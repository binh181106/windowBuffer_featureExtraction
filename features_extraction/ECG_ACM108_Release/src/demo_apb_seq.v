`timescale 1ns / 1ps
// =============================================================================
// Demo APB sequencer — deterministic bring-up + per-result APB access
// =============================================================================
// Drives a minimal APB AMBA3 master. No external CPU.
//
//   BRING-UP (once):  W: THRESH = {16'd0, INIT_ECG_THRESH}
//                     W: BAUD   = {16'd0, INIT_BAUD_DIV}
//                     W: CTRL   = 32'h0000_0003 (bit0=sys_enable, bit1=sys_start)
//   PER-RESULT LOOP:  `done_seen` latches every 1-cycle sys_done.
//                     On done_seen:
//                       APB READ ADDR_RESULT (SETUP then ACCESS; prdata valid
//                       the cycle after the ACCESS posedge)
//                       Latch `result_class <= prdata[1:0]` in S_RDACC when
//                       pready=1 so it stays valid when `pkt_req` fires in
//                       S_FIR (after psel drops and apb_slave_if clears prdata).
//                       RE-START: APB write CTRL = 0x0000_0003 again.
// =============================================================================

module demo_apb_seq #(
    parameter [15:0] INIT_BAUD_DIV   = 16'd434, // 50 MHz / 115200
    parameter [15:0] INIT_ECG_THRESH = 16'd80   // Default backwards-compat
) (
    input  wire             pclk,
    input  wire             presetn,

    // APB master out
    output reg  [7:0]       paddr,
    output reg              psel,
    output reg              penable,
    output reg              pwrite,
    output reg  [31:0]      pwdata,
    input  wire             pready,
    input  wire [31:0]      prdata,

    // Demo-internal trigger
    input  wire             sys_done,

    // Latched classification result & packetizer trigger
    output reg  [1:0]       result_class,
    output reg              pkt_req
);

    localparam [7:0]  A_CTRL   = 8'h00;
    localparam [7:0]  A_THRESH = 8'h08;
    localparam [7:0]  A_BAUD   = 8'h0C;
    localparam [7:0]  A_RES    = 8'h10;
    localparam [31:0] D_ENS    = 32'h0000_0003;  // enable + start

    localparam [2:0] S_IDLE    = 3'd0;
    localparam [2:0] S_WRACC   = 3'd1;   // ACCESS of bring-up writes
    localparam [2:0] S_RDSETUP = 3'd2;
    localparam [2:0] S_RDACC   = 3'd3;
    localparam [2:0] S_FIR     = 3'd4;   // fire pkt_req + start restart SETUP
    localparam [2:0] S_RSACC   = 3'd5;   // ACCESS of the restart write

    reg [2:0] state;
    reg [3:0] widx;        // 0: THRESH, 1: BAUD, 2: CTRL, 3: loop
    reg       done_seen;

    always @(posedge pclk or negedge presetn) begin
        if (!presetn) begin
            state        <= S_IDLE;
            widx         <= 4'd0;
            done_seen    <= 1'b0;
            paddr        <= 8'h00;
            psel         <= 1'b0;
            penable      <= 1'b0;
            pwrite       <= 1'b0;
            pwdata       <= 32'h0;
            result_class <= 2'd0;
            pkt_req      <= 1'b0;
        end else begin
            // Latch every done pulse (even while mid-transaction).
            if (sys_done)
                done_seen <= 1'b1;

            pkt_req <= 1'b0;
            case (state)
                S_IDLE: begin
                    if (widx < 4'd3) begin
                        // SETUP of bring-up write widx
                        case (widx)
                            4'd0: begin
                                paddr  <= A_THRESH;
                                pwdata <= {16'd0, INIT_ECG_THRESH};
                            end
                            4'd1: begin
                                paddr  <= A_BAUD;
                                pwdata <= {16'd0, INIT_BAUD_DIV};
                            end
                            default: begin
                                paddr  <= A_CTRL;
                                pwdata <= D_ENS;
                            end
                        endcase
                        pwrite  <= 1'b1;
                        psel    <= 1'b1;
                        penable <= 1'b0;
                        state   <= S_WRACC;
                    end else if (done_seen) begin
                        // SETUP of the RESULT read
                        paddr   <= A_RES;
                        pwrite  <= 1'b0;
                        psel    <= 1'b1;
                        penable <= 1'b0;
                        state   <= S_RDSETUP;
                    end else begin
                        pwrite  <= 1'b0;
                        psel    <= 1'b0;
                        penable <= 1'b0;
                    end
                end

                S_WRACC: begin
                    penable <= 1'b1;                     // ACCESS
                    if (pready) begin
                        penable <= 1'b0;
                        pwrite  <= 1'b0;
                        psel    <= 1'b0;
                        widx    <= widx + 4'd1;
                        state   <= S_IDLE;
                    end
                end

                S_RDSETUP: begin
                    penable <= 1'b1;                     // ACCESS
                    state   <= S_RDACC;
                end

                S_RDACC: begin
                    if (pready) begin
                        // Latch prdata while psel is still high (before slave clears prdata)
                        result_class <= prdata[1:0];
                        penable      <= 1'b0;
                        psel         <= 1'b0;
                        state        <= S_FIR;
                    end
                end

                // result_class is stable this cycle -> fire pkt_req and issue
                // SETUP of the restart write.
                S_FIR: begin
                    pkt_req   <= 1'b1;
                    done_seen <= 1'b0;                   // consume the done
                    paddr     <= A_CTRL;
                    pwdata    <= D_ENS;
                    pwrite    <= 1'b1;
                    psel      <= 1'b1;
                    penable   <= 1'b0;
                    state     <= S_RSACC;
                end

                S_RSACC: begin
                    penable <= 1'b1;                     // ACCESS of restart
                    if (pready) begin
                        penable <= 1'b0;
                        pwrite  <= 1'b0;
                        psel    <= 1'b0;
                        state   <= S_IDLE;               // wait next done_seen
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
