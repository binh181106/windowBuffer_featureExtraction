`timescale 1ns / 1ps

// =============================================================================
// Dual-Frame UART Packetizer (Result TYPE=0x01 + Live Sample TYPE=0x02)
// =============================================================================
// Unified Framing:
//   [0] 0xE7 (SYNC1)
//   [1] 0xA5 (SYNC2)
//   [2] TYPE (0x01 = AI/Features 33B, 0x02 = ECG Sample 7B)
//   [3] LEN  (28 for TYPE=0x01, 2 for TYPE=0x02)
//   [4 .. 3+LEN] Payload
//   [4+LEN] CHK = sum(byte[2 .. 3+LEN]) & 0xFF
//
// Arbitration:
//   - 1-deep pending buffer for TYPE=0x01 result packets (higher priority)
//   - 8-entry FIFO for TYPE=0x02 sample packets (raw ADC + scaled signed ECG)
//   - At 115200 bps, 360 Hz x 7B = 2520 B/s (~21.9% bandwidth); 8-entry FIFO
//     absorbs burst during 33B result packet (~2.86 ms) with zero drops.
// =============================================================================

module ecg_uart_packetizer (
    input  wire               clk,
    input  wire               rst_n,

    // TYPE=0x01: Feature + AI result packet trigger
    input  wire               pkt_req,
    input  wire        [15:0] win_index,
    input  wire signed [15:0] f0,
    input  wire signed [15:0] f1,
    input  wire signed [15:0] f2,
    input  wire signed [15:0] f3,
    input  wire signed [15:0] f4,
    input  wire signed [15:0] f5,
    input  wire signed [15:0] f6,
    input  wire signed [15:0] f7,
    input  wire signed [15:0] f8,
    input  wire signed [15:0] f9,
    input  wire signed [15:0] f10,
    input  wire signed [15:0] f11,
    input  wire        [1:0]  class_code,
    input  wire               err_adc,
    input  wire               err_feat,
    input  wire               err_mlp,

    // TYPE=0x02: Live ECG sample stream trigger
    input  wire               sample_req,
    input  wire        [7:0]  sample_raw,
    input  wire        [7:0]  sample_scaled,

    // UART TX interface
    output reg                tx_start,
    output reg         [7:0]  tx_data,
    input  wire               tx_done_tick,

    // Status
    output wire               pkt_busy,
    output reg                pkt_done,
    output reg                pkt_drop
);

    localparam [7:0] SYNC1    = 8'hE7;
    localparam [7:0] SYNC2    = 8'hA5;
    localparam [7:0] TYPE_RES = 8'h01;
    localparam [7:0] LEN_RES  = 8'd28;
    localparam [5:0] LAST_RES = 6'd32;

    localparam [7:0] TYPE_SMP = 8'h02;
    localparam [7:0] LEN_SMP  = 8'd2;
    localparam [5:0] LAST_SMP = 6'd6;

    // Result packet storage
    reg        res_pending;
    reg [15:0] w_idx;
    reg [7:0]  lf8 [0:23];
    reg [1:0]  l_class;
    reg [2:0]  l_flags;

    // 32-entry sample FIFO: {sample_scaled[7:0], sample_raw[7:0]}
    // Absorbs Windows USB-UART TX bursts (~20 ms) + 33B TYPE=0x01 without drops.
    reg [15:0] sfifo [0:31];
    reg [4:0]  sf_wr;
    reg [4:0]  sf_rd;
    reg [5:0]  sf_cnt;

    // Active sample payload
    reg [7:0]  s_raw;
    reg [7:0]  s_scl;

    // Pump state
    reg        pumping;
    reg        pump_type; // 0: TYPE_RES (33B), 1: TYPE_SMP (7B)
    reg [5:0]  pump_idx;

    integer idx_i;

    // Checksums
    wire [31:0] chk_res_sum =
        {24'd0, TYPE_RES}
      + {24'd0, LEN_RES}
      + {24'd0, w_idx[7:0]} + {24'd0, w_idx[15:8]}
      + {24'd0, lf8[0]}  + {24'd0, lf8[1]}
      + {24'd0, lf8[2]}  + {24'd0, lf8[3]}
      + {24'd0, lf8[4]}  + {24'd0, lf8[5]}
      + {24'd0, lf8[6]}  + {24'd0, lf8[7]}
      + {24'd0, lf8[8]}  + {24'd0, lf8[9]}
      + {24'd0, lf8[10]} + {24'd0, lf8[11]}
      + {24'd0, lf8[12]} + {24'd0, lf8[13]}
      + {24'd0, lf8[14]} + {24'd0, lf8[15]}
      + {24'd0, lf8[16]} + {24'd0, lf8[17]}
      + {24'd0, lf8[18]} + {24'd0, lf8[19]}
      + {24'd0, lf8[20]} + {24'd0, lf8[21]}
      + {24'd0, lf8[22]} + {24'd0, lf8[23]}
      + {30'd0, l_class}
      + {29'd0, l_flags};
    wire [7:0] chk_res = chk_res_sum[7:0];

    wire [9:0] chk_smp_sum =
        {2'd0, TYPE_SMP} + {2'd0, LEN_SMP} + {2'd0, s_raw} + {2'd0, s_scl};
    wire [7:0] chk_smp = chk_smp_sum[7:0];

    function [7:0] byte_res;
        input [5:0] n;
        begin
            case (n)
                6'd0:    byte_res = SYNC1;
                6'd1:    byte_res = SYNC2;
                6'd2:    byte_res = TYPE_RES;
                6'd3:    byte_res = LEN_RES;
                6'd4:    byte_res = w_idx[7:0];
                6'd5:    byte_res = w_idx[15:8];
                6'd30:   byte_res = {6'd0, l_class};
                6'd31:   byte_res = {5'd0, l_flags};
                6'd32:   byte_res = chk_res;
                default: byte_res = lf8[n - 6'd6];
            endcase
        end
    endfunction

    function [7:0] byte_smp;
        input [5:0] n;
        begin
            case (n)
                6'd0:    byte_smp = SYNC1;
                6'd1:    byte_smp = SYNC2;
                6'd2:    byte_smp = TYPE_SMP;
                6'd3:    byte_smp = LEN_SMP;
                6'd4:    byte_smp = s_raw;
                6'd5:    byte_smp = s_scl;
                default: byte_smp = chk_smp;
            endcase
        end
    endfunction

    wire start_res_now = (!pumping) && res_pending;
    wire start_smp_now = (!pumping) && (!res_pending) && (sf_cnt != 6'd0);
    wire fifo_full     = (sf_cnt == 6'd32);
    wire do_pop        = start_smp_now;
    wire do_push       = sample_req && (!fifo_full || do_pop);

    wire [5:0] last_idx   = pump_type ? LAST_SMP : LAST_RES;
    wire [5:0] next_p_idx = pump_idx + 6'd1;

    assign pkt_busy = pumping || res_pending || (sf_cnt != 6'd0);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            res_pending <= 1'b0;
            w_idx       <= 16'd0;
            l_class     <= 2'd0;
            l_flags     <= 3'd0;
            for (idx_i = 0; idx_i < 24; idx_i = idx_i + 1)
                lf8[idx_i] <= 8'd0;

            for (idx_i = 0; idx_i < 32; idx_i = idx_i + 1)
                sfifo[idx_i] <= 16'd0;
            sf_wr  <= 5'd0;
            sf_rd  <= 5'd0;
            sf_cnt <= 6'd0;
            s_raw  <= 8'd0;
            s_scl  <= 8'd0;

            pumping   <= 1'b0;
            pump_type <= 1'b0;
            pump_idx  <= 6'd0;
            tx_start  <= 1'b0;
            tx_data   <= 8'd0;
            pkt_done  <= 1'b0;
            pkt_drop  <= 1'b0;
        end else begin
            tx_start <= 1'b0;
            pkt_done <= 1'b0;

            // 1. Latch incoming result packet request
            if (pkt_req) begin
                if (!res_pending && !(pumping && !pump_type)) begin
                    res_pending <= 1'b1;
                    w_idx       <= win_index;
                    l_class     <= class_code;
                    l_flags     <= {err_mlp, err_feat, err_adc};
                    lf8[0]      <= f0[7:0];   lf8[1]  <= f0[15:8];
                    lf8[2]      <= f1[7:0];   lf8[3]  <= f1[15:8];
                    lf8[4]      <= f2[7:0];   lf8[5]  <= f2[15:8];
                    lf8[6]      <= f3[7:0];   lf8[7]  <= f3[15:8];
                    lf8[8]      <= f4[7:0];   lf8[9]  <= f4[15:8];
                    lf8[10]     <= f5[7:0];   lf8[11] <= f5[15:8];
                    lf8[12]     <= f6[7:0];   lf8[13] <= f6[15:8];
                    lf8[14]     <= f7[7:0];   lf8[15] <= f7[15:8];
                    lf8[16]     <= f8[7:0];   lf8[17] <= f8[15:8];
                    lf8[18]     <= f9[7:0];   lf8[19] <= f9[15:8];
                    lf8[20]     <= f10[7:0];  lf8[21] <= f10[15:8];
                    lf8[22]     <= f11[7:0];  lf8[23] <= f11[15:8];
                end else begin
                    pkt_drop <= 1'b1;
                end
            end

            // 2. Sample FIFO push/pop
            if (sample_req && fifo_full && !do_pop)
                pkt_drop <= 1'b1;

            if (do_push) begin
                sfifo[sf_wr] <= {sample_scaled, sample_raw};
                sf_wr        <= sf_wr + 5'd1;
            end
            if (do_pop)
                sf_rd <= sf_rd + 5'd1;

            if (do_push && !do_pop)
                sf_cnt <= sf_cnt + 6'd1;
            else if (!do_push && do_pop)
                sf_cnt <= sf_cnt - 6'd1;

            // 3. UART byte pump
            if (start_res_now) begin
                res_pending <= 1'b0;
                pumping     <= 1'b1;
                pump_type   <= 1'b0;
                pump_idx    <= 6'd0;
                tx_start    <= 1'b1;
                tx_data     <= SYNC1;
            end else if (start_smp_now) begin
                s_raw     <= sfifo[sf_rd][7:0];
                s_scl     <= sfifo[sf_rd][15:8];
                pumping   <= 1'b1;
                pump_type <= 1'b1;
                pump_idx  <= 6'd0;
                tx_start  <= 1'b1;
                tx_data   <= SYNC1;
            end else if (pumping) begin
                if (tx_done_tick) begin
                    if (pump_idx == last_idx) begin
                        pumping <= 1'b0;
                        if (!pump_type)
                            pkt_done <= 1'b1;
                    end else begin
                        pump_idx <= next_p_idx;
                        tx_start <= 1'b1;
                        tx_data  <= pump_type ? byte_smp(next_p_idx) : byte_res(next_p_idx);
                    end
                end
            end
        end
    end

endmodule
