`timescale 1ns / 1ps

// =============================================================================
// Feature Extraction v2 (Q4.12 Math + Synthesizable Gowin FPGA Architecture)
// =============================================================================
// Combines:
//   - Q4.12 mathematical definitions & signed RR peak detection from
//     features_extrac.v (matching weight.mi and hr_top.v).
//   - Synthesizable FPGA hardware architecture from feature_extraction.v:
//     * 3-cycle RAM read FSM (ADDR -> WAIT -> READ) matching Gowin_SDPB Bypass
//       (READ_MODE = 0, 1-cycle latency) + window_buffer read_en/sample_addr.
//     * Synchronous soft_reset & clean async rst_n.
//     * Shared 20-cycle restoring sqrt engine (3 sqrts sequentially).
//     * Shared 32-cycle restoring divider engine (6 divisions sequentially).
//     * Signed 16-bit Q4.12 saturation [-32768..+32767] (fixes signed wrap
//       bug in features_extrac.v's 61440 clip) and unclipped internal RMS
//       registers for crest / half_ratio divisions.
// =============================================================================

module feature_extraction_v2 #(
    parameter DATA_IN_WIDTH  = 8,
    parameter DATA_OUT_WIDTH = 16,
    parameter NUM_SAMPLES    = 512,
    parameter FS             = 360,
    parameter REFRACTORY_CNT = 50,
    parameter ADAPTIVE_RR    = 0,
    parameter PRE_SCALE_Q412 = 0
) (
    input  wire                              clk,
    input  wire                              rst_n,
    input  wire                              soft_reset,

    input  wire                              start_compute,
    input  wire [15:0]                       ecg_threshold,

    input  wire                              read_enable, // Unused (kept for compat)
    output reg  [8:0]                        sample_addr,
    input  wire [DATA_IN_WIDTH-1:0]          sample_in,
    output reg                               read_en,

    output reg  signed [DATA_OUT_WIDTH-1:0]  f_rms,        // Q4.12 unsigned-sat [+7.999]
    output reg  signed [DATA_OUT_WIDTH-1:0]  f_var,        // Q4.12 unsigned-sat [+7.999]
    output reg  signed [DATA_OUT_WIDTH-1:0]  f_peak,       // Q4.12 |x|max [+7.999]
    output reg  signed [DATA_OUT_WIDTH-1:0]  f_zc,         // Q4.12 zc_cnt/512*4096
    output reg  signed [DATA_OUT_WIDTH-1:0]  f_ptp,        // Q4.12 (max-min) [+7.999]
    output reg  signed [DATA_OUT_WIDTH-1:0]  f_crest,      // Q4.12 |peak|/rms [+7.999]
    output reg  signed [DATA_OUT_WIDTH-1:0]  f_half_ratio, // Q4.12 rms_h1/rms_h2 [+7.999]
    output reg  signed [DATA_OUT_WIDTH-1:0]  f_max,        // Q4.12 signed [-8.0..+7.999]
    output reg  signed [DATA_OUT_WIDTH-1:0]  f_rr,         // Q4.12 seconds [+7.999]
    output reg  signed [DATA_OUT_WIDTH-1:0]  f_rr_prev,    // Q4.12 seconds [+7.999]
    output reg  signed [DATA_OUT_WIDTH-1:0]  f_rr_ratio,   // Q4.12 rr/rr_prev [+7.999]
    output reg  signed [DATA_OUT_WIDTH-1:0]  f_rr_diff,    // Q4.12 seconds signed

    output reg                               feature_valid,
    output reg                               overflow
);

    // =========================================================================
    // Local Parameters & Constants
    // =========================================================================
    localparam [3:0] S_IDLE            = 4'd0;
    localparam [3:0] S_ACCUMULATE_ADDR = 4'd1;
    localparam [3:0] S_ACCUMULATE_WAIT = 4'd2;
    localparam [3:0] S_ACCUMULATE_READ = 4'd3;
    localparam [3:0] S_CALC_BASE       = 4'd4;
    localparam [3:0] S_CALC_VAR        = 4'd5;
    localparam [3:0] S_SQRT            = 4'd6;
    localparam [3:0] S_DIV_LOAD        = 4'd7;
    localparam [3:0] S_DIV_RUN         = 4'd8;
    localparam [3:0] S_DONE            = 4'd9;
    localparam [3:0] S_ACCUMULATE_SQ   = 4'd10;
    localparam [3:0] S_CALC_VAR_SQ     = 4'd11;

    localparam [15:0] REFRACTORY_U16 = REFRACTORY_CNT;
    localparam [19:0] FS_U20         = FS;
    localparam [9:0]  HALF_SAMPLES   = NUM_SAMPLES >> 1;
    localparam [9:0]  LAST_SAMPLE    = NUM_SAMPLES - 1;
    localparam signed [15:0] Q412_POS_MAX = 16'sh7FFF;
    localparam signed [15:0] Q412_NEG_MIN = 16'sh8000;

    // =========================================================================
    // State & Accumulation Registers
    // =========================================================================
    reg [3:0]  state;
    reg [9:0]  sample_cnt;

    reg signed [31:0] sum;
    reg        [23:0] sum_square;  // Max 512 * 128^2 = 2^23
    reg        [22:0] sum_sq_h1;   // Max 256 * 128^2 = 2^22
    reg        [22:0] sum_sq_h2;   // Max 256 * 128^2 = 2^22

    reg signed [7:0]  max_reg;
    reg signed [7:0]  min_reg;
    reg        [7:0]  peak_abs_reg;

    reg        [15:0] zc_cnt;
    reg        [1:0]  prev_sign;   // 2'b01 (>0), 2'b10 (<0), 2'b00 (==0)

    // Pipeline Registers (Timing Optimization)
    reg        [7:0]  sample_reg;
    reg        [15:0] sample_sq_reg;
    reg        [16:0] abs_sum_reg;
    reg        [33:0] sum_sq_term_reg;

    // RR Detection
    reg        [15:0] rr_timer;
    reg        [15:0] rr_current;
    reg        [15:0] rr_previous;
    reg               first_peak_found;
    reg signed [7:0]  sample_delayed;
    reg               win_seen;
    reg signed [7:0]  peak_env;
    reg signed [15:0] eff_thresh;

    // =========================================================================
    // Shared Restoring Sqrt Engine (40-bit radicand -> 20-bit root, 20 cycles)
    // =========================================================================
    reg  [1:0]  sq_sel;       // 0: rms_full, 1: rms_h1, 2: rms_h2
    reg  [39:0] sq_in;
    reg  [20:0] sq_rem;
    reg  [19:0] sq_root;
    reg  [4:0]  sq_cnt;
    reg  [19:0] rms_full_q;   // Unclipped Q4.12 RMS for crest divisor
    reg  [19:0] rms_h1_q;     // Unclipped Q4.12 half-1 RMS
    reg  [19:0] rms_h2_q;     // Unclipped Q4.12 half-2 RMS

    // =========================================================================
    // Shared Restoring Divider Engine (32-bit / 20-bit -> 32-bit, 32 cycles)
    // =========================================================================
    reg  [2:0]  div_sel;      // 0:crest, 1:half_ratio, 2:rr, 3:rr_prev, 4:rr_ratio, 5:rr_diff
    reg  [31:0] div_dividend;
    reg  [31:0] div_quot;
    reg  [19:0] div_divisor;
    reg  [20:0] div_rem;
    reg  [5:0]  div_cnt;
    reg         div_neg;

    // =========================================================================
    // Combinational Helpers
    // =========================================================================
    // Stage 1 (from BSRAM sample_in -> registered in S_ACCUMULATE_SQ)
    wire signed [7:0]  sample_in_s  = sample_in;
    wire signed [8:0]  sample_in_s9 = {sample_in_s[7], sample_in_s};
    wire signed [17:0] sample_sq_s  = sample_in_s9 * sample_in_s9;

    // Stage 2 (from registered sample_reg -> accumulated in S_ACCUMULATE_READ)
    wire signed [7:0] sample_s   = sample_reg;
    wire        [7:0] abs_sample = sample_reg[7] ? (~sample_reg + 8'd1) : sample_reg;
    wire        [1:0] curr_sign  = (sample_s > 8'sd0) ? 2'b01 :
                                   ((sample_s < 8'sd0) ? 2'b10 : 2'b00);

    // Peak-to-peak span (0..255)
    wire [8:0] ptp_span = $signed({max_reg[7], max_reg}) - $signed({min_reg[7], min_reg});

    // Exact Cauchy-Schwarz Q4.12 population variance:
    //   Var_Q4.12 = floor((512 * sum_square - sum^2) / 64)
    // Max |sum| = 512 * 128 = 65536 (17 bits unsigned).
    wire [16:0] abs_sum   = sum[31] ? (~sum[16:0] + 17'd1) : sum[16:0];
    wire [33:0] var_term1 = {1'b0, sum_square, 9'd0};
    wire [33:0] var_num   = (var_term1 >= sum_sq_term_reg) ? (var_term1 - sum_sq_term_reg) : 34'd0;
    wire [27:0] var_q412  = var_num[33:6];
    wire        var_ovf   = |var_q412[27:15];

    // Restoring sqrt step (2 radicand bits per cycle)
    wire [22:0] sq_cand  = {sq_rem, sq_in[39:38]};
    wire [22:0] sq_trial = {1'b0, sq_root, 2'b01};
    wire        sq_acc   = (sq_cand >= sq_trial);
    wire [22:0] sq_sub   = sq_cand - sq_trial;

    // Restoring divider step (1 bit per cycle)
    wire [20:0] div_trial = {div_rem[19:0], div_dividend[31]};
    wire        div_sub   = (div_trial >= {1'b0, div_divisor});

    // RR helper values
    wire        [15:0] rr_prev_eff = (rr_previous > 16'd0) ? rr_previous : rr_current;
    wire signed [16:0] rr_diff_s   = $signed({1'b0, rr_current}) - $signed({1'b0, rr_prev_eff});
    wire        [16:0] rr_diff_abs = rr_diff_s[16] ? (~rr_diff_s + 17'd1) : rr_diff_s;

    // Adaptive threshold & cross-window RR tracking helpers (used when ADAPTIVE_RR != 0)
    wire signed [11:0] peak_env_s12    = {{4{peak_env[7]}}, peak_env};
    wire signed [11:0] peak_env_x5     = (peak_env_s12 <<< 2) + peak_env_s12;
    wire signed [15:0] adapt_thresh    = {{7{peak_env_x5[11]}}, peak_env_x5[11:3]};
    wire signed [15:0] cfg_thresh_s    = $signed(ecg_threshold);
    wire signed [15:0] calc_eff_thresh = ((ADAPTIVE_RR != 0) && (adapt_thresh > cfg_thresh_s)) ? adapt_thresh : cfg_thresh_s;
    wire signed [9:0]  peak_env_sum    = ({{2{peak_env[7]}}, peak_env} <<< 1) +
                                         {{2{peak_env[7]}}, peak_env} +
                                         {{2{max_reg[7]}}, max_reg};
    wire               rr_scan_active  = (ADAPTIVE_RR == 0) ? 1'b1 : ((!win_seen) || (sample_cnt >= HALF_SAMPLES));

    // =========================================================================
    // Main Sequential FSM
    // =========================================================================
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state            <= S_IDLE;
            sample_addr      <= 9'd0;
            sample_cnt       <= 10'd0;
            read_en          <= 1'b0;
            feature_valid    <= 1'b0;
            overflow         <= 1'b0;

            sum              <= 32'sd0;
            sum_square       <= 24'd0;
            sum_sq_h1        <= 23'd0;
            sum_sq_h2        <= 23'd0;
            max_reg          <= -8'sd128;
            min_reg          <= 8'sd127;
            peak_abs_reg     <= 8'd0;
            zc_cnt           <= 16'd0;
            prev_sign        <= 2'b00;
            sample_reg       <= 8'd0;
            sample_sq_reg    <= 16'd0;
            abs_sum_reg      <= 17'd0;
            sum_sq_term_reg  <= 34'd0;

            rr_timer         <= 16'd0;
            rr_current       <= 16'd0;
            rr_previous      <= 16'd0;
            first_peak_found <= 1'b0;
            sample_delayed   <= 8'sd0;
            win_seen         <= 1'b0;
            peak_env         <= 8'sd0;
            eff_thresh       <= 16'sd0;

            sq_sel           <= 2'd0;
            sq_in            <= 40'd0;
            sq_rem           <= 21'd0;
            sq_root          <= 20'd0;
            sq_cnt           <= 5'd0;
            rms_full_q       <= 20'd0;
            rms_h1_q         <= 20'd0;
            rms_h2_q         <= 20'd0;

            div_sel          <= 3'd0;
            div_dividend     <= 32'd0;
            div_quot         <= 32'd0;
            div_divisor      <= 20'd0;
            div_rem          <= 21'd0;
            div_cnt          <= 6'd0;
            div_neg          <= 1'b0;

            f_rms            <= 16'sd0;
            f_var            <= 16'sd0;
            f_peak           <= 16'sd0;
            f_zc             <= 16'sd0;
            f_ptp            <= 16'sd0;
            f_crest          <= 16'sd0;
            f_half_ratio     <= 16'sd0;
            f_max            <= 16'sd0;
            f_rr             <= 16'sd0;
            f_rr_prev        <= 16'sd0;
            f_rr_ratio       <= 16'sd0;
            f_rr_diff        <= 16'sd0;
        end else if (soft_reset) begin
            state            <= S_IDLE;
            sample_addr      <= 9'd0;
            sample_cnt       <= 10'd0;
            read_en          <= 1'b0;
            feature_valid    <= 1'b0;
            overflow         <= 1'b0;

            sum              <= 32'sd0;
            sum_square       <= 24'd0;
            sum_sq_h1        <= 23'd0;
            sum_sq_h2        <= 23'd0;
            max_reg          <= -8'sd128;
            min_reg          <= 8'sd127;
            peak_abs_reg     <= 8'd0;
            zc_cnt           <= 16'd0;
            prev_sign        <= 2'b00;
            sample_reg       <= 8'd0;
            sample_sq_reg    <= 16'd0;
            abs_sum_reg      <= 17'd0;
            sum_sq_term_reg  <= 34'd0;

            rr_timer         <= 16'd0;
            rr_current       <= 16'd0;
            rr_previous      <= 16'd0;
            first_peak_found <= 1'b0;
            sample_delayed   <= 8'sd0;
            win_seen         <= 1'b0;
            peak_env         <= 8'sd0;
            eff_thresh       <= 16'sd0;

            sq_sel           <= 2'd0;
            sq_in            <= 40'd0;
            sq_rem           <= 21'd0;
            sq_root          <= 20'd0;
            sq_cnt           <= 5'd0;
            rms_full_q       <= 20'd0;
            rms_h1_q         <= 20'd0;
            rms_h2_q         <= 20'd0;

            div_sel          <= 3'd0;
            div_dividend     <= 32'd0;
            div_quot         <= 32'd0;
            div_divisor      <= 20'd0;
            div_rem          <= 21'd0;
            div_cnt          <= 6'd0;
            div_neg          <= 1'b0;
        end else begin
            case (state)
                // -------------------------------------------------------------
                S_IDLE: begin
                    read_en       <= 1'b0;
                    feature_valid <= 1'b0;
                    sample_addr   <= 9'd0;
                    sample_cnt    <= 10'd0;

                    if (start_compute) begin
                        overflow         <= 1'b0;
                        sum              <= 32'sd0;
                        sum_square       <= 24'd0;
                        sum_sq_h1        <= 23'd0;
                        sum_sq_h2        <= 23'd0;
                        max_reg          <= -8'sd128;
                        min_reg          <= 8'sd127;
                        peak_abs_reg     <= 8'd0;
                        zc_cnt           <= 16'd0;
                        prev_sign        <= 2'b00;
                        eff_thresh       <= calc_eff_thresh;
                        if (ADAPTIVE_RR == 0) begin
                            rr_timer         <= 16'd0;
                            first_peak_found <= 1'b0;
                            sample_delayed   <= 8'sd0;
                        end
                        state            <= S_ACCUMULATE_ADDR;
                    end
                end

                // -------------------------------------------------------------
                // 3-cycle synchronous RAM read protocol (Gowin_SDPB Bypass mode)
                // -------------------------------------------------------------
                S_ACCUMULATE_ADDR: begin
                    read_en     <= 1'b1;
                    sample_addr <= sample_cnt[8:0];
                    state       <= S_ACCUMULATE_WAIT;
                end

                S_ACCUMULATE_WAIT: begin
                    state <= S_ACCUMULATE_SQ;
                end

                S_ACCUMULATE_SQ: begin
                    sample_reg    <= sample_in;
                    sample_sq_reg <= sample_sq_s[15:0];
                    state         <= S_ACCUMULATE_READ;
                end

                S_ACCUMULATE_READ: begin
                    // 1. Sums & half-window sums
                    sum        <= sum + $signed({{24{sample_s[7]}}, sample_s});
                    sum_square <= sum_square + {8'd0, sample_sq_reg};

                    if (sample_cnt < HALF_SAMPLES)
                        sum_sq_h1 <= sum_sq_h1 + {7'd0, sample_sq_reg};
                    else
                        sum_sq_h2 <= sum_sq_h2 + {7'd0, sample_sq_reg};

                    // 2. Max, Min, |Peak|
                    if (abs_sample > peak_abs_reg)
                        peak_abs_reg <= abs_sample;
                    if (sample_s > max_reg)
                        max_reg <= sample_s;
                    if (sample_s < min_reg)
                        min_reg <= sample_s;

                    // 3. Zero Crossing: when PRE_SCALE_Q412!=0 ignore integer-0 baseline chatter
                    //    so hardware matches float32 sign reversals (+ <-> -).
                    if (PRE_SCALE_Q412 != 0) begin
                        if (curr_sign != 2'b00) begin
                            if ((prev_sign != 2'b00) && (curr_sign != prev_sign))
                                zc_cnt <= zc_cnt + 16'd1;
                            prev_sign <= curr_sign;
                        end
                    end else begin
                        if ((sample_cnt > 10'd0) && (curr_sign != prev_sign))
                            zc_cnt <= zc_cnt + 16'd1;
                        prev_sign <= curr_sign;
                    end

                    // 4. R-peak detection with 16-bit signed threshold & refractory
                    if (rr_scan_active) begin
                        if (($signed({{8{sample_delayed[7]}}, sample_delayed}) > eff_thresh) &&
                            (sample_s < sample_delayed) &&
                            (rr_timer > REFRACTORY_U16)) begin
                            if (!first_peak_found) begin
                                first_peak_found <= 1'b1;
                                rr_timer         <= 16'd0;
                            end else begin
                                if ((ADAPTIVE_RR == 0) || (rr_timer <= 16'd1080)) begin
                                    rr_previous <= (rr_current > 16'd0) ? rr_current : rr_timer;
                                    rr_current  <= rr_timer;
                                end
                                rr_timer <= 16'd0;
                            end
                        end else if (rr_timer != 16'hFFFF) begin
                            rr_timer <= rr_timer + 16'd1;
                        end
                        sample_delayed <= sample_s;
                    end

                    // 5. Loop control
                    if (sample_cnt == LAST_SAMPLE) begin
                        read_en <= 1'b0;
                        state   <= S_CALC_BASE;
                    end else begin
                        sample_cnt <= sample_cnt + 10'd1;
                        state      <= S_ACCUMULATE_ADDR;
                    end
                end

                // -------------------------------------------------------------
                // Base Q4.12 features: f_max, f_peak, f_ptp, f_zc
                // -------------------------------------------------------------
                S_CALC_BASE: begin
                    if (ADAPTIVE_RR != 0) begin
                        if (max_reg > 8'sd0) begin
                            if (!win_seen)
                                peak_env <= max_reg;
                            else
                                peak_env <= peak_env_sum[9:2];
                        end
                        win_seen <= 1'b1;
                    end
                    // f_max: PRE_SCALE_Q412=1 -> /16 (max_reg <<< 8, covers -128..+127 exact)
                    if (PRE_SCALE_Q412 != 0) begin
                        f_max <= $signed({max_reg, 8'd0});
                    end else if (max_reg > 8'sd7) begin
                        f_max    <= Q412_POS_MAX;
                        overflow <= 1'b1;
                    end else if (max_reg < -8'sd8) begin
                        f_max    <= Q412_NEG_MIN;
                        overflow <= 1'b1;
                    end else begin
                        f_max <= $signed({max_reg[3:0], 12'd0});
                    end

                    // f_peak: PRE_SCALE_Q412=1 -> /16 (peak_abs_reg << 8, covers 0..127.996)
                    if (PRE_SCALE_Q412 != 0) begin
                        if (peak_abs_reg[7]) begin
                            f_peak   <= Q412_POS_MAX;
                            overflow <= 1'b1;
                        end else begin
                            f_peak <= $signed({1'b0, peak_abs_reg[6:0], 8'd0});
                        end
                    end else if (peak_abs_reg > 8'd7) begin
                        f_peak   <= Q412_POS_MAX;
                        overflow <= 1'b1;
                    end else begin
                        f_peak <= $signed({1'b0, peak_abs_reg[2:0], 12'd0});
                    end

                    // f_ptp: PRE_SCALE_Q412=1 -> /32 (ptp_span << 7, covers 0..255 exact)
                    if (PRE_SCALE_Q412 != 0) begin
                        if (ptp_span[8]) begin
                            f_ptp    <= Q412_POS_MAX;
                            overflow <= 1'b1;
                        end else begin
                            f_ptp <= $signed({1'b0, ptp_span[7:0], 7'd0});
                        end
                    end else if (ptp_span > 9'd7) begin
                        f_ptp    <= Q412_POS_MAX;
                        overflow <= 1'b1;
                    end else begin
                        f_ptp <= $signed({1'b0, ptp_span[2:0], 12'd0});
                    end

                    // f_zc: PRE_SCALE_Q412=1 -> *32 (zc_cnt << 8, covers 0..0.25 with inv_scale/32=5.05)
                    if (PRE_SCALE_Q412 != 0) begin
                        if (zc_cnt > 16'd127) begin
                            f_zc     <= Q412_POS_MAX;
                            overflow <= 1'b1;
                        end else begin
                            f_zc <= $signed({1'b0, zc_cnt[6:0], 8'd0});
                        end
                    end else begin
                        f_zc <= $signed({zc_cnt[12:0], 3'd0});
                    end

                    abs_sum_reg <= abs_sum;
                    state       <= S_CALC_VAR_SQ;
                end

                S_CALC_VAR_SQ: begin
                    sum_sq_term_reg <= abs_sum_reg * abs_sum_reg;
                    state           <= S_CALC_VAR;
                end

                // -------------------------------------------------------------
                // Variance Q4.12 + Launch Sqrt #0 (rms_full)
                // -------------------------------------------------------------
                S_CALC_VAR: begin
                    if (PRE_SCALE_Q412 != 0) begin
                        // f_var / 64 (>> 6): covers 0..511.98 in Q4.12
                        if (|var_q412[27:21]) begin
                            f_var    <= Q412_POS_MAX;
                            overflow <= 1'b1;
                        end else begin
                            f_var <= $signed({1'b0, var_q412[20:6]});
                        end
                    end else if (var_ovf) begin
                        f_var    <= Q412_POS_MAX;
                        overflow <= 1'b1;
                    end else begin
                        f_var <= $signed(var_q412[15:0]);
                    end

                    // Launch sqrt #0: isqrt(sum_square << 15)
                    sq_sel  <= 2'd0;
                    sq_in   <= {1'b0, sum_square, 15'd0};
                    sq_rem  <= 21'd0;
                    sq_root <= 20'd0;
                    sq_cnt  <= 5'd0;
                    state   <= S_SQRT;
                end

                // -------------------------------------------------------------
                // Shared 20-cycle Restoring Square Root Engine
                // -------------------------------------------------------------
                S_SQRT: begin
                    if (sq_cnt == 5'd20) begin
                        case (sq_sel)
                            2'd0: begin
                                rms_full_q <= sq_root; // keep unshifted for f_crest division
                                if (PRE_SCALE_Q412 != 0) begin
                                    // f_rms / 8 (>> 3): covers 0..63.998 in Q4.12
                                    if (|sq_root[19:18]) begin
                                        f_rms    <= Q412_POS_MAX;
                                        overflow <= 1'b1;
                                    end else begin
                                        f_rms <= $signed({1'b0, sq_root[17:3]});
                                    end
                                end else if (sq_root > 20'd32767) begin
                                    f_rms    <= Q412_POS_MAX;
                                    overflow <= 1'b1;
                                end else begin
                                    f_rms <= $signed(sq_root[15:0]);
                                end
                                // Launch sqrt #1: isqrt(sum_sq_h1 << 16)
                                sq_sel  <= 2'd1;
                                sq_in   <= {1'b0, sum_sq_h1, 16'd0};
                                sq_rem  <= 21'd0;
                                sq_root <= 20'd0;
                                sq_cnt  <= 5'd0;
                            end

                            2'd1: begin
                                rms_h1_q <= sq_root;
                                // Launch sqrt #2: isqrt(sum_sq_h2 << 16)
                                sq_sel  <= 2'd2;
                                sq_in   <= {1'b0, sum_sq_h2, 16'd0};
                                sq_rem  <= 21'd0;
                                sq_root <= 20'd0;
                                sq_cnt  <= 5'd0;
                            end

                            default: begin
                                rms_h2_q <= sq_root;
                                div_sel  <= 3'd0;
                                state    <= S_DIV_LOAD;
                            end
                        endcase
                    end else begin
                        sq_rem  <= sq_acc ? sq_sub[20:0] : sq_cand[20:0];
                        sq_root <= {sq_root[18:0], sq_acc};
                        sq_in   <= {sq_in[37:0], 2'b00};
                        sq_cnt  <= sq_cnt + 5'd1;
                    end
                end

                // -------------------------------------------------------------
                // Shared 32-cycle Restoring Divider: Load Stage
                // -------------------------------------------------------------
                S_DIV_LOAD: begin
                    div_quot <= 32'd0;
                    div_rem  <= 21'd0;
                    div_cnt  <= 6'd0;
                    div_neg  <= 1'b0;

                    case (div_sel)
                        3'd0: begin // f_crest = (peak_abs_reg << 24) / rms_full_q
                            if (rms_full_q == 20'd0) begin
                                f_crest <= 16'sd0;
                                div_sel <= 3'd1;
                            end else begin
                                div_dividend <= {peak_abs_reg, 24'd0};
                                div_divisor  <= rms_full_q;
                                state        <= S_DIV_RUN;
                            end
                        end

                        3'd1: begin // f_half_ratio = (rms_h1_q << 12) / rms_h2_q
                            if (rms_h2_q == 20'd0) begin
                                f_half_ratio <= 16'sd0;
                                div_sel      <= 3'd2;
                            end else begin
                                div_dividend <= {rms_h1_q, 12'd0};
                                div_divisor  <= rms_h2_q;
                                state        <= S_DIV_RUN;
                            end
                        end

                        3'd2: begin // f_rr = (rr_current << 12) / FS
                            div_dividend <= {4'd0, rr_current, 12'd0};
                            div_divisor  <= FS_U20;
                            state        <= S_DIV_RUN;
                        end

                        3'd3: begin // f_rr_prev = (rr_prev_eff << 12) / FS
                            div_dividend <= {4'd0, rr_prev_eff, 12'd0};
                            div_divisor  <= FS_U20;
                            state        <= S_DIV_RUN;
                        end

                        3'd4: begin // f_rr_ratio = (rr_current << 12) / rr_prev_eff
                            if (rr_prev_eff == 16'd0) begin
                                f_rr_ratio <= 16'sd4096;
                                div_sel    <= 3'd5;
                            end else begin
                                div_dividend <= {4'd0, rr_current, 12'd0};
                                div_divisor  <= {4'd0, rr_prev_eff};
                                state        <= S_DIV_RUN;
                            end
                        end

                        default: begin // 3'd5: f_rr_diff = (rr_current - rr_prev_eff) * 4096 / FS
                            div_neg      <= rr_diff_s[16];
                            div_dividend <= {4'd0, rr_diff_abs[15:0], 12'd0};
                            div_divisor  <= FS_U20;
                            state        <= S_DIV_RUN;
                        end
                    endcase
                end

                // -------------------------------------------------------------
                // Shared 32-cycle Restoring Divider: Run & Saturate Stage
                // -------------------------------------------------------------
                S_DIV_RUN: begin
                    if (div_cnt == 6'd32) begin
                        case (div_sel)
                            3'd0: begin
                                if (PRE_SCALE_Q412 != 0) begin
                                    // f_crest / 2 (>> 1): covers 0..15.9995 in Q4.12
                                    if (|div_quot[31:16]) begin
                                        f_crest  <= Q412_POS_MAX;
                                        overflow <= 1'b1;
                                    end else begin
                                        f_crest <= $signed({1'b0, div_quot[15:1]});
                                    end
                                end else if (div_quot > 32'd32767) begin
                                    f_crest  <= Q412_POS_MAX;
                                    overflow <= 1'b1;
                                end else begin
                                    f_crest <= $signed(div_quot[15:0]);
                                end
                                div_sel <= 3'd1;
                                state   <= S_DIV_LOAD;
                            end

                            3'd1: begin
                                if (PRE_SCALE_Q412 != 0) begin
                                    // f_half_ratio / 2 (>> 1): covers 0..15.9995 in Q4.12
                                    if (|div_quot[31:16]) begin
                                        f_half_ratio <= Q412_POS_MAX;
                                        overflow     <= 1'b1;
                                    end else begin
                                        f_half_ratio <= $signed({1'b0, div_quot[15:1]});
                                    end
                                end else if (div_quot > 32'd32767) begin
                                    f_half_ratio <= Q412_POS_MAX;
                                    overflow     <= 1'b1;
                                end else begin
                                    f_half_ratio <= $signed(div_quot[15:0]);
                                end
                                div_sel <= 3'd2;
                                state   <= S_DIV_LOAD;
                            end

                            3'd2: begin
                                if (div_quot > 32'd32767) begin
                                    f_rr     <= Q412_POS_MAX;
                                    overflow <= 1'b1;
                                end else begin
                                    f_rr <= $signed(div_quot[15:0]);
                                end
                                div_sel <= 3'd3;
                                state   <= S_DIV_LOAD;
                            end

                            3'd3: begin
                                if (div_quot > 32'd32767) begin
                                    f_rr_prev <= Q412_POS_MAX;
                                    overflow  <= 1'b1;
                                end else begin
                                    f_rr_prev <= $signed(div_quot[15:0]);
                                end
                                div_sel <= 3'd4;
                                state   <= S_DIV_LOAD;
                            end

                            3'd4: begin
                                if (div_quot > 32'd32767) begin
                                    f_rr_ratio <= Q412_POS_MAX;
                                    overflow   <= 1'b1;
                                end else begin
                                    f_rr_ratio <= $signed(div_quot[15:0]);
                                end
                                div_sel <= 3'd5;
                                state   <= S_DIV_LOAD;
                            end

                            default: begin
                                if (div_neg) begin
                                    if (div_quot > 32'd32768) begin
                                        f_rr_diff <= Q412_NEG_MIN;
                                        overflow  <= 1'b1;
                                    end else if (div_quot == 32'd32768) begin
                                        f_rr_diff <= Q412_NEG_MIN;
                                    end else begin
                                        f_rr_diff <= -$signed(div_quot[15:0]);
                                    end
                                end else begin
                                    if (div_quot > 32'd32767) begin
                                        f_rr_diff <= Q412_POS_MAX;
                                        overflow  <= 1'b1;
                                    end else begin
                                        f_rr_diff <= $signed(div_quot[15:0]);
                                    end
                                end
                                state <= S_DONE;
                            end
                        endcase
                    end else begin
                        div_rem      <= div_sub ? (div_trial - {1'b0, div_divisor}) : div_trial;
                        div_quot     <= {div_quot[30:0], div_sub};
                        div_dividend <= {div_dividend[30:0], 1'b0};
                        div_cnt      <= div_cnt + 6'd1;
                    end
                end

                // -------------------------------------------------------------
                S_DONE: begin
                    feature_valid <= 1'b1;
                    state         <= S_IDLE;
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
