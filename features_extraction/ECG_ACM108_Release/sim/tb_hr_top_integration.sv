`timescale 1ns / 1ps

// =============================================================================
// Behavioral Gowin DPB primitive for simulation of Gowin_DPB (164 x 16 ROM)
// =============================================================================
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
                if (WREA)
                    mem[addr_a] <= DIA;
                else
                    doa_byp <= mem[addr_a];
            end
            if (OCEA)
                doa_pipe <= doa_byp;
        end
    end

    always @(posedge CLKB) begin
        if (RESETB) begin
            dob_byp  <= 16'd0;
            dob_pipe <= 16'd0;
        end else begin
            if (CEB) begin
                if (WREB)
                    mem[addr_b] <= DIB;
                else
                    dob_byp <= mem[addr_b];
            end
            if (OCEB)
                dob_pipe <= dob_byp;
        end
    end

    assign DOA = READ_MODE0 ? doa_pipe : doa_byp;
    assign DOB = READ_MODE1 ? dob_pipe : dob_byp;
endmodule

// =============================================================================
// Integrated Testbench: feature_extraction_v2 -> control_fsm -> hr_top
// =============================================================================
module tb_hr_top_integration;

    reg clk = 1'b0;
    always #10 clk = ~clk;

    reg rst_n = 1'b0;

    // -------------------------------------------------------------------------
    // 1. Standalone hr_top instance for direct bit-exact logit verification
    // -------------------------------------------------------------------------
    reg               dir_sreset = 1'b0;
    reg               dir_start  = 1'b0;
    reg               dir_enable = 1'b1;
    reg               dir_valid  = 1'b0;
    reg signed [15:0] dir_f [0:11];
    wire              dir_ready, dir_done, dir_overflow;
    wire [1:0]        dir_result;

    hr_top dut_direct (
        .clk          (clk),
        .rst_n        (rst_n),
        .soft_reset   (dir_sreset),
        .start        (dir_start),
        .enable       (dir_enable),
        .f_rms        (dir_f[0]),
        .f_var        (dir_f[1]),
        .f_peak       (dir_f[2]),
        .f_zc         (dir_f[3]),
        .f_ptp        (dir_f[4]),
        .f_crest      (dir_f[5]),
        .f_half_ratio (dir_f[6]),
        .f_max        (dir_f[7]),
        .f_rr         (dir_f[8]),
        .f_rr_prev    (dir_f[9]),
        .f_rr_ratio   (dir_f[10]),
        .f_rr_diff    (dir_f[11]),
        .valid        (dir_valid),
        .ready        (dir_ready),
        .done         (dir_done),
        .overflow     (dir_overflow),
        .result       (dir_result)
    );

    // -------------------------------------------------------------------------
    // 2. Integrated pipeline: feature_extraction_v2 -> control_fsm -> hr_top
    // -------------------------------------------------------------------------
    reg               int_sreset      = 1'b0;
    reg               int_sys_start   = 1'b0;
    reg               int_apb_enable  = 1'b1;
    reg               int_win_ready   = 1'b0;
    reg  [15:0]       int_thresh      = 16'd2;

    wire              int_fsm_idle, int_window_en, int_feat_start;
    wire              int_mlp_start, int_mlp_valid, int_sys_done;
    wire              int_feat_valid, int_feat_ovf;
    wire              int_mlp_ready, int_mlp_done, int_mlp_ovf;
    wire [1:0]        int_result;
    wire [8:0]        int_sample_addr;
    wire              int_read_en;
    reg  [7:0]        int_sample_in   = 8'd0;

    wire signed [15:0] pf_rms, pf_var, pf_peak, pf_zc, pf_ptp, pf_crest;
    wire signed [15:0] pf_half, pf_max, pf_rr, pf_rr_prev, pf_rr_ratio, pf_rr_diff;

    reg [7:0] int_mem [0:511];
    always @(posedge clk) begin
        if (int_read_en)
            int_sample_in <= int_mem[int_sample_addr];
    end

    feature_extraction_v2 #(
        .DATA_IN_WIDTH (8),
        .DATA_OUT_WIDTH(16),
        .NUM_SAMPLES   (512),
        .FS            (360),
        .REFRACTORY_CNT(50)
    ) u_feat (
        .clk           (clk),
        .rst_n         (rst_n),
        .soft_reset    (int_sreset),
        .start_compute (int_feat_start),
        .ecg_threshold (int_thresh),
        .read_enable   (1'b0),
        .sample_addr   (int_sample_addr),
        .sample_in     (int_sample_in),
        .read_en       (int_read_en),
        .f_rms         (pf_rms),
        .f_var         (pf_var),
        .f_peak        (pf_peak),
        .f_zc          (pf_zc),
        .f_ptp         (pf_ptp),
        .f_crest       (pf_crest),
        .f_half_ratio  (pf_half),
        .f_max         (pf_max),
        .f_rr          (pf_rr),
        .f_rr_prev     (pf_rr_prev),
        .f_rr_ratio    (pf_rr_ratio),
        .f_rr_diff     (pf_rr_diff),
        .feature_valid (int_feat_valid),
        .overflow      (int_feat_ovf)
    );

    control_fsm #(
        .LOAD_TIMEOUT(28'd200_000),
        .MLP_TIMEOUT (28'd10_000)
    ) u_ctrl (
        .clk             (clk),
        .rst_n           (rst_n),
        .start           (int_sys_start),
        .feat_valid      (int_feat_valid),
        .apb_enable      (int_apb_enable),
        .window_ready    (int_win_ready),
        .mlp_done        (int_mlp_done),
        .soft_reset      (int_sreset),
        .fsm_idle        (int_fsm_idle),
        .window_en       (int_window_en),
        .feature_start   (int_feat_start),
        .feature_read_en (),
        .mlp_start       (int_mlp_start),
        .mlp_valid       (int_mlp_valid),
        .uart_send       (),
        .done            (int_sys_done),
        .read_addr       (),
        .current_state   (),
        .next_state_debug()
    );

    hr_top u_hr (
        .clk          (clk),
        .rst_n        (rst_n),
        .soft_reset   (int_sreset),
        .start        (int_mlp_start),
        .enable       (int_apb_enable),
        .f_rms        (pf_rms),
        .f_var        (pf_var),
        .f_peak       (pf_peak),
        .f_zc         (pf_zc),
        .f_ptp        (pf_ptp),
        .f_crest      (pf_crest),
        .f_half_ratio (pf_half),
        .f_max        (pf_max),
        .f_rr         (pf_rr),
        .f_rr_prev    (pf_rr_prev),
        .f_rr_ratio   (pf_rr_ratio),
        .f_rr_diff    (pf_rr_diff),
        .valid        (int_mlp_valid),
        .ready        (int_mlp_ready),
        .done         (int_mlp_done),
        .overflow     (int_mlp_ovf),
        .result       (int_result)
    );

    // -------------------------------------------------------------------------
    // Golden reference loaded directly from src/weight.mi
    // -------------------------------------------------------------------------
    logic signed [15:0] w_mem [0:163];
    int checks = 0;
    int errors = 0;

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

    function automatic logic signed [31:0] sat32(input longint signed v, output bit ovf);
        begin
            ovf = 1'b0;
            if (v > 64'sd2147483647) begin
                ovf = 1'b1;
                return 32'sh7FFF_FFFF;
            end else if (v < -64'sd2147483648) begin
                ovf = 1'b1;
                return -32'sd2147483648;
            end else begin
                return v[31:0];
            end
        end
    endfunction

    task automatic golden_mlp(
        input  logic signed [15:0] f_in [0:11],
        output logic signed [31:0] g_fc1 [0:7],
        output logic signed [31:0] g_fc2 [0:3],
        output logic [1:0]         g_cls,
        output bit                 g_ovf
    );
        logic signed [31:0] g_norm [0:11];
        longint signed      tmp;
        bit                 o;
        begin
            g_ovf = 1'b0;
            for (int i = 0; i < 12; i++) begin
                tmp = (longint'(f_in[i]) - longint'(w_mem[i])) * longint'(w_mem[12 + i]);
                g_norm[i] = sat32(tmp >>> 12, o);
                g_ovf |= o;
            end

            for (int n = 0; n < 8; n++) begin
                g_fc1[n] = 32'sd0;
                for (int k = 0; k < 12; k++) begin
                    tmp = longint'(g_norm[k]) * longint'(w_mem[24 + n*12 + k]);
                    g_fc1[n] = sat32(longint'(g_fc1[n]) + (tmp >>> 12), o);
                    g_ovf |= o;
                end
                g_fc1[n] = sat32(longint'(g_fc1[n]) + longint'(w_mem[120 + n]), o);
                g_ovf |= o;
                if (g_fc1[n] < 0) g_fc1[n] = 0;
            end

            for (int n = 0; n < 4; n++) begin
                g_fc2[n] = 32'sd0;
                for (int k = 0; k < 8; k++) begin
                    tmp = longint'(g_fc1[k]) * longint'(w_mem[128 + n*8 + k]);
                    g_fc2[n] = sat32(longint'(g_fc2[n]) + (tmp >>> 12), o);
                    g_ovf |= o;
                end
                g_fc2[n] = sat32(longint'(g_fc2[n]) + longint'(w_mem[160 + n]), o);
                g_ovf |= o;
            end

            if (g_fc2[0] >= g_fc2[1] && g_fc2[0] >= g_fc2[2] && g_fc2[0] >= g_fc2[3])
                g_cls = 2'd0;
            else if (g_fc2[1] >= g_fc2[2] && g_fc2[1] >= g_fc2[3])
                g_cls = 2'd1;
            else if (g_fc2[2] >= g_fc2[3])
                g_cls = 2'd2;
            else
                g_cls = 2'd3;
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

    task automatic run_direct_case(
        input string cname,
        input logic signed [15:0] vec [0:11]
    );
        logic signed [31:0] g_fc1 [0:7];
        logic signed [31:0] g_fc2 [0:3];
        logic [1:0]         g_cls;
        bit                 g_ovf;
        int                 cycles;
        begin
            for (int k = 0; k < 12; k++) dir_f[k] = vec[k];
            golden_mlp(vec, g_fc1, g_fc2, g_cls, g_ovf);

            @(negedge clk);
            dir_start = 1'b1;
            dir_valid = 1'b1;
            @(negedge clk);
            dir_start = 1'b0;

            cycles = 0;
            while (dir_done !== 1'b1 && cycles < 500) begin
                @(posedge clk);
                #1;
                cycles++;
            end
            if (dir_done !== 1'b1) $fatal(1, "TIMEOUT direct %s", cname);

            for (int n = 0; n < 8; n++)
                check_eq($sformatf("%s.fc1[%0d]", cname, n), dut_direct.feature_after_fc1[n], g_fc1[n]);
            for (int n = 0; n < 4; n++)
                check_eq($sformatf("%s.fc2[%0d]", cname, n), dut_direct.feature_after_fc2[n], g_fc2[n]);
            check_eq({cname, ".result"},   dir_result,   g_cls);
            check_eq({cname, ".overflow"}, dir_overflow, g_ovf);

            // Drop valid and ensure clean return to IDLE
            @(negedge clk);
            dir_valid = 1'b0;
            repeat (2) @(negedge clk);
            check_eq({cname, ".done_cleared"}, dir_done, 0);

            $display("PASS direct %-14s (%0d cyc) class=%0d fc2=[%0d,%0d,%0d,%0d] ovf=%0b",
                     cname, cycles, dir_result, g_fc2[0], g_fc2[1], g_fc2[2], g_fc2[3], dir_overflow);
        end
    endtask

    task automatic run_integrated_window(input string wname);
        logic signed [15:0] pvec [0:11];
        logic signed [31:0] g_fc1 [0:7];
        logic signed [31:0] g_fc2 [0:3];
        logic [1:0]         g_cls;
        bit                 g_ovf;
        int                 cycles;
        begin
            // Start control_fsm, then pulse window_ready
            @(negedge clk);
            int_sys_start = 1'b1;
            @(negedge clk);
            int_sys_start = 1'b0;
            repeat (2) @(negedge clk);
            int_win_ready = 1'b1;
            @(negedge clk);
            int_win_ready = 1'b0;

            cycles = 0;
            while (int_sys_done !== 1'b1 && cycles < 5000) begin
                @(posedge clk);
                #1;
                cycles++;
            end
            if (int_sys_done !== 1'b1)
                $fatal(1, "TIMEOUT integrated %s (ctrl_state=%0d feat_state=%0d hr_state=%0d)",
                       wname, u_ctrl.current_state, u_feat.state, u_hr.state);

            pvec[0] = pf_rms;      pvec[1] = pf_var;      pvec[2] = pf_peak;
            pvec[3] = pf_zc;       pvec[4] = pf_ptp;      pvec[5] = pf_crest;
            pvec[6] = pf_half;     pvec[7] = pf_max;      pvec[8] = pf_rr;
            pvec[9] = pf_rr_prev;  pvec[10] = pf_rr_ratio; pvec[11] = pf_rr_diff;

            golden_mlp(pvec, g_fc1, g_fc2, g_cls, g_ovf);

            for (int n = 0; n < 8; n++)
                check_eq($sformatf("%s.fc1[%0d]", wname, n), u_hr.feature_after_fc1[n], g_fc1[n]);
            for (int n = 0; n < 4; n++)
                check_eq($sformatf("%s.fc2[%0d]", wname, n), u_hr.feature_after_fc2[n], g_fc2[n]);
            check_eq({wname, ".result"},   int_result,  g_cls);
            check_eq({wname, ".overflow"}, int_mlp_ovf, g_ovf);

            // Wait for control_fsm to return IDLE and hr_top to clear done
            repeat (4) @(negedge clk);
            check_eq({wname, ".ctrl_idle"}, int_fsm_idle, 1);
            check_eq({wname, ".hr_done0"},  int_mlp_done, 0);

            $display("PASS integr %-14s (%0d cyc) class=%0d fc2=[%0d,%0d,%0d,%0d]",
                     wname, cycles, int_result, g_fc2[0], g_fc2[1], g_fc2[2], g_fc2[3]);
        end
    endtask

    initial begin
        logic signed [15:0] v1 [0:11];
        logic signed [15:0] v2 [0:11];
        logic signed [15:0] v3 [0:11];

        load_weights_mi();

        // Check Gowin_DPB content matches weight.mi at key addresses
        @(negedge clk);
        rst_n = 1'b0;
        repeat (4) @(negedge clk);
        rst_n = 1'b1;
        repeat (2) @(negedge clk);

        for (int a = 0; a < 164; a++)
            check_eq($sformatf("dpb_mem[%0d]", a), $signed(dut_direct.u_rom.dpb_inst_0.mem[a]), w_mem[a]);

        // Case A1: Mean vector from weight.mi -> norm == 0, exercises biases
        for (int k = 0; k < 12; k++) v1[k] = w_mem[k];
        run_direct_case("A1_mean_vec", v1);

        // Case A2: High-amplitude ECG-like Q4.12 vector (exercises 48-bit MAC without 32-bit wrap)
        v2 = '{16'sd13550, 16'sd22572, 16'sd32109, 16'sd39, 16'sd32767, 16'sd11214,
               16'sd3720,  16'sd24629, 16'sd3225,  16'sd3226, 16'sd4228, -16'sd1};
        run_direct_case("A2_typical_ecg", v2);

        // Case A3: Large negative/positive contrast vector
        v3 = '{16'sd2000, 16'sd500, 16'sd8000, 16'sd200, 16'sd16000, 16'sd16384,
               16'sd4096, -16'sd8192, 16'sd4000, 16'sd2500, 16'sd6553, 16'sd1500};
        run_direct_case("A3_contrast", v3);

        // Case B1 & B2: Integrated feature_extraction_v2 -> control_fsm -> hr_top (2 windows)
        for (int k = 0; k < 512; k++)
            int_mem[k] = (k % 4 == 0) ? 8'sd1 : ((k % 4 == 2) ? -8'sd1 : 8'sd0);
        int_mem[99]  = 8'sd3; int_mem[100] = 8'sd4; int_mem[101] = 8'sd3;
        int_mem[349] = 8'sd3; int_mem[350] = 8'sd4; int_mem[351] = 8'sd3;
        run_integrated_window("B1_win1");

        for (int k = 0; k < 512; k++) int_mem[k] = 8'sd0;
        int_mem[79]  = 8'sd4; int_mem[80]  = 8'sd5; int_mem[81]  = 8'sd4;
        int_mem[279] = 8'sd4; int_mem[280] = 8'sd5; int_mem[281] = 8'sd4;
        run_integrated_window("B2_win2");

        // Case C: soft_reset mid-inference recovery on hr_top
        @(negedge clk);
        for (int k = 0; k < 12; k++) dir_f[k] = v2[k];
        dir_start = 1'b1;
        dir_valid = 1'b1;
        @(negedge clk);
        dir_start = 1'b0;
        repeat (20) @(negedge clk);
        dir_sreset = 1'b1;
        @(negedge clk);
        dir_sreset = 1'b0;
        dir_valid  = 1'b0;
        check_eq("C_hr_idle", dut_direct.state, 0);
        check_eq("C_hr_done0", dir_done, 0);
        run_direct_case("C_post_srst", v2);

        if (errors != 0)
            $fatal(1, "TB_HR_TOP_INTEGRATION FAIL: checks=%0d errors=%0d", checks, errors);

        $display("TB_HR_TOP_INTEGRATION PASS: checks=%0d errors=%0d", checks, errors);
        $finish;
    end

endmodule
