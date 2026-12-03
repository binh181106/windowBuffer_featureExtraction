`timescale 1ns / 1ps

// =============================================================================
// Behavioral Gowin SDPB & DPB primitives for UART RX full-system simulation
// =============================================================================
module SDPB #(
    parameter bit READ_MODE = 1'b0,
    parameter int BIT_WIDTH_0 = 8,
    parameter int BIT_WIDTH_1 = 8,
    parameter [2:0] BLK_SEL_0 = 3'b000,
    parameter [2:0] BLK_SEL_1 = 3'b000,
    parameter RESET_MODE = "SYNC"
) (
    output wire [31:0] DO,
    input  wire        CLKA,
    input  wire        CEA,
    input  wire        CLKB,
    input  wire        CEB,
    input  wire        OCE,
    input  wire        RESET,
    input  wire [2:0]  BLKSELA,
    input  wire [2:0]  BLKSELB,
    input  wire [13:0] ADA,
    input  wire [31:0] DI,
    input  wire [13:0] ADB
);
    reg [7:0]  mem [0:511];
    reg [31:0] do_byp, do_pipe;

    initial begin
        for (int k = 0; k < 512; k++) mem[k] = 8'd0;
        do_byp  = 32'd0;
        do_pipe = 32'd0;
    end

    always @(posedge CLKA) begin
        if (CEA)
            mem[ADA[11:3]] <= DI[7:0];
    end

    always @(posedge CLKB) begin
        if (RESET) begin
            do_byp  <= 32'd0;
            do_pipe <= 32'd0;
        end else begin
            if (CEB)
                do_byp <= {24'd0, mem[ADB[11:3]]};
            if (OCE)
                do_pipe <= do_byp;
        end
    end

    assign DO = READ_MODE ? do_pipe : do_byp;
endmodule

module DPB #(
    parameter bit READ_MODE0 = 1'b0,
    parameter bit READ_MODE1 = 1'b0,
    parameter [1:0] WRITE_MODE0 = 2'b00,
    parameter [1:0] WRITE_MODE1 = 2'b00,
    parameter int BIT_WIDTH_0 = 16,
    parameter int BIT_WIDTH_1 = 16,
    parameter [2:0] BLK_SEL_0 = 3'b000,
    parameter [2:0] BLK_SEL_1 = 3'b000,
    parameter RESET_MODE = "SYNC",
    parameter [255:0] INIT_RAM_00 = 256'd0,
    parameter [255:0] INIT_RAM_01 = 256'd0,
    parameter [255:0] INIT_RAM_02 = 256'd0,
    parameter [255:0] INIT_RAM_03 = 256'd0,
    parameter [255:0] INIT_RAM_04 = 256'd0,
    parameter [255:0] INIT_RAM_05 = 256'd0,
    parameter [255:0] INIT_RAM_06 = 256'd0,
    parameter [255:0] INIT_RAM_07 = 256'd0,
    parameter [255:0] INIT_RAM_08 = 256'd0,
    parameter [255:0] INIT_RAM_09 = 256'd0,
    parameter [255:0] INIT_RAM_0A = 256'd0
) (
    output wire [15:0] DOA,
    output wire [15:0] DOB,
    input  wire        CLKA,
    input  wire        OCEA,
    input  wire        CEA,
    input  wire        RESETA,
    input  wire        WREA,
    input  wire        CLKB,
    input  wire        OCEB,
    input  wire        CEB,
    input  wire        RESETB,
    input  wire        WREB,
    input  wire [2:0]  BLKSELA,
    input  wire [2:0]  BLKSELB,
    input  wire [13:0] ADA,
    input  wire [15:0] DIA,
    input  wire [13:0] ADB,
    input  wire [15:0] DIB
);
    reg [15:0] mem [0:255];
    reg [15:0] doa_byp, doa_pipe;
    reg [15:0] dob_byp, dob_pipe;

    function automatic void load_block(input int base, input logic [255:0] blk);
        for (int w = 0; w < 16; w++)
            mem[base + w] = blk[w*16 +: 16];
    endfunction

    initial begin
        for (int k = 0; k < 256; k++) mem[k] = 16'd0;
        load_block(0,   INIT_RAM_00);
        load_block(16,  INIT_RAM_01);
        load_block(32,  INIT_RAM_02);
        load_block(48,  INIT_RAM_03);
        load_block(64,  INIT_RAM_04);
        load_block(80,  INIT_RAM_05);
        load_block(96,  INIT_RAM_06);
        load_block(112, INIT_RAM_07);
        load_block(128, INIT_RAM_08);
        load_block(144, INIT_RAM_09);
        load_block(160, INIT_RAM_0A);
        doa_byp  = 16'd0;
        doa_pipe = 16'd0;
        dob_byp  = 16'd0;
        dob_pipe = 16'd0;
    end

    wire [7:0] addr_a = ADA[11:4];
    wire [7:0] addr_b = ADB[11:4];

    always @(posedge CLKA) begin
        if (RESETA) begin
            doa_byp  <= 16'd0;
            doa_pipe <= 16'd0;
        end else begin
            if (CEA) begin
                if (WREA) mem[addr_a] <= DIA;
                else      doa_byp <= mem[addr_a];
            end
            if (OCEA) doa_pipe <= doa_byp;
        end
    end

    always @(posedge CLKB) begin
        if (RESETB) begin
            dob_byp  <= 16'd0;
            dob_pipe <= 16'd0;
        end else begin
            if (CEB) begin
                if (WREB) mem[addr_b] <= DIB;
                else      dob_byp <= mem[addr_b];
            end
            if (OCEB) dob_pipe <= dob_byp;
        end
    end

    assign DOA = READ_MODE0 ? doa_pipe : doa_byp;
    assign DOB = READ_MODE1 ? dob_pipe : dob_byp;
endmodule

// =============================================================================
// UART RX Injection End-to-End Testbench (using input_data.txt = 768 samples)
// =============================================================================
module tb_uart_rx_input_data;

    localparam int TOTAL_SAMPLES     = 768;
    localparam int NUM_WINDOWS       = 2;
    localparam int RES_PKT_BYTES     = 33;
    localparam int SMP_PKT_BYTES     = 7;
    localparam int FS                = 360;
    localparam int REFRACTORY_CNT    = 50;
    localparam int BASELINE_OFFSET   = 169;
    localparam int SCALE_SHIFT       = 2;
    localparam [15:0] UART_CLKS      = 16'd8;
    localparam [15:0] ECG_THRESH     = 16'd2;

    reg sys_clk = 1'b0;
    always #10 sys_clk = ~sys_clk;

    reg        sys_rst_n   = 1'b0;
    reg        uart_rxd    = 1'b1;
    wire       adc_clk;
    wire       uart_txd;
    wire [3:0] status_led;
    wire       sys_done_out;
    wire       sys_overflow_out;
    wire [1:0] sys_class_out;

    top_ecg_system #(
        .CLK_HZ            (50_000_000),
        .TARGET_HZ         (FS),
        .ADC_CLK_HALF_DIV  (1),
        .ADC_AVG_SHIFT     (0),
        .ADC_SAMPLE_DIV    (138889),
        .BASELINE_OFFSET   (BASELINE_OFFSET),
        .SIGNED_MODE       (1),
        .SCALE_SHIFT       (SCALE_SHIFT),
        .ECG_THRESHOLD     (ECG_THRESH),
        .UART_CLKS_PER_BIT (UART_CLKS),
        .REFRACTORY_CNT    (REFRACTORY_CNT),
        .INPUT_SRC_UART    (1),
        .UART_RX_IS_SIGNED (1)
    ) dut (
        .sys_clk          (sys_clk),
        .sys_rst_n        (sys_rst_n),
        .adc_data_in      (8'd0),
        .adc_clk          (adc_clk),
        .uart_txd         (uart_txd),
        .uart_rxd         (uart_rxd),
        .status_led       (status_led),
        .sys_done_out     (sys_done_out),
        .sys_overflow_out (sys_overflow_out),
        .sys_class_out    (sys_class_out)
    );

    reg [7:0] input_mem  [0:TOTAL_SAMPLES-1];
    reg [7:0] raw_recon  [0:TOTAL_SAMPLES-1];

    // -------------------------------------------------------------------------
    // UART TX Driver (PC -> FPGA uart_rxd)
    // -------------------------------------------------------------------------
    task automatic send_uart_byte(input logic [7:0] b);
        begin
            uart_rxd = 1'b0; // Start bit
            repeat (UART_CLKS) @(posedge sys_clk);

            for (int bit_i = 0; bit_i < 8; bit_i++) begin
                uart_rxd = b[bit_i];
                repeat (UART_CLKS) @(posedge sys_clk);
            end

            uart_rxd = 1'b1; // Stop bit + inter-byte margin
            repeat (UART_CLKS * 2) @(posedge sys_clk);
        end
    endtask

    // -------------------------------------------------------------------------
    // Dual-Frame UART TX Monitor (FPGA uart_txd -> PC)
    // -------------------------------------------------------------------------
    reg [7:0] rx_res_pkts [0:NUM_WINDOWS-1][0:RES_PKT_BYTES-1];
    reg [7:0] rx_smp_pkts [0:TOTAL_SAMPLES-1][0:SMP_PKT_BYTES-1];
    int       rx_res_count = 0;
    int       rx_smp_count = 0;
    int       rx_total_bytes = 0;

    task automatic recv_uart_byte(output logic [7:0] b);
        bit got_start;
        begin
            got_start = 1'b0;
            while (!got_start) begin
                @(posedge sys_clk);
                #1;
                if (uart_txd === 1'b0)
                    got_start = 1'b1;
            end
            repeat (UART_CLKS / 2) begin
                @(posedge sys_clk);
                #1;
            end
            if (uart_txd !== 1'b0)
                $fatal(1, "UART false start bit at byte %0d", rx_total_bytes);

            b = 8'd0;
            for (int bit_i = 0; bit_i < 8; bit_i++) begin
                repeat (UART_CLKS) begin
                    @(posedge sys_clk);
                    #1;
                end
                b[bit_i] = uart_txd;
            end

            repeat (UART_CLKS) begin
                @(posedge sys_clk);
                #1;
            end
            if (uart_txd !== 1'b1)
                $fatal(1, "UART framing error at byte %0d", rx_total_bytes);

            rx_total_bytes++;
        end
    endtask

    initial begin
        logic [7:0] hdr0, hdr1, ptype, plen, b;
        @(posedge sys_rst_n);
        repeat (5) @(posedge sys_clk);

        while (rx_res_count < NUM_WINDOWS || rx_smp_count < TOTAL_SAMPLES) begin
            recv_uart_byte(hdr0);
            if (hdr0 !== 8'hE7)
                $fatal(1, "Unexpected sync0=0x%02x at byte %0d", hdr0, rx_total_bytes);
            recv_uart_byte(hdr1);
            if (hdr1 !== 8'hA5)
                $fatal(1, "Unexpected sync1=0x%02x at byte %0d", hdr1, rx_total_bytes);
            recv_uart_byte(ptype);
            recv_uart_byte(plen);

            if (ptype == 8'h01 && plen == 8'd28) begin
                if (rx_res_count >= NUM_WINDOWS)
                    $fatal(1, "Extra result packet received");
                rx_res_pkts[rx_res_count][0] = hdr0;
                rx_res_pkts[rx_res_count][1] = hdr1;
                rx_res_pkts[rx_res_count][2] = ptype;
                rx_res_pkts[rx_res_count][3] = plen;
                for (int k = 4; k < RES_PKT_BYTES; k++) begin
                    recv_uart_byte(b);
                    rx_res_pkts[rx_res_count][k] = b;
                end
                rx_res_count++;
            end else if (ptype == 8'h02 && plen == 8'd2) begin
                if (rx_smp_count >= TOTAL_SAMPLES)
                    $fatal(1, "Extra sample packet received");
                rx_smp_pkts[rx_smp_count][0] = hdr0;
                rx_smp_pkts[rx_smp_count][1] = hdr1;
                rx_smp_pkts[rx_smp_count][2] = ptype;
                rx_smp_pkts[rx_smp_count][3] = plen;
                for (int k = 4; k < SMP_PKT_BYTES; k++) begin
                    recv_uart_byte(b);
                    rx_smp_pkts[rx_smp_count][k] = b;
                end
                rx_smp_count++;
            end else begin
                $fatal(1, "Unknown frame type=0x%02x len=%0d", ptype, plen);
            end
        end
    end

    // -------------------------------------------------------------------------
    // Independent Golden Model
    // -------------------------------------------------------------------------
    logic signed [15:0] w_mem [0:163];
    int checks = 0;
    int errors = 0;

    function automatic longint unsigned isqrt64(input longint unsigned x);
        longint unsigned lo, hi, mid, sq;
        begin
            if (x == 0) return 0;
            lo = 0;
            hi = (x > 64'h0000_0000_FFFF_FFFF) ? 64'h0000_0000_FFFF_FFFF : x;
            while (lo < hi) begin
                mid = (lo + hi + 1) >> 1;
                sq = mid * mid;
                if (sq <= x) lo = mid;
                else         hi = mid - 1;
            end
            return lo;
        end
    endfunction

    function automatic logic signed [31:0] sat32(input longint signed v, output bit ovf);
        begin
            ovf = 1'b0;
            if (v > 64'sd2147483647) begin ovf = 1'b1; return 32'sh7FFF_FFFF; end
            else if (v < -64'sd2147483648) begin ovf = 1'b1; return -32'sd2147483648; end
            else return v[31:0];
        end
    endfunction

    task automatic load_weights_mi;
        int fh, idx, r;
        string line;
        logic [15:0] word;
        begin
            fh = $fopen("src/weight.mi", "r");
            if (fh == 0) $fatal(1, "Cannot open src/weight.mi");
            idx = 0;
            while (!$feof(fh) && idx < 164) begin
                line = "";
                void'($fgets(line, fh));
                if (line.len() == 0 || line.getc(0) == "#") continue;
                r = $sscanf(line, "%h", word);
                if (r == 1) begin
                    w_mem[idx] = word;
                    idx++;
                end
            end
            $fclose(fh);
            if (idx != 164) $fatal(1, "Expected 164 words in src/weight.mi, got %0d", idx);
        end
    endtask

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

    // -------------------------------------------------------------------------
    // Main Stimulus & Verification
    // -------------------------------------------------------------------------
    initial begin
        longint unsigned g_rr_cur, g_rr_prev;
        logic [7:0]      exp_pkt [0:NUM_WINDOWS-1][0:32];
        int              exp_cls [0:NUM_WINDOWS-1];
        int              wait_cyc;

        $readmemh("input_data.txt", input_mem);
        load_weights_mi();

        for (int i = 0; i < TOTAL_SAMPLES; i++) begin
            automatic int s_plus = $signed(input_mem[i]) + BASELINE_OFFSET;
            if (s_plus < 0) s_plus = 0;
            if (s_plus > 255) s_plus = 255;
            raw_recon[i] = s_plus[7:0];
        end

        // Compute independent golden result packets for the 2 windows in input_data.txt
        g_rr_cur = 0;
        g_rr_prev = 0;
        for (int w = 0; w < NUM_WINDOWS; w++) begin
            automatic int start_i = w * 256;
            automatic longint signed   s_sum = 0;
            automatic longint unsigned s_sum_sq = 0, s_sq_h1 = 0, s_sq_h2 = 0;
            automatic int s_max = -128, s_min = 127, s_peak_abs = 0;
            automatic int s_zc = 0, prev_sgn = 0, cur_sgn = 0;
            automatic int s_del = 0;
            automatic longint unsigned rr_tmr = 0;
            automatic bit first_pk = 0;
            automatic bit feat_ovf = 0, mlp_ovf = 0;
            logic signed [15:0] feats [0:11];
            logic signed [31:0] g_norm [0:11], g_fc1 [0:7], g_fc2 [0:3];
            longint unsigned var_num, var_q, rms_full, h1_q, h2_q;
            longint unsigned crest_u, half_u, rr_u, rr_p_u, rr_rat_u, rr_diff_u, rr_p_eff;
            longint signed   rr_diff_s, max_s, tmp;
            bit o;
            int chk;

            for (int k = 0; k < 512; k++) begin
                automatic int val = $signed(input_mem[start_i + k]);

                s_sum += val;
                s_sum_sq += longint'(val) * longint'(val);
                if (k < 256) s_sq_h1 += longint'(val) * longint'(val);
                else         s_sq_h2 += longint'(val) * longint'(val);

                if ((val < 0 ? -val : val) > s_peak_abs)
                    s_peak_abs = (val < 0 ? -val : val);
                if (val > s_max) s_max = val;
                if (val < s_min) s_min = val;

                cur_sgn = (val > 0) ? 1 : ((val < 0) ? 2 : 0);
                if (k > 0 && cur_sgn != prev_sgn) s_zc++;
                prev_sgn = cur_sgn;

                if ((s_del > $signed(ECG_THRESH)) && (val < s_del) && (rr_tmr > REFRACTORY_CNT)) begin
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

            rms_full = isqrt64(s_sum_sq << 15);
            feats[0] = (rms_full > 32767) ? 16'sh7FFF : rms_full[15:0];

            var_num = (512 * s_sum_sq) - longint'((s_sum < 0 ? -s_sum : s_sum) * (s_sum < 0 ? -s_sum : s_sum));
            var_q = var_num >> 6;
            feats[1] = (var_q > 32767) ? 16'sh7FFF : var_q[15:0];

            feats[2] = (s_peak_abs * 4096 > 32767) ? 16'sh7FFF : 16'(s_peak_abs * 4096);
            feats[3] = 16'(s_zc * 8);
            feats[4] = ((s_max - s_min) * 4096 > 32767) ? 16'sh7FFF : 16'((s_max - s_min) * 4096);

            crest_u = (rms_full == 0) ? 0 : ((longint'(s_peak_abs) << 24) / rms_full);
            feats[5] = (crest_u > 32767) ? 16'sh7FFF : crest_u[15:0];

            h1_q = isqrt64(s_sq_h1 << 16);
            h2_q = isqrt64(s_sq_h2 << 16);
            half_u = (h2_q == 0) ? 0 : ((h1_q << 12) / h2_q);
            feats[6] = (half_u > 32767) ? 16'sh7FFF : half_u[15:0];

            max_s = longint'(s_max) * 4096;
            if (max_s > 32767) feats[7] = 16'sh7FFF;
            else if (max_s < -32768) feats[7] = -16'sh8000;
            else feats[7] = max_s[15:0];

            rr_p_eff = (g_rr_prev > 0) ? g_rr_prev : g_rr_cur;
            rr_u = (g_rr_cur << 12) / FS;
            feats[8] = (rr_u > 32767) ? 16'sh7FFF : rr_u[15:0];
            rr_p_u = (rr_p_eff << 12) / FS;
            feats[9] = (rr_p_u > 32767) ? 16'sh7FFF : rr_p_u[15:0];

            if (rr_p_eff == 0) feats[10] = 16'sd4096;
            else begin
                rr_rat_u = (g_rr_cur << 12) / rr_p_eff;
                feats[10] = (rr_rat_u > 32767) ? 16'sh7FFF : rr_rat_u[15:0];
            end

            rr_diff_s = longint'(g_rr_cur) - longint'(rr_p_eff);
            rr_diff_u = ((rr_diff_s < 0 ? -rr_diff_s : rr_diff_s) << 12) / FS;
            feats[11] = (rr_diff_s < 0) ? -16'(rr_diff_u[15:0]) : 16'(rr_diff_u[15:0]);

            for (int i = 0; i < 12; i++) begin
                tmp = (longint'(feats[i]) - longint'(w_mem[i])) * longint'(w_mem[12 + i]);
                g_norm[i] = sat32(tmp >>> 12, o); mlp_ovf |= o;
            end
            for (int n = 0; n < 8; n++) begin
                g_fc1[n] = 32'sd0;
                for (int k = 0; k < 12; k++) begin
                    tmp = longint'(g_norm[k]) * longint'(w_mem[24 + n*12 + k]);
                    g_fc1[n] = sat32(longint'(g_fc1[n]) + (tmp >>> 12), o); mlp_ovf |= o;
                end
                g_fc1[n] = sat32(longint'(g_fc1[n]) + longint'(w_mem[120 + n]), o); mlp_ovf |= o;
                if (g_fc1[n] < 0) g_fc1[n] = 0;
            end
            for (int n = 0; n < 4; n++) begin
                g_fc2[n] = 32'sd0;
                for (int k = 0; k < 8; k++) begin
                    tmp = longint'(g_fc1[k]) * longint'(w_mem[128 + n*8 + k]);
                    g_fc2[n] = sat32(longint'(g_fc2[n]) + (tmp >>> 12), o); mlp_ovf |= o;
                end
                g_fc2[n] = sat32(longint'(g_fc2[n]) + longint'(w_mem[160 + n]), o); mlp_ovf |= o;
            end
            if (g_fc2[0] >= g_fc2[1] && g_fc2[0] >= g_fc2[2] && g_fc2[0] >= g_fc2[3]) exp_cls[w] = 0;
            else if (g_fc2[1] >= g_fc2[2] && g_fc2[1] >= g_fc2[3]) exp_cls[w] = 1;
            else if (g_fc2[2] >= g_fc2[3]) exp_cls[w] = 2;
            else exp_cls[w] = 3;

            exp_pkt[w][0] = 8'hE7;
            exp_pkt[w][1] = 8'hA5;
            exp_pkt[w][2] = 8'h01;
            exp_pkt[w][3] = 8'd28;
            exp_pkt[w][4] = (w + 1) & 8'hFF;
            exp_pkt[w][5] = ((w + 1) >> 8) & 8'hFF;
            for (int f = 0; f < 12; f++) begin
                exp_pkt[w][6 + 2*f] = feats[f][7:0];
                exp_pkt[w][7 + 2*f] = feats[f][15:8];
            end
            exp_pkt[w][30] = exp_cls[w] & 8'hFF;
            exp_pkt[w][31] = {5'd0, mlp_ovf, feat_ovf, 1'b0};
            chk = 0;
            for (int b = 2; b < 32; b++) chk += exp_pkt[w][b];
            exp_pkt[w][32] = chk & 8'hFF;
        end

        // Release reset and wait for APB init before streaming UART RX bytes
        @(negedge sys_clk);
        sys_rst_n = 1'b0;
        uart_rxd = 1'b1;
        repeat (5) @(negedge sys_clk);
        sys_rst_n = 1'b1;

        while (!(dut.uart_enable === 1'b1 && dut.window_enable === 1'b1))
            @(posedge sys_clk);
        repeat (20) @(posedge sys_clk);

        // Stream all 768 bytes from input_data.txt via UART RX
        for (int s = 0; s < TOTAL_SAMPLES; s++) begin
            send_uart_byte(input_mem[s]);
            // Space each byte so echoed 7-byte TYPE=0x02 finishes; on window edges allow 33-byte TYPE=0x01
            if (s == 511 || s == 767)
                repeat (4000) @(posedge sys_clk);
            else
                repeat (800) @(posedge sys_clk);
        end

        wait_cyc = 0;
        while ((rx_res_count < NUM_WINDOWS || rx_smp_count < TOTAL_SAMPLES) && wait_cyc < 500_000) begin
            @(posedge sys_clk);
            wait_cyc++;
        end
        if (rx_res_count < NUM_WINDOWS || rx_smp_count < TOTAL_SAMPLES)
            $fatal(1, "TIMEOUT: res=%0d/%0d smp=%0d/%0d", rx_res_count, NUM_WINDOWS, rx_smp_count, TOTAL_SAMPLES);

        check_eq("pkt_drop_zero",   dut.pkt_drop_r,     0);
        check_eq("rx_frame_err_0",  dut.uart_rx_err,    0);

        // Verify all 768 TYPE=0x02 ECG sample packets echoed by FPGA
        for (int s = 0; s < TOTAL_SAMPLES; s++) begin
            automatic logic [7:0] exp_chk = (8'h02 + 8'd2 + raw_recon[s] + input_mem[s]) & 8'hFF;
            check_eq($sformatf("smp%0d_raw", s), rx_smp_pkts[s][4], raw_recon[s]);
            check_eq($sformatf("smp%0d_scl", s), rx_smp_pkts[s][5], input_mem[s]);
            check_eq($sformatf("smp%0d_chk", s), rx_smp_pkts[s][6], exp_chk);
        end

        // Verify both TYPE=0x01 AI result packets
        for (int w = 0; w < NUM_WINDOWS; w++) begin
            automatic real f_rr_real, bpm_real, f_rms_real, f_crest_real, f_max_real;
            for (int b = 0; b < RES_PKT_BYTES; b++) begin
                check_eq($sformatf("res%0d_byte[%0d]", w + 1, b),
                         rx_res_pkts[w][b], exp_pkt[w][b]);
            end
            f_rms_real   = real'($signed({rx_res_pkts[w][7],  rx_res_pkts[w][6]}))  / 4096.0;
            f_crest_real = real'($signed({rx_res_pkts[w][17], rx_res_pkts[w][16]})) / 4096.0;
            f_max_real   = real'($signed({rx_res_pkts[w][21], rx_res_pkts[w][20]})) / 4096.0;
            f_rr_real    = real'($signed({rx_res_pkts[w][23], rx_res_pkts[w][22]})) / 4096.0;
            bpm_real     = (f_rr_real > 0.0) ? (60.0 / f_rr_real) : 0.0;
            $display("PASS UART_RX RES win=%0d class=%0d BPM=%.2f f_rr=%.4fs f_rms=%.4f f_crest=%.4f f_max=%.4f chk=0x%02x",
                     w + 1, rx_res_pkts[w][30], bpm_real, f_rr_real, f_rms_real, f_crest_real, f_max_real, rx_res_pkts[w][32]);
        end

        if (errors != 0)
            $fatal(1, "TB_UART_RX_INPUT_DATA FAIL: checks=%0d errors=%0d", checks, errors);

        $display("TB_UART_RX_INPUT_DATA PASS: checks=%0d errors=0 (768x TYPE=0x02 + 2x TYPE=0x01 verified)",
                 checks);
        $finish;
    end

endmodule
