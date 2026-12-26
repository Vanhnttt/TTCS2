`timescale 1ns / 1ps

module clk_rst_gen #(
    parameter integer PHY_RST_CYCLES  = 1_000_000,
    parameter integer LINK_WAIT_CYCLES = 250_000_000
) (
    input  wire sys_clk_in,
    input  wire ext_rstn,
    output wire clk_100m,
    output wire eth_ref_clk,
    output wire sys_rstn,
    output reg  phy_rstn,
    output reg  phy_link_ready
);
    wire clk_fb_unbuf, clk_fb;
    wire clk_100m_unbuf, clk_25m_unbuf;
    wire mmcm_locked;

    MMCME2_BASE #(
        .BANDWIDTH          ("OPTIMIZED"),
        .CLKFBOUT_MULT_F    (10.0),
        .CLKIN1_PERIOD      (10.0),
        .CLKOUT0_DIVIDE_F   (10.0),
        .CLKOUT1_DIVIDE     (40),
        .DIVCLK_DIVIDE      (1),
        .STARTUP_WAIT       ("FALSE")
    ) u_mmcm (
        .CLKIN1   (sys_clk_in),
        .CLKFBIN  (clk_fb),
        .CLKFBOUT (clk_fb_unbuf),
        .CLKOUT0  (clk_100m_unbuf),
        .CLKOUT1  (clk_25m_unbuf),
        .LOCKED   (mmcm_locked),
        .PWRDWN   (1'b0),
        .RST      (~ext_rstn)
    );

    BUFG u_bufg_fb  (.I(clk_fb_unbuf),   .O(clk_fb));
    BUFG u_bufg_100 (.I(clk_100m_unbuf), .O(clk_100m));
    BUFG u_bufg_25  (.I(clk_25m_unbuf),  .O(eth_ref_clk));

    reg [2:0] rst_sync = 3'b000;
    always @(posedge clk_100m or negedge mmcm_locked) begin
        if (!mmcm_locked)
            rst_sync <= 3'b000;
        else
            rst_sync <= {rst_sync[1:0], ext_rstn};
    end
    assign sys_rstn = rst_sync[2];

    reg [27:0] phy_cnt = 28'd0;
    always @(posedge clk_100m) begin
        if (!sys_rstn) begin
            phy_cnt        <= 28'd0;
            phy_rstn       <= 1'b0;
            phy_link_ready <= 1'b0;
        end else begin
            if (phy_cnt < PHY_RST_CYCLES) begin
                phy_cnt        <= phy_cnt + 28'd1;
                phy_rstn       <= 1'b0;
                phy_link_ready <= 1'b0;
            end else if (phy_cnt < (PHY_RST_CYCLES + LINK_WAIT_CYCLES)) begin
                phy_cnt        <= phy_cnt + 28'd1;
                phy_rstn       <= 1'b1;
                phy_link_ready <= 1'b0;
            end else begin
                phy_rstn       <= 1'b1;
                phy_link_ready <= 1'b1;
            end
        end
    end
endmodule
