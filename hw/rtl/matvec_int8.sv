// =============================================================================
// matvec_int8.sv — int8 matrix-vector engine, v1:  group sums of  W · x
//
// STATUS: verified in simulation against a NumPy golden model (hw/tb). Not yet
// wrapped in AXI and not yet run on a board.
//
// What it computes
// ----------------
// llama2.c's quantized matmul (runq.c) does NOT produce one integer per row.
// It sums each group of GS elements in int32, then scales that sum by two
// floats on the CPU. So this engine emits ONE int32 PER GROUP:
//
//     y[row][group] = sum over k in the group of  W[row][k] * x[k]
//
// in the order row 0 group 0, row 0 group 1, ... The float scales stay on the
// ARM, which keeps everything in here exact integer math.
//
// How it is built
// ---------------
//   * x (int8) is loaded once into an on-chip block RAM (sdp_ram.sv). Every
//     row of W reuses it, so it is worth keeping next to the multipliers.
//   * W (int8) streams in row-major, LANES elements per clock ("one beat"),
//     over a valid/ready handshake. Each weight is used exactly once per
//     matvec, so weights are never stored. They flow straight through.
//   * Each beat goes through LANES multipliers, an adder tree, and an
//     accumulator. The last beat of a group pushes the total into a small FIFO.
//
// Pipeline (stage numbers are for LANES = 16; the tree depth follows LANES)
//
//   S0      handshake + three counters (beat-in-row, beat-in-group, row)
//   S1      x RAM read (synchronous) + weight beat registered beside it
//   S2      operand registers          -> DSP48E2 A/B registers
//   S3      LANES signed 8x8 products  -> DSP48E2 M register
//   S4      product register           -> DSP48E2 P register
//   S5..S8  adder tree, one register per level: 16 -> 8 -> 4 -> 2 -> 1
//   S9      accumulator (first beat of a group LOADS it)
//   S10     output FIFO holding {last, data}
//
// The pipeline never stalls in the middle. Every data register captures on
// every clock, and a 1-bit `valid` travelling beside the data says whether the
// contents mean anything. Flow control happens only at the two ends: w_ready
// at the entrance and the FIFO at the exit (see "Credits" below).
//
// Bit widths (why nothing can overflow)
// -------------------------------------
//   one product   : -128 * -128 = +16,384 = 2^14. Signed 15 bits only reach
//                   +16,383, so a product needs 16 signed bits.
//   one beat      : LANES products. 16 * 2^14 = 2^18, which needs 20 signed
//                   bits. In general PRODUCT_W + log2(LANES): each tree level
//                   adds two numbers, so each level needs one more bit.
//   one 64-group  : 64 * 2^14 = 2^20.
//   one full row  : LANES * MAX_COL_WORDS = 8,192 columns -> 2^27.
//   So the int32 accumulator (largest positive value 2^31 - 1) can never overflow.
//   A group sum below 2^24 also converts to float32 exactly, because float32
//   has a 24-bit significand. That is what lets the ARM reproduce runq.c.
//   An elaboration-time check below rejects parameters that break this.
//
// Reset policy
// ------------
// Synchronous, active low, and ONLY on control state (valid bits, counters,
// FIFO pointers). Data registers have no reset at all. Two reasons:
//   1. A DSP48E2's internal registers have no asynchronous reset, and a reset
//      the DSP cannot implement forces the tools to build those registers out
//      of ordinary fabric flip-flops instead.
//   2. Data guarded by valid = 0 is never looked at, so resetting it only
//      costs routing.
// =============================================================================
module matvec_int8 #(
    parameter int LANES         = 16,   // power of two; int8 elements per beat
    parameter int MAX_COL_WORDS = 512,  // x RAM depth in beats (512*16 = 8192 columns)
    parameter int FIFO_DEPTH    = 16,   // output FIFO entries, power of two
    parameter int ROW_W         = 16    // bits in the row counter (vocab is 32,000 rows)
) (
    input  logic clk,
    input  logic rst_n,                 // synchronous, active low

    // Config: hold stable from the first weight beat until y_last is taken.
    // All three must be >= 1.
    input  logic [$clog2(MAX_COL_WORDS):0] cfg_row_beats,    // n / LANES
    input  logic [$clog2(MAX_COL_WORDS):0] cfg_group_beats,  // GS / LANES; divides cfg_row_beats
    input  logic [ROW_W-1:0]               cfg_rows,         // d

    // Load x before streaming W. Never write during a run.
    input  logic                             x_wr_en,
    input  logic [$clog2(MAX_COL_WORDS)-1:0] x_wr_addr,
    input  logic [LANES*8-1:0]               x_wr_data,

    // Weights: row-major, element k of a beat in bits [8k+7:8k]
    input  logic               w_valid,
    output logic               w_ready,
    input  logic [LANES*8-1:0] w_data,

    // One int32 per group, in order: row 0 group 0, row 0 group 1, ...
    output logic               y_valid,
    input  logic               y_ready,
    output logic signed [31:0] y_data,
    output logic               y_last    // final result of the whole matvec (future TLAST)
);

    // -------------------------------------------------------------------------
    // Derived sizes. Nothing below uses a bare number for a width.
    // -------------------------------------------------------------------------
    localparam int ELEM_W      = 8;                       // int8 weights and activations
    localparam int PRODUCT_W   = 2 * ELEM_W;              // 16: int8 * int8
    localparam int TREE_LEVELS = $clog2(LANES);           // 4 for 16 lanes
    localparam int BEAT_SUM_W  = PRODUCT_W + TREE_LEVELS; // 20: sum of LANES products
    localparam int ACC_W       = 32;                      // y_data is int32
    localparam int WORD_W      = LANES * ELEM_W;          // 128: one beat
    localparam int ADDR_W      = $clog2(MAX_COL_WORDS);   // x RAM address bits
    localparam int BEATS_W     = ADDR_W + 1;              // can hold MAX_COL_WORDS itself
    localparam int FIFO_PTR_W  = $clog2(FIFO_DEPTH);
    localparam int COUNT_W     = FIFO_PTR_W + 1;          // can hold FIFO_DEPTH itself

    // The largest magnitude one product can have is 2^(PRODUCT_W-2) = 2^14.
    localparam int PRODUCT_MAX_LOG2 = PRODUCT_W - 2;

    // Pipeline stage numbers, used to index the control shift register.
    // Flags captured at the S0 handshake sit at index 1 while the data is in
    // S1, at index 2 while it is in S2, and so on.
    localparam int S_FIRST_REG = 1;                  // S1: RAM read / weight register
    localparam int S_TREE_OUT  = 4 + TREE_LEVELS;    // S8: last adder tree register

    // -------------------------------------------------------------------------
    // Elaboration-time parameter checks. These run when the design is built,
    // not while it simulates, so a bad parameter fails the build immediately.
    // -------------------------------------------------------------------------
    if (LANES < 2 || (LANES & (LANES - 1)) != 0) begin : g_check_lanes
        $error("LANES (%0d) must be a power of two and at least 2.", LANES);
    end
    if (MAX_COL_WORDS < 2 || (MAX_COL_WORDS & (MAX_COL_WORDS - 1)) != 0) begin : g_check_depth
        $error("MAX_COL_WORDS (%0d) must be a power of two and at least 2.", MAX_COL_WORDS);
    end
    if (FIFO_DEPTH < 2 || (FIFO_DEPTH & (FIFO_DEPTH - 1)) != 0) begin : g_check_fifo
        $error("FIFO_DEPTH (%0d) must be a power of two and at least 2.", FIFO_DEPTH);
    end
    if (ROW_W < 1) begin : g_check_row_w
        $error("ROW_W (%0d) must be at least 1.", ROW_W);
    end
    // Worst row sum = 2^14 * LANES * MAX_COL_WORDS. It must stay below 2^31,
    // so log2(LANES * MAX_COL_WORDS) may be at most 31 - 1 - 14 = 16.
    if (PRODUCT_MAX_LOG2 + $clog2(LANES * MAX_COL_WORDS) > ACC_W - 2) begin : g_check_overflow
        $error("A full row of %0d int8 columns could overflow the int32 accumulator.",
               LANES * MAX_COL_WORDS);
    end

    // =========================================================================
    // S0: input handshake and the three counters
    // =========================================================================
    // A weight beat is transferred on a clock edge where w_valid and w_ready
    // are both high. Nothing else in the design looks at w_valid.
    logic w_fire;
    assign w_fire = w_valid && w_ready;

    // Three separate counters, because they answer three separate questions:
    //   beat_in_row   : which word of x does this beat multiply against?
    //   beat_in_group : is this the first / last beat of a group sum?
    //   row           : is this the last row of the whole job?
    // The starter engine used ONE counter for the first two, which is why it
    // could only ever produce one result per row.
    logic [ADDR_W-1:0] beat_in_row;     // doubles as the x RAM read address
    logic [ADDR_W-1:0] beat_in_group;
    logic [ROW_W-1:0]  row;

    // Index of the last beat. The config holds a count (1..MAX_COL_WORDS) and
    // needs ADDR_W+1 bits; count-1 is an index (0..MAX_COL_WORDS-1) and fits
    // in ADDR_W bits, so the top bit is dropped on purpose.
    //
    // A consequence: the top bit of cfg_row_beats and cfg_group_beats never
    // reaches any logic, and Vivado reports it as a port with no load
    // (Synth 8-7129). That is expected. The top bit is set only for the value
    // MAX_COL_WORDS itself, and MAX_COL_WORDS - 1 has the same low bits as
    // 0 - 1 (all ones). So a count of MAX_COL_WORDS works, and a count of 0,
    // which is not allowed, would behave like MAX_COL_WORDS.
    logic [ADDR_W-1:0] row_last_beat;
    logic [ADDR_W-1:0] group_last_beat;
    assign row_last_beat   = ADDR_W'(cfg_row_beats   - BEATS_W'(1));
    assign group_last_beat = ADDR_W'(cfg_group_beats - BEATS_W'(1));

    logic s0_first_in_group;   // this beat starts a new group sum
    logic s0_last_in_group;    // this beat completes a group sum
    logic s0_last_in_row;
    logic s0_last_row;
    logic s0_last_in_job;      // this beat completes the final result of the matvec

    assign s0_first_in_group = (beat_in_group == '0);
    assign s0_last_in_group  = (beat_in_group == group_last_beat);
    assign s0_last_in_row    = (beat_in_row   == row_last_beat);
    assign s0_last_row       = (row == cfg_rows - ROW_W'(1));
    assign s0_last_in_job    = s0_last_in_row && s0_last_row;

    // x address: restarts at the end of each ROW, because every row of W is
    // multiplied against the same x from the beginning.
    always_ff @(posedge clk) begin : beat_in_row_counter
        if (!rst_n)
            beat_in_row <= '0;
        else if (w_fire)
            beat_in_row <= s0_last_in_row ? '0 : beat_in_row + ADDR_W'(1);
    end

    // Group position: restarts at the end of each GROUP.
    always_ff @(posedge clk) begin : beat_in_group_counter
        if (!rst_n)
            beat_in_group <= '0;
        else if (w_fire)
            beat_in_group <= s0_last_in_group ? '0 : beat_in_group + ADDR_W'(1);
    end

    // Row number: advances at the end of each row and wraps to 0 after the
    // last one, so the next job can start with no reset in between.
    always_ff @(posedge clk) begin : row_counter
        if (!rst_n)
            row <= '0;
        else if (w_fire && s0_last_in_row)
            row <= s0_last_row ? '0 : row + ROW_W'(1);
    end

    // =========================================================================
    // Control shift register: flags that travel beside the data
    // =========================================================================
    // Bit [k] describes the beat whose data is currently in stage Sk. Each
    // clock, everything moves up one position, exactly like the data does.
    // The length comes from LANES (through TREE_LEVELS), never a literal.
    logic [S_TREE_OUT:S_FIRST_REG] valid_q;           // a real beat is in this stage
    logic [S_TREE_OUT:S_FIRST_REG] first_in_group_q;
    logic [S_TREE_OUT:S_FIRST_REG] last_in_group_q;
    logic [S_TREE_OUT:S_FIRST_REG] last_in_job_q;

    // valid is control state, so it is the one that gets a reset. After reset
    // the pipeline is "empty" no matter what the data registers contain.
    always_ff @(posedge clk) begin : valid_shift
        if (!rst_n)
            valid_q <= '0;
        else
            valid_q <= {valid_q[S_TREE_OUT-1:S_FIRST_REG], w_fire};
    end

    // The other flags are only ever used together with valid, so they need no
    // reset. (Without one, the tools are free to pack them into shift-register
    // LUTs instead of spending a flip-flop per stage.)
    always_ff @(posedge clk) begin : flag_shift
        first_in_group_q <= {first_in_group_q[S_TREE_OUT-1:S_FIRST_REG], s0_first_in_group};
        last_in_group_q  <= {last_in_group_q [S_TREE_OUT-1:S_FIRST_REG], s0_last_in_group};
        last_in_job_q    <= {last_in_job_q   [S_TREE_OUT-1:S_FIRST_REG], s0_last_in_job};
    end

    // =========================================================================
    // S1: x RAM read, with the weight beat registered beside it
    // =========================================================================
    // x lives in a block RAM (sdp_ram.sv). A block RAM read is SYNCHRONOUS:
    // the address goes in on one clock edge and the data comes out after it.
    // That built-in register is stage S1 for x. The weight beat gets a plain
    // register in the same stage so the two stay aligned.
    //
    // The read runs every clock, valid beat or not. An unneeded read costs
    // nothing and it keeps the read path free of enable logic.
    //
    // keep_hierarchy tells Vivado not to optimize across this module's
    // boundary. Without it, a DSP multiplier absorbed the RAM's read register
    // as an extra input register, and the RAM could no longer be built from
    // block RAM (measured in Vivado 2025.2; see sdp_ram.sv).
    logic [WORD_W-1:0] s1_x_word;   // x word for the beat in S1
    logic [WORD_W-1:0] s1_w_word;   // weight beat in S1

    (* keep_hierarchy = "yes" *)
    sdp_ram #(
        .WORD_W(WORD_W),
        .DEPTH (MAX_COL_WORDS)
    ) u_x_ram (
        .clk    (clk),
        .wr_en  (x_wr_en),
        .wr_addr(x_wr_addr),
        .wr_data(x_wr_data),
        .rd_addr(beat_in_row),
        .rd_data(s1_x_word)
    );

    always_ff @(posedge clk) begin : weight_beat_register
        s1_w_word <= w_data;
    end

    // =========================================================================
    // S2, S3, S4: one multiplier per lane
    // =========================================================================
    // A DSP48E2 slice has registers built in at its inputs (A, B), after the
    // multiplier (M) and at its output (P). Writing exactly that register
    // pattern lets Vivado absorb all three stages into the slice, so the
    // multiply runs at the DSP's full speed and costs no fabric flip-flops.
    logic signed [PRODUCT_W-1:0] s4_product [LANES];

    for (genvar lane = 0; lane < LANES; lane++) begin : g_lane
        // `signed` matters here. A part-select like word[8*lane +: 8] is
        // UNSIGNED in SystemVerilog even if `word` is signed. Copying the 8
        // bits into a signed variable is what makes -1 mean -1 and not 255.
        logic signed [ELEM_W-1:0]    s2_w_elem;
        logic signed [ELEM_W-1:0]    s2_x_elem;

        // use_dsp is a hint to Vivado: build the multiply that drives this
        // signal in a DSP48E2. Without it, Vivado 2025.2 builds an 8x8
        // multiply out of LUTs and carry chains, because so small a multiply
        // uses only a corner of the DSP's 27x18 multiplier. We have DSPs to
        // spare and want the hardened, pre-pipelined one.
        //   * This is still inference. No DSP primitive is instantiated, and
        //     simulators ignore the attribute.
        //   * It is on this ONE signal on purpose. On the whole module it
        //     would pull the adder tree and accumulator into DSPs as well.
        (* use_dsp = "yes" *)
        logic signed [PRODUCT_W-1:0] s3_mult;

        // S2: operand registers (DSP A and B registers).
        always_ff @(posedge clk) begin : operand_registers
            s2_w_elem <= s1_w_word[lane*ELEM_W +: ELEM_W];
            s2_x_elem <= s1_x_word[lane*ELEM_W +: ELEM_W];
        end

        // S3: signed multiply into the DSP M register. Both operands are
        // sign-extended to the product width first, so the multiply is done
        // at 16 bits and nothing is truncated.
        always_ff @(posedge clk) begin : multiply
            s3_mult <= PRODUCT_W'(s2_w_elem) * PRODUCT_W'(s2_x_elem);
        end

        // S4: product register (DSP P register).
        always_ff @(posedge clk) begin : product_register
            s4_product[lane] <= s3_mult;
        end
    end

    // =========================================================================
    // S5..S8: adder tree, one register per level
    // =========================================================================
    // Adding 16 numbers in one clock would chain four adders back to back.
    // Registering every level means each clock period only has to fit ONE
    // adder. The price is latency (4 more cycles), which is free here because
    // nothing waits on a single beat's result.
    //
    // Level L takes 2*NODES inputs of IN_W bits and produces NODES sums of
    // IN_W+1 bits (two N-bit numbers need N+1 bits for their sum).
    for (genvar level = 0; level < TREE_LEVELS; level++) begin : g_tree
        localparam int NODES = LANES >> (level + 1);   // 8, 4, 2, 1
        localparam int IN_W  = PRODUCT_W + level;      // 16, 17, 18, 19
        localparam int OUT_W = IN_W + 1;               // 17, 18, 19, 20

        logic signed [OUT_W-1:0] sum_q [NODES];

        for (genvar node = 0; node < NODES; node++) begin : g_node
            logic signed [IN_W-1:0] left;
            logic signed [IN_W-1:0] right;

            if (level == 0) begin : g_from_products
                assign left  = s4_product[2*node];
                assign right = s4_product[2*node + 1];
            end else begin : g_from_previous_level
                assign left  = g_tree[level-1].sum_q[2*node];
                assign right = g_tree[level-1].sum_q[2*node + 1];
            end

            always_ff @(posedge clk) begin : add_pair
                sum_q[node] <= OUT_W'(left) + OUT_W'(right);
            end
        end
    end

    // The single output of the last level: the dot product of one beat.
    logic signed [BEAT_SUM_W-1:0] s8_beat_sum;
    assign s8_beat_sum = g_tree[TREE_LEVELS-1].sum_q[0];

    // Flags for the beat that is leaving the tree.
    logic s8_valid;
    logic s8_first_in_group;
    logic s8_last_in_group;
    logic s8_last_in_job;
    assign s8_valid          = valid_q         [S_TREE_OUT];
    assign s8_first_in_group = first_in_group_q[S_TREE_OUT];
    assign s8_last_in_group  = last_in_group_q [S_TREE_OUT];
    assign s8_last_in_job    = last_in_job_q   [S_TREE_OUT];

    // =========================================================================
    // S9: accumulator
    // =========================================================================
    // The first beat of a group LOADS the accumulator; later beats ADD to it.
    // Because loading replaces the old value, no cycle is ever spent clearing
    // it, and the next group can arrive on the very next clock. This is also
    // why the accumulator needs no reset.
    logic signed [ACC_W-1:0] s9_acc;
    logic                    s9_result_valid;   // s9_acc holds a finished group sum
    logic                    s9_result_last;    // ...and it is the last one of the job

    always_ff @(posedge clk) begin : accumulator
        if (s8_valid) begin
            if (s8_first_in_group)
                s9_acc <= ACC_W'(s8_beat_sum);
            else
                s9_acc <= s9_acc + ACC_W'(s8_beat_sum);
        end
    end

    always_ff @(posedge clk) begin : result_valid_register
        if (!rst_n)
            s9_result_valid <= 1'b0;
        else
            s9_result_valid <= s8_valid && s8_last_in_group;
    end

    always_ff @(posedge clk) begin : result_last_register
        s9_result_last <= s8_last_in_job;
    end

    // =========================================================================
    // S10: output FIFO
    // =========================================================================
    // A small first-in first-out buffer of {last, data}. It is what lets the
    // pipeline keep running while the consumer of y is briefly busy.
    //
    // The read is combinational (the head entry is always on y_data), which
    // for 16 entries maps to LUT RAM. That also gives the valid/ready rule for
    // free: the head entry cannot change until it is popped.
    logic [ACC_W:0]          fifo_mem [FIFO_DEPTH];   // bit ACC_W = last, rest = data
    logic [FIFO_PTR_W-1:0]   fifo_wr_ptr;
    logic [FIFO_PTR_W-1:0]   fifo_rd_ptr;
    logic [COUNT_W-1:0]      fifo_count;              // entries currently stored
    logic                    fifo_push;
    logic                    fifo_pop;

    assign fifo_push = s9_result_valid;
    assign fifo_pop  = y_valid && y_ready;

    always_ff @(posedge clk) begin : fifo_write
        if (fifo_push)
            fifo_mem[fifo_wr_ptr] <= {s9_result_last, s9_acc};
    end

    // FIFO_DEPTH is a power of two, so the pointers wrap around by themselves
    // when they overflow. No compare-and-reset needed.
    always_ff @(posedge clk) begin : fifo_write_pointer
        if (!rst_n)
            fifo_wr_ptr <= '0;
        else if (fifo_push)
            fifo_wr_ptr <= fifo_wr_ptr + FIFO_PTR_W'(1);
    end

    always_ff @(posedge clk) begin : fifo_read_pointer
        if (!rst_n)
            fifo_rd_ptr <= '0;
        else if (fifo_pop)
            fifo_rd_ptr <= fifo_rd_ptr + FIFO_PTR_W'(1);
    end

    always_ff @(posedge clk) begin : fifo_counter
        if (!rst_n)
            fifo_count <= '0;
        else begin
            case ({fifo_push, fifo_pop})
                2'b10:   fifo_count <= fifo_count + COUNT_W'(1);
                2'b01:   fifo_count <= fifo_count - COUNT_W'(1);
                default: fifo_count <= fifo_count;   // neither, or both at once
            endcase
        end
    end

    assign y_valid          = (fifo_count != '0);
    assign {y_last, y_data} = fifo_mem[fifo_rd_ptr];

    // =========================================================================
    // Credits: backpressure decided at the entrance
    // =========================================================================
    // `outstanding` counts results that have been PROMISED but not yet taken:
    // +1 when the last beat of a group is accepted (that group will produce a
    //    result about ten clocks later),
    // -1 when a result leaves on the y stream.
    //
    // New beats are accepted only while outstanding < FIFO_DEPTH. So every
    // group already inside the pipeline has a FIFO slot reserved for it, and
    // no stage ever needs a "please wait" signal. That is what "the pipeline
    // never stalls" rests on.
    //
    // w_ready comes straight from this register. It does not depend on w_valid
    // or y_ready, so there is no combinational path from one port to another.
    //
    // FIFO_DEPTH should be larger than the pipeline depth (10 stages at 16
    // lanes). Otherwise one-beat groups would use up every credit before the
    // first result comes out, which is still correct but throttles the input.
    logic [COUNT_W-1:0] outstanding;
    logic               result_promised;
    logic               result_taken;

    assign result_promised = w_fire && s0_last_in_group;
    assign result_taken    = fifo_pop;

    always_ff @(posedge clk) begin : credit_counter
        if (!rst_n)
            outstanding <= '0;
        else begin
            case ({result_promised, result_taken})
                2'b10:   outstanding <= outstanding + COUNT_W'(1);
                2'b01:   outstanding <= outstanding - COUNT_W'(1);
                default: outstanding <= outstanding;   // neither, or both at once
            endcase
        end
    end

    assign w_ready = (outstanding < COUNT_W'(FIFO_DEPTH));

    // =========================================================================
    // Assertions (simulation only; enable with Verilator's --assert)
    // =========================================================================
    // These state the rules the design relies on. If one ever fires, the bug
    // is reported at the cycle it happens instead of as a wrong number later.
`ifndef SYNTHESIS
    // valid/ready rule on y: once offered, a result stays offered, unchanged,
    // until it is taken.
    a_y_holds_until_taken: assert property (
        @(posedge clk) disable iff (!rst_n)
        (y_valid && !y_ready) |=> (y_valid && $stable(y_data) && $stable(y_last))
    ) else $error("y changed or dropped valid before y_ready");

    // The FIFO is never written while full and never read while empty.
    a_fifo_no_overflow: assert property (
        @(posedge clk) disable iff (!rst_n)
        !(fifo_push && fifo_count == COUNT_W'(FIFO_DEPTH))
    ) else $error("output FIFO overflow: a result was lost");

    a_fifo_no_underflow: assert property (
        @(posedge clk) disable iff (!rst_n)
        !(fifo_pop && fifo_count == '0)
    ) else $error("output FIFO underflow");

    // The credit counter never promises more results than the FIFO can hold,
    // and the FIFO never holds more than was promised.
    a_credits_bounded: assert property (
        @(posedge clk) disable iff (!rst_n)
        outstanding <= COUNT_W'(FIFO_DEPTH)
    ) else $error("outstanding (%0d) exceeds FIFO_DEPTH", outstanding);

    a_fifo_within_credits: assert property (
        @(posedge clk) disable iff (!rst_n)
        fifo_count <= outstanding
    ) else $error("FIFO holds %0d entries but only %0d were promised", fifo_count, outstanding);

    // Config sanity, checked whenever a beat is accepted.
    a_cfg_in_range: assert property (
        @(posedge clk) disable iff (!rst_n)
        w_fire |-> (cfg_rows != '0 &&
                    cfg_group_beats != '0 &&
                    cfg_row_beats != '0 &&
                    cfg_row_beats <= BEATS_W'(MAX_COL_WORDS))
    ) else $error("bad config: rows, group_beats, row_beats must be >= 1 and row_beats <= MAX_COL_WORDS");

    // cfg_group_beats must divide cfg_row_beats: a row always ends on a group
    // boundary.
    a_row_ends_on_group: assert property (
        @(posedge clk) disable iff (!rst_n)
        (w_fire && s0_last_in_row) |-> s0_last_in_group
    ) else $error("cfg_group_beats does not divide cfg_row_beats");

    // x must not be written during a run. A run lasts from the first weight
    // beat until the last result is taken, which is exactly when any of these
    // is true: a beat is being accepted, the counters are partway through a
    // job, a beat is still in the pipeline, or a result is still owed.
    logic run_in_progress;
    assign run_in_progress = w_fire ||
                             (beat_in_row != '0) || (beat_in_group != '0) || (row != '0) ||
                             (valid_q != '0) || s9_result_valid || (outstanding != '0);

    a_no_x_write_during_run: assert property (
        @(posedge clk) disable iff (!rst_n)
        !(x_wr_en && run_in_progress)
    ) else $error("x was written while a matvec was running");
`endif

endmodule
