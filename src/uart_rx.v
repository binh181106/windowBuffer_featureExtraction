`timescale 1ns / 1ps

// =============================================================================
// UART RX Engine Module (8N1, LSB-first)
// =============================================================================
// Function: Receive 8-bit serial samples over UART into the FPGA ECG pipeline
//           for hardware verification without physical analog sensors.
// =============================================================================

module uart_rx #(
    parameter CLKS_PER_BIT = 434  // 115200 bps @ 50 MHz: 50000000/115200 = 434.03
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        soft_reset,

    input  wire [15:0] baud_div,
    input  wire        rx_enable,
    input  wire        uart_rxd,

    output reg  [7:0]  rx_data,
    output reg         rx_valid,
    output reg         rx_busy,
    output reg         rx_frame_err
);

    localparam [1:0] S_IDLE  = 2'd0;
    localparam [1:0] S_START = 2'd1;
    localparam [1:0] S_DATA  = 2'd2;
    localparam [1:0] S_STOP  = 2'd3;

    reg [1:0]  state;
    reg [15:0] clk_cnt;
    reg [15:0] div_reg;
    reg [15:0] half_div_reg;
    reg [2:0]  bit_idx;
    reg [7:0]  shift_reg;

    reg        rx_sync_0;
    reg        rx_sync_1;
    reg        rx_prev;

    wire [15:0] eff_div = (baud_div >= 16'd4) ? baud_div : CLKS_PER_BIT;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_sync_0    <= 1'b1;
            rx_sync_1    <= 1'b1;
            rx_prev      <= 1'b1;
            state        <= S_IDLE;
            clk_cnt      <= 16'd0;
            div_reg      <= CLKS_PER_BIT;
            half_div_reg <= CLKS_PER_BIT >> 1;
            bit_idx      <= 3'd0;
            shift_reg    <= 8'd0;
            rx_data      <= 8'd0;
            rx_valid     <= 1'b0;
            rx_busy      <= 1'b0;
            rx_frame_err <= 1'b0;
        end else if (soft_reset) begin
            rx_sync_0    <= uart_rxd;
            rx_sync_1    <= rx_sync_0;
            rx_prev      <= rx_sync_1;
            state        <= S_IDLE;
            clk_cnt      <= 16'd0;
            div_reg      <= CLKS_PER_BIT;
            half_div_reg <= CLKS_PER_BIT >> 1;
            bit_idx      <= 3'd0;
            shift_reg    <= 8'd0;
            rx_data      <= 8'd0;
            rx_valid     <= 1'b0;
            rx_busy      <= 1'b0;
            rx_frame_err <= 1'b0;
        end else begin
            // 2-FF input synchronizer + edge history
            rx_sync_0    <= uart_rxd;
            rx_sync_1    <= rx_sync_0;
            rx_prev      <= rx_sync_1;

            // Single-cycle status pulses
            rx_valid     <= 1'b0;
            rx_frame_err <= 1'b0;

            case (state)
                S_IDLE: begin
                    clk_cnt <= 16'd0;
                    bit_idx <= 3'd0;
                    rx_busy <= 1'b0;

                    if (rx_enable && rx_prev && !rx_sync_1) begin
                        div_reg      <= eff_div;
                        half_div_reg <= {1'b0, eff_div[15:1]};
                        rx_busy      <= 1'b1;
                        state        <= S_START;
                    end
                end

                S_START: begin
                    if (clk_cnt < (half_div_reg - 16'd1)) begin
                        clk_cnt <= clk_cnt + 16'd1;
                    end else begin
                        clk_cnt <= 16'd0;
                        if (rx_sync_1 == 1'b0) begin
                            bit_idx <= 3'd0;
                            state   <= S_DATA;
                        end else begin
                            // Start-bit glitch rejection
                            rx_busy <= 1'b0;
                            state   <= S_IDLE;
                        end
                    end
                end

                S_DATA: begin
                    if (clk_cnt < (div_reg - 16'd1)) begin
                        clk_cnt <= clk_cnt + 16'd1;
                    end else begin
                        clk_cnt   <= 16'd0;
                        shift_reg <= {rx_sync_1, shift_reg[7:1]};
                        if (bit_idx == 3'd7) begin
                            bit_idx <= 3'd0;
                            state   <= S_STOP;
                        end else begin
                            bit_idx <= bit_idx + 3'd1;
                        end
                    end
                end

                S_STOP: begin
                    if (clk_cnt < (div_reg - 16'd1)) begin
                        clk_cnt <= clk_cnt + 16'd1;
                    end else begin
                        clk_cnt <= 16'd0;
                        rx_busy <= 1'b0;
                        if (rx_sync_1 == 1'b1) begin
                            rx_data  <= shift_reg;
                            rx_valid <= 1'b1;
                        end else begin
                            rx_frame_err <= 1'b1;
                        end
                        state <= S_IDLE;
                    end
                end

                default: begin
                    rx_busy <= 1'b0;
                    state   <= S_IDLE;
                end
            endcase
        end
    end

endmodule
