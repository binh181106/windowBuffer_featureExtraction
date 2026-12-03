`timescale 1ns / 1ps

module hr_top (
    input  wire               clk,
    input  wire               rst_n,
    input  wire               soft_reset,
    input  wire               start,
    input  wire               enable,

    input  wire signed [15:0] f_rms,
    input  wire signed [15:0] f_var,
    input  wire signed [15:0] f_peak,
    input  wire signed [15:0] f_zc,
    input  wire signed [15:0] f_ptp,
    input  wire signed [15:0] f_crest,
    input  wire signed [15:0] f_half_ratio,
    input  wire signed [15:0] f_max,
    input  wire signed [15:0] f_rr,
    input  wire signed [15:0] f_rr_prev,
    input  wire signed [15:0] f_rr_ratio,
    input  wire signed [15:0] f_rr_diff,
    input  wire               valid,

    output wire               ready,
    output reg                done,
    output reg                overflow,
    output reg         [1:0]  result
);

    // -------------------------------------------------------------------------
    // FSM States
    // -------------------------------------------------------------------------
    localparam [3:0] IDLE      = 4'd0;
    localparam [3:0] LOAD      = 4'd1;
    localparam [3:0] NORMALIZE = 4'd2;
    localparam [3:0] FC1       = 4'd3;
    localparam [3:0] FC1_BIAS  = 4'd4;
    localparam [3:0] RELU      = 4'd5;
    localparam [3:0] FC2       = 4'd6;
    localparam [3:0] FC2_BIAS  = 4'd7;
    localparam [3:0] ARGMAX    = 4'd8;
    localparam [3:0] DONE_S    = 4'd9;

    localparam signed [31:0] S32_MAX_VAL = 32'sh7FFF_FFFF;
    localparam signed [31:0] S32_MIN_VAL = -32'sd2147483648;

    reg [3:0] state;
    assign ready = (state == LOAD);

    // -------------------------------------------------------------------------
    // Buffers & Counters
    // -------------------------------------------------------------------------
    reg signed [15:0] features          [0:11];
    reg signed [31:0] features_norm     [0:11];
    reg signed [31:0] feature_after_fc1 [0:7];
    reg signed [31:0] feature_after_fc2 [0:3];

    reg [6:0] cnt;
    reg [3:0] in_idx;
    reg [2:0] out_idx;
    integer i;

    // -------------------------------------------------------------------------
    // Pipelined Shared DSP Multiplier & Scalar Accumulator Registers
    // -------------------------------------------------------------------------
    reg signed [31:0] op_a_reg;
    reg signed [31:0] mul_a_reg;
    reg signed [15:0] mul_b_reg;
    reg signed [47:0] mac_prod_reg;
    reg signed [31:0] mac_acc;

    reg [3:0] stage1_idx;
    reg [3:0] stage2_idx;
    reg [3:0] stage3_idx;
    reg [3:0] stage4_idx;
    reg       stage1_valid;
    reg       stage2_valid;
    reg       stage3_valid;
    reg       stage4_commit;
    reg       stage1_first;
    reg       stage2_first;
    reg       stage3_first;
    reg       stage1_last;
    reg       stage2_last;
    reg       stage3_last;

    // -------------------------------------------------------------------------
    // Gowin True Dual Port BSRAM ROM (weight.mi, 164 x 16-bit, 1-cycle Bypass)
    //   0..11   : mean[0..11]
    //   12..23  : inv_scale[0..11]
    //   24..119 : fc1_weights[0..95] (8 neurons x 12 inputs)
    //   120..127: fc1_biases[0..7]
    //   128..159: fc2_weights[0..31] (4 neurons x 8 hidden)
    //   160..163: fc2_biases[0..3]
    // -------------------------------------------------------------------------
    reg  [7:0]         rom_addr_1;
    reg  [7:0]         rom_addr_2;
    wire signed [15:0] rom_data_1;
    wire signed [15:0] rom_data_2;
    wire               rom_reset = (~rst_n) | soft_reset;

    Gowin_DPB u_rom (
        .douta  (rom_data_1),
        .doutb  (rom_data_2),
        .clka   (clk),
        .clkb   (clk),
        .ada    (rom_addr_1),
        .adb    (rom_addr_2),
        .cea    (1'b1),
        .ceb    (1'b1),
        .ocea   (1'b1),
        .oceb   (1'b1),
        .wrea   (1'b0),
        .wreb   (1'b0),
        .reseta (rom_reset),
        .resetb (rom_reset),
        .dina   (16'd0),
        .dinb   (16'd0)
    );

    // -------------------------------------------------------------------------
    // Pure Registered 32x16 Signed Multiplier (Zero Pre-DSP Mux)
    // -------------------------------------------------------------------------
    wire signed [16:0] norm_diff =
        $signed(op_a_reg[16:0]) - $signed({rom_data_1[15], rom_data_1});
    wire signed [47:0] mul_prod =
        $signed({{16{mul_a_reg[31]}}, mul_a_reg}) * $signed({{32{mul_b_reg[15]}}, mul_b_reg});

    // -------------------------------------------------------------------------
    // Single Shared 37-bit Scalar Accumulator & Fast Overflow Flags
    // -------------------------------------------------------------------------
    wire signed [35:0] prod_shifted36 = mac_prod_reg[47:12];
    wire signed [31:0] mac_acc_base   = stage3_first ? 32'sd0 : mac_acc;
    wire signed [36:0] mac_acc_next   =
        $signed({{5{mac_acc_base[31]}}, mac_acc_base}) +
        $signed({prod_shifted36[35], prod_shifted36});

    wire [2:0] bias_idx = cnt[2:0] - 3'd1;

    wire signed [32:0] fc1_bias_next =
        $signed({feature_after_fc1[bias_idx][31], feature_after_fc1[bias_idx]}) +
        $signed({{17{rom_data_2[15]}}, rom_data_2});

    wire signed [32:0] fc2_bias_next =
        $signed({feature_after_fc2[cnt[1:0] - 2'd1][31],
                 feature_after_fc2[cnt[1:0] - 2'd1]}) +
        $signed({{17{rom_data_2[15]}}, rom_data_2});

    wire norm_ovf_pos = (~prod_shifted36[35]) & (|prod_shifted36[34:31]);
    wire norm_ovf_neg = prod_shifted36[35]    & (~(&prod_shifted36[34:31]));

    wire mac_ovf_pos  = (~mac_acc_next[36]) & (|mac_acc_next[35:31]);
    wire mac_ovf_neg  = mac_acc_next[36]    & (~(&mac_acc_next[35:31]));

    wire fb1_ovf_pos  = (~fc1_bias_next[32]) & fc1_bias_next[31];
    wire fb1_ovf_neg  = fc1_bias_next[32]    & (~fc1_bias_next[31]);

    wire fb2_ovf_pos  = (~fc2_bias_next[32]) & fc2_bias_next[31];
    wire fb2_ovf_neg  = fc2_bias_next[32]    & (~fc2_bias_next[31]);

    // -------------------------------------------------------------------------
    // Main FSM Logic
    // -------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state         <= IDLE;
            done          <= 1'b0;
            overflow      <= 1'b0;
            result        <= 2'd0;
            cnt           <= 7'd0;
            in_idx        <= 4'd0;
            out_idx       <= 3'd0;
            rom_addr_1    <= 8'd0;
            rom_addr_2    <= 8'd0;

            op_a_reg      <= 32'sd0;
            mul_a_reg     <= 32'sd0;
            mul_b_reg     <= 16'sd0;
            mac_prod_reg  <= 48'sd0;
            mac_acc       <= 32'sd0;
            stage1_idx    <= 4'd0;
            stage2_idx    <= 4'd0;
            stage3_idx    <= 4'd0;
            stage4_idx    <= 4'd0;
            stage1_valid  <= 1'b0;
            stage2_valid  <= 1'b0;
            stage3_valid  <= 1'b0;
            stage4_commit <= 1'b0;
            stage1_first  <= 1'b0;
            stage2_first  <= 1'b0;
            stage3_first  <= 1'b0;
            stage1_last   <= 1'b0;
            stage2_last   <= 1'b0;
            stage3_last   <= 1'b0;

            for (i = 0; i < 12; i = i + 1) begin
                features[i]      <= 16'sd0;
                features_norm[i] <= 32'sd0;
            end
            for (i = 0; i < 8; i = i + 1)
                feature_after_fc1[i] <= 32'sd0;
            for (i = 0; i < 4; i = i + 1)
                feature_after_fc2[i] <= 32'sd0;
        end else if (soft_reset) begin
            state         <= IDLE;
            done          <= 1'b0;
            overflow      <= 1'b0;
            cnt           <= 7'd0;
            in_idx        <= 4'd0;
            out_idx       <= 3'd0;
            rom_addr_1    <= 8'd0;
            rom_addr_2    <= 8'd0;

            op_a_reg      <= 32'sd0;
            mul_a_reg     <= 32'sd0;
            mul_b_reg     <= 16'sd0;
            mac_prod_reg  <= 48'sd0;
            mac_acc       <= 32'sd0;
            stage1_idx    <= 4'd0;
            stage2_idx    <= 4'd0;
            stage3_idx    <= 4'd0;
            stage4_idx    <= 4'd0;
            stage1_valid  <= 1'b0;
            stage2_valid  <= 1'b0;
            stage3_valid  <= 1'b0;
            stage4_commit <= 1'b0;
            stage1_first  <= 1'b0;
            stage2_first  <= 1'b0;
            stage3_first  <= 1'b0;
            stage1_last   <= 1'b0;
            stage2_last   <= 1'b0;
            stage3_last   <= 1'b0;
        end else begin
            case (state)
                IDLE: begin
                    done          <= 1'b0;
                    stage1_valid  <= 1'b0;
                    stage2_valid  <= 1'b0;
                    stage3_valid  <= 1'b0;
                    stage4_commit <= 1'b0;
                    stage1_first  <= 1'b0;
                    stage2_first  <= 1'b0;
                    stage3_first  <= 1'b0;
                    stage1_last   <= 1'b0;
                    stage2_last   <= 1'b0;
                    stage3_last   <= 1'b0;
                    if (start && enable) begin
                        overflow   <= 1'b0;
                        cnt        <= 7'd0;
                        in_idx     <= 4'd0;
                        out_idx    <= 3'd0;
                        rom_addr_1 <= 8'd0;
                        rom_addr_2 <= 8'd0;

                        for (i = 0; i < 12; i = i + 1) begin
                            features[i]      <= 16'sd0;
                            features_norm[i] <= 32'sd0;
                        end
                        for (i = 0; i < 8; i = i + 1)
                            feature_after_fc1[i] <= 32'sd0;
                        for (i = 0; i < 4; i = i + 1)
                            feature_after_fc2[i] <= 32'sd0;

                        state <= LOAD;
                    end
                end

                LOAD: begin
                    if (valid) begin
                        features[0]  <= f_rms;
                        features[1]  <= f_var;
                        features[2]  <= f_peak;
                        features[3]  <= f_zc;
                        features[4]  <= f_ptp;
                        features[5]  <= f_crest;
                        features[6]  <= f_half_ratio;
                        features[7]  <= f_max;
                        features[8]  <= f_rr;
                        features[9]  <= f_rr_prev;
                        features[10] <= f_rr_ratio;
                        features[11] <= f_rr_diff;

                        rom_addr_1    <= 8'd0;   // mean[0]
                        rom_addr_2    <= 8'd12;  // inv_scale[0]
                        cnt           <= 7'd0;
                        stage1_valid  <= 1'b0;
                        stage2_valid  <= 1'b0;
                        stage3_valid  <= 1'b0;
                        stage4_commit <= 1'b0;
                        stage1_first  <= 1'b0;
                        stage2_first  <= 1'b0;
                        stage3_first  <= 1'b0;
                        stage1_last   <= 1'b0;
                        stage2_last   <= 1'b0;
                        stage3_last   <= 1'b0;
                        state         <= NORMALIZE;
                    end
                end

                // 4-stage pipeline:
                //   cnt=k: read ROM & latch features[k]
                //   cnt+1: mul_a_reg <= op_a - mean, mul_b_reg <= inv_scale
                //   cnt+2: mac_prod_reg <= mul_a_reg * mul_b_reg (DSP register)
                //   cnt+3: saturate >>> 12 -> features_norm[k]
                NORMALIZE: begin
                    if (cnt < 7'd12) begin
                        op_a_reg     <= $signed({{16{features[cnt[3:0]][15]}}, features[cnt[3:0]]});
                        stage1_idx   <= cnt[3:0];
                        stage1_valid <= 1'b1;
                        rom_addr_1   <= rom_addr_1 + 8'd1;
                        rom_addr_2   <= rom_addr_2 + 8'd1;
                    end else begin
                        stage1_valid <= 1'b0;
                    end

                    if (stage1_valid) begin
                        mul_a_reg    <= $signed({{15{norm_diff[16]}}, norm_diff});
                        mul_b_reg    <= rom_data_2;
                        stage2_idx   <= stage1_idx;
                        stage2_valid <= 1'b1;
                    end else begin
                        stage2_valid <= 1'b0;
                    end

                    if (stage2_valid) begin
                        mac_prod_reg <= mul_prod;
                        stage3_idx   <= stage2_idx;
                        stage3_valid <= 1'b1;
                    end else begin
                        stage3_valid <= 1'b0;
                    end

                    if (stage3_valid) begin
                        if (norm_ovf_pos) begin
                            features_norm[stage3_idx] <= S32_MAX_VAL;
                            overflow                  <= 1'b1;
                        end else if (norm_ovf_neg) begin
                            features_norm[stage3_idx] <= S32_MIN_VAL;
                            overflow                  <= 1'b1;
                        end else begin
                            features_norm[stage3_idx] <= prod_shifted36[31:0];
                        end
                    end

                    if (cnt == 7'd14) begin
                        cnt           <= 7'd0;
                        in_idx        <= 4'd0;
                        out_idx       <= 3'd0;
                        stage1_valid  <= 1'b0;
                        stage2_valid  <= 1'b0;
                        stage3_valid  <= 1'b0;
                        stage4_commit <= 1'b0;
                        rom_addr_1    <= 8'd24;   // fc1_weights[0]
                        rom_addr_2    <= 8'd120;  // fc1_biases[0]
                        state         <= FC1;
                    end else begin
                        cnt <= cnt + 7'd1;
                    end
                end

                // 5-stage pipeline:
                //   Stage 0: read ROM & pre-register op_a_reg = features_norm[in_idx]
                //   Stage 1: register DSP inputs mul_a_reg = op_a_reg, mul_b_reg = rom_data_1
                //   Stage 2: mac_prod_reg <= mul_a_reg * mul_b_reg (DSP register)
                //   Stage 3: accumulate scalar mac_acc + saturate
                //   Stage 4: commit mac_acc -> feature_after_fc1[stage4_idx[2:0]] on stage4_commit
                FC1: begin
                    if (cnt < 7'd96) begin
                        op_a_reg     <= features_norm[in_idx];
                        stage1_idx   <= {1'b0, out_idx};
                        stage1_valid <= 1'b1;
                        stage1_first <= (in_idx == 4'd0);
                        stage1_last  <= (in_idx == 4'd11);
                        rom_addr_1   <= rom_addr_1 + 8'd1;

                        if (in_idx == 4'd11) begin
                            in_idx  <= 4'd0;
                            out_idx <= out_idx + 3'd1;
                        end else begin
                            in_idx  <= in_idx + 4'd1;
                        end
                    end else begin
                        stage1_valid <= 1'b0;
                        stage1_first <= 1'b0;
                        stage1_last  <= 1'b0;
                    end

                    if (stage1_valid) begin
                        mul_a_reg    <= op_a_reg;
                        mul_b_reg    <= rom_data_1;
                        stage2_idx   <= stage1_idx;
                        stage2_valid <= 1'b1;
                        stage2_first <= stage1_first;
                        stage2_last  <= stage1_last;
                    end else begin
                        stage2_valid <= 1'b0;
                        stage2_first <= 1'b0;
                        stage2_last  <= 1'b0;
                    end

                    if (stage2_valid) begin
                        mac_prod_reg <= mul_prod;
                        stage3_idx   <= stage2_idx;
                        stage3_valid <= 1'b1;
                        stage3_first <= stage2_first;
                        stage3_last  <= stage2_last;
                    end else begin
                        stage3_valid <= 1'b0;
                        stage3_first <= 1'b0;
                        stage3_last  <= 1'b0;
                    end

                    if (stage3_valid) begin
                        if (mac_ovf_pos) begin
                            mac_acc  <= S32_MAX_VAL;
                            overflow <= 1'b1;
                        end else if (mac_ovf_neg) begin
                            mac_acc  <= S32_MIN_VAL;
                            overflow <= 1'b1;
                        end else begin
                            mac_acc  <= mac_acc_next[31:0];
                        end
                        stage4_idx    <= stage3_idx;
                        stage4_commit <= stage3_last;
                    end else begin
                        stage4_commit <= 1'b0;
                    end

                    if (stage4_commit) begin
                        feature_after_fc1[stage4_idx[2:0]] <= mac_acc;
                    end

                    if (cnt == 7'd99) begin
                        cnt           <= 7'd0;
                        stage1_valid  <= 1'b0;
                        stage2_valid  <= 1'b0;
                        stage3_valid  <= 1'b0;
                        stage4_commit <= 1'b0;
                        rom_addr_2    <= 8'd120;
                        state         <= FC1_BIAS;
                    end else begin
                        cnt <= cnt + 7'd1;
                    end
                end

                FC1_BIAS: begin
                    if (cnt > 7'd0) begin
                        if (fb1_ovf_pos) begin
                            feature_after_fc1[bias_idx] <= S32_MAX_VAL;
                            overflow                    <= 1'b1;
                        end else if (fb1_ovf_neg) begin
                            feature_after_fc1[bias_idx] <= S32_MIN_VAL;
                            overflow                    <= 1'b1;
                        end else begin
                            feature_after_fc1[bias_idx] <= fc1_bias_next[31:0];
                        end
                    end

                    if (cnt == 7'd8) begin
                        cnt        <= 7'd0;
                        rom_addr_1 <= 8'd128; // fc2_weights[0]
                        state      <= RELU;
                    end else begin
                        cnt        <= cnt + 7'd1;
                        rom_addr_2 <= rom_addr_2 + 8'd1;
                    end
                end

                RELU: begin
                    if (feature_after_fc1[cnt[2:0]] < 32'sd0)
                        feature_after_fc1[cnt[2:0]] <= 32'sd0;

                    if (cnt == 7'd7) begin
                        cnt           <= 7'd0;
                        in_idx        <= 4'd0;
                        out_idx       <= 3'd0;
                        stage1_valid  <= 1'b0;
                        stage2_valid  <= 1'b0;
                        stage3_valid  <= 1'b0;
                        stage4_commit <= 1'b0;
                        state         <= FC2;
                    end else begin
                        cnt <= cnt + 7'd1;
                    end
                end

                // 5-stage pipeline for FC2
                FC2: begin
                    if (cnt < 7'd32) begin
                        op_a_reg     <= feature_after_fc1[in_idx[2:0]];
                        stage1_idx   <= {1'b0, out_idx};
                        stage1_valid <= 1'b1;
                        stage1_first <= (in_idx == 4'd0);
                        stage1_last  <= (in_idx == 4'd7);
                        rom_addr_1   <= rom_addr_1 + 8'd1;

                        if (in_idx == 4'd7) begin
                            in_idx  <= 4'd0;
                            out_idx <= out_idx + 3'd1;
                        end else begin
                            in_idx  <= in_idx + 4'd1;
                        end
                    end else begin
                        stage1_valid <= 1'b0;
                        stage1_first <= 1'b0;
                        stage1_last  <= 1'b0;
                    end

                    if (stage1_valid) begin
                        mul_a_reg    <= op_a_reg;
                        mul_b_reg    <= rom_data_1;
                        stage2_idx   <= stage1_idx;
                        stage2_valid <= 1'b1;
                        stage2_first <= stage1_first;
                        stage2_last  <= stage1_last;
                    end else begin
                        stage2_valid <= 1'b0;
                        stage2_first <= 1'b0;
                        stage2_last  <= 1'b0;
                    end

                    if (stage2_valid) begin
                        mac_prod_reg <= mul_prod;
                        stage3_idx   <= stage2_idx;
                        stage3_valid <= 1'b1;
                        stage3_first <= stage2_first;
                        stage3_last  <= stage2_last;
                    end else begin
                        stage3_valid <= 1'b0;
                        stage3_first <= 1'b0;
                        stage3_last  <= 1'b0;
                    end

                    if (stage3_valid) begin
                        if (mac_ovf_pos) begin
                            mac_acc  <= S32_MAX_VAL;
                            overflow <= 1'b1;
                        end else if (mac_ovf_neg) begin
                            mac_acc  <= S32_MIN_VAL;
                            overflow <= 1'b1;
                        end else begin
                            mac_acc  <= mac_acc_next[31:0];
                        end
                        stage4_idx    <= stage3_idx;
                        stage4_commit <= stage3_last;
                    end else begin
                        stage4_commit <= 1'b0;
                    end

                    if (stage4_commit) begin
                        feature_after_fc2[stage4_idx[1:0]] <= mac_acc;
                    end

                    if (cnt == 7'd35) begin
                        cnt           <= 7'd0;
                        stage1_valid  <= 1'b0;
                        stage2_valid  <= 1'b0;
                        stage3_valid  <= 1'b0;
                        stage4_commit <= 1'b0;
                        rom_addr_2    <= 8'd160; // fc2_biases[0]
                        state         <= FC2_BIAS;
                    end else begin
                        cnt <= cnt + 7'd1;
                    end
                end

                FC2_BIAS: begin
                    if (cnt > 7'd0) begin
                        if (fb2_ovf_pos) begin
                            feature_after_fc2[cnt[1:0] - 2'd1] <= S32_MAX_VAL;
                            overflow                           <= 1'b1;
                        end else if (fb2_ovf_neg) begin
                            feature_after_fc2[cnt[1:0] - 2'd1] <= S32_MIN_VAL;
                            overflow                           <= 1'b1;
                        end else begin
                            feature_after_fc2[cnt[1:0] - 2'd1] <= fc2_bias_next[31:0];
                        end
                    end

                    if (cnt == 7'd4) begin
                        cnt   <= 7'd0;
                        state <= ARGMAX;
                    end else begin
                        cnt        <= cnt + 7'd1;
                        rom_addr_2 <= rom_addr_2 + 8'd1;
                    end
                end

                ARGMAX: begin
                    if ((feature_after_fc2[0] >= feature_after_fc2[1]) &&
                        (feature_after_fc2[0] >= feature_after_fc2[2]) &&
                        (feature_after_fc2[0] >= feature_after_fc2[3])) begin
                        result <= 2'd0;
                    end else if ((feature_after_fc2[1] >= feature_after_fc2[2]) &&
                                 (feature_after_fc2[1] >= feature_after_fc2[3])) begin
                        result <= 2'd1;
                    end else if (feature_after_fc2[2] >= feature_after_fc2[3]) begin
                        result <= 2'd2;
                    end else begin
                        result <= 2'd3;
                    end

                    done  <= 1'b1;
                    state <= DONE_S;
                end

                DONE_S: begin
                    if (!start) begin
                        done  <= 1'b0;
                        state <= IDLE;
                    end else begin
                        done <= 1'b1;
                    end
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule
