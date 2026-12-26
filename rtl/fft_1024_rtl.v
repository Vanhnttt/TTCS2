`timescale 1ns / 1ps

module fft_1024_rtl #(
    parameter integer BIT_REVERSED_OUT = 1,
    parameter         TWIDDLE_FILE     = "fft_twiddle_rom.mem"
) (
    input  wire        aclk,
    input  wire        aresetn,

    input  wire [31:0] s_axis_tdata,
    input  wire        s_axis_tvalid,
    output wire        s_axis_tready,
    input  wire        s_axis_tlast,

    output reg  [31:0] m_axis_tdata,
    output reg         m_axis_tvalid,
    input  wire        m_axis_tready,
    output reg         m_axis_tlast,

    output wire        busy
);
    function [9:0] bitrev10(input [9:0] x);
        begin
            bitrev10 = {x[0], x[1], x[2], x[3], x[4],
                        x[5], x[6], x[7], x[8], x[9]};
        end
    endfunction

    localparam [3:0] S_LOAD      = 4'd0,
                     S_CALC_RD_A = 4'd1,
                     S_CALC_RD_B = 4'd2,
                     S_CALC_MUL  = 4'd3,
                     S_CALC_ADD  = 4'd4,
                     S_CALC_WR_A = 4'd5,
                     S_CALC_WR_B = 4'd6,
                     S_OUT_RD    = 4'd7,
                     S_OUT_TX    = 4'd8;

    reg [3:0] state;
    reg [9:0] load_cnt;
    reg [3:0] stage;
    reg [8:0] bfly_cnt;
    reg [9:0] out_cnt;

    assign s_axis_tready = (state == S_LOAD) && aresetn;
    assign busy          = (state != S_LOAD);

    wire [9:0] half_len = 10'd1 << stage;
    wire [9:0] j_mask   = half_len - 10'd1;
    wire [9:0] j_idx    = {1'b0, bfly_cnt} & j_mask;
    wire [9:0] g_idx    = {1'b0, bfly_cnt} >> stage;
    wire [9:0] bfly_a   = (g_idx << (stage + 4'd1)) | j_idx;
    wire [9:0] bfly_b   = bfly_a | half_len;
    wire [8:0] bfly_tw  = j_idx[8:0] << (4'd9 - stage);

    wire [9:0] out_addr = (BIT_REVERSED_OUT != 0) ? bitrev10(out_cnt) : out_cnt;

    (* ram_style = "block" *) reg [31:0] data_mem [0:1023];

    reg        ram_we;
    reg [9:0]  ram_waddr, ram_raddr;
    reg [31:0] ram_wdata, ram_rdata;

    always @(posedge aclk) begin
        if (ram_we)
            data_mem[ram_waddr] <= ram_wdata;
        ram_rdata <= data_mem[ram_raddr];
    end

    (* rom_style = "block" *) reg [31:0] tw_rom [0:511];
    initial begin
        $readmemh(TWIDDLE_FILE, tw_rom);
    end

    reg [8:0]  tw_addr;
    reg [31:0] tw_dout;
    always @(posedge aclk) begin
        tw_dout <= tw_rom[tw_addr];
    end

    reg signed [15:0] ar_reg, ai_reg, wr_reg, wi_reg;
    reg signed [31:0] p_br_wr, p_bi_wi, p_br_wi, p_bi_wr;
    reg signed [15:0] res_ar, res_ai, res_br, res_bi;
    reg        [9:0]  wb_addr_a, wb_addr_b;

    wire signed [15:0] in_re_s = $signed(s_axis_tdata[15:0])  >>> 1;
    wire signed [15:0] in_im_s = $signed(s_axis_tdata[31:16]) >>> 1;

    always @(*) begin
        ram_we    = 1'b0;
        ram_waddr = 10'd0;
        ram_wdata = 32'd0;
        ram_raddr = 10'd0;
        tw_addr   = 9'd0;

        case (state)
            S_LOAD: begin
                if (s_axis_tvalid && aresetn) begin
                    ram_we    = 1'b1;
                    ram_waddr = bitrev10(load_cnt);
                    ram_wdata = {in_im_s, in_re_s};
                end
            end
            S_CALC_RD_A: begin
                ram_raddr = bfly_a;
                tw_addr   = bfly_tw;
            end
            S_CALC_RD_B: begin
                ram_raddr = wb_addr_b;
            end
            S_CALC_WR_A: begin
                ram_we    = 1'b1;
                ram_waddr = wb_addr_a;
                ram_wdata = {res_ai, res_ar};
            end
            S_CALC_WR_B: begin
                ram_we    = 1'b1;
                ram_waddr = wb_addr_b;
                ram_wdata = {res_bi, res_br};
            end
            S_OUT_RD: begin
                ram_raddr = out_addr;
            end
            default: ;
        endcase
    end

    wire signed [32:0] prod_re_full = $signed(p_br_wr) - $signed(p_bi_wi) + 33'sd8192;
    wire signed [32:0] prod_im_full = $signed(p_br_wi) + $signed(p_bi_wr) + 33'sd8192;
    wire signed [16:0] prod_re      = prod_re_full[30:14];
    wire signed [16:0] prod_im      = prod_im_full[30:14];

    wire signed [17:0] sum_re  = $signed(ar_reg) + $signed(prod_re);
    wire signed [17:0] sum_im  = $signed(ai_reg) + $signed(prod_im);
    wire signed [17:0] diff_re = $signed(ar_reg) - $signed(prod_re);
    wire signed [17:0] diff_im = $signed(ai_reg) - $signed(prod_im);

    always @(posedge aclk) begin
        if (!aresetn) begin
            state         <= S_LOAD;
            load_cnt      <= 10'd0;
            stage         <= 4'd0;
            bfly_cnt      <= 9'd0;
            out_cnt       <= 10'd0;
            m_axis_tvalid <= 1'b0;
            m_axis_tlast  <= 1'b0;
            m_axis_tdata  <= 32'd0;
            ar_reg        <= 16'sd0;
            ai_reg        <= 16'sd0;
            wr_reg        <= 16'sd0;
            wi_reg        <= 16'sd0;
            p_br_wr       <= 32'sd0;
            p_bi_wi       <= 32'sd0;
            p_br_wi       <= 32'sd0;
            p_bi_wr       <= 32'sd0;
            res_ar        <= 16'sd0;
            res_ai        <= 16'sd0;
            res_br        <= 16'sd0;
            res_bi        <= 16'sd0;
            wb_addr_a     <= 10'd0;
            wb_addr_b     <= 10'd0;
        end else begin
            case (state)
                S_LOAD: begin
                    m_axis_tvalid <= 1'b0;
                    m_axis_tlast  <= 1'b0;
                    if (s_axis_tvalid) begin
                        if (load_cnt == 10'd1023 || s_axis_tlast) begin
                            load_cnt <= 10'd0;
                            stage    <= 4'd0;
                            bfly_cnt <= 9'd0;
                            state    <= S_CALC_RD_A;
                        end else begin
                            load_cnt <= load_cnt + 10'd1;
                        end
                    end
                end

                S_CALC_RD_A: begin
                    wb_addr_a <= bfly_a;
                    wb_addr_b <= bfly_b;
                    state     <= S_CALC_RD_B;
                end

                S_CALC_RD_B: begin
                    ar_reg <= $signed(ram_rdata[15:0]);
                    ai_reg <= $signed(ram_rdata[31:16]);
                    wr_reg <= $signed(tw_dout[15:0]);
                    wi_reg <= $signed(tw_dout[31:16]);
                    state  <= S_CALC_MUL;
                end

                S_CALC_MUL: begin
                    p_br_wr <= $signed(ram_rdata[15:0])  * wr_reg;
                    p_bi_wi <= $signed(ram_rdata[31:16]) * wi_reg;
                    p_br_wi <= $signed(ram_rdata[15:0])  * wi_reg;
                    p_bi_wr <= $signed(ram_rdata[31:16]) * wr_reg;
                    state   <= S_CALC_ADD;
                end

                S_CALC_ADD: begin
                    res_ar <= sum_re[16:1];
                    res_ai <= sum_im[16:1];
                    res_br <= diff_re[16:1];
                    res_bi <= diff_im[16:1];
                    state  <= S_CALC_WR_A;
                end

                S_CALC_WR_A: begin
                    state <= S_CALC_WR_B;
                end

                S_CALC_WR_B: begin
                    if (bfly_cnt == 9'd511) begin
                        bfly_cnt <= 9'd0;
                        if (stage == 4'd9) begin
                            out_cnt <= 10'd0;
                            state   <= S_OUT_RD;
                        end else begin
                            stage <= stage + 4'd1;
                            state <= S_CALC_RD_A;
                        end
                    end else begin
                        bfly_cnt <= bfly_cnt + 9'd1;
                        state    <= S_CALC_RD_A;
                    end
                end

                S_OUT_RD: begin
                    state <= S_OUT_TX;
                end

                S_OUT_TX: begin
                    if (!m_axis_tvalid) begin
                        m_axis_tdata  <= ram_rdata;
                        m_axis_tvalid <= 1'b1;
                        m_axis_tlast  <= (out_cnt == 10'd1023);
                    end else if (m_axis_tready) begin
                        m_axis_tvalid <= 1'b0;
                        m_axis_tlast  <= 1'b0;
                        if (out_cnt == 10'd1023) begin
                            out_cnt  <= 10'd0;
                            load_cnt <= 10'd0;
                            state    <= S_LOAD;
                        end else begin
                            out_cnt <= out_cnt + 10'd1;
                            state   <= S_OUT_RD;
                        end
                    end
                end

                default: state <= S_LOAD;
            endcase
        end
    end
endmodule
