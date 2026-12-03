`timescale 1ns / 1ps

module tb_feature_extraction_v2;

    localparam int NUM_SAMPLES    = 512;
    localparam int FS             = 360;
    localparam int REFRACTORY_CNT = 50;

    reg         clk = 1'b0;
    always #10 clk = ~clk;

    reg         rst_n         = 1'b0;
    reg         soft_reset    = 1'b0;
    reg         start_compute = 1'b0;
    reg  [15:0] ecg_threshold = 16'd2;

    wire [8:0]  sample_addr;
    reg  [7:0]  sample_in     = 8'd0;
    wire        read_en;

    wire signed [15:0] f_rms;
    wire signed [15:0] f_var;
    wire signed [15:0] f_peak;
    wire signed [15:0] f_zc;
    wire signed [15:0] f_ptp;
    wire signed [15:0] f_crest;
    wire signed [15:0] f_half_ratio;
    wire signed [15:0] f_max;
    wire signed [15:0] f_rr;
    wire signed [15:0] f_rr_prev;
    wire signed [15:0] f_rr_ratio;
    wire signed [15:0] f_rr_diff;
    wire               feature_valid;
    wire               overflow;

    // 1-cycle synchronous RAM model matching Gowin_SDPB Bypass mode
    reg [7:0] mem [0:NUM_SAMPLES-1];
    always @(posedge clk) begin
        if (read_en)
            sample_in <= mem[sample_addr];
    end

    feature_extraction_v2 #(
        .DATA_IN_WIDTH (8),
        .DATA_OUT_WIDTH(16),
        .NUM_SAMPLES   (NUM_SAMPLES),
        .FS            (FS),
        .REFRACTORY_CNT(REFRACTORY_CNT)
    ) dut (
        .clk           (clk),
        .rst_n         (rst_n),
        .soft_reset    (soft_reset),
        .start_compute (start_compute),
        .ecg_threshold (ecg_threshold),
        .read_enable   (1'b0),
        .sample_addr   (sample_addr),
        .sample_in     (sample_in),
        .read_en       (read_en),
        .f_rms         (f_rms),
        .f_var         (f_var),
        .f_peak        (f_peak),
        .f_zc          (f_zc),
        .f_ptp         (f_ptp),
        .f_crest       (f_crest),
        .f_half_ratio  (f_half_ratio),
        .f_max         (f_max),
        .f_rr          (f_rr),
        .f_rr_prev     (f_rr_prev),
        .f_rr_ratio    (f_rr_ratio),
        .f_rr_diff     (f_rr_diff),
        .feature_valid (feature_valid),
        .overflow      (overflow)
    );

    // Golden state mirroring persistent RR across windows
    longint unsigned g_rr_cur  = 0;
    longint unsigned g_rr_prev = 0;

    int checks = 0;
    int errors = 0;

    // Exact integer square root for golden verification
    function automatic longint unsigned isqrt64(input longint unsigned x);
        longint unsigned lo, hi, mid, sq;
        begin
            if (x == 0) return 0;
            lo = 0;
            hi = (x > 64'h0000_0000_FFFF_FFFF) ? 64'h0000_0000_FFFF_FFFF : x;
            while (lo < hi) begin
                mid = (lo + hi + 1) >> 1;
                sq = mid * mid;
                if (sq <= x)
                    lo = mid;
                else
                    hi = mid - 1;
            end
            return lo;
        end
    endfunction

    task automatic check_eq(
        input string label,
        input longint signed actual,
        input longint signed expected
    );
        begin
            checks++;
            if (actual !== expected) begin
                errors++;
                $display("FAIL [%s]: actual=%0d expected=%0d", label, actual, expected);
            end
        end
    endtask

    task automatic run_and_verify(
        input string case_name,
        input logic signed [15:0] thresh_val
    );
        longint signed   s_sum;
        longint unsigned s_sum_sq, s_sq_h1, s_sq_h2;
        int              s_max, s_min, s_peak_abs;
        int              s_zc, prev_sgn, cur_sgn;
        int              s_del, val;
        longint unsigned rr_tmr;
        bit              first_pk;
        longint unsigned var_num, var_q, rms_full, h1_q, h2_q;
        longint unsigned crest_u, half_u, rr_u, rr_p_u, rr_rat_u, rr_diff_u;
        longint unsigned rr_p_eff;
        longint signed   rr_diff_s, max_s;
        logic signed [15:0] e_rms, e_var, e_peak, e_zc, e_ptp, e_crest;
        logic signed [15:0] e_half, e_max, e_rr, e_rr_prev, e_rr_ratio, e_rr_diff;
        bit                 e_ovf;
        int                 cycles;
        begin
            ecg_threshold = thresh_val;

            // Compute independent golden from mem[0:511]
            s_sum = 0;
            s_sum_sq = 0;
            s_sq_h1 = 0;
            s_sq_h2 = 0;
            s_max = -128;
            s_min = 127;
            s_peak_abs = 0;
            s_zc = 0;
            prev_sgn = 0;
            rr_tmr = 0;
            first_pk = 0;
            s_del = 0;
            e_ovf = 0;

            for (int k = 0; k < NUM_SAMPLES; k++) begin
                val = $signed(mem[k]);
                s_sum += val;
                s_sum_sq += longint'(val) * longint'(val);
                if (k < 256)
                    s_sq_h1 += longint'(val) * longint'(val);
                else
                    s_sq_h2 += longint'(val) * longint'(val);

                if ((val < 0 ? -val : val) > s_peak_abs)
                    s_peak_abs = (val < 0 ? -val : val);
                if (val > s_max) s_max = val;
                if (val < s_min) s_min = val;

                cur_sgn = (val > 0) ? 1 : ((val < 0) ? 2 : 0);
                if (k > 0 && cur_sgn != prev_sgn)
                    s_zc++;
                prev_sgn = cur_sgn;

                if ((s_del > $signed(thresh_val)) && (val < s_del) && (rr_tmr > REFRACTORY_CNT)) begin
                    if (!first_pk) begin
                        first_pk = 1'b1;
                        rr_tmr = 0;
                    end else begin
                        g_rr_prev = (g_rr_cur > 0) ? g_rr_cur : rr_tmr;
                        g_rr_cur  = rr_tmr;
                        rr_tmr    = 0;
                    end
                end else begin
                    rr_tmr++;
                end
                s_del = val;
            end

            max_s = longint'(s_max) * 4096;
            if (max_s > 32767) begin e_max = 16'sh7FFF; e_ovf = 1'b1; end
            else if (max_s < -32768) begin e_max = -16'sh8000; e_ovf = 1'b1; end
            else e_max = max_s[15:0];

            if (s_peak_abs * 4096 > 32767) begin e_peak = 16'sh7FFF; e_ovf = 1'b1; end
            else e_peak = 16'(s_peak_abs * 4096);

            if ((s_max - s_min) * 4096 > 32767) begin e_ptp = 16'sh7FFF; e_ovf = 1'b1; end
            else e_ptp = 16'((s_max - s_min) * 4096);

            e_zc = 16'(s_zc * 8);

            var_num = (512 * s_sum_sq) - longint'((s_sum < 0 ? -s_sum : s_sum) * (s_sum < 0 ? -s_sum : s_sum));
            var_q = var_num >> 6;
            if (var_q > 32767) begin e_var = 16'sh7FFF; e_ovf = 1'b1; end
            else e_var = var_q[15:0];

            rms_full = isqrt64(s_sum_sq << 15);
            if (rms_full > 32767) begin e_rms = 16'sh7FFF; e_ovf = 1'b1; end
            else e_rms = rms_full[15:0];

            h1_q = isqrt64(s_sq_h1 << 16);
            h2_q = isqrt64(s_sq_h2 << 16);

            if (rms_full == 0) e_crest = 0;
            else begin
                crest_u = (longint'(s_peak_abs) << 24) / rms_full;
                if (crest_u > 32767) begin e_crest = 16'sh7FFF; e_ovf = 1'b1; end
                else e_crest = crest_u[15:0];
            end

            if (h2_q == 0) e_half = 0;
            else begin
                half_u = (h1_q << 12) / h2_q;
                if (half_u > 32767) begin e_half = 16'sh7FFF; e_ovf = 1'b1; end
                else e_half = half_u[15:0];
            end

            rr_p_eff = (g_rr_prev > 0) ? g_rr_prev : g_rr_cur;

            rr_u = (g_rr_cur << 12) / FS;
            if (rr_u > 32767) begin e_rr = 16'sh7FFF; e_ovf = 1'b1; end
            else e_rr = rr_u[15:0];

            rr_p_u = (rr_p_eff << 12) / FS;
            if (rr_p_u > 32767) begin e_rr_prev = 16'sh7FFF; e_ovf = 1'b1; end
            else e_rr_prev = rr_p_u[15:0];

            if (rr_p_eff == 0) e_rr_ratio = 16'sd4096;
            else begin
                rr_rat_u = (g_rr_cur << 12) / rr_p_eff;
                if (rr_rat_u > 32767) begin e_rr_ratio = 16'sh7FFF; e_ovf = 1'b1; end
                else e_rr_ratio = rr_rat_u[15:0];
            end

            rr_diff_s = longint'(g_rr_cur) - longint'(rr_p_eff);
            rr_diff_u = ((rr_diff_s < 0 ? -rr_diff_s : rr_diff_s) << 12) / FS;
            if (rr_diff_s < 0) begin
                if (rr_diff_u > 32768) begin e_rr_diff = -16'sh8000; e_ovf = 1'b1; end
                else if (rr_diff_u == 32768) e_rr_diff = -16'sh8000;
                else e_rr_diff = -16'(rr_diff_u[15:0]);
            end else begin
                if (rr_diff_u > 32767) begin e_rr_diff = 16'sh7FFF; e_ovf = 1'b1; end
                else e_rr_diff = 16'(rr_diff_u[15:0]);
            end

            // Drive DUT
            @(negedge clk);
            start_compute = 1'b1;
            @(negedge clk);
            start_compute = 1'b0;

            cycles = 0;
            while (feature_valid !== 1'b1 && cycles < 5000) begin
                @(posedge clk);
                #1;
                cycles++;
            end
            if (feature_valid !== 1'b1)
                $fatal(1, "TIMEOUT in %s (cycles=%0d state=%0d)", case_name, cycles, dut.state);

            check_eq({case_name, ".f_rms"},        f_rms,        e_rms);
            check_eq({case_name, ".f_var"},        f_var,        e_var);
            check_eq({case_name, ".f_peak"},       f_peak,       e_peak);
            check_eq({case_name, ".f_zc"},         f_zc,         e_zc);
            check_eq({case_name, ".f_ptp"},        f_ptp,        e_ptp);
            check_eq({case_name, ".f_crest"},      f_crest,      e_crest);
            check_eq({case_name, ".f_half_ratio"}, f_half_ratio, e_half);
            check_eq({case_name, ".f_max"},        f_max,        e_max);
            check_eq({case_name, ".f_rr"},         f_rr,         e_rr);
            check_eq({case_name, ".f_rr_prev"},    f_rr_prev,    e_rr_prev);
            check_eq({case_name, ".f_rr_ratio"},   f_rr_ratio,   e_rr_ratio);
            check_eq({case_name, ".f_rr_diff"},    f_rr_diff,    e_rr_diff);
            check_eq({case_name, ".overflow"},     overflow,     e_ovf);

            $display("PASS %-18s (%0d cycles) rms=%0d var=%0d crest=%0d half=%0d rr=%0d rr_prev=%0d rr_diff=%0d ovf=%0b",
                     case_name, cycles, f_rms, f_var, f_crest, f_half_ratio, f_rr, f_rr_prev, f_rr_diff, overflow);
        end
    endtask

    task automatic clear_mem(input logic signed [7:0] val);
        for (int i = 0; i < NUM_SAMPLES; i++) mem[i] = val;
    endtask

    task automatic place_peak(input int idx, input logic signed [7:0] pk);
        mem[idx - 1] = pk - 8'sd1;
        mem[idx]     = pk;
        mem[idx + 1] = pk - 8'sd1;
    endtask

    initial begin
        @(negedge clk);
        rst_n = 1'b0;
        repeat (4) @(negedge clk);
        rst_n = 1'b1;
        repeat (2) @(negedge clk);

        // Case 1: Small signed ECG-like waveform [-3..+3], 2 peaks (100, 300), ovf=0
        for (int i = 0; i < NUM_SAMPLES; i++)
            mem[i] = (i % 4 == 0) ? 8'sd1 : ((i % 4 == 2) ? -8'sd1 : 8'sd0);
        place_peak(100, 8'sd3);
        place_peak(300, 8'sd3);
        run_and_verify("case1_ecg_2peaks", 16'sd2);

        // Case 2: Consecutive window #2 (wider RR: peaks at 80 and 380)
        for (int i = 0; i < NUM_SAMPLES; i++) mem[i] = 8'sd0;
        place_peak(80,  8'sd4);
        place_peak(380, 8'sd4);
        run_and_verify("case2_wide_rr", 16'sd2);
        check_eq("case2_rr_ratio_gt1", (f_rr_ratio > 16'sd4096), 1);
        check_eq("case2_rr_diff_pos",  (f_rr_diff > 16'sd0), 1);

        // Case 3: Consecutive window #3 (shorter RR: peaks at 100 and 220)
        for (int i = 0; i < NUM_SAMPLES; i++) mem[i] = 8'sd0;
        place_peak(100, 8'sd4);
        place_peak(220, 8'sd4);
        run_and_verify("case3_short_rr", 16'sd2);
        check_eq("case3_rr_ratio_lt1", (f_rr_ratio < 16'sd4096), 1);
        check_eq("case3_rr_diff_neg",  (f_rr_diff < 16'sd0), 1);

        // Case 4: Asymmetric halves (+4/-4 first half, +2/-2 second half -> half_ratio = 8192)
        for (int i = 0; i < NUM_SAMPLES; i++) begin
            if (i < 256) mem[i] = (i % 2 == 0) ? 8'sd4 : -8'sd4;
            else         mem[i] = (i % 2 == 0) ? 8'sd2 : -8'sd2;
        end
        run_and_verify("case4_half_ratio2", 16'sd10);
        check_eq("case4_exact_8192", f_half_ratio, 16'sd8192);

        // Case 5: 3-state zero crossing (+1, 0, -1, 0, ...)
        for (int i = 0; i < NUM_SAMPLES; i++) begin
            case (i % 4)
                0: mem[i] = 8'sd1;
                1: mem[i] = 8'sd0;
                2: mem[i] = -8'sd1;
                default: mem[i] = 8'sd0;
            endcase
        end
        run_and_verify("case5_zc_3state", 16'sd10);

        // Case 6: soft_reset + all-zero window (div-by-zero guards)
        @(negedge clk);
        soft_reset = 1'b1;
        g_rr_cur = 0; g_rr_prev = 0;
        @(negedge clk);
        soft_reset = 1'b0;
        clear_mem(8'sd0);
        run_and_verify("case6_all_zero", 16'sd2);
        check_eq("case6_rr_ratio_guard", f_rr_ratio, 16'sd4096);
        check_eq("case6_ovf_zero",       overflow,   0);

        // Case 7: Constant -3 window
        clear_mem(-8'sd3);
        run_and_verify("case7_const_neg3", 16'sd2);
        check_eq("case7_fmax",  f_max,  -16'sd12288);
        check_eq("case7_fpeak", f_peak,  16'sd12288);
        check_eq("case7_fptp",  f_ptp,   16'sd0);
        check_eq("case7_fvar",  f_var,   16'sd0);
        check_eq("case7_frms",  f_rms,   16'sd12288);
        check_eq("case7_fcrest",f_crest, 16'sd4096);
        check_eq("case7_ovf",   overflow, 0);

        // Case 8: Exact -8 boundary (f_max = -32768 without overflow, f_peak = 32767 with overflow)
        clear_mem(-8'sd8);
        run_and_verify("case8_neg8_bound", 16'sd2);
        check_eq("case8_fmax_min", f_max, -64'sd32768);
        check_eq("case8_fpeak_sat", f_peak, 16'sd32767);
        check_eq("case8_ovf", overflow, 1);

        // Case 9: Full-scale [-128, +127] stress (no signed wrap, unclipped rms_full_q & rms_h1_q)
        for (int i = 0; i < NUM_SAMPLES; i++)
            mem[i] = (i % 2 == 0) ? -8'sd128 : 8'sd127;
        run_and_verify("case9_fullscale", 16'sd200);
        check_eq("case9_frms_sat",  f_rms,        16'sd32767);
        check_eq("case9_fvar_sat",  f_var,        16'sd32767);
        check_eq("case9_fpeak_sat", f_peak,       16'sd32767);
        check_eq("case9_fptp_sat",  f_ptp,        16'sd32767);
        check_eq("case9_crest_ok",  f_crest,      16'sd4112);
        check_eq("case9_half_ok",   f_half_ratio, 16'sd4096);

        // Case 10: Refractory rejection (peaks 20 samples apart) + soft_reset mid-compute
        clear_mem(8'sd0);
        place_peak(100, 8'sd4);
        place_peak(120, 8'sd4); // < 50 samples from 100 -> rejected
        place_peak(250, 8'sd4); // >= 50 samples from 100 -> accepted!
        // Start then abort mid-accumulation via soft_reset
        @(negedge clk);
        start_compute = 1'b1;
        @(negedge clk);
        start_compute = 1'b0;
        repeat (30) @(negedge clk);
        soft_reset = 1'b1;
        g_rr_cur = 0; g_rr_prev = 0;
        @(negedge clk);
        soft_reset = 1'b0;
        check_eq("case10_idle_after_srst", dut.state, 0);
        // Re-run cleanly
        run_and_verify("case10_refrac_srst", 16'sd2);

        if (errors != 0)
            $fatal(1, "TB_FEATURE_EXTRACTION_V2 FAIL: checks=%0d errors=%0d", checks, errors);

        $display("TB_FEATURE_EXTRACTION_V2 PASS: checks=%0d errors=%0d", checks, errors);
        $finish;
    end

endmodule
