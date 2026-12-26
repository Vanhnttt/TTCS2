`timescale 1ns / 1ps

module img_stream_gen #(
    parameter LOGO_FILE = "img_logo_kma.mem"
) (
    input  wire        aclk,
    input  wire        mode_rgb,
    input  wire [31:0] frame_id,
    input  wire [13:0] word_addr,
    output reg  [31:0] word_dout
);

    (* rom_style = "block" *) reg [31:0] logo_rom [0:12287];
    initial begin
        $readmemh(LOGO_FILE, logo_rom);
    end

    reg [31:0] logo_q;
    always @(posedge aclk) begin
        logo_q <= logo_rom[word_addr];
    end

    function [7:0] gray_pixel(input [5:0] y, input [5:0] x, input [5:0] box_x);
        begin
            if (y < 6'd32 && x < 6'd32) begin
                gray_pixel = {x[4:0], 3'b000};
            end else if (y < 6'd32 && x >= 6'd32) begin
                gray_pixel = ((y[3] ^ x[3]) == 1'b0) ? 8'd220 : 8'd36;
            end else if (y >= 6'd32 && x < 6'd32) begin
                if (y >= 6'd40 && y < 6'd56 && x >= box_x && x < (box_x + 6'd8))
                    gray_pixel = 8'd255;
                else
                    gray_pixel = {y[4:0], 3'b000};
            end else begin
                gray_pixel = {1'b0, y[5:0], 1'b0} + {1'b0, x[5:0], 1'b0};
            end
        end
    endfunction

    wire [5:0] y_row  = word_addr[9:4];
    wire [5:0] x_base = {word_addr[3:0], 2'b00};
    wire [5:0] box_x  = ((frame_id[2:0] * 6'd5) & 6'h17);

    reg [31:0] gray_q;
    always @(posedge aclk) begin
        gray_q <= {
            gray_pixel(y_row, x_base + 6'd3, box_x),
            gray_pixel(y_row, x_base + 6'd2, box_x),
            gray_pixel(y_row, x_base + 6'd1, box_x),
            gray_pixel(y_row, x_base + 6'd0, box_x)
        };
    end

    always @(*) begin
        word_dout = mode_rgb ? logo_q : gray_q;
    end
endmodule
