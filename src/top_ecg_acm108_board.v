`timescale 1ns / 1ps

// =============================================================================
// ACG525 (GW5A-LV25UG324) Board Top-Level for AD8232 + ACM108 ECG System
// =============================================================================
// Connects top_ecg_system to physical board pins:
//   - 50 MHz system clock (T9) + KEY0 reset (B16)
//   - ACM108 8-bit parallel ADC (K13 adc_clk @ 1 MHz, adc_data_in[7:0])
//   - UART TX (V8 @ 115200 bps)
//   - 4 Status LEDs (D14, C14, B9, A9)
// =============================================================================

module top_ecg_acm108_board #(
    parameter integer LED_ACTIVE_LOW    = 0,
    parameter integer BASELINE_OFFSET   = 169,
    parameter integer SCALE_SHIFT       = 1,
    parameter integer IIR_SHIFT         = 3,
    parameter integer ADAPTIVE_RR       = 1,
    parameter integer REFRACTORY_CNT    = 108,     // 300 ms @ 360 Hz (reject T-wave false peaks)
    parameter [15:0]  ECG_THRESHOLD     = 16'd2,
    parameter integer ADC_CLK_HALF_DIV  = 25,      // 1 MHz adc_clk @ 50 MHz
    parameter integer ADC_AVG_SHIFT     = 4,       // 16-sample average
    parameter integer ADC_SAMPLE_DIV    = 138889,  // 360 Hz @ 50 MHz
    parameter [15:0]  UART_CLKS_PER_BIT = 16'd434, // 115200 bps @ 50 MHz
    parameter integer INPUT_SRC_UART    = 1,       // 1: UART RX test mode (no sensor), 0: ACM108 ADC
    parameter integer UART_RX_IS_SIGNED = 0        // 0: raw adc_u8 0..255 (-169 & >>2); 1: signed input_data.txt
) (
    input  wire       sys_clk,
    input  wire       key0_n,
    input  wire [7:0] adc_data_in,
    output wire       adc_clk,
    output wire       uart_txd,
    input  wire       uart_rxd,
    output wire       oled_scl,
    inout  wire       oled_sda,
    output wire [3:0] status_led
);

    reg [1:0]  key0_sync       = 2'b11;
    reg [7:0]  startup_shift   = 8'd0;
    reg [24:0] heartbeat_count = 25'd0;
    reg        sticky_pkt_done;

    wire       sys_rst_n;
    wire       sys_done_out;
    wire [1:0] sys_class_out;
    wire [3:0] debug_led;

    assign sys_rst_n = startup_shift[7];

    always @(posedge sys_clk) begin
        key0_sync       <= {key0_sync[0], key0_n};
        heartbeat_count <= heartbeat_count + 25'd1;

        if (!key0_sync[1]) begin
            startup_shift <= 8'd0;
        end else if (!startup_shift[7]) begin
            if (heartbeat_count >= 25'd5_000_000)
                startup_shift <= {startup_shift[6:0], 1'b1};
        end
    end

    top_ecg_system #(
        .CLK_HZ            (50_000_000),
        .TARGET_HZ         (360),
        .ADC_CLK_HALF_DIV  (ADC_CLK_HALF_DIV),
        .ADC_AVG_SHIFT     (ADC_AVG_SHIFT),
        .ADC_SAMPLE_DIV    (ADC_SAMPLE_DIV),
        .BASELINE_OFFSET   (BASELINE_OFFSET),
        .SIGNED_MODE       (1),
        .SCALE_SHIFT       (SCALE_SHIFT),
        .IIR_SHIFT         (IIR_SHIFT),
        .ADAPTIVE_RR       (ADAPTIVE_RR),
        .ECG_THRESHOLD     (ECG_THRESHOLD),
        .UART_CLKS_PER_BIT (UART_CLKS_PER_BIT),
        .REFRACTORY_CNT    (REFRACTORY_CNT),
        .INPUT_SRC_UART    (INPUT_SRC_UART),
        .UART_RX_IS_SIGNED (UART_RX_IS_SIGNED)
    ) u_sys (
        .sys_clk          (sys_clk),
        .sys_rst_n        (sys_rst_n),
        .adc_data_in      (adc_data_in),
        .adc_clk          (adc_clk),
        .uart_txd         (uart_txd),
        .uart_rxd         (uart_rxd),
        .status_led       (),
        .sys_done_out     (sys_done_out),
        .sys_overflow_out (),
        .sys_class_out    (sys_class_out)
    );

    always @(posedge sys_clk or negedge sys_rst_n) begin
        if (!sys_rst_n)
            sticky_pkt_done <= 1'b0;
        else if (sys_done_out)
            sticky_pkt_done <= 1'b1;
    end

    oled_ecg_display #(
        .SYS_CLOCK       (50_000_000),
        .SCL_CLOCK       (400_000),
        .PWR_WAIT_CYCLES (22'd3_000_000)
    ) u_oled (
        .clk        (sys_clk),
        .rst_n      (sys_rst_n),
        .has_result (sticky_pkt_done),
        .class_code (sys_class_out),
        .oled_scl   (oled_scl),
        .oled_sda   (oled_sda),
        .oled_ready ()
    );

    assign debug_led = {
        sys_class_out,
        sticky_pkt_done,
        heartbeat_count[24]
    };

    assign status_led = LED_ACTIVE_LOW ? ~debug_led : debug_led;

endmodule
