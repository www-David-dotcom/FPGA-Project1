`timescale 1ns / 1ps

// Unit testbench for requantize:
//   shift -> clamp to [-127, 127] -> optional ReLU
module tb_requantize;
    reg  [31:0] in_sum;
    reg  [4:0]  in_shift;
    reg         relu_enable;
    wire [7:0]  out_data;

    integer errors;
    integer checks;

    requantize dut (
        .in_sum(in_sum),
        .in_shift(in_shift),
        .relu_enable(relu_enable),
        .out_data(out_data)
    );

    task check;
        input [31:0] sum_value;
        input [4:0]  shift_value;
        input        relu_value;
        input [7:0]  expected_value;
    begin
        in_sum      = sum_value;
        in_shift    = shift_value;
        relu_enable = relu_value;
        #1;

        checks = checks + 1;
        if (out_data !== expected_value) begin
            $display("FAIL: sum=%0d shift=%0d relu=%0d got=%0d expected=%0d",
                     $signed(sum_value), shift_value, relu_value,
                     $signed(out_data), $signed(expected_value));
            errors = errors + 1;
        end
    end
    endtask

    initial begin
        errors = 0;
        checks = 0;
        in_sum = 0;
        in_shift = 0;
        relu_enable = 0;

        // Basic positive and negative values with shift = 9 (conv1)
        check(32'sd0,          5'd9, 1'b1, 8'sd0);
        check(32'sd512,        5'd9, 1'b1, 8'sd1);
        check(32'sd511,        5'd9, 1'b1, 8'sd0);
        check(-32'sd512,       5'd9, 1'b0, -8'sd1);
        check(-32'sd513,       5'd9, 1'b0, -8'sd2);
        check(-32'sd1,         5'd9, 1'b1, 8'sd0);
        check(-32'sd1,         5'd9, 1'b0, -8'sd1);

        // Clamp high/low with shift = 8 (conv2-4)
        check(32'sd32768,      5'd8, 1'b1, 8'sd127);
        check(32'sd32512,      5'd8, 1'b1, 8'sd127);
        check(32'sd32640,      5'd8, 1'b0, 8'sd127);
        check(-32'sd32768,     5'd8, 1'b0, -8'sd127);
        check(-32'sd32512,     5'd8, 1'b0, -8'sd127);
        check(-32'sd32768,     5'd8, 1'b1, 8'sd0);
        check(-32'sd256,       5'd8, 1'b1, 8'sd0);
        check(-32'sd256,       5'd8, 1'b0, -8'sd1);

        // Clamp high/low with shift = 6 (fc)
        check(32'sd12800,      5'd6, 1'b1, 8'sd127);
        check(32'sd4032,       5'd6, 1'b1, 8'sd63);
        check(32'sd8128,       5'd6, 1'b1, 8'sd127);
        check(-32'sd12800,     5'd6, 1'b0, -8'sd127);
        check(-32'sd8128,      5'd6, 1'b0, -8'sd127);

        // Zero shift edge cases
        check(32'sd100,        5'd0, 1'b0, 8'sd100);
        check(32'sd127,        5'd0, 1'b1, 8'sd127);
        check(32'sd128,        5'd0, 1'b1, 8'sd127);
        check(-32'sd100,       5'd0, 1'b0, -8'sd100);
        check(-32'sd100,       5'd0, 1'b1, 8'sd0);

        if (errors == 0)
            $display("REQUANTIZE TB: PASS (%0d checks)", checks);
        else
            $display("REQUANTIZE TB: FAIL (%0d errors / %0d checks)", errors, checks);
        $finish;
    end
endmodule
