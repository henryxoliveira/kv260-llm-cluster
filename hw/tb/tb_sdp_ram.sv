// =============================================================================
// tb_sdp_ram.sv — self-checking testbench for sdp_ram
//
// Run:  cd hw/tb && make run-sdp-ram      (also part of plain `make`)
//
// A memory has no arithmetic to get wrong, so the reference model is simply
// "the last word written to each address", kept in an array here.
//
// What is checked
//   1. Fill every address, then read every address back.
//   2. The read takes exactly ONE clock: the word for the address presented
//      on one edge is on rd_data before the next edge, and not earlier.
//   3. Random writes and reads on the same cycles (different addresses), to
//      show the two ports do not disturb each other.
//   4. wr_en low never changes the memory.
//
// Reading an address in the same cycle it is written is NOT tested: the
// module says not to rely on it, and matvec_int8 never does it.
// =============================================================================
module tb_sdp_ram;

    localparam int WORD_W = 128;    // same shape matvec_int8 uses at LANES = 16
    localparam int DEPTH  = 512;
    localparam int ADDR_W = $clog2(DEPTH);

    localparam int CLK_HALF_PERIOD_NS = 5;
    localparam int RANDOM_CYCLES      = 20_000;

    logic clk;
    initial begin : clock_generator
        clk = 1'b0;
        forever #(CLK_HALF_PERIOD_NS) clk = ~clk;
    end

    logic              wr_en;
    logic [ADDR_W-1:0] wr_addr;
    logic [WORD_W-1:0] wr_data;
    logic [ADDR_W-1:0] rd_addr;
    logic [WORD_W-1:0] rd_data;

    sdp_ram #(
        .WORD_W(WORD_W),
        .DEPTH (DEPTH)
    ) dut (
        .clk    (clk),
        .wr_en  (wr_en),
        .wr_addr(wr_addr),
        .wr_data(wr_data),
        .rd_addr(rd_addr),
        .rd_data(rd_data)
    );

    // ---- Reference model and checker (one always block owns all of it) ----
    logic [WORD_W-1:0] model [DEPTH];       // last word written to each address
    logic              model_written [DEPTH];
    logic              checker_on;          // driven by the main sequence
    logic              rd_pending;          // a read was issued on the previous edge
    logic [ADDR_W-1:0] rd_addr_prev;
    int                reads_checked;
    int                errors;

    always @(posedge clk) begin : reference_model_and_checker
        if (!checker_on) begin
            rd_pending    <= 1'b0;
            reads_checked <= 0;
            errors        <= 0;
            for (int a = 0; a < DEPTH; a++) model_written[a] <= 1'b0;
        end else begin
            // Mirror the write port.
            if (wr_en) begin
                model[wr_addr]         <= wr_data;
                model_written[wr_addr] <= 1'b1;
            end

            // The address presented on the PREVIOUS edge must be answered now.
            // Skip addresses never written, and the same-cycle collision case.
            rd_pending   <= !(wr_en && wr_addr == rd_addr);
            rd_addr_prev <= rd_addr;
            if (rd_pending && model_written[rd_addr_prev]) begin
                reads_checked <= reads_checked + 1;
                if (rd_data !== model[rd_addr_prev]) begin
                    errors <= errors + 1;
                    if (errors < 8)
                        $display("  MISMATCH addr %0d: got %h expected %h",
                                 rd_addr_prev, rd_data, model[rd_addr_prev]);
                end
            end
        end
    end

    function automatic logic [WORD_W-1:0] random_word();
        logic [WORD_W-1:0] word;
        for (int bit_index = 0; bit_index < WORD_W; bit_index += 32)
            word[bit_index +: 32] = $urandom();
        return word;
    endfunction

    task automatic wait_cycles(input int n);
        for (int i = 0; i < n; i++) @(posedge clk);
    endtask

    initial begin : main
        logic [ADDR_W-1:0] random_wr_addr;
        logic [ADDR_W-1:0] random_rd_addr;

        wr_en      <= 1'b0;
        wr_addr    <= '0;
        wr_data    <= '0;
        rd_addr    <= '0;
        checker_on <= 1'b0;
        wait_cycles(2);
        checker_on <= 1'b1;
        @(posedge clk);

        // ---- 1. fill every address ----
        for (int a = 0; a < DEPTH; a++) begin
            wr_en   <= 1'b1;
            wr_addr <= ADDR_W'(a);
            wr_data <= random_word();
            @(posedge clk);
        end
        wr_en <= 1'b0;
        @(posedge clk);

        // ---- 2. read every address back, one per clock ----
        for (int a = 0; a < DEPTH; a++) begin
            rd_addr <= ADDR_W'(a);
            @(posedge clk);
        end
        wait_cycles(2);

        // ---- 3 and 4. random traffic on both ports at once ----
        for (int i = 0; i < RANDOM_CYCLES; i++) begin
            random_wr_addr = ADDR_W'($urandom_range(DEPTH - 1, 0));
            random_rd_addr = ADDR_W'($urandom_range(DEPTH - 1, 0));
            // Keep the two ports on different addresses (see header).
            if (random_rd_addr == random_wr_addr)
                random_rd_addr = random_rd_addr + ADDR_W'(1);
            wr_en   <= ($urandom_range(99, 0) < 40);     // write on about 40% of cycles
            wr_addr <= random_wr_addr;
            wr_data <= random_word();
            rd_addr <= random_rd_addr;
            @(posedge clk);
        end
        wr_en <= 1'b0;
        wait_cycles(3);

        if (errors != 0 || reads_checked < DEPTH + RANDOM_CYCLES / 2)
            $fatal(1, "FAILED tb_sdp_ram: %0d mismatches in %0d reads checked", errors, reads_checked);
        $display("PASS  tb_sdp_ram: %0d x %0d bits, %0d reads checked, 0 mismatches",
                 DEPTH, WORD_W, reads_checked);
        $finish;
    end

endmodule
