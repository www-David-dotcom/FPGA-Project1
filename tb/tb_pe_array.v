`timescale 1ns / 1ps

// Unit testbench for pe_array:
// - first/last accumulation timing
// - signed multiply-accumulate values
// - channel_mask and position_mask disable unused lanes
module tb_pe_array;
    reg clk;
    reg rst;

    reg in_valid;
    reg in_first;
    reg in_last;
    reg [7:0] in_channel_mask;
    reg [15:0] in_position_mask;
    reg [127:0] in_activations;
    reg [63:0] in_weights;

    wire out_valid;
    wire [4095:0] out_sums;

    integer errors;
    integer checks;
    integer m;
    integer p;
    integer beat;
    integer total_beats;
    integer errors_this;

    // Values used to build the vectors and compute expected sums
    integer act_values [0:15];
    integer wgt_values [0:7];
    integer exp_sums [0:127];
    integer exp_value;

    reg [7:0] act_byte;
    reg [7:0] wgt_byte;

    pe_array #(
        .OC_LANES(8),
        .POS_LANES(16)
    ) dut (
        .clk(clk),
        .rst(rst),
        .in_valid(in_valid),
        .in_first(in_first),
        .in_last(in_last),
        .in_channel_mask(in_channel_mask),
        .in_position_mask(in_position_mask),
        .in_activations(in_activations),
        .in_weights(in_weights),
        .out_valid(out_valid),
        .out_sums(out_sums)
    );

    always #5 clk = ~clk;

    task apply_reset;
    begin
        @(negedge clk);
        rst = 1'b1;
        in_valid = 1'b0;
        in_first = 1'b0;
        in_last = 1'b0;
        in_channel_mask = 8'hff;
        in_position_mask = 16'hffff;
        in_activations = 128'd0;
        in_weights = 64'd0;
        repeat (2) @(negedge clk);
        rst = 1'b0;
        @(negedge clk);
    end
    endtask

    // Pack integer arrays into the flat PE input vectors
    task pack_inputs;
    integer i;
    begin
        in_activations = 128'd0;
        in_weights = 64'd0;
        for (i = 0; i < 16; i = i + 1) begin
            act_byte = act_values[i][7:0];
            in_activations[8*i +: 8] = act_byte;
        end
        for (i = 0; i < 8; i = i + 1) begin
            wgt_byte = wgt_values[i][7:0];
            in_weights[8*i +: 8] = wgt_byte;
        end
    end
    endtask

    initial begin
        clk = 1'b0;
        rst = 1'b1;
        in_valid = 1'b0;
        in_first = 1'b0;
        in_last = 1'b0;
        in_channel_mask = 8'hff;
        in_position_mask = 16'hffff;
        in_activations = 128'd0;
        in_weights = 64'd0;
        errors = 0;
        checks = 0;

        // ================================================================
        // Test 1: one beat, first=1 and last=1 at the same time
        //         (single-product tile)
        // ================================================================
        apply_reset();

        for (p = 0; p < 16; p = p + 1)
            act_values[p] = p - 8;      // -8 .. 7
        for (m = 0; m < 8; m = m + 1)
            wgt_values[m] = m - 4;      // -4 .. 3

        pack_inputs();
        in_channel_mask = 8'hff;
        in_position_mask = 16'hffff;

        // Drive one beat at negedge
        @(negedge clk);
        in_valid = 1'b1;
        in_first = 1'b1;
        in_last = 1'b1;

        // Next negedge: beat was accepted at the posedge between.
        @(negedge clk);
        in_valid = 1'b0;
        in_first = 1'b0;
        in_last = 1'b0;

        // Wait one more negedge; out_valid should now be 1
        @(negedge clk);
        checks = checks + 1;
        if (out_valid !== 1'b1) begin
            $display("FAIL: single-beat out_valid not high");
            errors = errors + 1;
        end
        for (m = 0; m < 8; m = m + 1) begin
            for (p = 0; p < 16; p = p + 1) begin
                exp_value = act_values[p] * wgt_values[m];
                checks = checks + 1;
                if ($signed(out_sums[32*(m*16+p) +: 32]) !== exp_value) begin
                    $display("FAIL: single beat ch=%0d pos=%0d got=%0d expected=%0d",
                             m, p, $signed(out_sums[32*(m*16+p) +: 32]), exp_value);
                    errors = errors + 1;
                end
            end
        end

        // ================================================================
        // Test 2: three-beat accumulation with signed values and masks
        // ================================================================
        apply_reset();
        total_beats = 3;
        in_channel_mask = 8'b1111_1101;  // disable channel 1
        in_position_mask = 16'hfffe;     // disable position 0

        for (m = 0; m < 8; m = m + 1)
            for (p = 0; p < 16; p = p + 1)
                exp_sums[m*16+p] = 0;

        @(negedge clk);
        for (beat = 0; beat < total_beats; beat = beat + 1) begin
            // Build this beat's operands
            for (p = 0; p < 16; p = p + 1)
                act_values[p] = (p - 6) + beat * 3;
            for (m = 0; m < 8; m = m + 1)
                wgt_values[m] = (m - 4) - beat * 2;

            pack_inputs();

            // Update expected sums
            for (m = 0; m < 8; m = m + 1) begin
                for (p = 0; p < 16; p = p + 1) begin
                    if (in_channel_mask[m] && in_position_mask[p])
                        exp_sums[m*16+p] = exp_sums[m*16+p] +
                                           act_values[p] * wgt_values[m];
                end
            end

            // Drive this beat at the current negedge
            in_valid = 1'b1;
            in_first = (beat == 0);
            in_last = (beat == total_beats - 1);

            // out_valid must stay low until the last beat is accumulated
            checks = checks + 1;
            if (out_valid !== 1'b0) begin
                $display("FAIL: out_valid high too early at beat %0d", beat);
                errors = errors + 1;
            end

            @(negedge clk);
        end

        // Last beat was captured at the previous posedge; out_valid is still
        // low now and becomes high after one more posedge.
        in_valid = 1'b0;
        in_first = 1'b0;
        in_last = 1'b0;
        checks = checks + 1;
        if (out_valid !== 1'b0) begin
            $display("FAIL: out_valid high one cycle early");
            errors = errors + 1;
        end

        @(negedge clk);
        checks = checks + 1;
        if (out_valid !== 1'b1) begin
            $display("FAIL: multi-beat out_valid not high at end");
            errors = errors + 1;
        end

        // Check all 128 sums
        for (m = 0; m < 8; m = m + 1) begin
            for (p = 0; p < 16; p = p + 1) begin
                checks = checks + 1;
                if ($signed(out_sums[32*(m*16+p) +: 32]) !== exp_sums[m*16+p]) begin
                    $display("FAIL: multi beat ch=%0d pos=%0d got=%0d expected=%0d",
                             m, p, $signed(out_sums[32*(m*16+p) +: 32]), exp_sums[m*16+p]);
                    errors = errors + 1;
                end
            end
        end

        if (errors == 0)
            $display("PE_ARRAY TB: PASS (%0d checks)", checks);
        else
            $display("PE_ARRAY TB: FAIL (%0d errors / %0d checks)", errors, checks);
        $finish;
    end
endmodule
