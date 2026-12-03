`timescale 1ns / 1ps

// =============================================================================
// Window Buffer Module - 50% Overlap Circular Buffer
// =============================================================================
// Application: ECG R-peak detection @ 360 Hz
//
// Features:
//   - Circular Buffer 512 samples, 50% overlap (triggers every 256 samples)
//   - Configurable baseline subtraction mode:
//       * SIGNED_MODE = 0 (legacy): clamp unsigned (sample >= BASELINE) ? diff : 0
//       * SIGNED_MODE = 1 (signed): ($signed(sample) - $signed(BASELINE)) >>> SCALE_SHIFT
//         saturated to signed 8-bit [-128..+127]
//       * SIGNED_MODE = 2 (passthrough): sample_in is already signed (ADC - BASELINE)
//   - Latches `read_base_ptr` when `window_ready` fires so reads never drift
//     even if new samples arrive while feature extraction is scanning.
//   - Gowin_SDPB (512x8, Bypass mode, 1-cycle read latency).
// =============================================================================

module window_buffer #(
    parameter DATA_WIDTH      = 8,
    parameter WINDOW_SIZE     = 512,
    parameter OVERLAP         = 256,
    parameter BASELINE_OFFSET = 169,
    parameter SIGNED_MODE     = 0,
    parameter SCALE_SHIFT     = 0,
    parameter IIR_SHIFT       = 0
) (
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  enable,
    input  wire                  soft_reset,
    input  wire [DATA_WIDTH-1:0] sample_in,
    input  wire                  sample_valid,
    input  wire                  read_en,
    input  wire [8:0]            read_addr,
    output wire [DATA_WIDTH-1:0] frame_out,
    output wire [DATA_WIDTH-1:0] sample_corrected,
    output reg                   window_ready,
    output reg                   ready_bank,     // Alias for window_ready
    output reg  [31:0]           samples_collected,
    output reg  [8:0]            sample_cnt
);

    localparam ADDR_W = 9;
    localparam [ADDR_W-1:0] ADDR_MAX = WINDOW_SIZE - 1;
    localparam [DATA_WIDTH-1:0] BASELINE_OFF_W = BASELINE_OFFSET;

    localparam signed [15:0] S_MAX_S16 = (16'sd1 <<< (DATA_WIDTH - 1)) - 16'sd1;
    localparam signed [15:0] S_MIN_S16 = -(16'sd1 <<< (DATA_WIDTH - 1));
    localparam [DATA_WIDTH-1:0] S_MAX_BITS = {1'b0, {(DATA_WIDTH-1){1'b1}}};
    localparam [DATA_WIDTH-1:0] S_MIN_BITS = {1'b1, {(DATA_WIDTH-1){1'b0}}};

    // =========================================================================
    // Baseline Subtraction + Optional Exponential Moving-Average IIR Filter
    // =========================================================================
    reg signed [15:0] iir_acc;
    reg               iir_init;

    wire [DATA_WIDTH:0] baseline_sub = {1'b0, sample_in} - {1'b0, BASELINE_OFF_W};
    wire [DATA_WIDTH-1:0] unsigned_corrected =
        (sample_in >= BASELINE_OFF_W) ? baseline_sub[DATA_WIDTH-1:0] : {DATA_WIDTH{1'b0}};

    wire signed [DATA_WIDTH:0] signed_diff =
        $signed({1'b0, sample_in}) - $signed({1'b0, BASELINE_OFF_W});
    wire signed [15:0] signed_diff_s16 =
        {{(15-DATA_WIDTH){signed_diff[DATA_WIDTH]}}, signed_diff};
    wire signed [15:0] iir_seed = signed_diff_s16 <<< IIR_SHIFT;
    wire signed [15:0] iir_next =
        iir_init ? (iir_acc + signed_diff_s16 - (iir_acc >>> IIR_SHIFT)) : iir_seed;
    wire signed [15:0] signed_scaled_s16 =
        (IIR_SHIFT != 0) ? (iir_next >>> (IIR_SHIFT + SCALE_SHIFT))
                         : (signed_diff_s16 >>> SCALE_SHIFT);
    wire [DATA_WIDTH-1:0] signed_corrected =
        (signed_scaled_s16 > S_MAX_S16) ? S_MAX_BITS :
        (signed_scaled_s16 < S_MIN_S16) ? S_MIN_BITS :
        signed_scaled_s16[DATA_WIDTH-1:0];

    wire [DATA_WIDTH-1:0] baseline_corrected =
        (SIGNED_MODE == 2) ? sample_in :
        (SIGNED_MODE != 0) ? signed_corrected :
                             unsigned_corrected;
    assign sample_corrected = baseline_corrected;

    // =========================================================================
    // Write Pointer & Snapshot Read Base Pointer
    // =========================================================================
    reg  [ADDR_W-1:0] write_ptr;
    reg  [ADDR_W-1:0] read_base_ptr;

    wire [ADDR_W-1:0] next_write_ptr =
        (write_ptr == ADDR_MAX) ? {ADDR_W{1'b0}} : (write_ptr + 9'd1);
    wire [31:0] next_samples_collected = samples_collected + 32'd1;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            write_ptr         <= 9'd0;
            read_base_ptr     <= 9'd0;
            sample_cnt        <= 9'd0;
            window_ready      <= 1'b0;
            ready_bank        <= 1'b0;
            samples_collected <= 32'd0;
            iir_acc           <= 16'sd0;
            iir_init          <= 1'b0;
        end else if (soft_reset) begin
            write_ptr         <= 9'd0;
            read_base_ptr     <= 9'd0;
            sample_cnt        <= 9'd0;
            window_ready      <= 1'b0;
            ready_bank        <= 1'b0;
            samples_collected <= 32'd0;
            iir_acc           <= 16'sd0;
            iir_init          <= 1'b0;
        end else begin
            window_ready <= 1'b0;
            ready_bank   <= 1'b0;

            if (enable && sample_valid) begin
                write_ptr <= next_write_ptr;

                if (IIR_SHIFT != 0) begin
                    iir_acc  <= iir_next;
                    iir_init <= 1'b1;
                end

                if (sample_cnt < ADDR_MAX)
                    sample_cnt <= sample_cnt + 9'd1;

                samples_collected <= next_samples_collected;

                // Overlap trigger: full 512-sample window, every OVERLAP (256) samples
                if (next_samples_collected >= WINDOW_SIZE &&
                    ((next_samples_collected - WINDOW_SIZE) % OVERLAP) == 0) begin
                    window_ready  <= 1'b1;
                    ready_bank    <= 1'b1;
                    read_base_ptr <= next_write_ptr;
                end
            end
        end
    end

    // Circular wrap modulo 512 using latched read_base_ptr
    wire [ADDR_W-1:0] actual_read_addr = read_base_ptr + read_addr;

    // =========================================================================
    // RAM for circular buffer (Gowin SDPB IP, Bypass mode)
    // =========================================================================
    Gowin_SDPB u_hw_buffer (
        // --- PORT A: WRITE ---
        .clka  (clk),
        .cea   (enable & sample_valid),
        .ada   (write_ptr),
        .din   (baseline_corrected),

        // --- PORT B: READ ---
        .clkb  (clk),
        .ceb   (read_en),
        .oce   (1'b1),
        .adb   (actual_read_addr),
        .dout  (frame_out),

        // --- RESET ---
        .reset (~rst_n | soft_reset)
    );

endmodule
