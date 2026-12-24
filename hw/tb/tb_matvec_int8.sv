// =============================================================================
// tb_matvec_int8.sv — self-checking testbench for matvec_int8
//
// Run:  cd hw/tb && make          (needs Verilator >= 5.0 and NumPy)
//
// This testbench computes NO expected values. gen_vectors.py (NumPy) writes the
// inputs and the expected outputs to hex files; this file drives the inputs
// and compares what comes out, result by result.
//
// Structure
//   * main sequence (one `initial`): for each stall profile, run every case in
//     the manifest back to back with no reset in between, then a set of
//     mid-job resets each followed by a clean job.
//   * monitor (one `always`): the only place that looks at the handshakes. It
//     checks y_data and y_last on every result and counts cycles.
//   * y_ready driver (one `always`): random backpressure.
//
// Each testbench variable has exactly one writer (main sequence or monitor).
// Every DUT input is driven with a nonblocking assignment (<=), so the DUT
// sees a new value on the clock edge AFTER the one where the testbench set it,
// the same as if a real register were driving it. That avoids simulation
// races between the testbench and the design.
//
// Plusargs
//   +vectors=<dir>   vector directory (default vectors/lanes<LANES>)
//   +case=<name>     run only this case (skips the reset tests)
//   +wstall=<pct> +ystall=<pct>   run only this stall profile
//   +trace           dump tb_matvec_int8.vcd
// =============================================================================
module tb_matvec_int8 #(
    parameter int LANES = 16
);

    // ---- DUT parameters ----
    localparam int MAX_COL_WORDS = 512;
    localparam int FIFO_DEPTH    = 16;
    localparam int ROW_W         = 16;

    localparam int WORD_W  = LANES * 8;
    localparam int ADDR_W  = $clog2(MAX_COL_WORDS);
    localparam int BEATS_W = ADDR_W + 1;

    // ---- Testbench limits and pass criteria ----
    localparam int MAX_CASES   = 256;
    localparam int MAX_W_BEATS = 1 << 16;       // weight beats in one case
    localparam int MAX_RESULTS = 1 << 16;       // results in one case

    // With no stalls, first weight beat -> last result must take at most
    // (beats + this many) cycles.
    localparam int THROUGHPUT_SLACK_CYCLES = 16;
    // A full default run must compare at least this many outputs.
    localparam int MIN_OUTPUTS_FULL_RUN = 10_000;
    // Cycles with no forward progress before the test gives up loudly.
    localparam int TIMEOUT_CYCLES = 20_000;
    localparam int MAX_MISMATCH_PRINTS_PER_JOB = 8;

    localparam int CLK_HALF_PERIOD_NS = 5;      // 100 MHz, only matters for waveforms
    localparam int RESET_CYCLES       = 3;

    // Stall percentages. Every case runs under all 3 x 3 combinations of
    // (w_valid stall, y_ready stall), because the two sides fail differently:
    // a slow consumer with a fast producer is what fills the output FIFO.
    localparam int NUM_STALL_LEVELS = 3;
    localparam int unsigned STALL_PCT [NUM_STALL_LEVELS] = '{0, 30, 80};

    // Tallies: categories 0..4 come from the manifest; 5 is for the clean jobs
    // that run right after a mid-job reset.
    localparam int TALLY_AFTER_RESET = 5;
    localparam int NUM_TALLIES       = 6;

    function automatic string tally_name(input int tally);
        case (tally)
            0:       return "real shapes";
            1:       return "extremes (widest row)";
            2:       return "identity";
            3:       return "edge shapes";
            4:       return "random shapes";
            default: return "clean job after mid-job reset";
        endcase
    endfunction

    // =========================================================================
    // Clock and DUT
    // =========================================================================
    logic clk;
    initial begin : clock_generator
        clk = 1'b0;
        forever #(CLK_HALF_PERIOD_NS) clk = ~clk;
    end

    logic                rst_n;
    logic [BEATS_W-1:0]  cfg_row_beats;
    logic [BEATS_W-1:0]  cfg_group_beats;
    logic [ROW_W-1:0]    cfg_rows;
    logic                x_wr_en;
    logic [ADDR_W-1:0]   x_wr_addr;
    logic [WORD_W-1:0]   x_wr_data;
    logic                w_valid;
    logic                w_ready;
    logic [WORD_W-1:0]   w_data;
    logic                y_valid;
    logic                y_ready;
    logic signed [31:0]  y_data;
    logic                y_last;

    matvec_int8 #(
        .LANES        (LANES),
        .MAX_COL_WORDS(MAX_COL_WORDS),
        .FIFO_DEPTH   (FIFO_DEPTH),
        .ROW_W        (ROW_W)
    ) dut (
        .clk            (clk),
        .rst_n          (rst_n),
        .cfg_row_beats  (cfg_row_beats),
        .cfg_group_beats(cfg_group_beats),
        .cfg_rows       (cfg_rows),
        .x_wr_en        (x_wr_en),
        .x_wr_addr      (x_wr_addr),
        .x_wr_data      (x_wr_data),
        .w_valid        (w_valid),
        .w_ready        (w_ready),
        .w_data         (w_data),
        .y_valid        (y_valid),
        .y_ready        (y_ready),
        .y_data         (y_data),
        .y_last         (y_last)
    );

    // =========================================================================
    // Test vectors (filled from files; nothing here is computed)
    // =========================================================================
    string vector_dir;
    int    num_cases;
    string case_name        [MAX_CASES];
    int    case_category    [MAX_CASES];
    int    case_row_beats   [MAX_CASES];
    int    case_group_beats [MAX_CASES];
    int    case_rows        [MAX_CASES];

    logic [WORD_W-1:0] x_vec [MAX_COL_WORDS];   // current case: x, one beat per entry
    logic [WORD_W-1:0] w_vec [MAX_W_BEATS];     // current case: W, row-major beats
    logic [31:0]       y_exp [MAX_RESULTS];     // current case: expected results

    // =========================================================================
    // State owned by the main sequence
    // =========================================================================
    int unsigned w_stall_pct;        // chance (%) of an idle cycle before each weight beat
    int unsigned y_stall_pct;        // chance (%) that y_ready is low in a cycle
    logic        mon_reset;          // clears every monitor counter (start of test)
    logic        mon_clear;          // one-cycle pulse: clears the per-job counters
    logic        job_active;         // results are expected right now
    int          exp_total;          // results expected from the current job
    int          exp_groups_per_row; // only used to print row/group of a mismatch
    string       current_case;

    int jobs_run          [NUM_TALLIES];
    int jobs_failed       [NUM_TALLIES];
    int outputs_in_tally  [NUM_TALLIES];
    int throughput_checks;
    int throughput_failures;
    int resets_done;
    int jobs_since_reset;
    int longest_run_without_reset;
    int config_changes;
    int prev_row_beats, prev_group_beats, prev_rows;

    // =========================================================================
    // Random backpressure on y
    // =========================================================================
    always @(posedge clk) begin : y_ready_driver
        y_ready <= ($urandom_range(99, 0) >= y_stall_pct);
    end

    // =========================================================================
    // Monitor: the only code that watches the handshakes
    // =========================================================================
    // It samples on the clock edge, so it sees exactly the values the DUT sees.
    int unsigned cycle;
    // Per job (cleared by mon_clear)
    int          results_seen;
    int          job_mismatches;
    int          job_beats;             // weight beats accepted
    int          input_stall_cycles;    // cycles with w_valid high but w_ready low
    int unsigned first_fire_cycle;
    int unsigned last_take_cycle;
    // Whole run (cleared by mon_reset)
    int          total_compared;
    int          total_mismatches;
    int          total_unexpected;
    // Coverage: proof that the stalled profiles really reach the corners.
    int          total_backpressure_cycles;   // w_valid high, w_ready low (credits used up)
    int          total_fifo_full_cycles;      // output FIFO completely full

    logic exp_last;
    assign exp_last = (results_seen == exp_total - 1);

    always @(posedge clk) begin : monitor
        if (mon_reset) begin
            cycle              <= 0;
            results_seen       <= 0;
            job_mismatches     <= 0;
            job_beats          <= 0;
            input_stall_cycles <= 0;
            first_fire_cycle   <= 0;
            last_take_cycle    <= 0;
            total_compared     <= 0;
            total_mismatches   <= 0;
            total_unexpected   <= 0;
            total_backpressure_cycles <= 0;
            total_fifo_full_cycles    <= 0;
        end else begin
            cycle <= cycle + 1;

            if (rst_n) begin
                // ---- weight side ----
                if (w_valid && w_ready) begin
                    if (job_beats == 0) first_fire_cycle <= cycle;
                    job_beats <= job_beats + 1;
                end
                if (w_valid && !w_ready) begin
                    input_stall_cycles        <= input_stall_cycles + 1;
                    total_backpressure_cycles <= total_backpressure_cycles + 1;
                end
                // Looks inside the DUT by hierarchical name. Fine in a testbench.
                if (int'(dut.fifo_count) == FIFO_DEPTH)
                    total_fifo_full_cycles <= total_fifo_full_cycles + 1;

                // ---- result side ----
                if (y_valid && y_ready) begin
                    if (!job_active || mon_clear || results_seen >= exp_total) begin
                        total_unexpected <= total_unexpected + 1;
                        $display("  UNEXPECTED result %0d (y_last=%b) with no result pending, case %s",
                                 y_data, y_last, current_case);
                    end else begin
                        total_compared  <= total_compared + 1;
                        results_seen    <= results_seen + 1;
                        last_take_cycle <= cycle;
                        if (y_data !== $signed(y_exp[results_seen]) || y_last !== exp_last) begin
                            total_mismatches <= total_mismatches + 1;
                            job_mismatches   <= job_mismatches + 1;
                            if (job_mismatches < MAX_MISMATCH_PRINTS_PER_JOB)
                                $display("  MISMATCH %s row %0d group %0d: got %0d expected %0d (y_last got %b expected %b)",
                                         current_case,
                                         results_seen / exp_groups_per_row,
                                         results_seen % exp_groups_per_row,
                                         y_data, $signed(y_exp[results_seen]),
                                         y_last, exp_last);
                        end
                    end
                end
            end

            // Written last on purpose: when two nonblocking assignments in one
            // block target the same variable, the later one wins.
            if (mon_clear) begin
                results_seen       <= 0;
                job_mismatches     <= 0;
                job_beats          <= 0;
                input_stall_cycles <= 0;
            end
        end
    end

    // =========================================================================
    // Helpers
    // =========================================================================
    task automatic wait_cycles(input int n);
        for (int i = 0; i < n; i++) @(posedge clk);
    endtask

    function automatic int find_case(input string name);
        for (int c = 0; c < num_cases; c++)
            if (case_name[c] == name) return c;
        $fatal(1, "case '%s' is not in the manifest", name);
        return 0;
    endfunction

    task automatic read_manifest();
        int    fd;
        int    fields;
        int    manifest_lanes;
        int    manifest_depth;
        string word_lanes, word_depth, word_cases;
        string path;

        path = {vector_dir, "/manifest.txt"};
        fd = $fopen(path, "r");
        if (fd == 0)
            $fatal(1, "cannot open %s (run `make vectors` first)", path);

        fields = $fscanf(fd, "%s %d %s %d %s %d",
                         word_lanes, manifest_lanes, word_depth, manifest_depth,
                         word_cases, num_cases);
        if (fields != 6 || word_lanes != "lanes" || word_depth != "max_col_words" ||
            word_cases != "cases")
            $fatal(1, "%s: malformed header line", path);
        if (manifest_lanes != LANES)
            $fatal(1, "%s was generated for LANES=%0d but this testbench has LANES=%0d",
                   path, manifest_lanes, LANES);
        if (manifest_depth != MAX_COL_WORDS)
            $fatal(1, "%s was generated for MAX_COL_WORDS=%0d, testbench has %0d",
                   path, manifest_depth, MAX_COL_WORDS);
        if (num_cases < 1 || num_cases > MAX_CASES)
            $fatal(1, "%s: %0d cases, testbench supports 1..%0d", path, num_cases, MAX_CASES);

        for (int c = 0; c < num_cases; c++) begin
            fields = $fscanf(fd, "%s %d %d %d %d",
                             case_name[c], case_category[c],
                             case_row_beats[c], case_group_beats[c], case_rows[c]);
            if (fields != 5)
                $fatal(1, "%s: malformed line for case %0d", path, c);
            if (case_rows[c] * case_row_beats[c] > MAX_W_BEATS)
                $fatal(1, "case %s has too many weight beats for the testbench", case_name[c]);
        end
        $fclose(fd);
    endtask

    // Hold reset for a few cycles, then check the engine came up idle.
    task automatic reset_dut();
        rst_n      <= 1'b0;
        w_valid    <= 1'b0;
        x_wr_en    <= 1'b0;
        job_active <= 1'b0;
        mon_clear  <= 1'b0;
        wait_cycles(RESET_CYCLES);
        rst_n <= 1'b1;
        wait_cycles(2);
        if (y_valid !== 1'b0 || w_ready !== 1'b1)
            $fatal(1, "after reset: y_valid=%b (want 0), w_ready=%b (want 1)", y_valid, w_ready);
        resets_done      = resets_done + 1;
        jobs_since_reset = 0;
    endtask

    // =========================================================================
    // Run one job
    // =========================================================================
    // abort_after_beats < 0 : run the whole job and check every result.
    // abort_after_beats >= 0: send only that many weight beats, idle for
    //                         abort_idle_cycles, and return. The caller then
    //                         resets the DUT (the mid-job reset test).
    // Lint waiver, scoped to these two arguments: `c` and `tally` are plain
    // ints used as array indexes, so the tool reports their upper bits as
    // unused (the arrays have far fewer than 2^32 entries). That is expected.
    /* verilator lint_off UNUSEDSIGNAL */
    task automatic run_job(input int c,
                           input int tally,
    /* verilator lint_on UNUSEDSIGNAL */
                           input int abort_after_beats,
                           input int abort_idle_cycles);
        int  total_beats;
        int  beats_to_send;
        int  waited;
        int  unexpected_before;
        int  cycles_used;
        int  cycle_limit;
        bit  aborting;
        bit  failed;

        aborting          = (abort_after_beats >= 0);
        total_beats       = case_rows[c] * case_row_beats[c];
        beats_to_send     = aborting ? ((abort_after_beats < total_beats) ? abort_after_beats : total_beats)
                                     : total_beats;
        unexpected_before = total_unexpected;

        // ---- load this case's vectors from the files NumPy wrote ----
        $readmemh({vector_dir, "/", case_name[c], ".x.hex"}, x_vec, 0, case_row_beats[c] - 1);
        $readmemh({vector_dir, "/", case_name[c], ".w.hex"}, w_vec, 0, total_beats - 1);
        exp_groups_per_row = case_row_beats[c] / case_group_beats[c];
        exp_total          = case_rows[c] * exp_groups_per_row;
        $readmemh({vector_dir, "/", case_name[c], ".y.hex"}, y_exp, 0, exp_total - 1);
        current_case = case_name[c];

        if (case_row_beats[c] != prev_row_beats || case_group_beats[c] != prev_group_beats ||
            case_rows[c] != prev_rows)
            config_changes = config_changes + 1;
        prev_row_beats   = case_row_beats[c];
        prev_group_beats = case_group_beats[c];
        prev_rows        = case_rows[c];

        // ---- configure, and clear the monitor's per-job counters ----
        @(posedge clk);
        cfg_row_beats   <= BEATS_W'(case_row_beats[c]);
        cfg_group_beats <= BEATS_W'(case_group_beats[c]);
        cfg_rows        <= ROW_W'(case_rows[c]);
        job_active      <= 1'b1;
        mon_clear       <= 1'b1;
        @(posedge clk);
        mon_clear       <= 1'b0;

        // ---- load x into the engine's RAM, one beat per clock ----
        for (int beat = 0; beat < case_row_beats[c]; beat++) begin
            x_wr_en   <= 1'b1;
            x_wr_addr <= ADDR_W'(beat);
            x_wr_data <= x_vec[beat];
            @(posedge clk);
        end
        x_wr_en <= 1'b0;

        // ---- stream W ----
        for (int beat = 0; beat < beats_to_send; beat++) begin
            // Random idle cycles first (an upstream that isn't always ready).
            while ($urandom_range(99, 0) < w_stall_pct) begin
                w_valid <= 1'b0;
                @(posedge clk);
            end
            w_valid <= 1'b1;
            w_data  <= w_vec[beat];
            // valid/ready rule: once valid is high the beat must hold still
            // until an edge where w_ready is also high.
            waited = 0;
            do begin
                @(posedge clk);
                waited++;
                if (waited > TIMEOUT_CYCLES)
                    $fatal(1, "TIMEOUT in %s: w_ready stayed low for %0d cycles at beat %0d of %0d (%0d of %0d results seen)",
                           case_name[c], waited, beat, total_beats, results_seen, exp_total);
            end while (!w_ready);
        end
        w_valid <= 1'b0;

        if (aborting) begin
            wait_cycles(abort_idle_cycles);
            return;
        end

        // ---- wait for every result ----
        waited = 0;
        while (results_seen < exp_total) begin
            @(posedge clk);
            waited++;
            if (waited > TIMEOUT_CYCLES)
                $fatal(1, "TIMEOUT in %s: only %0d of %0d results after all %0d weight beats were sent",
                       case_name[c], results_seen, exp_total, total_beats);
        end
        // A few idle cycles so a stray extra result would be caught.
        wait_cycles(3);
        job_active <= 1'b0;
        @(posedge clk);

        // ---- judge the job ----
        failed = (job_mismatches != 0) || (results_seen != exp_total) ||
                 (total_unexpected != unexpected_before);

        if (w_stall_pct == 0 && y_stall_pct == 0) begin
            cycles_used = int'(last_take_cycle - first_fire_cycle) + 1;
            cycle_limit = total_beats + THROUGHPUT_SLACK_CYCLES;
            throughput_checks = throughput_checks + 1;
            $display("  %-26s n=%5d GS=%5d rows=%3d | beats=%5d results=%5d cycles=%5d (limit %5d) util=%5.1f%% w_ready-low cycles=%0d",
                     case_name[c], case_row_beats[c] * LANES, case_group_beats[c] * LANES,
                     case_rows[c], total_beats, exp_total, cycles_used, cycle_limit,
                     100.0 * real'(total_beats) / real'(cycles_used), input_stall_cycles);
            if (cycles_used > cycle_limit || input_stall_cycles != 0) begin
                $display("  THROUGHPUT FAIL %s: %0d cycles for %0d beats (limit %0d), w_ready low for %0d cycles",
                         case_name[c], cycles_used, total_beats, cycle_limit, input_stall_cycles);
                throughput_failures = throughput_failures + 1;
                failed = 1'b1;
            end
        end

        jobs_run[tally]         = jobs_run[tally] + 1;
        outputs_in_tally[tally] = outputs_in_tally[tally] + results_seen;
        if (failed) begin
            jobs_failed[tally] = jobs_failed[tally] + 1;
            $display("  JOB FAILED: %s (w_stall=%0d%% y_stall=%0d%%): %0d mismatches, %0d of %0d results",
                     case_name[c], w_stall_pct, y_stall_pct, job_mismatches, results_seen, exp_total);
        end

        jobs_since_reset = jobs_since_reset + 1;
        if (jobs_since_reset > longest_run_without_reset)
            longest_run_without_reset = jobs_since_reset;
    endtask

    // =========================================================================
    // Mid-job reset: abort a job partway, reset, then run a clean job
    // =========================================================================
    task automatic reset_tests();
        int          victim;
        int          follow_up;
        int          abort_beats;
        int          idle_cycles;
        int unsigned saved_y_stall;

        victim = find_case("real_n288_gs32");
        for (int variant = 0; variant < 4; variant++) begin
            saved_y_stall = y_stall_pct;
            idle_cycles   = 0;
            case (variant)
                // One beat in: the pipeline holds a single half-finished group.
                0: begin abort_beats = 1;  follow_up = find_case("edge_one_beat_per_group"); end
                // Mid-group and mid-row, results still in flight.
                1: begin abort_beats = 7;  follow_up = find_case("identity_n96_gs32"); end
                // Consumer fully blocked: send exactly enough beats to use every
                // credit, wait for the FIFO to fill, then reset with y_valid high.
                2: begin
                    abort_beats = FIFO_DEPTH * case_group_beats[victim];
                    idle_cycles = 24;
                    y_stall_pct = 100;
                    follow_up   = find_case("real_n288_gs32");
                end
                // Deep into the job, partway through a row.
                default: begin abort_beats = 333; follow_up = find_case("random_00"); end
            endcase

            run_job(victim, TALLY_AFTER_RESET, abort_beats, idle_cycles);
            reset_dut();
            y_stall_pct = saved_y_stall;
            run_job(follow_up, TALLY_AFTER_RESET, -1, 0);
        end
    endtask

    // =========================================================================
    // Main sequence
    // =========================================================================
    initial begin : main
        string       only_case;
        int unsigned only_w_stall;
        int unsigned only_y_stall;
        bit          filter_case;
        bit          filter_profile;
        int          jobs_before;
        int          outputs_before;
        int          backpressure_before;
        int          fifo_full_before;
        int          total_jobs;
        int          total_failed;
        bit          any_failure;

        if ($test$plusargs("trace")) begin
            $dumpfile("tb_matvec_int8.vcd");
            $dumpvars(0, tb_matvec_int8);
        end
        if (!$value$plusargs("vectors=%s", vector_dir))
            vector_dir = $sformatf("vectors/lanes%0d", LANES);
        filter_case    = ($value$plusargs("case=%s", only_case) != 0);
        filter_profile = ($value$plusargs("wstall=%d", only_w_stall) != 0);
        if (($value$plusargs("ystall=%d", only_y_stall) != 0) != filter_profile)
            $fatal(1, "+wstall and +ystall must be given together");

        // ---- time 0: every DUT input gets a defined value ----
        rst_n           <= 1'b0;
        cfg_row_beats   <= BEATS_W'(1);
        cfg_group_beats <= BEATS_W'(1);
        cfg_rows        <= ROW_W'(1);
        x_wr_en         <= 1'b0;
        x_wr_addr       <= '0;
        x_wr_data       <= '0;
        w_valid         <= 1'b0;
        w_data          <= '0;
        mon_reset       <= 1'b1;
        mon_clear       <= 1'b0;
        job_active      <= 1'b0;
        w_stall_pct     = 0;
        y_stall_pct     = 0;
        exp_total       = 0;
        exp_groups_per_row = 1;
        current_case    = "(none)";

        read_manifest();
        $display("tb_matvec_int8: LANES=%0d MAX_COL_WORDS=%0d FIFO_DEPTH=%0d, %0d cases from %s",
                 LANES, MAX_COL_WORDS, FIFO_DEPTH, num_cases, vector_dir);
        if (filter_case) void'(find_case(only_case));

        wait_cycles(2);
        mon_reset <= 1'b0;
        reset_dut();
        resets_done = 0;     // the power-on reset doesn't count as a mid-job reset

        for (int wi = 0; wi < NUM_STALL_LEVELS; wi++) begin
            for (int yi = 0; yi < NUM_STALL_LEVELS; yi++) begin
                if (filter_profile && (STALL_PCT[wi] != only_w_stall || STALL_PCT[yi] != only_y_stall))
                    continue;
                w_stall_pct = STALL_PCT[wi];
                y_stall_pct = STALL_PCT[yi];
                $display("---- stall profile: w_valid idle %0d%%, y_ready low %0d%% ----",
                         w_stall_pct, y_stall_pct);

                jobs_before    = 0;
                outputs_before = total_compared;
                backpressure_before = total_backpressure_cycles;
                fifo_full_before    = total_fifo_full_cycles;
                for (int t = 0; t < NUM_TALLIES; t++) jobs_before += jobs_run[t];

                for (int c = 0; c < num_cases; c++) begin
                    if (filter_case && case_name[c] != only_case) continue;
                    run_job(c, case_category[c], -1, 0);
                end
                if (!filter_case) reset_tests();

                total_jobs = 0;
                for (int t = 0; t < NUM_TALLIES; t++) total_jobs += jobs_run[t];
                $display("     %0d jobs, %0d outputs compared | w_ready held low for %0d cycles, FIFO full for %0d cycles",
                         total_jobs - jobs_before, total_compared - outputs_before,
                         total_backpressure_cycles - backpressure_before,
                         total_fifo_full_cycles - fifo_full_before);
            end
        end

        // ---- summary ----
        total_jobs   = 0;
        total_failed = 0;
        $display("");
        $display("==== SUMMARY  LANES=%0d ====", LANES);
        for (int t = 0; t < NUM_TALLIES; t++) begin
            total_jobs   += jobs_run[t];
            total_failed += jobs_failed[t];
            $display("  %-30s %4d jobs %7d outputs  %s", tally_name(t), jobs_run[t],
                     outputs_in_tally[t],
                     (jobs_run[t] == 0) ? "NOT RUN" : (jobs_failed[t] == 0) ? "PASS" : "FAIL");
        end
        $display("  back-to-back jobs with no reset: longest run %0d jobs, %0d config changes in total",
                 longest_run_without_reset, config_changes);
        $display("  mid-job resets: %0d", resets_done);
        $display("  throughput (no-stall profile): %0d jobs checked against beats+%0d, %0d failed",
                 throughput_checks, THROUGHPUT_SLACK_CYCLES, throughput_failures);
        $display("  coverage: w_ready held low for %0d cycles, output FIFO full for %0d cycles",
                 total_backpressure_cycles, total_fifo_full_cycles);
        $display("  int32 outputs compared against NumPy: %0d  (mismatches %0d, unexpected %0d)",
                 total_compared, total_mismatches, total_unexpected);

        any_failure = (total_failed != 0) || (total_mismatches != 0) || (total_unexpected != 0) ||
                      (throughput_failures != 0) || (total_jobs == 0);
        if (!filter_case && !filter_profile && total_compared < MIN_OUTPUTS_FULL_RUN) begin
            $display("  FAIL: a full run must compare at least %0d outputs", MIN_OUTPUTS_FULL_RUN);
            any_failure = 1'b1;
        end
        // A regression that never pushes back on the engine has not tested the
        // credit logic, however many numbers matched.
        if (!filter_case && !filter_profile &&
            (total_backpressure_cycles == 0 || total_fifo_full_cycles == 0)) begin
            $display("  FAIL: the stalled profiles never filled the FIFO or never held w_ready low");
            any_failure = 1'b1;
        end

        if (any_failure)
            $fatal(1, "FAILED  LANES=%0d: %0d of %0d jobs failed", LANES, total_failed, total_jobs);
        $display("PASS  LANES=%0d: %0d jobs, %0d outputs matched NumPy", LANES, total_jobs, total_compared);
        $finish;
    end

endmodule
