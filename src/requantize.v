`timescale 1ns / 1ps

// convert a signed 32-bit accumulated sum into a signed 8-bit activation
// processing order: shift -> clamp -> optional ReLU

// shift: 9 for conv1, 8 for conv2-4 and 6 for fc

module requantize(
    input wire signed [31:0] in_sum,
    input wire [4:0] in_shift,
    input wire relu_enable, // enable means replace negative results with 0
    output reg signed [7:0] out_data
);
    reg signed [31:0] shifted_sum;
    reg signed [31:0] clamped_sum;

    always @* begin
        // shift
        shifted_sum = in_sum >>> in_shift;

        // clamp to -127 to 127
        if(shifted_sum > 32'sd127) begin
            clamped_sum = 32'sd127;
        end else if(shifted_sum < -32'sd127) begin
            clamped_sum = -32'sd127;
        end else begin
            clamped_sum = shifted_sum;
        end

        // apply relu if requested
        // and truncate to 8 bits
        if (relu_enable && (clamped_sum < 32'sd0)) begin
            out_data = 8'sd0;
        end else begin
            out_data = clamped_sum[7:0];
        end
    end
endmodule
