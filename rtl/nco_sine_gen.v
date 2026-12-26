`timescale 1ns / 1ps

module nco_sine_gen #(
    parameter [3:0] PHASE_STEP = 4'd2
) (
    input  wire        aclk,
    input  wire        aresetn,
    output wire [31:0] m_axis_tdata,
    output wire        m_axis_tvalid,
    input  wire        m_axis_tready,
    output wire        m_axis_tlast
);
    reg [9:0]         sample_cnt;
    reg [3:0]         phase_idx;
    reg signed [15:0] sine_val;

    always @(*) begin
        case (phase_idx)
            4'd0:  sine_val =  16'sd0;
            4'd1:  sine_val =  16'sd4592;
            4'd2:  sine_val =  16'sd8485;
            4'd3:  sine_val =  16'sd11087;
            4'd4:  sine_val =  16'sd12000;
            4'd5:  sine_val =  16'sd11087;
            4'd6:  sine_val =  16'sd8485;
            4'd7:  sine_val =  16'sd4592;
            4'd8:  sine_val =  16'sd0;
            4'd9:  sine_val = -16'sd4592;
            4'd10: sine_val = -16'sd8485;
            4'd11: sine_val = -16'sd11087;
            4'd12: sine_val = -16'sd12000;
            4'd13: sine_val = -16'sd11087;
            4'd14: sine_val = -16'sd8485;
            4'd15: sine_val = -16'sd4592;
            default: sine_val = 16'sd0;
        endcase
    end

    always @(posedge aclk) begin
        if (!aresetn) begin
            sample_cnt <= 10'd0;
            phase_idx  <= 4'd0;
        end else if (m_axis_tvalid && m_axis_tready) begin
            sample_cnt <= sample_cnt + 10'd1;
            phase_idx  <= phase_idx + PHASE_STEP;
        end
    end

    assign m_axis_tdata  = {16'd0, sine_val};
    assign m_axis_tvalid = aresetn;
    assign m_axis_tlast  = aresetn && (sample_cnt == 10'd1023);
endmodule
