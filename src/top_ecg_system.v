`timescale 1ns / 1ps

// =============================================================================
// Unified Internal ECG Classification System Top-Level
// =============================================================================
// Pipeline:
//   adc_interface_acm108 -> window_buffer (Gowin_SDPB) -> feature_extraction_v2
//   -> hr_top (Gowin_DPB weight.mi) <-> control_fsm <-> apb_slave_if <->
//   demo_apb_seq -> demo_uart_packetizer -> uart_tx
// =============================================================================

module top_ecg_system #(
    parameter integer CLK_HZ            = 50_000_000,
    parameter integer TARGET_HZ         = 360,
    parameter integer ADC_CLK_HALF_DIV  = 25,
    parameter integer ADC_AVG_SHIFT     = 4,
    parameter integer ADC_SAMPLE_DIV    = 138889,
    parameter integer BASELINE_OFFSET   = 128,
    parameter integer SIGNED_MODE       = 1,
    parameter integer SCALE_SHIFT       = 4,
    parameter [15:0]  ECG_THRESHOLD     = 16'd2,
    parameter [15:0]  UART_CLKS_PER_BIT = 16'd434,
    parameter integer REFRACTORY_CNT    = 50,
    parameter integer IIR_SHIFT         = 0,
    parameter integer ADAPTIVE_RR       = 0,
    parameter integer INPUT_SRC_UART    = 0,  // 0: ACM108 ADC, 1: UART RX test injection
    parameter integer UART_RX_IS_SIGNED = 1   // 1: UART RX bytes are pre-subtracted signed (ADC-169)
) (
    input  wire       sys_clk,
    input  wire       sys_rst_n,

    // ACM108 ADC parallel interface
    input  wire [7:0] adc_data_in,
    output wire       adc_clk,

    // UART interface
    output wire       uart_txd,
    input  wire       uart_rxd,

    // Status outputs
    output wire [3:0] status_led,
    output wire       sys_done_out,
    output wire       sys_overflow_out,
    output wire [1:0] sys_class_out
);

    wire clk   = sys_clk;
    wire rst_n = sys_rst_n;
    wire _unused_clk_hz   = (CLK_HZ != 0);

    // Interconnects
    wire [7:0] adc_sample;
    wire       adc_sample_valid, adc_overflow;

    wire [7:0] uart_rx_data;
    wire       uart_rx_valid, uart_rx_busy, uart_rx_err;

    wire       window_enable, window_ready;
    wire [8:0] feat_read_addr;
    wire       feat_read_en;
    wire [7:0] window_frame_wire;
    wire [7:0] window_sample_corrected;

    wire       feature_start, feat_valid, feature_overflow;
    wire       mlp_start, mlp_valid, mlp_done, mlp_overflow;
    wire [1:0] sys_class_code;
    wire       sys_done, sys_busy, sys_start, sys_enable;
    wire       sys_overflow;

    wire [31:0] csr_prdata;
    wire        csr_pready, csr_pslverr, csr_irq;
    wire [15:0] ecg_threshold, baud_div;
    wire        ble_enable, uart_enable, soft_reset;

    wire signed [15:0] f_rms, f_var, f_peak, f_zc, f_ptp, f_crest;
    wire signed [15:0] f_half_ratio, f_max, f_rr, f_rr_prev, f_rr_ratio, f_rr_diff;

    wire [31:0] apb_paddr, apb_pwdata;
    wire        apb_psel, apb_penable, apb_pwrite;

    wire        pkt_req, pkt_tx_start;
    wire [1:0]  seq_result_class;
    wire [7:0]  pkt_tx_data;
    wire        pkt_done_r, pkt_drop_r, pkt_busy_r;
    wire        uart_tx_busy, uart_tx_done;
    wire        fsm_idle;

    reg [15:0] win_index;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            win_index <= 16'd0;
        else if (soft_reset)
            win_index <= 16'd0;
        else if (window_ready)
            win_index <= win_index + 16'd1;
    end

    // -------------------------------------------------------------------------
    // 1. ACM108 Parallel ADC & UART RX Fake-Sample Injection Mux
    // -------------------------------------------------------------------------
    adc_interface_acm108 #(
        .DATA_WIDTH       (8),
        .ADC_CLK_HALF_DIV (ADC_CLK_HALF_DIV),
        .AVG_SHIFT        (ADC_AVG_SHIFT),
        .SAMPLE_DIV       (ADC_SAMPLE_DIV)
    ) u_adc_if (
        .clk          (clk),
        .rst_n        (rst_n),
        .soft_reset   (soft_reset),
        .adc_data_in  (adc_data_in),
        .adc_clk      (adc_clk),
        .sample_out   (adc_sample),
        .sample_valid (adc_sample_valid),
        .adc_overflow (adc_overflow),
        .sample_count ()
    );

    uart_rx #(
        .CLKS_PER_BIT (UART_CLKS_PER_BIT)
    ) u_uart_rx (
        .clk          (clk),
        .rst_n        (rst_n),
        .soft_reset   (soft_reset),
        .baud_div     (baud_div),
        .rx_enable    (uart_enable),
        .uart_rxd     (uart_rxd),
        .rx_data      (uart_rx_data),
        .rx_valid     (uart_rx_valid),
        .rx_busy      (uart_rx_busy),
        .rx_frame_err (uart_rx_err)
    );

    // Reconstruct unsigned 8-bit raw ADC byte for telemetry/CSV compatibility when RX is signed
    localparam signed [9:0] BASELINE_S10 = BASELINE_OFFSET;
    wire signed [9:0] rx_plus_base =
        $signed({{2{uart_rx_data[7]}}, uart_rx_data}) + BASELINE_S10;
    wire [7:0] rx_raw_recon =
        (rx_plus_base < 10'sd0)   ? 8'd0   :
        (rx_plus_base > 10'sd255) ? 8'd255 :
                                    rx_plus_base[7:0];

    localparam integer EFF_SIGNED_MODE =
        ((INPUT_SRC_UART != 0) && (UART_RX_IS_SIGNED != 0)) ? 2 : SIGNED_MODE;

    wire [7:0] active_sample_in    = (INPUT_SRC_UART != 0) ? uart_rx_data  : adc_sample;
    wire       active_sample_valid = (INPUT_SRC_UART != 0) ? uart_rx_valid : adc_sample_valid;
    wire [7:0] active_sample_raw   = (INPUT_SRC_UART != 0)
                                   ? ((UART_RX_IS_SIGNED != 0) ? rx_raw_recon : uart_rx_data)
                                   : adc_sample;
    wire       active_adc_overflow = (INPUT_SRC_UART != 0) ? uart_rx_err   : adc_overflow;

    // -------------------------------------------------------------------------
    // 2. 512-Sample 50% Overlap Circular Buffer (Gowin_SDPB)
    // -------------------------------------------------------------------------
    window_buffer #(
        .DATA_WIDTH      (8),
        .WINDOW_SIZE     (512),
        .OVERLAP         (256),
        .BASELINE_OFFSET (BASELINE_OFFSET),
        .SIGNED_MODE     (EFF_SIGNED_MODE),
        .SCALE_SHIFT     (SCALE_SHIFT),
        .IIR_SHIFT       (IIR_SHIFT)
    ) u_window (
        .clk               (clk),
        .rst_n             (rst_n),
        .enable            (window_enable),
        .soft_reset        (soft_reset),
        .sample_in         (active_sample_in),
        .sample_valid      (active_sample_valid),
        .read_en           (feat_read_en),
        .read_addr         (feat_read_addr),
        .frame_out         (window_frame_wire),
        .sample_corrected  (window_sample_corrected),
        .window_ready      (window_ready),
        .ready_bank        (),
        .samples_collected (),
        .sample_cnt        ()
    );

    // -------------------------------------------------------------------------
    // 3. Q4.12 Feature Extraction v2
    // -------------------------------------------------------------------------
    feature_extraction_v2 #(
        .DATA_IN_WIDTH  (8),
        .DATA_OUT_WIDTH (16),
        .NUM_SAMPLES    (512),
        .FS             (TARGET_HZ),
        .REFRACTORY_CNT (REFRACTORY_CNT),
        .ADAPTIVE_RR    (ADAPTIVE_RR)
    ) u_feature (
        .clk           (clk),
        .rst_n         (rst_n),
        .soft_reset    (soft_reset),
        .start_compute (feature_start),
        .ecg_threshold (ecg_threshold),
        .read_enable   (1'b0),
        .sample_addr   (feat_read_addr),
        .sample_in     (window_frame_wire),
        .read_en       (feat_read_en),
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
        .feature_valid (feat_valid),
        .overflow      (feature_overflow)
    );

    // -------------------------------------------------------------------------
    // 4. Pipeline Master Control FSM
    // -------------------------------------------------------------------------
    control_fsm u_ctrl_fsm (
        .clk              (clk),
        .rst_n            (rst_n),
        .start            (sys_start),
        .feat_valid       (feat_valid),
        .apb_enable       (sys_enable),
        .window_ready     (window_ready),
        .mlp_done         (mlp_done),
        .soft_reset       (soft_reset),
        .fsm_idle         (fsm_idle),
        .window_en        (window_enable),
        .feature_start    (feature_start),
        .feature_read_en  (),
        .mlp_start        (mlp_start),
        .mlp_valid        (mlp_valid),
        .uart_send        (),
        .done             (sys_done),
        .read_addr        (),
        .current_state    (),
        .next_state_debug ()
    );

    // -------------------------------------------------------------------------
    // 5. MLP Classifier with Preloaded Gowin_DPB ROM (weight.mi)
    // -------------------------------------------------------------------------
    hr_top u_hr (
        .clk          (clk),
        .rst_n        (rst_n),
        .soft_reset   (soft_reset),
        .start        (mlp_start),
        .enable       (sys_enable),
        .f_rms        (f_rms),
        .f_var        (f_var),
        .f_peak       (f_peak),
        .f_zc         (f_zc),
        .f_ptp        (f_ptp),
        .f_crest      (f_crest),
        .f_half_ratio (f_half_ratio),
        .f_max        (f_max),
        .f_rr         (f_rr),
        .f_rr_prev    (f_rr_prev),
        .f_rr_ratio   (f_rr_ratio),
        .f_rr_diff    (f_rr_diff),
        .valid        (mlp_valid),
        .ready        (),
        .done         (mlp_done),
        .overflow     (mlp_overflow),
        .result       (sys_class_code)
    );

    // -------------------------------------------------------------------------
    // 6. APB Slave CSR & Deterministic APB Sequencer
    // -------------------------------------------------------------------------
    assign apb_paddr[31:8] = 24'd0;

    apb_slave_if #(
        .ADDR_WIDTH (8),
        .DATA_WIDTH (32)
    ) u_apb (
        .pclk           (clk),
        .presetn        (rst_n),
        .paddr          (apb_paddr[7:0]),
        .psel           (apb_psel),
        .penable        (apb_penable),
        .pwrite         (apb_pwrite),
        .pwdata         (apb_pwdata),
        .prdata         (csr_prdata),
        .pready         (csr_pready),
        .pslverr        (csr_pslverr),
        .p_irq          (csr_irq),
        .sys_enable     (sys_enable),
        .sys_start      (sys_start),
        .ecg_threshold  (ecg_threshold),
        .baud_div       (baud_div),
        .ble_enable     (ble_enable),
        .uart_enable    (uart_enable),
        .soft_reset     (soft_reset),
        .sys_busy       (sys_busy),
        .sys_done       (sys_done),
        .sys_class_code (sys_class_code),
        .sys_overflow   (sys_overflow)
    );

    demo_apb_seq #(
        .INIT_BAUD_DIV   (UART_CLKS_PER_BIT),
        .INIT_ECG_THRESH (ECG_THRESHOLD)
    ) u_seq (
        .pclk         (clk),
        .presetn      (rst_n),
        .paddr        (apb_paddr[7:0]),
        .psel         (apb_psel),
        .penable      (apb_penable),
        .pwrite       (apb_pwrite),
        .pwdata       (apb_pwdata),
        .pready       (csr_pready),
        .prdata       (csr_prdata),
        .sys_done     (sys_done),
        .result_class (seq_result_class),
        .pkt_req      (pkt_req)
    );

    // -------------------------------------------------------------------------
    // 7. Dual-Frame UART Packetizer (33B Result + 7B Live Sample) & UART TX
    // -------------------------------------------------------------------------
    ecg_uart_packetizer u_pz (
        .clk           (clk),
        .rst_n         (rst_n),
        .pkt_req       (pkt_req),
        .win_index     (win_index),
        .f0            (f_rms),
        .f1            (f_var),
        .f2            (f_peak),
        .f3            (f_zc),
        .f4            (f_ptp),
        .f5            (f_crest),
        .f6            (f_half_ratio),
        .f7            (f_max),
        .f8            (f_rr),
        .f9            (f_rr_prev),
        .f10           (f_rr_ratio),
        .f11           (f_rr_diff),
        .class_code    (seq_result_class),
        .err_adc       (active_adc_overflow),
        .err_feat      (feature_overflow),
        .err_mlp       (mlp_overflow),
        .sample_req    (active_sample_valid & window_enable),
        .sample_raw    (active_sample_raw),
        .sample_scaled (window_sample_corrected),
        .tx_start      (pkt_tx_start),
        .tx_data       (pkt_tx_data),
        .tx_done_tick  (uart_tx_done),
        .pkt_busy      (pkt_busy_r),
        .pkt_done      (pkt_done_r),
        .pkt_drop      (pkt_drop_r)
    );

    uart_tx #(
        .CLKS_PER_BIT (UART_CLKS_PER_BIT)
    ) u_uart_tx (
        .clk          (clk),
        .rst_n        (rst_n),
        .baud_div     (baud_div),
        .tx_data      (pkt_tx_data),
        .tx_start     (pkt_tx_start),
        .tx_enable    (uart_enable),
        .tx_busy      (uart_tx_busy),
        .tx_done_tick (uart_tx_done),
        .uart_txd     (uart_txd)
    );

    assign sys_busy         = ~fsm_idle;
    assign sys_overflow     = active_adc_overflow | feature_overflow | mlp_overflow;
    assign sys_done_out     = pkt_done_r;
    assign sys_overflow_out = sys_overflow | pkt_drop_r;
    assign sys_class_out    = sys_class_code;

    assign status_led[0] = sys_done;
    assign status_led[1] = active_sample_valid;
    assign status_led[2] = window_enable;
    assign status_led[3] = pkt_done_r;

endmodule
