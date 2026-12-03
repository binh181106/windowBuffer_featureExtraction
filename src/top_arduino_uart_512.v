`timescale 1ns / 1ps

// =============================================================================
// ACG525 (GW5A-LV25UG324C2/I1) Standalone 512-Sample UART ECG Compare Top-Level
// =============================================================================
// Purpose:
//   - Receives 512 raw 8-bit ACM108 ECG samples (0..255, baseline 169) via UART RX
//     (115200 bps, 8N1) converted from Arduino 10-bit ADC data.
//   - Applies hardware baseline subtraction (-169) and IIR EMA filter (IIR_SHIFT=3,
//     SCALE_SHIFT=0) matching create_dataset_adc.py amplitude scale.
//   - Echoes every accepted sample as a 7-byte TYPE=0x02 UART packet containing
//     (raw_u8, filtered_signed_s8) so Python can compare all 512 samples 1-to-1.
//   - Triggers feature_extraction_v2 (Q4.12, ADAPTIVE_RR=0, ECG_THRESHOLD=8,
//     REFRACTORY_CNT=108) and hr_top (4-class MLP with weight.mi) on every
//     non-overlapping 512-sample block (OVERLAP=512).
//   - Returns a 33-byte TYPE=0x01 UART packet with win_index, all 12 Q4.12
//     features, class_code, and error flags.
//   - Includes UART Idle Auto-Sync Reset (IDLE_SYNC_CLKS = 0.5 s @ 50 MHz):
//     automatically resets window_buffer & feature_extraction_v2 after 0.5 s of
//     UART RX silence when idle, so no manual key0_n press is ever needed between
//     512-sample runs or after an interrupted transfer.
// =============================================================================

module top_arduino_uart_512 #(
    parameter integer LED_ACTIVE_LOW    = 0,
    parameter integer BASELINE_OFFSET   = 169,
    parameter integer SCALE_SHIFT       = 0,
    parameter integer IIR_SHIFT         = 3,
    parameter integer WINDOW_OVERLAP    = 256,           // 50% overlap (realtime 0.711 s/win; 1st win still fires at 512)
    parameter integer ADAPTIVE_RR       = 1,             // Cross-window RR tracking + adaptive R-peak envelope
    parameter [15:0]  ECG_THRESHOLD     = 16'd8,
    parameter integer REFRACTORY_CNT    = 108,
    parameter [15:0]  UART_CLKS_PER_BIT = 16'd434,       // 115200 bps @ 50 MHz
    parameter [27:0]  IDLE_SYNC_CLKS    = 28'd25_000_000,// 0.5 s @ 50 MHz
    parameter [24:0]  STARTUP_WAIT_CLKS = 25'd5_000_000, // 100 ms @ 50 MHz
    parameter [21:0]  OLED_PWR_WAIT     = 22'd3_000_000  // 60 ms @ 50 MHz
) (
    input  wire       sys_clk,
    input  wire       key0_n,
    output wire       uart_txd,
    input  wire       uart_rxd,
    output wire       oled_scl,
    inout  wire       oled_sda,
    output wire [3:0] status_led
);

    // -------------------------------------------------------------------------
    // 1. Power-On & KEY0 Reset Synchronizer
    // -------------------------------------------------------------------------
    reg [1:0]  key0_sync       = 2'b11;
    reg [7:0]  startup_shift   = 8'd0;
    reg [24:0] heartbeat_count = 25'd0;

    wire sys_rst_n = startup_shift[7];

    always @(posedge sys_clk) begin
        key0_sync       <= {key0_sync[0], key0_n};
        heartbeat_count <= heartbeat_count + 25'd1;

        if (!key0_sync[1]) begin
            startup_shift <= 8'd0;
        end else if (!startup_shift[7]) begin
            if (heartbeat_count >= STARTUP_WAIT_CLKS)
                startup_shift <= {startup_shift[6:0], 1'b1};
        end
    end

    // -------------------------------------------------------------------------
    // 2. Internal Signals
    // -------------------------------------------------------------------------
    wire [7:0]  uart_rx_data;
    wire        uart_rx_valid;
    wire        uart_rx_err;

    wire        window_enable;
    wire        window_ready;
    wire [8:0]  feat_read_addr;
    wire        feat_read_en;
    wire [7:0]  window_frame_wire;
    wire [7:0]  window_sample_corrected;
    wire [31:0] samples_collected;

    wire        feature_start;
    wire        feat_valid;
    wire        feature_overflow;
    wire        mlp_start;
    wire        mlp_valid;
    wire        mlp_done;
    wire        mlp_overflow;
    wire [1:0]  sys_class_code;
    wire        sys_done;
    wire        sys_start;
    wire        sys_enable;
    wire        fsm_idle;

    wire [31:0] csr_prdata;
    wire        csr_pready;
    wire [15:0] ecg_threshold;
    wire [15:0] baud_div;
    wire        uart_enable;
    wire        apb_soft_reset;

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

    wire [7:0]  apb_paddr;
    wire [31:0] apb_pwdata;
    wire        apb_psel;
    wire        apb_penable;
    wire        apb_pwrite;

    wire        pkt_req;
    wire        pkt_tx_start;
    wire [1:0]  seq_result_class;
    wire [7:0]  pkt_tx_data;
    wire        pkt_done_r;
    wire        pkt_drop_r;
    wire        pkt_busy_r;
    wire        uart_tx_done;

    // -------------------------------------------------------------------------
    // 3. UART Idle Auto-Sync Reset (No Manual KEY0 Reset Needed Between Runs)
    // -------------------------------------------------------------------------
    reg [27:0] rx_idle_cnt;
    reg        pipe_computing;
    reg        auto_sync_rst;
    reg [15:0] win_index;
    reg        sticky_pkt_done;
    reg [1:0]  latched_class_code;

    wire [27:0] idle_sync_last = IDLE_SYNC_CLKS - 28'd1;
    wire        pipe_soft_rst  = apb_soft_reset | auto_sync_rst;

    always @(posedge sys_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            rx_idle_cnt    <= 28'd0;
            pipe_computing <= 1'b0;
            auto_sync_rst  <= 1'b0;
        end else if (apb_soft_reset) begin
            rx_idle_cnt    <= 28'd0;
            pipe_computing <= 1'b0;
            auto_sync_rst  <= 1'b0;
        end else begin
            auto_sync_rst <= 1'b0;

            if (window_ready)
                pipe_computing <= 1'b1;
            else if (sys_done)
                pipe_computing <= 1'b0;

            if (uart_rx_valid || pipe_computing || pkt_busy_r || (samples_collected == 32'd0)) begin
                rx_idle_cnt <= 28'd0;
            end else if (rx_idle_cnt == idle_sync_last) begin
                rx_idle_cnt   <= 28'd0;
                auto_sync_rst <= 1'b1;
            end else begin
                rx_idle_cnt <= rx_idle_cnt + 28'd1;
            end
        end
    end

    always @(posedge sys_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            win_index          <= 16'd0;
            sticky_pkt_done    <= 1'b0;
            latched_class_code <= 2'd0;
        end else if (apb_soft_reset) begin
            win_index          <= 16'd0;
            sticky_pkt_done    <= 1'b0;
            latched_class_code <= 2'd0;
        end else begin
            if (window_ready)
                win_index <= win_index + 16'd1;
            if (sys_done)
                latched_class_code <= sys_class_code;
            if (pkt_done_r)
                sticky_pkt_done <= 1'b1;
        end
    end

    // -------------------------------------------------------------------------
    // 4. UART Receiver (115200 bps, 8N1)
    // -------------------------------------------------------------------------
    uart_rx #(
        .CLKS_PER_BIT (UART_CLKS_PER_BIT)
    ) u_uart_rx (
        .clk          (sys_clk),
        .rst_n        (sys_rst_n),
        .soft_reset   (apb_soft_reset),
        .baud_div     (baud_div),
        .rx_enable    (uart_enable),
        .uart_rxd     (uart_rxd),
        .rx_data      (uart_rx_data),
        .rx_valid     (uart_rx_valid),
        .rx_busy      (),
        .rx_frame_err (uart_rx_err)
    );

    // -------------------------------------------------------------------------
    // 5. 512-Sample Sliding Window Buffer (50% Overlap, BASELINE=169, IIR=>>3)
    // -------------------------------------------------------------------------
    window_buffer #(
        .DATA_WIDTH      (8),
        .WINDOW_SIZE     (512),
        .OVERLAP         (WINDOW_OVERLAP),
        .BASELINE_OFFSET (BASELINE_OFFSET),
        .SIGNED_MODE     (1),
        .SCALE_SHIFT     (SCALE_SHIFT),
        .IIR_SHIFT       (IIR_SHIFT)
    ) u_window (
        .clk               (sys_clk),
        .rst_n             (sys_rst_n),
        .enable            (window_enable),
        .soft_reset        (pipe_soft_rst),
        .sample_in         (uart_rx_data),
        .sample_valid      (uart_rx_valid),
        .read_en           (feat_read_en),
        .read_addr         (feat_read_addr),
        .frame_out         (window_frame_wire),
        .sample_corrected  (window_sample_corrected),
        .window_ready      (window_ready),
        .ready_bank        (),
        .samples_collected (samples_collected),
        .sample_cnt        ()
    );

    // -------------------------------------------------------------------------
    // 6. Q4.12 Feature Extraction v2 (PRE_SCALE_Q412=1, Cross-Window RR)
    // -------------------------------------------------------------------------
    feature_extraction_v2 #(
        .DATA_IN_WIDTH  (8),
        .DATA_OUT_WIDTH (16),
        .NUM_SAMPLES    (512),
        .FS             (360),
        .REFRACTORY_CNT (REFRACTORY_CNT),
        .ADAPTIVE_RR    (ADAPTIVE_RR),
        .PRE_SCALE_Q412 (1)
    ) u_feature (
        .clk           (sys_clk),
        .rst_n         (sys_rst_n),
        .soft_reset    (pipe_soft_rst),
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
    // 7. Pipeline Master Control FSM
    // -------------------------------------------------------------------------
    control_fsm u_ctrl_fsm (
        .clk              (sys_clk),
        .rst_n            (sys_rst_n),
        .start            (sys_start),
        .feat_valid       (feat_valid),
        .apb_enable       (sys_enable),
        .window_ready     (window_ready),
        .mlp_done         (mlp_done),
        .soft_reset       (apb_soft_reset),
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
    // 8. 4-Class MLP Classifier (Gowin_DPB Preloaded weight.mi)
    // -------------------------------------------------------------------------
    hr_top u_hr (
        .clk          (sys_clk),
        .rst_n        (sys_rst_n),
        .soft_reset   (apb_soft_reset),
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
    // 9. APB CSR & Automatic Bring-Up Sequencer
    // -------------------------------------------------------------------------
    wire sys_busy     = ~fsm_idle;
    wire sys_overflow = uart_rx_err | feature_overflow | mlp_overflow | pkt_drop_r;

    apb_slave_if #(
        .ADDR_WIDTH (8),
        .DATA_WIDTH (32)
    ) u_apb (
        .pclk           (sys_clk),
        .presetn        (sys_rst_n),
        .paddr          (apb_paddr),
        .psel           (apb_psel),
        .penable        (apb_penable),
        .pwrite         (apb_pwrite),
        .pwdata         (apb_pwdata),
        .prdata         (csr_prdata),
        .pready         (csr_pready),
        .pslverr        (),
        .p_irq          (),
        .sys_enable     (sys_enable),
        .sys_start      (sys_start),
        .ecg_threshold  (ecg_threshold),
        .baud_div       (baud_div),
        .ble_enable     (),
        .uart_enable    (uart_enable),
        .soft_reset     (apb_soft_reset),
        .sys_busy       (sys_busy),
        .sys_done       (sys_done),
        .sys_class_code (sys_class_code),
        .sys_overflow   (sys_overflow)
    );

    demo_apb_seq #(
        .INIT_BAUD_DIV   (UART_CLKS_PER_BIT),
        .INIT_ECG_THRESH (ECG_THRESHOLD)
    ) u_seq (
        .pclk         (sys_clk),
        .presetn      (sys_rst_n),
        .paddr        (apb_paddr),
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
    // 10. Dual-Frame UART Packetizer (TYPE=0x01 Result + TYPE=0x02 Sample Echo)
    // -------------------------------------------------------------------------
    ecg_uart_packetizer u_pz (
        .clk           (sys_clk),
        .rst_n         (sys_rst_n),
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
        .err_adc       (uart_rx_err),
        .err_feat      (feature_overflow),
        .err_mlp       (mlp_overflow),
        .sample_req    (uart_rx_valid & window_enable),
        .sample_raw    (uart_rx_data),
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
        .clk          (sys_clk),
        .rst_n        (sys_rst_n),
        .baud_div     (baud_div),
        .tx_data      (pkt_tx_data),
        .tx_start     (pkt_tx_start),
        .tx_enable    (uart_enable),
        .tx_busy      (),
        .tx_done_tick (uart_tx_done),
        .uart_txd     (uart_txd)
    );

    // -------------------------------------------------------------------------
    // 11. Onboard OLED SSD1306 & Status LEDs
    // -------------------------------------------------------------------------
    oled_ecg_display #(
        .SYS_CLOCK       (50_000_000),
        .SCL_CLOCK       (400_000),
        .PWR_WAIT_CYCLES (OLED_PWR_WAIT)
    ) u_oled (
        .clk        (sys_clk),
        .rst_n      (sys_rst_n),
        .has_result (sticky_pkt_done),
        .class_code (latched_class_code),
        .oled_scl   (oled_scl),
        .oled_sda   (oled_sda),
        .oled_ready ()
    );

    wire [3:0] debug_led = {
        latched_class_code,
        sticky_pkt_done,
        heartbeat_count[24]
    };

    assign status_led = LED_ACTIVE_LOW ? ~debug_led : debug_led;

endmodule
