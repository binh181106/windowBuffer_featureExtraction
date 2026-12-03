`timescale 1ns / 1ps

/*============================================================================
*  LOGIC CORE:          I2C controller top-level (Verilog-2001 clean)
*  MODULE NAME:         i2c_control
============================================================================*/

module i2c_control #(
    parameter integer SYS_CLOCK = 50_000_000,
    parameter integer SCL_CLOCK = 400_000
) (
    input  wire        Clk,
    input  wire        Rst_n,
    input  wire        wrreg_req,
    input  wire        rdreg_req,
    input  wire [15:0] addr,
    input  wire        addr_mode,
    input  wire [7:0]  wrdata,
    output reg  [7:0]  rddata,
    input  wire [7:0]  device_id,
    output reg         RW_Done,
    output reg         ack,
    output wire        i2c_sclk,
    inout  wire        i2c_sdat
);

    localparam [5:0]
        WR   = 6'b000001,
        STA  = 6'b000010,
        RD   = 6'b000100,
        STO  = 6'b001000,
        ACK  = 6'b010000;

    localparam [6:0]
        IDLE         = 7'b0000001,
        WR_REG       = 7'b0000010,
        WAIT_WR_DONE = 7'b0000100,
        WR_REG_DONE  = 7'b0001000,
        RD_REG       = 7'b0010000,
        WAIT_RD_DONE = 7'b0100000,
        RD_REG_DONE  = 7'b1000000;

    reg  [5:0] Cmd;
    reg  [7:0] Tx_DATA;
    wire       Trans_Done;
    wire       ack_o;
    reg        Go;
    wire [7:0] Rx_DATA;
    reg  [6:0] state;
    reg  [7:0] cnt;

    wire [15:0] reg_addr = addr_mode ? addr : {addr[7:0], addr[15:8]};

    i2c_bit_shift #(
        .SYS_CLOCK (SYS_CLOCK),
        .SCL_CLOCK (SCL_CLOCK)
    ) u_i2c_bit_shift (
        .Clk        (Clk),
        .Rst_n      (Rst_n),
        .Cmd        (Cmd),
        .Go         (Go),
        .Rx_DATA    (Rx_DATA),
        .Tx_DATA    (Tx_DATA),
        .Trans_Done (Trans_Done),
        .ack_o      (ack_o),
        .i2c_sclk   (i2c_sclk),
        .i2c_sdat   (i2c_sdat)
    );

    task write_byte;
        input [5:0] Ctrl_Cmd;
        input [7:0] Wr_Byte_Data;
        begin
            Cmd     <= Ctrl_Cmd;
            Tx_DATA <= Wr_Byte_Data;
            Go      <= 1'b1;
        end
    endtask

    task read_byte;
        input [5:0] Ctrl_Cmd;
        begin
            Cmd <= Ctrl_Cmd;
            Go  <= 1'b1;
        end
    endtask

    always @(posedge Clk or negedge Rst_n) begin
        if (!Rst_n) begin
            Cmd     <= 6'd0;
            Tx_DATA <= 8'd0;
            Go      <= 1'b0;
            rddata  <= 8'd0;
            RW_Done <= 1'b0;
            state   <= IDLE;
            cnt     <= 8'd0;
            ack     <= 1'b0;
        end else begin
            case (state)
                IDLE: begin
                    cnt     <= 8'd0;
                    ack     <= 1'b0;
                    RW_Done <= 1'b0;
                    if (wrreg_req)
                        state <= WR_REG;
                    else if (rdreg_req)
                        state <= RD_REG;
                    else
                        state <= IDLE;
                end

                WR_REG: begin
                    state <= WAIT_WR_DONE;
                    case (cnt)
                        8'd0: write_byte(WR | STA, device_id);
                        8'd1: write_byte(WR, reg_addr[15:8]);
                        8'd2: write_byte(WR, reg_addr[7:0]);
                        8'd3: write_byte(WR | STO, wrdata);
                        default: ;
                    endcase
                end

                WAIT_WR_DONE: begin
                    Go <= 1'b0;
                    if (Trans_Done) begin
                        ack <= ack | ack_o;
                        case (cnt)
                            8'd0: begin
                                cnt   <= 8'd1;
                                state <= WR_REG;
                            end
                            8'd1: begin
                                state <= WR_REG;
                                cnt   <= addr_mode ? 8'd2 : 8'd3;
                            end
                            8'd2: begin
                                cnt   <= 8'd3;
                                state <= WR_REG;
                            end
                            8'd3: state <= WR_REG_DONE;
                            default: state <= IDLE;
                        endcase
                    end
                end

                WR_REG_DONE: begin
                    RW_Done <= 1'b1;
                    state   <= IDLE;
                end

                RD_REG: begin
                    state <= WAIT_RD_DONE;
                    case (cnt)
                        8'd0: write_byte(WR | STA, device_id);
                        8'd1: begin
                            if (addr_mode)
                                write_byte(WR, reg_addr[15:8]);
                            else
                                write_byte(WR | STO, reg_addr[15:8]);
                        end
                        8'd2: write_byte(WR | STO, reg_addr[7:0]);
                        8'd3: write_byte(WR | STA, device_id | 8'd1);
                        8'd4: read_byte(RD | ACK | STO);
                        default: ;
                    endcase
                end

                WAIT_RD_DONE: begin
                    Go <= 1'b0;
                    if (Trans_Done) begin
                        if (cnt <= 8'd3)
                            ack <= ack | ack_o;
                        case (cnt)
                            8'd0: begin cnt <= 8'd1; state <= RD_REG; end
                            8'd1: begin
                                state <= RD_REG;
                                cnt   <= addr_mode ? 8'd2 : 8'd3;
                            end
                            8'd2: begin cnt <= 8'd3; state <= RD_REG; end
                            8'd3: begin cnt <= 8'd4; state <= RD_REG; end
                            8'd4: state <= RD_REG_DONE;
                            default: state <= IDLE;
                        endcase
                    end
                end

                RD_REG_DONE: begin
                    RW_Done <= 1'b1;
                    rddata  <= Rx_DATA;
                    state   <= IDLE;
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule
