`timescale 1ns / 1ps

/*============================================================================
*  LOGIC CORE:          I2C bit-shift engine (Verilog-2001 clean)
*  MODULE NAME:         i2c_bit_shift
============================================================================*/

module i2c_bit_shift #(
    parameter integer SYS_CLOCK = 50_000_000,
    parameter integer SCL_CLOCK = 400_000
) (
    input  wire       Clk,
    input  wire       Rst_n,
    input  wire [5:0] Cmd,
    input  wire       Go,
    output reg  [7:0] Rx_DATA,
    input  wire [7:0] Tx_DATA,
    output reg        Trans_Done,
    output reg        ack_o,
    output reg        i2c_sclk,
    inout  wire       i2c_sdat
);

    localparam [19:0] SCL_CNT_M = (SYS_CLOCK / SCL_CLOCK / 4) - 1;

    localparam [5:0]
        WR   = 6'b000001,
        STA  = 6'b000010,
        RD   = 6'b000100,
        STO  = 6'b001000,
        ACK  = 6'b010000,
        NACK = 6'b100000;

    localparam [7:0]
        IDLE      = 8'b00000001,
        GEN_STA   = 8'b00000010,
        WR_DATA   = 8'b00000100,
        RD_DATA   = 8'b00001000,
        CHECK_ACK = 8'b00010000,
        GEN_ACK   = 8'b00100000,
        GEN_STO   = 8'b01000000;

    reg        i2c_sdat_o;
    reg        i2c_sdat_oe;
    reg [19:0] div_cnt;
    reg        en_div_cnt;
    reg [7:0]  state;
    reg [4:0]  cnt;

    wire sclk_plus = (div_cnt == SCL_CNT_M);
    assign i2c_sdat = i2c_sdat_oe ? i2c_sdat_o : 1'bz;

    always @(posedge Clk or negedge Rst_n) begin
        if (!Rst_n)
            div_cnt <= 20'd0;
        else if (en_div_cnt) begin
            if (div_cnt < SCL_CNT_M)
                div_cnt <= div_cnt + 20'd1;
            else
                div_cnt <= 20'd0;
        end else begin
            div_cnt <= 20'd0;
        end
    end

    always @(posedge Clk or negedge Rst_n) begin
        if (!Rst_n) begin
            Rx_DATA     <= 8'd0;
            i2c_sdat_oe <= 1'b0;
            en_div_cnt  <= 1'b0;
            i2c_sdat_o  <= 1'b1;
            i2c_sclk    <= 1'b1;
            Trans_Done  <= 1'b0;
            ack_o       <= 1'b0;
            state       <= IDLE;
            cnt         <= 5'd0;
        end else begin
            case (state)
                IDLE: begin
                    Trans_Done  <= 1'b0;
                    i2c_sdat_oe <= 1'b1;
                    if (Go) begin
                        en_div_cnt <= 1'b1;
                        if (|(Cmd & STA))
                            state <= GEN_STA;
                        else if (|(Cmd & WR))
                            state <= WR_DATA;
                        else if (|(Cmd & RD))
                            state <= RD_DATA;
                        else
                            state <= IDLE;
                    end else begin
                        en_div_cnt <= 1'b0;
                        state      <= IDLE;
                    end
                end

                GEN_STA: begin
                    if (sclk_plus) begin
                        if (cnt == 5'd3)
                            cnt <= 5'd0;
                        else
                            cnt <= cnt + 5'd1;

                        case (cnt)
                            5'd0: begin i2c_sdat_o <= 1'b1; i2c_sdat_oe <= 1'b1; end
                            5'd1: begin i2c_sclk   <= 1'b1; end
                            5'd2: begin i2c_sdat_o <= 1'b0; i2c_sclk    <= 1'b1; end
                            5'd3: begin i2c_sclk   <= 1'b0; end
                            default: begin i2c_sdat_o <= 1'b1; i2c_sclk <= 1'b1; end
                        endcase

                        if (cnt == 5'd3) begin
                            if (|(Cmd & WR))
                                state <= WR_DATA;
                            else if (|(Cmd & RD))
                                state <= RD_DATA;
                        end
                    end
                end

                WR_DATA: begin
                    if (sclk_plus) begin
                        if (cnt == 5'd31)
                            cnt <= 5'd0;
                        else
                            cnt <= cnt + 5'd1;

                        case (cnt)
                            5'd0, 5'd4, 5'd8, 5'd12, 5'd16, 5'd20, 5'd24, 5'd28: begin
                                i2c_sdat_o  <= Tx_DATA[3'd7 - cnt[4:2]];
                                i2c_sdat_oe <= 1'b1;
                            end
                            5'd1, 5'd5, 5'd9, 5'd13, 5'd17, 5'd21, 5'd25, 5'd29: begin
                                i2c_sclk <= 1'b1;
                            end
                            5'd2, 5'd6, 5'd10, 5'd14, 5'd18, 5'd22, 5'd26, 5'd30: begin
                                i2c_sclk <= 1'b1;
                            end
                            5'd3, 5'd7, 5'd11, 5'd15, 5'd19, 5'd23, 5'd27, 5'd31: begin
                                i2c_sclk <= 1'b0;
                            end
                            default: begin
                                i2c_sdat_o <= 1'b1;
                                i2c_sclk   <= 1'b1;
                            end
                        endcase

                        if (cnt == 5'd31)
                            state <= CHECK_ACK;
                    end
                end

                RD_DATA: begin
                    if (sclk_plus) begin
                        if (cnt == 5'd31)
                            cnt <= 5'd0;
                        else
                            cnt <= cnt + 5'd1;

                        case (cnt)
                            5'd0, 5'd4, 5'd8, 5'd12, 5'd16, 5'd20, 5'd24, 5'd28: begin
                                i2c_sdat_oe <= 1'b0;
                                i2c_sclk    <= 1'b0;
                            end
                            5'd1, 5'd5, 5'd9, 5'd13, 5'd17, 5'd21, 5'd25, 5'd29: begin
                                i2c_sclk <= 1'b1;
                            end
                            5'd2, 5'd6, 5'd10, 5'd14, 5'd18, 5'd22, 5'd26, 5'd30: begin
                                i2c_sclk <= 1'b1;
                                Rx_DATA  <= {Rx_DATA[6:0], i2c_sdat};
                            end
                            5'd3, 5'd7, 5'd11, 5'd15, 5'd19, 5'd23, 5'd27, 5'd31: begin
                                i2c_sclk <= 1'b0;
                            end
                            default: begin
                                i2c_sdat_o <= 1'b1;
                                i2c_sclk   <= 1'b1;
                            end
                        endcase

                        if (cnt == 5'd31)
                            state <= GEN_ACK;
                    end
                end

                CHECK_ACK: begin
                    if (sclk_plus) begin
                        if (cnt == 5'd3)
                            cnt <= 5'd0;
                        else
                            cnt <= cnt + 5'd1;

                        case (cnt)
                            5'd0: begin i2c_sdat_oe <= 1'b0; i2c_sclk <= 1'b0; end
                            5'd1: begin i2c_sclk    <= 1'b1; end
                            5'd2: begin ack_o       <= i2c_sdat; i2c_sclk <= 1'b1; end
                            5'd3: begin i2c_sclk    <= 1'b0; end
                            default: begin i2c_sdat_o <= 1'b1; i2c_sclk <= 1'b1; end
                        endcase

                        if (cnt == 5'd3) begin
                            if (|(Cmd & STO))
                                state <= GEN_STO;
                            else begin
                                state      <= IDLE;
                                Trans_Done <= 1'b1;
                            end
                        end
                    end
                end

                GEN_ACK: begin
                    if (sclk_plus) begin
                        if (cnt == 5'd3)
                            cnt <= 5'd0;
                        else
                            cnt <= cnt + 5'd1;

                        case (cnt)
                            5'd0: begin
                                i2c_sdat_oe <= 1'b1;
                                i2c_sclk    <= 1'b0;
                                if (|(Cmd & ACK))
                                    i2c_sdat_o <= 1'b0;
                                else if (|(Cmd & NACK))
                                    i2c_sdat_o <= 1'b1;
                            end
                            5'd1: begin i2c_sclk <= 1'b1; end
                            5'd2: begin i2c_sclk <= 1'b1; end
                            5'd3: begin i2c_sclk <= 1'b0; end
                            default: begin i2c_sdat_o <= 1'b1; i2c_sclk <= 1'b1; end
                        endcase

                        if (cnt == 5'd3) begin
                            if (|(Cmd & STO))
                                state <= GEN_STO;
                            else begin
                                state      <= IDLE;
                                Trans_Done <= 1'b1;
                            end
                        end
                    end
                end

                GEN_STO: begin
                    if (sclk_plus) begin
                        if (cnt == 5'd3)
                            cnt <= 5'd0;
                        else
                            cnt <= cnt + 5'd1;

                        case (cnt)
                            5'd0: begin i2c_sdat_o <= 1'b0; i2c_sdat_oe <= 1'b1; end
                            5'd1: begin i2c_sclk   <= 1'b1; end
                            5'd2: begin i2c_sdat_o <= 1'b1; i2c_sclk    <= 1'b1; end
                            5'd3: begin i2c_sclk   <= 1'b1; end
                            default: begin i2c_sdat_o <= 1'b1; i2c_sclk <= 1'b1; end
                        endcase

                        if (cnt == 5'd3) begin
                            Trans_Done <= 1'b1;
                            state      <= IDLE;
                        end
                    end
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule
