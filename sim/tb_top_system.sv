`timescale 1ns / 1ps

module tb_top_system;

    reg        sys_clk_100m = 1'b0;
    reg        eth_tx_clk   = 1'b0;
    reg        ck_rst       = 1'b0;
    reg  [3:0] sw           = 4'b0100;

    wire       eth_rstn;
    wire       eth_tx_en;
    wire [3:0] eth_txd;
    wire [3:0] led;

    integer    fft_rx_cnt   = 0;
    integer    eth_pkt_cnt  = 0;
    integer    eth_byte_cnt = 0;
    integer    error_cnt    = 0;

    always #5  sys_clk_100m = ~sys_clk_100m;
    always #20 eth_tx_clk   = ~eth_tx_clk;

    top_fft_eth_rtl #(
        .PHY_RST_CYCLES   (10),
        .LINK_WAIT_CYCLES (20),
        .FFT_BURST_FRAMES (1),
        .IMG_BURST_FRAMES (1)
    ) dut (
        .sys_clk_100m (sys_clk_100m),
        .ck_rst       (ck_rst),
        .sw           (sw),
        .btn0         (1'b0),
        .led          (led),
        .eth_ref_clk  (),
        .eth_rstn     (eth_rstn),
        .eth_tx_clk   (eth_tx_clk),
        .eth_tx_en    (eth_tx_en),
        .eth_txd      (eth_txd)
    );

    always @(posedge dut.clk_100m) begin : mon_fft
        integer re_val, im_val;
        if (dut.fft_tvalid && dut.fft_tready) begin
            re_val = $signed(dut.fft_tdata[15:0]);
            im_val = $signed(dut.fft_tdata[31:16]);
            if (fft_rx_cnt == 4)
                $display("FFT Bin 128 (idx 4) : Re=%0d, Im=%0d", re_val, im_val);
            if (fft_rx_cnt == 7)
                $display("FFT Bin 896 (idx 7) : Re=%0d, Im=%0d", re_val, im_val);
            fft_rx_cnt = fft_rx_cnt + 1;
        end
    end

    always @(posedge eth_tx_clk) begin : mon_eth
        static reg     prev_en = 1'b0;
        static integer nib_cnt = 0;

        if (eth_tx_en) begin
            if (!prev_en) begin
                nib_cnt      = 1;
                eth_byte_cnt = 0;
            end else begin
                nib_cnt      = nib_cnt + 1;
                eth_byte_cnt = nib_cnt / 2;
            end
        end else if (prev_en) begin
            eth_pkt_cnt = eth_pkt_cnt + 1;
            $display("ETH Packet #%0d sent : %0d bytes", eth_pkt_cnt, eth_byte_cnt);
            if (eth_byte_cnt != 1098)
                error_cnt = error_cnt + 1;
        end
        prev_en = eth_tx_en;
    end

    initial begin
        $display("=== BAT DAU MO PHONG HE THONG PURE-RTL (NCO -> FFT -> ETHERNET) ===");
        #100;
        ck_rst = 1'b1;

        wait (led[2] === 1'b1);
        #200;

        $display("---------------------------------------------------------------");
        $display("FFT Samples  : %0d / 1024", fft_rx_cnt);
        $display("ETH Packets  : %0d / 4 (moi goi %0d byte)", eth_pkt_cnt, eth_byte_cnt);
        $display("LED[2] DONE  : %0b | Errors : %0d", led[2], error_cnt);
        $display("---------------------------------------------------------------");

        if (fft_rx_cnt == 1024 && eth_pkt_cnt == 4 && eth_byte_cnt == 1098 && error_cnt == 0)
            $display("PASS: MO PHONG HE THONG FFT + ETHERNET THANH CONG!");
        else begin
            $display("FAIL: CO LOI TRONG MO PHONG!");
            $fatal(1, "SYSTEM SIMULATION FAILED");
        end
        $finish;
    end

    initial begin
        #5_000_000;
        $fatal(1, "TIMEOUT: Simulation exceeded 5 ms");
    end

endmodule
