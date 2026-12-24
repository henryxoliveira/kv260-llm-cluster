// =============================================================================
// sdp_ram.sv — simple dual-port block RAM: one write port, one read port
//
// "Simple dual port" means one side only writes and the other side only
// reads. Both use the same clock.
//
// The read is SYNCHRONOUS: present rd_addr on one clock edge and rd_data shows
// the word after that edge, so one clock later. That one register is not
// optional. A block RAM physically cannot read any other way, and writing the
// code in exactly this shape is what makes Vivado build it from RAMB36 blocks.
//
// Why this is its own module
// --------------------------
// It is only a few lines, and it used to sit inline in matvec_int8.sv. But the
// read register there was right next to the DSP multipliers, and Vivado 2025.2
// absorbed it into a DSP as an extra input register. With its register gone
// the memory had an unregistered read, could no longer be a block RAM, and was
// rebuilt from about 1,200 LUTs (warning Synth 8-6849).
//
// A module boundary marked keep_hierarchy is a fence the optimizer does not
// reach across. Inside the fence, this register belongs to the RAM.
//
// Reading and writing the same address in the same cycle
// ------------------------------------------------------
// Do not rely on what rd_data returns in that case. matvec_int8 never does it:
// x is written only between runs, and an assertion there enforces that.
// =============================================================================
module sdp_ram #(
    parameter int WORD_W = 128,   // bits per word
    parameter int DEPTH  = 512    // number of words, power of two
) (
    input  logic                     clk,

    input  logic                     wr_en,
    input  logic [$clog2(DEPTH)-1:0] wr_addr,
    input  logic [WORD_W-1:0]        wr_data,

    input  logic [$clog2(DEPTH)-1:0] rd_addr,
    output logic [WORD_W-1:0]        rd_data    // the word at rd_addr, one clock later
);

    if (DEPTH < 2 || (DEPTH & (DEPTH - 1)) != 0) begin : g_check_depth
        $error("DEPTH (%0d) must be a power of two and at least 2.", DEPTH);
    end
    if (WORD_W < 1) begin : g_check_word_w
        $error("WORD_W (%0d) must be at least 1.", WORD_W);
    end

    // ram_style asks for block RAM. Vivado warns if it cannot comply.
    (* ram_style = "block" *)
    logic [WORD_W-1:0] mem [DEPTH];

    always_ff @(posedge clk) begin : write_port
        if (wr_en)
            mem[wr_addr] <= wr_data;
    end

    // No reset and no enable: this is storage, not control state. The read
    // runs every clock; a read nobody uses costs nothing.
    always_ff @(posedge clk) begin : read_port
        rd_data <= mem[rd_addr];
    end

endmodule
