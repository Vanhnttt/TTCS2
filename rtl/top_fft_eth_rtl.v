`timescale 1ns / 1ps

module top_fft_eth_rtl #(
    parameter [47:0] SRC_MAC          = 48'h00_0A_35_00_01_02,
    parameter [47:0] DST_MAC          = 48'hAC_91_A1_58_11_99,
    parameter [31:0] SRC_IP           = 32'hC0_A8_01_0A,
    parameter [31:0] DST_IP           = 32'hC0_A8_01_64,
    parameter [15:0] UDP_PORT         = 16'd8080,
    parameter integer PHY_RST_CYCLES  = 1_000_000,
    parameter integer LINK_WAIT_CYCLES= 250_000_000,
    parameter integer FFT_BURST_FRAMES= 2000,
    parameter integer IMG_BURST_FRAMES= 5
) (
    input  wire       sys_clk_100m,
    input  wire       ck_rst,
    input  wire [3:0] sw,
    input  wire       btn0,
    output wire [3:0] led,

    output wire       eth_ref_clk,
    output wire       eth_rstn,
    input  wire       eth_tx_clk,
    output wire       eth_tx_en,
    output wire [3:0] eth_txd
);

    wire clk_100m, sys_rstn, phy_link_ready;

    clk_rst_gen #(
        .PHY_RST_CYCLES   (PHY_RST_CYCLES),
        .LINK_WAIT_CYCLES (LINK_WAIT_CYCLES)
    ) u_clk_rst (
        .sys_clk_in     (sys_clk_100m),
        .ext_rstn       (ck_rst),
        .clk_100m       (clk_100m),
        .eth_ref_clk    (eth_ref_clk),
        .sys_rstn       (sys_rstn),
        .phy_rstn       (eth_rstn),
        .phy_link_ready (phy_link_ready)
    );

    (* ASYNC_REG = "TRUE" *) reg [2:0] tx_rst_sync = 3'b000;
    always @(posedge eth_tx_clk or negedge sys_rstn) begin
        if (!sys_rstn)
            tx_rst_sync <= 3'b000;
        else
            tx_rst_sync <= {tx_rst_sync[1:0], 1'b1};
    end
    wire tx_rstn = tx_rst_sync[2];

    (* ASYNC_REG = "TRUE" *) reg [3:0] sw_s1, sw_s2;
    (* ASYNC_REG = "TRUE" *) reg [2:0] btn_s;
    always @(posedge clk_100m) begin
        sw_s1 <= sw;
        sw_s2 <= sw_s1;
        btn_s <= {btn_s[1:0], btn0};
    end
    wire btn0_rise = btn_s[1] && !btn_s[2];

    (* ASYNC_REG = "TRUE" *) reg [1:0] turbo_sync;
    always @(posedge eth_tx_clk) begin
        turbo_sync <= {turbo_sync[0], sw_s2[2]};
    end

    localparam [2:0] C_WAIT_LINK  = 3'd0,
                     C_FILL_FFT   = 3'd1,
                     C_FILL_IMG_R = 3'd2,
                     C_FILL_IMG_W = 3'd3,
                     C_SEND_WAIT  = 3'd4,
                     C_DONE       = 3'd5;
    reg [2:0] cstate;

    wire        fft_rstn = sys_rstn && (cstate != C_WAIT_LINK);
    wire [31:0] nco_tdata;
    wire        nco_tvalid, nco_tready, nco_tlast;

    nco_sine_gen #(
        .PHASE_STEP (4'd2)
    ) u_nco (
        .aclk          (clk_100m),
        .aresetn       (fft_rstn),
        .m_axis_tdata  (nco_tdata),
        .m_axis_tvalid (nco_tvalid),
        .m_axis_tready (nco_tready),
        .m_axis_tlast  (nco_tlast)
    );

    wire [31:0] fft_tdata;
    wire        fft_tvalid, fft_tlast;
    wire        fft_tready;

    fft_1024_rtl #(
        .BIT_REVERSED_OUT (1),
        .TWIDDLE_FILE     ("fft_twiddle_rom.mem")
    ) u_fft (
        .aclk          (clk_100m),
        .aresetn       (fft_rstn),
        .s_axis_tdata  (nco_tdata),
        .s_axis_tvalid (nco_tvalid),
        .s_axis_tready (nco_tready),
        .s_axis_tlast  (nco_tlast),
        .m_axis_tdata  (fft_tdata),
        .m_axis_tvalid (fft_tvalid),
        .m_axis_tready (fft_tready),
        .m_axis_tlast  (fft_tlast),
        .busy          ()
    );

    reg         img_mode_rgb;
    reg  [31:0] cur_frame_id;
    reg  [13:0] img_word_addr;
    wire [31:0] img_word_dout;

    img_stream_gen #(
        .LOGO_FILE ("img_logo_kma.mem")
    ) u_img (
        .aclk      (clk_100m),
        .mode_rgb  (img_mode_rgb),
        .frame_id  (cur_frame_id),
        .word_addr (img_word_addr),
        .word_dout (img_word_dout)
    );

    (* ram_style = "block" *) reg [31:0] chunk_buf [0:255];

    reg        buf_we;
    reg [7:0]  buf_wr_addr;
    reg [31:0] buf_wr_data;

    always @(posedge clk_100m) begin
        if (buf_we)
            chunk_buf[buf_wr_addr] <= buf_wr_data;
    end

    wire [7:0]  pld_rd_addr;
    reg  [31:0] pld_rd_data;

    always @(posedge eth_tx_clk) begin
        pld_rd_data <= chunk_buf[pld_rd_addr];
    end

    reg  tx_req_tog = 1'b0;
    (* ASYNC_REG = "TRUE" *) reg [2:0] tx_req_sync = 3'b000;
    reg  tx_ack_tog = 1'b0;
    (* ASYNC_REG = "TRUE" *) reg [2:0] tx_ack_sync = 3'b000;

    always @(posedge eth_tx_clk) begin
        if (!tx_rstn)
            tx_req_sync <= 3'b000;
        else
            tx_req_sync <= {tx_req_sync[1:0], tx_req_tog};
    end
    wire tx_start_25m = tx_req_sync[2] ^ tx_req_sync[1];

    wire tx_busy_25m, tx_done_25m;
    always @(posedge eth_tx_clk) begin
        if (!tx_rstn)
            tx_ack_tog <= 1'b0;
        else if (tx_done_25m)
            tx_ack_tog <= ~tx_ack_tog;
    end

    always @(posedge clk_100m) begin
        if (!sys_rstn)
            tx_ack_sync <= 3'b000;
        else
            tx_ack_sync <= {tx_ack_sync[1:0], tx_ack_tog};
    end
    wire tx_ack_pulse_100m = tx_ack_sync[2] ^ tx_ack_sync[1];

    reg [31:0] hdr_magic;
    reg [31:0] hdr_frame_id;
    reg [15:0] hdr_chunk_idx;
    reg [15:0] hdr_chunk_cnt;
    reg [31:0] hdr_total_bytes;
    reg [31:0] hdr_offset;

    eth_udp_mii_tx #(
        .SRC_MAC  (SRC_MAC),
        .DST_MAC  (DST_MAC),
        .SRC_IP   (SRC_IP),
        .DST_IP   (DST_IP),
        .SRC_PORT (UDP_PORT),
        .DST_PORT (UDP_PORT)
    ) u_eth_tx (
        .tx_clk          (eth_tx_clk),
        .tx_rstn         (tx_rstn),
        .turbo_mode      (turbo_sync[1]),
        .start_pkt       (tx_start_25m),
        .busy            (tx_busy_25m),
        .pkt_done_pulse  (tx_done_25m),
        .app_magic       (hdr_magic),
        .app_frame_id    (hdr_frame_id),
        .app_chunk_idx   (hdr_chunk_idx),
        .app_chunk_cnt   (hdr_chunk_cnt),
        .app_total_bytes (hdr_total_bytes),
        .app_offset      (hdr_offset),
        .pld_rd_addr     (pld_rd_addr),
        .pld_rd_data     (pld_rd_data),
        .eth_tx_en       (eth_tx_en),
        .eth_txd         (eth_txd)
    );

    localparam [31:0] MAGIC_FFT1 = 32'h31544646;
    localparam [31:0] MAGIC_IMG1 = 32'h31474D49;
    localparam [31:0] MAGIC_IMG2 = 32'h32474D49;

    reg [1:0]  active_mode;
    reg [7:0]  fill_cnt;
    reg [15:0] cur_chunk_idx;
    reg [15:0] cur_chunk_cnt;
    reg [31:0] cur_total_bytes;
    reg [31:0] target_frames;
    reg [23:0] blink_cnt;

    assign fft_tready = (cstate == C_FILL_FFT) || (active_mode != 2'b00);

    always @(posedge clk_100m) begin
        if (!sys_rstn) begin
            cstate          <= C_WAIT_LINK;
            active_mode     <= 2'b00;
            img_mode_rgb    <= 1'b0;
            cur_frame_id    <= 32'd1;
            fill_cnt        <= 8'd0;
            cur_chunk_idx   <= 16'd0;
            cur_chunk_cnt   <= 16'd4;
            cur_total_bytes <= 32'd4096;
            target_frames   <= FFT_BURST_FRAMES;
            img_word_addr   <= 14'd0;
            buf_we          <= 1'b0;
            buf_wr_addr     <= 8'd0;
            buf_wr_data     <= 32'd0;
            tx_req_tog      <= 1'b0;
            hdr_magic       <= MAGIC_FFT1;
            hdr_frame_id    <= 32'd1;
            hdr_chunk_idx   <= 16'd0;
            hdr_chunk_cnt   <= 16'd4;
            hdr_total_bytes <= 32'd4096;
            hdr_offset      <= 32'd0;
            blink_cnt       <= 24'd0;
        end else begin
            buf_we <= 1'b0;

            case (cstate)
                C_WAIT_LINK: begin
                    if (phy_link_ready) begin
                        active_mode  <= sw_s2[1:0];
                        img_mode_rgb <= sw_s2[1];
                        cur_frame_id <= 32'd1;
                        cur_chunk_idx<= 16'd0;
                        fill_cnt     <= 8'd0;
                        if (sw_s2[1:0] == 2'b00) begin
                            hdr_magic       <= MAGIC_FFT1;
                            cur_chunk_cnt   <= 16'd4;
                            cur_total_bytes <= 32'd4096;
                            target_frames   <= FFT_BURST_FRAMES;
                            cstate          <= C_FILL_FFT;
                        end else if (sw_s2[1:0] == 2'b01) begin
                            hdr_magic       <= MAGIC_IMG1;
                            cur_chunk_cnt   <= 16'd4;
                            cur_total_bytes <= 32'd4096;
                            target_frames   <= IMG_BURST_FRAMES;
                            img_word_addr   <= 14'd0;
                            cstate          <= C_FILL_IMG_R;
                        end else begin
                            hdr_magic       <= MAGIC_IMG2;
                            cur_chunk_cnt   <= 16'd48;
                            cur_total_bytes <= 32'd49152;
                            target_frames   <= IMG_BURST_FRAMES;
                            img_word_addr   <= 14'd0;
                            cstate          <= C_FILL_IMG_R;
                        end
                    end
                end

                C_FILL_FFT: begin
                    if (fft_tvalid) begin
                        buf_we      <= 1'b1;
                        buf_wr_addr <= fill_cnt;
                        buf_wr_data <= fft_tdata;
                        if (fill_cnt == 8'd255) begin
                            fill_cnt        <= 8'd0;
                            hdr_frame_id    <= cur_frame_id;
                            hdr_chunk_idx   <= cur_chunk_idx;
                            hdr_chunk_cnt   <= cur_chunk_cnt;
                            hdr_total_bytes <= cur_total_bytes;
                            hdr_offset      <= {cur_chunk_idx, 10'd0};
                            tx_req_tog      <= ~tx_req_tog;
                            cstate          <= C_SEND_WAIT;
                        end else begin
                            fill_cnt <= fill_cnt + 8'd1;
                        end
                    end
                end

                C_FILL_IMG_R: begin
                    cstate <= C_FILL_IMG_W;
                end

                C_FILL_IMG_W: begin
                    buf_we      <= 1'b1;
                    buf_wr_addr <= fill_cnt;
                    buf_wr_data <= img_word_dout;
                    if (fill_cnt == 8'd255) begin
                        fill_cnt        <= 8'd0;
                        hdr_frame_id    <= cur_frame_id;
                        hdr_chunk_idx   <= cur_chunk_idx;
                        hdr_chunk_cnt   <= cur_chunk_cnt;
                        hdr_total_bytes <= cur_total_bytes;
                        hdr_offset      <= {cur_chunk_idx, 10'd0};
                        tx_req_tog      <= ~tx_req_tog;
                        cstate          <= C_SEND_WAIT;
                    end else begin
                        fill_cnt      <= fill_cnt + 8'd1;
                        img_word_addr <= img_word_addr + 14'd1;
                        cstate        <= C_FILL_IMG_R;
                    end
                end

                C_SEND_WAIT: begin
                    blink_cnt <= blink_cnt + 24'd1;
                    if (tx_ack_pulse_100m) begin
                        if (cur_chunk_idx + 16'd1 == cur_chunk_cnt) begin
                            cur_chunk_idx <= 16'd0;
                            img_word_addr <= 14'd0;
                            if (!sw_s2[3] && (cur_frame_id >= target_frames)) begin
                                cstate <= C_DONE;
                            end else begin
                                cur_frame_id <= cur_frame_id + 32'd1;
                                cstate <= (active_mode == 2'b00) ? C_FILL_FFT : C_FILL_IMG_R;
                            end
                        end else begin
                            cur_chunk_idx <= cur_chunk_idx + 16'd1;
                            img_word_addr <= img_word_addr + 14'd1;
                            cstate <= (active_mode == 2'b00) ? C_FILL_FFT : C_FILL_IMG_R;
                        end
                    end
                end

                C_DONE: begin
                    if (btn0_rise) begin
                        cstate <= C_WAIT_LINK;
                    end
                end

                default: cstate <= C_WAIT_LINK;
            endcase
        end
    end

    assign led[0] = eth_rstn;
    assign led[1] = (cstate != C_DONE && cstate != C_WAIT_LINK) ? blink_cnt[21] : 1'b0;
    assign led[2] = (cstate == C_DONE);
    assign led[3] = (active_mode != 2'b00);
endmodule
