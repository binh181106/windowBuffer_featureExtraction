`timescale 1ns / 1ps

// =============================================================================
// ACM108 Parallel ADC Interface (MS9280 / AD9280) with Oversampling & Decimation
// =============================================================================
// Function:
//   - Generates 50% duty-cycle conversion clock `adc_clk` for ACM108
//     (freq = sys_clk / (2 * ADC_CLK_HALF_DIV)).
//   - Samples 8-bit parallel `adc_data_in` on the `1 -> 0` transition of
//     `adc_clk` (half-period setup/hold margin after rising sampling edge).
//   - Optional block averaging of 2^AVG_SHIFT samples (AVG_SHIFT=0 bypasses).
//   - Decimates to target ECG rate via `SAMPLE_DIV` (138889 @ 50 MHz -> 360 Hz).
// =============================================================================

module adc_interface_acm108 #(
    parameter DATA_WIDTH       = 8,
    parameter ADC_CLK_HALF_DIV = 25,      // 50 MHz / (2*25) = 1 MHz adc_clk
    parameter AVG_SHIFT        = 4,       // Average 2^4 = 16 ADC samples
    parameter SAMPLE_DIV       = 138889   // 50 MHz / 138889 = 360.00 Hz
) (
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  soft_reset,

    // ACM108 Parallel ADC pins
    input  wire [DATA_WIDTH-1:0] adc_data_in,
    output reg                   adc_clk,

    // Output to Window Buffer
    output reg  [DATA_WIDTH-1:0] sample_out,
    output reg                   sample_valid,
    output reg                   adc_overflow,
    output reg  [31:0]           sample_count
);

    localparam [15:0] HALF_DIV_LAST   = ADC_CLK_HALF_DIV - 1;
    localparam [31:0] SAMPLE_DIV_LAST = SAMPLE_DIV - 1;
    localparam        ACC_W           = (AVG_SHIFT > 0) ? (DATA_WIDTH + AVG_SHIFT) : DATA_WIDTH;
    localparam        CNT_W           = (AVG_SHIFT > 0) ? AVG_SHIFT : 1;

    reg [15:0]           clk_div_cnt;
    reg [31:0]           rate_timer;
    reg [DATA_WIDTH-1:0] avg_ready_val;
    reg                  avg_valid;
    reg [ACC_W-1:0]      avg_acc;
    reg [CNT_W-1:0]      avg_cnt;

    wire adc_sample_strobe = adc_clk && (clk_div_cnt == HALF_DIV_LAST);

    wire [ACC_W-1:0] avg_next_sum;
    generate
        if (AVG_SHIFT > 0) begin : GEN_AVG_SUM
            assign avg_next_sum = avg_acc + {{AVG_SHIFT{1'b0}}, adc_data_in};
        end else begin : GEN_AVG_PASS
            assign avg_next_sum = adc_data_in;
        end
    endgenerate

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            clk_div_cnt   <= 16'd0;
            adc_clk       <= 1'b0;
            rate_timer    <= 32'd0;
            avg_ready_val <= {DATA_WIDTH{1'b0}};
            avg_valid     <= 1'b0;
            avg_acc       <= {ACC_W{1'b0}};
            avg_cnt       <= {CNT_W{1'b0}};
            sample_out    <= {DATA_WIDTH{1'b0}};
            sample_valid  <= 1'b0;
            adc_overflow  <= 1'b0;
            sample_count  <= 32'd0;
        end else if (soft_reset) begin
            clk_div_cnt   <= 16'd0;
            adc_clk       <= 1'b0;
            rate_timer    <= 32'd0;
            avg_ready_val <= {DATA_WIDTH{1'b0}};
            avg_valid     <= 1'b0;
            avg_acc       <= {ACC_W{1'b0}};
            avg_cnt       <= {CNT_W{1'b0}};
            sample_out    <= {DATA_WIDTH{1'b0}};
            sample_valid  <= 1'b0;
            adc_overflow  <= 1'b0;
            sample_count  <= 32'd0;
        end else begin
            sample_valid <= 1'b0;
            adc_overflow <= 1'b0;

            // 1. Generate 50% duty cycle adc_clk
            if (clk_div_cnt == HALF_DIV_LAST) begin
                clk_div_cnt <= 16'd0;
                adc_clk     <= ~adc_clk;
            end else begin
                clk_div_cnt <= clk_div_cnt + 16'd1;
            end

            // 2. Capture & average ADC data on adc_clk 1->0 edge
            if (adc_sample_strobe) begin
                if (AVG_SHIFT == 0) begin
                    avg_ready_val <= adc_data_in;
                    avg_valid     <= 1'b1;
                end else begin
                    if (avg_cnt == {CNT_W{1'b1}}) begin
                        avg_ready_val <= avg_next_sum[ACC_W-1:AVG_SHIFT];
                        avg_valid     <= 1'b1;
                        avg_acc       <= {ACC_W{1'b0}};
                        avg_cnt       <= {CNT_W{1'b0}};
                    end else begin
                        avg_acc <= avg_next_sum;
                        avg_cnt <= avg_cnt + {{(CNT_W-1){1'b0}}, 1'b1};
                    end
                end
            end

            // 3. Emit decimated sample at TARGET_HZ
            if (rate_timer == SAMPLE_DIV_LAST) begin
                rate_timer <= 32'd0;
                if (avg_valid) begin
                    sample_out   <= avg_ready_val;
                    sample_valid <= 1'b1;
                    sample_count <= sample_count + 32'd1;
                end else begin
                    adc_overflow <= 1'b1;
                end
            end else begin
                rate_timer <= rate_timer + 32'd1;
            end
        end
    end

endmodule
