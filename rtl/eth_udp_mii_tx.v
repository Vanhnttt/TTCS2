`timescale 1ns / 1ps

module eth_udp_mii_tx #(
    parameter [47:0] SRC_MAC  = 48'h00_0A_35_00_01_02,
    parameter [47:0] DST_MAC  = 48'hAC_91_A1_58_11_99,
    parameter [31:0] SRC_IP   = 32'hC0_A8_01_0A,
    parameter [31:0] DST_IP   = 32'hC0_A8_01_64,
    parameter [15:0] SRC_PORT = 16'd8080,
    parameter [15:0] DST_PORT = 16'd8080,
    parameter integer IFG_MIN_CYCLES  = 28,
    parameter integer IFG_GUI_CYCLES  = 10000
) (
    input  wire        tx_clk,
    input  wire        tx_rstn,
    input  wire        turbo_mode,

    input  wire        start_pkt,
    output wire        busy,
    output reg         pkt_done_pulse,

    input  wire [31:0] app_magic,
    input  wire [31:0] app_frame_id,
    input  wire [15:0] app_chunk_idx,
    input  wire [15:0] app_chunk_cnt,
    input  wire [31:0] app_total_bytes,
    input  wire [31:0] app_offset,

    output reg  [7:0]  pld_rd_addr,
    input  wire [31:0] pld_rd_data,

    output reg         eth_tx_en,
    output reg  [3:0]  eth_txd
);
    localparam [15:0] IP_TOTAL_LEN = 16'd1072;
    localparam [15:0] UDP_LEN      = 16'd1052;

    localparam [2:0] S_IDLE     = 3'd0,
                     S_PREAMBLE = 3'd1,
                     S_HEADER   = 3'd2,
                     S_PAYLOAD  = 3'd3,
                     S_FCS      = 3'd4,
                     S_IFG      = 3'd5;

    reg [2:0]  state;
    reg [10:0] byte_cnt;
    reg        nib_hi;
    reg [15:0] ip_id;
    reg [15:0] ip_csum;
    reg [31:0] fcs_latch;
    reg [2:0]  fcs_nib_idx;
    reg [15:0] ifg_cnt;
    reg [31:0] pld_word_reg;

    assign busy = (state != S_IDLE);

    function [15:0] calc_ip_csum(input [15:0] id);
        reg [19:0] s0;
        reg [16:0] s1;
        reg [16:0] s2;
        begin
            s0 = 20'h04500 + IP_TOTAL_LEN + id + 20'h04000 + 20'h04011 +
                 SRC_IP[31:16] + SRC_IP[15:0] + DST_IP[31:16] + DST_IP[15:0];
            s1 = {1'b0, s0[15:0]} + {13'd0, s0[19:16]};
            s2 = {1'b0, s1[15:0]} + {16'd0, s1[16]};
            calc_ip_csum = ~s2[15:0];
        end
    endfunction

    reg [7:0] hdr_byte;
    always @(*) begin
        case (byte_cnt[5:0])

            6'd0:  hdr_byte = DST_MAC[47:40];
            6'd1:  hdr_byte = DST_MAC[39:32];
            6'd2:  hdr_byte = DST_MAC[31:24];
            6'd3:  hdr_byte = DST_MAC[23:16];
            6'd4:  hdr_byte = DST_MAC[15:8];
            6'd5:  hdr_byte = DST_MAC[7:0];
            6'd6:  hdr_byte = SRC_MAC[47:40];
            6'd7:  hdr_byte = SRC_MAC[39:32];
            6'd8:  hdr_byte = SRC_MAC[31:24];
            6'd9:  hdr_byte = SRC_MAC[23:16];
            6'd10: hdr_byte = SRC_MAC[15:8];
            6'd11: hdr_byte = SRC_MAC[7:0];
            6'd12: hdr_byte = 8'h08;
            6'd13: hdr_byte = 8'h00;

            6'd14: hdr_byte = 8'h45;
            6'd15: hdr_byte = 8'h00;
            6'd16: hdr_byte = IP_TOTAL_LEN[15:8];
            6'd17: hdr_byte = IP_TOTAL_LEN[7:0];
            6'd18: hdr_byte = ip_id[15:8];
            6'd19: hdr_byte = ip_id[7:0];
            6'd20: hdr_byte = 8'h40;
            6'd21: hdr_byte = 8'h00;
            6'd22: hdr_byte = 8'h40;
            6'd23: hdr_byte = 8'h11;
            6'd24: hdr_byte = ip_csum[15:8];
            6'd25: hdr_byte = ip_csum[7:0];
            6'd26: hdr_byte = SRC_IP[31:24];
            6'd27: hdr_byte = SRC_IP[23:16];
            6'd28: hdr_byte = SRC_IP[15:8];
            6'd29: hdr_byte = SRC_IP[7:0];
            6'd30: hdr_byte = DST_IP[31:24];
            6'd31: hdr_byte = DST_IP[23:16];
            6'd32: hdr_byte = DST_IP[15:8];
            6'd33: hdr_byte = DST_IP[7:0];

            6'd34: hdr_byte = SRC_PORT[15:8];
            6'd35: hdr_byte = SRC_PORT[7:0];
            6'd36: hdr_byte = DST_PORT[15:8];
            6'd37: hdr_byte = DST_PORT[7:0];
            6'd38: hdr_byte = UDP_LEN[15:8];
            6'd39: hdr_byte = UDP_LEN[7:0];
            6'd40: hdr_byte = 8'h00;
            6'd41: hdr_byte = 8'h00;

            6'd42: hdr_byte = app_magic[7:0];
            6'd43: hdr_byte = app_magic[15:8];
            6'd44: hdr_byte = app_magic[23:16];
            6'd45: hdr_byte = app_magic[31:24];
            6'd46: hdr_byte = app_frame_id[7:0];
            6'd47: hdr_byte = app_frame_id[15:8];
            6'd48: hdr_byte = app_frame_id[23:16];
            6'd49: hdr_byte = app_frame_id[31:24];
            6'd50: hdr_byte = app_chunk_idx[7:0];
            6'd51: hdr_byte = app_chunk_idx[15:8];
            6'd52: hdr_byte = app_chunk_cnt[7:0];
            6'd53: hdr_byte = app_chunk_cnt[15:8];
            6'd54: hdr_byte = app_total_bytes[7:0];
            6'd55: hdr_byte = app_total_bytes[15:8];
            6'd56: hdr_byte = app_total_bytes[23:16];
            6'd57: hdr_byte = app_total_bytes[31:24];
            6'd58: hdr_byte = app_offset[7:0];
            6'd59: hdr_byte = app_offset[15:8];
            6'd60: hdr_byte = app_offset[23:16];
            6'd61: hdr_byte = app_offset[31:24];
            default: hdr_byte = 8'h00;
        endcase
    end

    reg [7:0] pld_byte;
    always @(*) begin
        case (byte_cnt[1:0])
            2'd0: pld_byte = pld_word_reg[7:0];
            2'd1: pld_byte = pld_word_reg[15:8];
            2'd2: pld_byte = pld_word_reg[23:16];
            2'd3: pld_byte = pld_word_reg[31:24];
        endcase
    end

    wire [7:0] cur_byte = (state == S_HEADER) ? hdr_byte : pld_byte;
    wire [3:0] cur_nib  = nib_hi ? cur_byte[7:4] : cur_byte[3:0];

    wire        crc_init = (state == S_PREAMBLE);
    wire        crc_en   = (state == S_HEADER) || (state == S_PAYLOAD);
    wire [31:0] crc_fcs;

    eth_crc32 u_crc32 (
        .clk     (tx_clk),
        .init    (crc_init),
        .en      (crc_en),
        .nibble  (cur_nib),
        .fcs_out (crc_fcs)
    );

    wire [15:0] ifg_target = turbo_mode ? IFG_MIN_CYCLES[15:0] : IFG_GUI_CYCLES[15:0];

    always @(posedge tx_clk) begin
        if (!tx_rstn) begin
            state          <= S_IDLE;
            byte_cnt       <= 11'd0;
            nib_hi         <= 1'b0;
            ip_id          <= 16'd1;
            ip_csum        <= 16'd0;
            fcs_latch      <= 32'd0;
            fcs_nib_idx    <= 3'd0;
            ifg_cnt        <= 16'd0;
            pld_rd_addr    <= 8'd0;
            pld_word_reg   <= 32'd0;
            eth_tx_en      <= 1'b0;
            eth_txd        <= 4'h0;
            pkt_done_pulse <= 1'b0;
        end else begin
            pkt_done_pulse <= 1'b0;

            case (state)
                S_IDLE: begin
                    eth_tx_en <= 1'b0;
                    eth_txd   <= 4'h0;
                    if (start_pkt) begin
                        ip_csum     <= calc_ip_csum(ip_id);
                        byte_cnt    <= 11'd0;
                        nib_hi      <= 1'b0;
                        pld_rd_addr <= 8'd0;
                        state       <= S_PREAMBLE;
                    end
                end

                S_PREAMBLE: begin
                    eth_tx_en <= 1'b1;
                    if (byte_cnt < 11'd7)
                        eth_txd <= 4'h5;
                    else
                        eth_txd <= nib_hi ? 4'hD : 4'h5;

                    if (!nib_hi) begin
                        nib_hi <= 1'b1;
                    end else begin
                        nib_hi <= 1'b0;
                        if (byte_cnt == 11'd7) begin
                            byte_cnt <= 11'd0;
                            state    <= S_HEADER;
                        end else begin
                            byte_cnt <= byte_cnt + 11'd1;
                        end
                    end
                end

                S_HEADER: begin
                    eth_tx_en <= 1'b1;
                    eth_txd   <= cur_nib;

                    if (byte_cnt == 11'd60 && nib_hi)
                        pld_rd_addr <= 8'd0;

                    if (!nib_hi) begin
                        nib_hi <= 1'b1;
                    end else begin
                        nib_hi <= 1'b0;
                        if (byte_cnt == 11'd61) begin
                            pld_word_reg <= pld_rd_data;
                            pld_rd_addr  <= 8'd1;
                            byte_cnt     <= 11'd0;
                            state        <= S_PAYLOAD;
                        end else begin
                            byte_cnt <= byte_cnt + 11'd1;
                        end
                    end
                end

                S_PAYLOAD: begin
                    eth_tx_en <= 1'b1;
                    eth_txd   <= cur_nib;

                    if (!nib_hi) begin
                        nib_hi <= 1'b1;
                    end else begin
                        nib_hi <= 1'b0;
                        if (byte_cnt == 11'd1023) begin

                            fcs_nib_idx <= 3'd0;
                            state       <= S_FCS;
                        end else begin
                            if (byte_cnt[1:0] == 2'd3) begin
                                pld_word_reg <= pld_rd_data;
                                pld_rd_addr  <= pld_rd_addr + 8'd1;
                            end
                            byte_cnt <= byte_cnt + 11'd1;
                        end
                    end
                end

                S_FCS: begin
                    eth_tx_en <= 1'b1;
                    if (fcs_nib_idx == 3'd0) begin
                        eth_txd   <= crc_fcs[3:0];
                        fcs_latch <= crc_fcs;
                    end else begin
                        case (fcs_nib_idx)
                            3'd1: eth_txd <= fcs_latch[7:4];
                            3'd2: eth_txd <= fcs_latch[11:8];
                            3'd3: eth_txd <= fcs_latch[15:12];
                            3'd4: eth_txd <= fcs_latch[19:16];
                            3'd5: eth_txd <= fcs_latch[23:20];
                            3'd6: eth_txd <= fcs_latch[27:24];
                            3'd7: eth_txd <= fcs_latch[31:28];
                            default: eth_txd <= 4'h0;
                        endcase
                    end

                    if (fcs_nib_idx == 3'd7) begin
                        ip_id   <= ip_id + 16'd1;
                        ifg_cnt <= 16'd0;
                        state   <= S_IFG;
                    end else begin
                        fcs_nib_idx <= fcs_nib_idx + 3'd1;
                    end
                end

                S_IFG: begin
                    eth_tx_en <= 1'b0;
                    eth_txd   <= 4'h0;
                    if (ifg_cnt >= ifg_target) begin
                        pkt_done_pulse <= 1'b1;
                        state          <= S_IDLE;
                    end else begin
                        ifg_cnt <= ifg_cnt + 16'd1;
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end
endmodule
