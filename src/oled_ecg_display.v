`timescale 1ns / 1ps

// =============================================================================
// SSD1306 128x64 I2C OLED ECG AI Result Display
// =============================================================================
// Reuses the proven Xiaomeige I2C stack + SSD1306 init sequence from FFT_Audio
// (oled_scl = R3, oled_sda = T3) to display large, crisp AI classification text:
//   - Page 0: "ECG AI MONITOR"
//   - Page 1: horizontal divider
//   - Pages 3..4 (2x large bold font):
//       has_result == 0 -> "WAITING..."
//       class_code == 0 -> "NORMAL"
//       class_code == 1 -> "FAST"
//       class_code == 2 -> "SLOW"
//       class_code == 3 -> "ABNORMAL"
//   - Page 6: horizontal divider
//   - Page 7: detail line ("CLASS 0: NORMAL" / "CLASS 1: TACHY" / ...)
// =============================================================================

module oled_ecg_display #(
    parameter integer SYS_CLOCK        = 50_000_000,
    parameter integer SCL_CLOCK        = 400_000,
    parameter [21:0]  PWR_WAIT_CYCLES  = 22'd3_000_000  // 60ms @ 50MHz
) (
    input  wire       clk,
    input  wire       rst_n,
    input  wire       has_result,
    input  wire [1:0] class_code,
    output wire       oled_scl,
    inout  wire       oled_sda,
    output reg        oled_ready
);

    // -------------------------------------------------------------------------
    // 1. I2C Controller (SSD1306 address 8'h78, 400 kHz)
    // -------------------------------------------------------------------------
    reg         i2c_req;
    reg         i2c_mode;  // 0: Command (0x00), 1: Display RAM (0x40)
    reg  [7:0]  i2c_data;
    wire        i2c_done;
    wire        i2c_ack;

    wire [15:0] i2c_ctrl_addr = {8'h00, i2c_mode ? 8'h40 : 8'h00};

    i2c_control #(
        .SYS_CLOCK (SYS_CLOCK),
        .SCL_CLOCK (SCL_CLOCK)
    ) u_oled_i2c (
        .Clk       (clk),
        .Rst_n     (rst_n),
        .wrreg_req (i2c_req),
        .rdreg_req (1'b0),
        .addr      (i2c_ctrl_addr),
        .addr_mode (1'b0),
        .wrdata    (i2c_data),
        .rddata    (),
        .device_id (8'h78),
        .RW_Done   (i2c_done),
        .ack       (i2c_ack),
        .i2c_sclk  (oled_scl),
        .i2c_sdat  (oled_sda)
    );

    // -------------------------------------------------------------------------
    // 2. SSD1306 28-command Initialization Sequence
    // -------------------------------------------------------------------------
    function [7:0] init_cmd;
        input [4:0] idx;
        begin
            case (idx)
                5'd0:  init_cmd = 8'hAE; // Display OFF
                5'd1:  init_cmd = 8'hD5;
                5'd2:  init_cmd = 8'h80;
                5'd3:  init_cmd = 8'hA8;
                5'd4:  init_cmd = 8'h3F;
                5'd5:  init_cmd = 8'hD3;
                5'd6:  init_cmd = 8'h00;
                5'd7:  init_cmd = 8'h40;
                5'd8:  init_cmd = 8'h8D;
                5'd9:  init_cmd = 8'h14; // Charge pump ON
                5'd10: init_cmd = 8'h20;
                5'd11: init_cmd = 8'h02; // Page addressing mode
                5'd12: init_cmd = 8'hA1; // Segment remap
                5'd13: init_cmd = 8'hC8; // COM scan direction
                5'd14: init_cmd = 8'hDA;
                5'd15: init_cmd = 8'h12;
                5'd16: init_cmd = 8'h81;
                5'd17: init_cmd = 8'hFF; // Max contrast
                5'd18: init_cmd = 8'hD9;
                5'd19: init_cmd = 8'hF1;
                5'd20: init_cmd = 8'hDB;
                5'd21: init_cmd = 8'h40;
                5'd22: init_cmd = 8'hA4; // Resume from RAM
                5'd23: init_cmd = 8'hA6; // Normal polarity
                5'd24: init_cmd = 8'h2E; // Deactivate scroll
                5'd25: init_cmd = 8'h00;
                5'd26: init_cmd = 8'h10;
                default: init_cmd = 8'hAF; // Display ON
            endcase
        end
    endfunction

    // -------------------------------------------------------------------------
    // 3. 5x7 Column-Major Font ROM (bit[0]=top row .. bit[6]=bottom row)
    // -------------------------------------------------------------------------
    function [6:0] font_col;
        input [7:0] ch;
        input [2:0] col;
        begin
            font_col = 7'h00;
            case (ch)
                8'h41: begin // 'A'
                    case (col)
                        3'd0: font_col = 7'h7E;
                        3'd1: font_col = 7'h11;
                        3'd2: font_col = 7'h11;
                        3'd3: font_col = 7'h11;
                        3'd4: font_col = 7'h7E;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h42: begin // 'B'
                    case (col)
                        3'd0: font_col = 7'h7F;
                        3'd1: font_col = 7'h49;
                        3'd2: font_col = 7'h49;
                        3'd3: font_col = 7'h49;
                        3'd4: font_col = 7'h36;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h43: begin // 'C'
                    case (col)
                        3'd0: font_col = 7'h3E;
                        3'd1: font_col = 7'h41;
                        3'd2: font_col = 7'h41;
                        3'd3: font_col = 7'h41;
                        3'd4: font_col = 7'h22;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h44: begin // 'D'
                    case (col)
                        3'd0: font_col = 7'h7F;
                        3'd1: font_col = 7'h41;
                        3'd2: font_col = 7'h41;
                        3'd3: font_col = 7'h22;
                        3'd4: font_col = 7'h1C;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h45: begin // 'E'
                    case (col)
                        3'd0: font_col = 7'h7F;
                        3'd1: font_col = 7'h49;
                        3'd2: font_col = 7'h49;
                        3'd3: font_col = 7'h49;
                        3'd4: font_col = 7'h41;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h46: begin // 'F'
                    case (col)
                        3'd0: font_col = 7'h7F;
                        3'd1: font_col = 7'h09;
                        3'd2: font_col = 7'h09;
                        3'd3: font_col = 7'h09;
                        3'd4: font_col = 7'h01;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h47: begin // 'G'
                    case (col)
                        3'd0: font_col = 7'h3E;
                        3'd1: font_col = 7'h41;
                        3'd2: font_col = 7'h49;
                        3'd3: font_col = 7'h49;
                        3'd4: font_col = 7'h7A;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h48: begin // 'H'
                    case (col)
                        3'd0: font_col = 7'h7F;
                        3'd1: font_col = 7'h08;
                        3'd2: font_col = 7'h08;
                        3'd3: font_col = 7'h08;
                        3'd4: font_col = 7'h7F;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h49: begin // 'I'
                    case (col)
                        3'd0: font_col = 7'h00;
                        3'd1: font_col = 7'h41;
                        3'd2: font_col = 7'h7F;
                        3'd3: font_col = 7'h41;
                        3'd4: font_col = 7'h00;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h4C: begin // 'L'
                    case (col)
                        3'd0: font_col = 7'h7F;
                        3'd1: font_col = 7'h40;
                        3'd2: font_col = 7'h40;
                        3'd3: font_col = 7'h40;
                        3'd4: font_col = 7'h40;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h4D: begin // 'M'
                    case (col)
                        3'd0: font_col = 7'h7F;
                        3'd1: font_col = 7'h02;
                        3'd2: font_col = 7'h0C;
                        3'd3: font_col = 7'h02;
                        3'd4: font_col = 7'h7F;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h4E: begin // 'N'
                    case (col)
                        3'd0: font_col = 7'h7F;
                        3'd1: font_col = 7'h04;
                        3'd2: font_col = 7'h08;
                        3'd3: font_col = 7'h10;
                        3'd4: font_col = 7'h7F;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h4F: begin // 'O'
                    case (col)
                        3'd0: font_col = 7'h3E;
                        3'd1: font_col = 7'h41;
                        3'd2: font_col = 7'h41;
                        3'd3: font_col = 7'h41;
                        3'd4: font_col = 7'h3E;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h50: begin // 'P'
                    case (col)
                        3'd0: font_col = 7'h7F;
                        3'd1: font_col = 7'h09;
                        3'd2: font_col = 7'h09;
                        3'd3: font_col = 7'h09;
                        3'd4: font_col = 7'h06;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h52: begin // 'R'
                    case (col)
                        3'd0: font_col = 7'h7F;
                        3'd1: font_col = 7'h09;
                        3'd2: font_col = 7'h19;
                        3'd3: font_col = 7'h29;
                        3'd4: font_col = 7'h46;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h53: begin // 'S'
                    case (col)
                        3'd0: font_col = 7'h46;
                        3'd1: font_col = 7'h49;
                        3'd2: font_col = 7'h49;
                        3'd3: font_col = 7'h49;
                        3'd4: font_col = 7'h31;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h54: begin // 'T'
                    case (col)
                        3'd0: font_col = 7'h01;
                        3'd1: font_col = 7'h01;
                        3'd2: font_col = 7'h7F;
                        3'd3: font_col = 7'h01;
                        3'd4: font_col = 7'h01;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h57: begin // 'W'
                    case (col)
                        3'd0: font_col = 7'h3F;
                        3'd1: font_col = 7'h40;
                        3'd2: font_col = 7'h38;
                        3'd3: font_col = 7'h40;
                        3'd4: font_col = 7'h3F;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h59: begin // 'Y'
                    case (col)
                        3'd0: font_col = 7'h07;
                        3'd1: font_col = 7'h08;
                        3'd2: font_col = 7'h70;
                        3'd3: font_col = 7'h08;
                        3'd4: font_col = 7'h07;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h30: begin // '0'
                    case (col)
                        3'd0: font_col = 7'h3E;
                        3'd1: font_col = 7'h51;
                        3'd2: font_col = 7'h49;
                        3'd3: font_col = 7'h45;
                        3'd4: font_col = 7'h3E;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h31: begin // '1'
                    case (col)
                        3'd0: font_col = 7'h00;
                        3'd1: font_col = 7'h42;
                        3'd2: font_col = 7'h7F;
                        3'd3: font_col = 7'h40;
                        3'd4: font_col = 7'h00;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h32: begin // '2'
                    case (col)
                        3'd0: font_col = 7'h42;
                        3'd1: font_col = 7'h61;
                        3'd2: font_col = 7'h51;
                        3'd3: font_col = 7'h49;
                        3'd4: font_col = 7'h46;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h33: begin // '3'
                    case (col)
                        3'd0: font_col = 7'h22;
                        3'd1: font_col = 7'h41;
                        3'd2: font_col = 7'h49;
                        3'd3: font_col = 7'h49;
                        3'd4: font_col = 7'h36;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h35: begin // '5'
                    case (col)
                        3'd0: font_col = 7'h27;
                        3'd1: font_col = 7'h45;
                        3'd2: font_col = 7'h45;
                        3'd3: font_col = 7'h45;
                        3'd4: font_col = 7'h39;
                        default: font_col = 7'h00;
                    endcase
                end
                8'h2E: begin // '.'
                    font_col = (col == 3'd2 || col == 3'd3) ? 7'h60 : 7'h00;
                end
                8'h3A: begin // ':'
                    font_col = (col == 3'd2) ? 7'h36 : 7'h00;
                end
                8'h21: begin // '!'
                    font_col = (col == 3'd2) ? 7'h5F : 7'h00;
                end
                default: font_col = 7'h00; // ' '
            endcase
        end
    endfunction

    // -------------------------------------------------------------------------
    // 4. Text Lines Lookup & Combinational Pixel Generator
    // -------------------------------------------------------------------------
    reg        lat_has_result;
    reg [1:0]  lat_class;
    reg [2:0]  cur_page;
    reg [6:0]  col_cnt;

    // Header (Page 0, 14 chars centered @ col 22..105, 6px/char)
    wire [6:0] hdr_rel  = col_cnt - 7'd22;
    wire [3:0] hdr_cidx = hdr_rel / 7'd6;
    wire [2:0] hdr_px   = hdr_rel % 7'd6;
    reg  [7:0] hdr_ch;
    always @(*) begin
        case (hdr_cidx)
            4'd0:  hdr_ch = "E";
            4'd1:  hdr_ch = "C";
            4'd2:  hdr_ch = "G";
            4'd3:  hdr_ch = " ";
            4'd4:  hdr_ch = "A";
            4'd5:  hdr_ch = "I";
            4'd6:  hdr_ch = " ";
            4'd7:  hdr_ch = "M";
            4'd8:  hdr_ch = "O";
            4'd9:  hdr_ch = "N";
            4'd10: hdr_ch = "I";
            4'd11: hdr_ch = "T";
            4'd12: hdr_ch = "O";
            4'd13: hdr_ch = "R";
            default: hdr_ch = " ";
        endcase
    end

    // Big Status (Pages 3 & 4, 2x size: 10px wide + 2px space = 12px/char)
    reg [6:0] big_start;
    reg [6:0] big_end;
    always @(*) begin
        if (!lat_has_result) begin
            big_start = 7'd4;   big_end = 7'd124; // "WAITING..." (10 chars)
        end else begin
            case (lat_class)
                2'd0: begin big_start = 7'd28; big_end = 7'd100; end // "NORMAL" (6)
                2'd1: begin big_start = 7'd40; big_end = 7'd88;  end // "FAST" (4)
                2'd2: begin big_start = 7'd40; big_end = 7'd88;  end // "SLOW" (4)
                default: begin big_start = 7'd16; big_end = 7'd112; end // "ABNORMAL" (8)
            endcase
        end
    end

    wire [6:0] big_rel  = col_cnt - big_start;
    wire [3:0] big_cidx = big_rel / 7'd12;
    wire [3:0] big_px   = big_rel % 7'd12; // 0..9 -> font col = big_px >> 1
    reg  [7:0] big_ch;
    always @(*) begin
        if (!lat_has_result) begin
            case (big_cidx)
                4'd0: big_ch = "W";
                4'd1: big_ch = "A";
                4'd2: big_ch = "I";
                4'd3: big_ch = "T";
                4'd4: big_ch = "I";
                4'd5: big_ch = "N";
                4'd6: big_ch = "G";
                4'd7: big_ch = ".";
                4'd8: big_ch = ".";
                4'd9: big_ch = ".";
                default: big_ch = " ";
            endcase
        end else begin
            case (lat_class)
                2'd0: begin
                    case (big_cidx)
                        4'd0: big_ch = "N";
                        4'd1: big_ch = "O";
                        4'd2: big_ch = "R";
                        4'd3: big_ch = "M";
                        4'd4: big_ch = "A";
                        4'd5: big_ch = "L";
                        default: big_ch = " ";
                    endcase
                end
                2'd1: begin
                    case (big_cidx)
                        4'd0: big_ch = "F";
                        4'd1: big_ch = "A";
                        4'd2: big_ch = "S";
                        4'd3: big_ch = "T";
                        default: big_ch = " ";
                    endcase
                end
                2'd2: begin
                    case (big_cidx)
                        4'd0: big_ch = "S";
                        4'd1: big_ch = "L";
                        4'd2: big_ch = "O";
                        4'd3: big_ch = "W";
                        default: big_ch = " ";
                    endcase
                end
                default: begin
                    case (big_cidx)
                        4'd0: big_ch = "A";
                        4'd1: big_ch = "B";
                        4'd2: big_ch = "N";
                        4'd3: big_ch = "O";
                        4'd4: big_ch = "R";
                        4'd5: big_ch = "M";
                        4'd6: big_ch = "A";
                        4'd7: big_ch = "L";
                        default: big_ch = " ";
                    endcase
                end
            endcase
        end
    end

    // Footer (Page 7, 1x size, 6px/char)
    reg [6:0] ftr_start;
    reg [6:0] ftr_end;
    always @(*) begin
        if (!lat_has_result) begin
            ftr_start = 7'd16; ftr_end = 7'd112; // "WAIT 512 SAMPLES" (16)
        end else begin
            case (lat_class)
                2'd0: begin ftr_start = 7'd19; ftr_end = 7'd109; end // "CLASS 0: NORMAL" (15)
                2'd1: begin ftr_start = 7'd22; ftr_end = 7'd106; end // "CLASS 1: TACHY" (14)
                2'd2: begin ftr_start = 7'd22; ftr_end = 7'd106; end // "CLASS 2: BRADY" (14)
                default: begin ftr_start = 7'd19; ftr_end = 7'd109; end // "CLASS 3: ALERT!" (15)
            endcase
        end
    end

    wire [6:0] ftr_rel  = col_cnt - ftr_start;
    wire [3:0] ftr_cidx = ftr_rel / 7'd6;
    wire [2:0] ftr_px   = ftr_rel % 7'd6;
    reg  [7:0] ftr_ch;
    always @(*) begin
        if (!lat_has_result) begin
            case (ftr_cidx)
                4'd0:  ftr_ch = "W";
                4'd1:  ftr_ch = "A";
                4'd2:  ftr_ch = "I";
                4'd3:  ftr_ch = "T";
                4'd4:  ftr_ch = " ";
                4'd5:  ftr_ch = "5";
                4'd6:  ftr_ch = "1";
                4'd7:  ftr_ch = "2";
                4'd8:  ftr_ch = " ";
                4'd9:  ftr_ch = "S";
                4'd10: ftr_ch = "A";
                4'd11: ftr_ch = "M";
                4'd12: ftr_ch = "P";
                4'd13: ftr_ch = "L";
                4'd14: ftr_ch = "E";
                4'd15: ftr_ch = "S";
                default: ftr_ch = " ";
            endcase
        end else begin
            case (ftr_cidx)
                4'd0: ftr_ch = "C";
                4'd1: ftr_ch = "L";
                4'd2: ftr_ch = "A";
                4'd3: ftr_ch = "S";
                4'd4: ftr_ch = "S";
                4'd5: ftr_ch = " ";
                4'd6: begin
                    case (lat_class)
                        2'd0: ftr_ch = "0";
                        2'd1: ftr_ch = "1";
                        2'd2: ftr_ch = "2";
                        default: ftr_ch = "3";
                    endcase
                end
                4'd7: ftr_ch = ":";
                4'd8: ftr_ch = " ";
                default: begin
                    case (lat_class)
                        2'd0: begin // "NORMAL"
                            case (ftr_cidx)
                                4'd9:  ftr_ch = "N";
                                4'd10: ftr_ch = "O";
                                4'd11: ftr_ch = "R";
                                4'd12: ftr_ch = "M";
                                4'd13: ftr_ch = "A";
                                4'd14: ftr_ch = "L";
                                default: ftr_ch = " ";
                            endcase
                        end
                        2'd1: begin // "TACHY"
                            case (ftr_cidx)
                                4'd9:  ftr_ch = "T";
                                4'd10: ftr_ch = "A";
                                4'd11: ftr_ch = "C";
                                4'd12: ftr_ch = "H";
                                4'd13: ftr_ch = "Y";
                                default: ftr_ch = " ";
                            endcase
                        end
                        2'd2: begin // "BRADY"
                            case (ftr_cidx)
                                4'd9:  ftr_ch = "B";
                                4'd10: ftr_ch = "R";
                                4'd11: ftr_ch = "A";
                                4'd12: ftr_ch = "D";
                                4'd13: ftr_ch = "Y";
                                default: ftr_ch = " ";
                            endcase
                        end
                        default: begin // "ALERT!"
                            case (ftr_cidx)
                                4'd9:  ftr_ch = "A";
                                4'd10: ftr_ch = "L";
                                4'd11: ftr_ch = "E";
                                4'd12: ftr_ch = "R";
                                4'd13: ftr_ch = "T";
                                4'd14: ftr_ch = "!";
                                default: ftr_ch = " ";
                            endcase
                        end
                    endcase
                end
            endcase
        end
    end

    // Render byte for (cur_page, col_cnt)
    reg [7:0] render_byte;
    reg [6:0] g_col;
    always @(*) begin
        render_byte = 8'h00;
        g_col       = 7'h00;
        case (cur_page)
            3'd0: begin
                if (col_cnt >= 7'd22 && col_cnt < 7'd106 && hdr_px < 3'd5)
                    render_byte = {1'b0, font_col(hdr_ch, hdr_px)};
            end
            3'd1: begin
                if (col_cnt >= 7'd4 && col_cnt < 7'd124)
                    render_byte = 8'h18; // Double-line divider
            end
            3'd3: begin
                if (col_cnt >= big_start && col_cnt < big_end && big_px < 4'd10) begin
                    g_col = font_col(big_ch, big_px[3:1]);
                    render_byte = {g_col[3], g_col[3], g_col[2], g_col[2],
                                   g_col[1], g_col[1], g_col[0], g_col[0]};
                end
            end
            3'd4: begin
                if (col_cnt >= big_start && col_cnt < big_end && big_px < 4'd10) begin
                    g_col = font_col(big_ch, big_px[3:1]);
                    render_byte = {1'b0, 1'b0, g_col[6], g_col[6],
                                   g_col[5], g_col[5], g_col[4], g_col[4]};
                end
            end
            3'd6: begin
                if (col_cnt >= 7'd4 && col_cnt < 7'd124)
                    render_byte = 8'h08; // Thin divider
            end
            3'd7: begin
                if (col_cnt >= ftr_start && col_cnt < ftr_end && ftr_px < 3'd5)
                    render_byte = {1'b0, font_col(ftr_ch, ftr_px)};
            end
            default: render_byte = 8'h00;
        endcase
    end

    // -------------------------------------------------------------------------
    // 5. Screen Refresh FSM (Non-tearing latch per full frame)
    // -------------------------------------------------------------------------
    localparam [2:0]
        S_PWR_WAIT  = 3'd0,
        S_INIT_SEND = 3'd1,
        S_INIT_WAIT = 3'd2,
        S_PAGE_SET  = 3'd3,
        S_PAGE_WAIT = 3'd4,
        S_DATA_SEND = 3'd5,
        S_DATA_WAIT = 3'd6;

    reg [2:0]  state;
    reg [21:0] pwr_cnt;
    reg [4:0]  init_idx;
    reg [1:0]  page_step;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            lat_has_result <= 1'b0;
            lat_class      <= 2'd0;
        end else if (state == S_PAGE_SET && cur_page == 3'd0 && page_step == 2'd0) begin
            lat_has_result <= has_result;
            lat_class      <= class_code;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state      <= S_PWR_WAIT;
            pwr_cnt    <= 22'd0;
            init_idx   <= 5'd0;
            cur_page   <= 3'd0;
            page_step  <= 2'd0;
            col_cnt    <= 7'd0;
            oled_ready <= 1'b0;
            i2c_req    <= 1'b0;
            i2c_mode   <= 1'b0;
            i2c_data   <= 8'd0;
        end else begin
            i2c_req <= 1'b0;

            case (state)
                S_PWR_WAIT: begin
                    if (pwr_cnt >= PWR_WAIT_CYCLES)
                        state <= S_INIT_SEND;
                    else
                        pwr_cnt <= pwr_cnt + 22'd1;
                end

                S_INIT_SEND: begin
                    i2c_req  <= 1'b1;
                    i2c_mode <= 1'b0;
                    i2c_data <= init_cmd(init_idx);
                    state    <= S_INIT_WAIT;
                end

                S_INIT_WAIT: begin
                    if (i2c_done) begin
                        if (init_idx == 5'd27) begin
                            cur_page   <= 3'd0;
                            page_step  <= 2'd0;
                            oled_ready <= 1'b1;
                            state      <= S_PAGE_SET;
                        end else begin
                            init_idx <= init_idx + 5'd1;
                            state    <= S_INIT_SEND;
                        end
                    end
                end

                S_PAGE_SET: begin
                    i2c_req  <= 1'b1;
                    i2c_mode <= 1'b0;
                    case (page_step)
                        2'd0:    i2c_data <= 8'hB0 | {5'd0, cur_page};
                        2'd1:    i2c_data <= 8'h00;
                        default: i2c_data <= 8'h10;
                    endcase
                    state <= S_PAGE_WAIT;
                end

                S_PAGE_WAIT: begin
                    if (i2c_done) begin
                        if (page_step == 2'd2) begin
                            col_cnt <= 7'd0;
                            state   <= S_DATA_SEND;
                        end else begin
                            page_step <= page_step + 2'd1;
                            state     <= S_PAGE_SET;
                        end
                    end
                end

                S_DATA_SEND: begin
                    i2c_req  <= 1'b1;
                    i2c_mode <= 1'b1;
                    i2c_data <= render_byte;
                    state    <= S_DATA_WAIT;
                end

                S_DATA_WAIT: begin
                    if (i2c_done) begin
                        if (col_cnt == 7'd127) begin
                            col_cnt   <= 7'd0;
                            page_step <= 2'd0;
                            cur_page  <= cur_page + 3'd1;
                            state     <= S_PAGE_SET;
                        end else begin
                            col_cnt <= col_cnt + 7'd1;
                            state   <= S_DATA_SEND;
                        end
                    end
                end

                default: state <= S_PWR_WAIT;
            endcase
        end
    end

endmodule
