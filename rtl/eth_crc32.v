`timescale 1ns / 1ps

module eth_crc32 (
    input  wire        clk,
    input  wire        init,
    input  wire        en,
    input  wire [3:0]  nibble,
    output wire [31:0] fcs_out
);
    reg [31:0] crc_reg;

    function [31:0] next_crc4(input [31:0] c, input [3:0] d);
        integer i;
        reg [31:0] tmp;
        begin
            tmp = c;
            for (i = 0; i < 4; i = i + 1) begin
                if (tmp[0] ^ d[i])
                    tmp = (tmp >> 1) ^ 32'hEDB88320;
                else
                    tmp = (tmp >> 1);
            end
            next_crc4 = tmp;
        end
    endfunction

    always @(posedge clk) begin
        if (init)
            crc_reg <= 32'hFFFF_FFFF;
        else if (en)
            crc_reg <= next_crc4(crc_reg, nibble);
    end

    assign fcs_out = ~crc_reg;
endmodule
