`timescale 1ns / 1ps

// Unit testbench for activation_buffer:
// - write/read round trips for widths 1, 4, 8, 16, 32
// - buffers A and B (BRAM and distributed RAM)
// - lane ordering after bank read
// - simultaneous read A + write B (ping-pong)
// - same-buffer read/write conflict, bank conflict, out-of-bounds, bad width
module tb_activation_buffer;
    reg clk;
    reg rst;

    reg rd_valid;
    wire rd_ready;
    reg rd_buffer;
    reg [5:0] rd_width;
    reg [287:0] rd_addr;
    reg [15:0] rd_zero;

    wire rsp_valid;
    wire [127:0] rsp_data;

    reg wr_valid;
    wire wr_ready;
    reg wr_buffer;
    reg [5:0] wr_width;
    reg [143:0] wr_addr;
    reg [63:0] wr_data;
    reg [7:0] wr_mask;

    wire access_error;

    integer errors;
    integer checks;
    integer lane;
    reg [127:0] last_rsp;
    reg [7:0] exp_byte;

    activation_buffer dut (
        .clk(clk),
        .rst(rst),
        .rd_valid(rd_valid),
        .rd_ready(rd_ready),
        .rd_buffer(rd_buffer),
        .rd_width(rd_width),
        .rd_addr(rd_addr),
        .rd_zero(rd_zero),
        .rsp_valid(rsp_valid),
        .rsp_data(rsp_data),
        .wr_valid(wr_valid),
        .wr_ready(wr_ready),
        .wr_buffer(wr_buffer),
        .wr_width(wr_width),
        .wr_addr(wr_addr),
        .wr_data(wr_data),
        .wr_mask(wr_mask),
        .access_error(access_error)
    );

    always #5 clk = ~clk;

    task apply_reset;
    begin
        @(negedge clk);
        rst = 1'b1;
        rd_valid = 1'b0;
        wr_valid = 1'b0;
        rd_buffer = 1'b0;
        wr_buffer = 1'b0;
        rd_width = 6'd0;
        wr_width = 6'd0;
        rd_addr = 288'd0;
        wr_addr = 144'd0;
        rd_zero = 16'hffff;
        wr_data = 64'd0;
        wr_mask = 8'd0;
        repeat (2) @(negedge clk);
        rst = 1'b0;
        @(negedge clk);
    end
    endtask

    // Write 8 consecutive bytes: data_start .. data_start+7
    task write8;
        input buf_sel;
        input [5:0] width_value;
        input [17:0] base_addr;
        input [7:0] data_start;
        integer j;
    begin
        @(negedge clk);
        wr_valid = 1'b1;
        wr_buffer = buf_sel;
        wr_width = width_value;
        wr_mask = 8'hff;
        wr_addr = 144'd0;
        wr_data = 64'd0;
        for (j = 0; j < 8; j = j + 1) begin
            wr_addr[18*j +: 18] = base_addr + j;
            wr_data[8*j +: 8] = data_start + j;
        end

        @(posedge clk);
        checks = checks + 1;
        if (wr_ready !== 1'b1) begin
            $display("FAIL: write8 not ready buf_sel=%0d width=%0d base=%0d",
                     buf_sel, width_value, base_addr);
            errors = errors + 1;
        end

        @(negedge clk);
        wr_valid = 1'b0;
        wr_mask = 8'd0;
    end
    endtask

    // Read 16 consecutive lanes; zero_mask bit=1 means lane is zeroed
    task read16;
        input buf_sel;
        input [5:0] width_value;
        input [17:0] base_addr;
        input [15:0] zero_mask;
        integer j;
    begin
        @(negedge clk);
        rd_valid = 1'b1;
        rd_buffer = buf_sel;
        rd_width = width_value;
        rd_zero = zero_mask;
        rd_addr = 288'd0;
        for (j = 0; j < 16; j = j + 1) begin
            if (!zero_mask[j])
                rd_addr[18*j +: 18] = base_addr + j;
            else
                rd_addr[18*j +: 18] = 18'd0;
        end

        @(posedge clk);
        checks = checks + 1;
        if (rd_ready !== 1'b1) begin
            $display("FAIL: read16 not ready buf_sel=%0d width=%0d base=%0d",
                     buf_sel, width_value, base_addr);
            errors = errors + 1;
        end

        @(negedge clk);
        rd_valid = 1'b0;
        rd_zero = 16'hffff;

        // activation_buffer read latency is 2 cycles
        @(negedge clk);
        checks = checks + 1;
        if (rsp_valid !== 1'b1) begin
            $display("FAIL: rsp_valid missing buf_sel=%0d width=%0d base=%0d",
                     buf_sel, width_value, base_addr);
            errors = errors + 1;
        end
        last_rsp = rsp_data;
    end
    endtask

    initial begin
        clk = 1'b0;
        rst = 1'b1;
        rd_valid = 1'b0;
        rd_buffer = 1'b0;
        rd_width = 6'd0;
        rd_addr = 288'd0;
        rd_zero = 16'hffff;
        wr_valid = 1'b0;
        wr_buffer = 1'b0;
        wr_width = 6'd0;
        wr_addr = 144'd0;
        wr_data = 64'd0;
        wr_mask = 8'd0;
        errors = 0;
        checks = 0;
        last_rsp = 128'd0;

        apply_reset();

        // ----------------------------------------------------------------
        // Test 1: buffer A, width 32, write 16 bytes and read 16 lanes
        // ----------------------------------------------------------------
        write8(1'b0, 6'd32, 18'd0, 8'h10);
        write8(1'b0, 6'd32, 18'd8, 8'h18);
        read16(1'b0, 6'd32, 18'd0, 16'h0000);
        for (lane = 0; lane < 16; lane = lane + 1) begin
            exp_byte = 8'h10 + lane;
            checks = checks + 1;
            if (last_rsp[8*lane +: 8] !== exp_byte) begin
                $display("FAIL: T1 lane=%0d got=%0d expected=%0d",
                         lane, last_rsp[8*lane +: 8], exp_byte);
                errors = errors + 1;
            end
        end

        // ----------------------------------------------------------------
        // Test 2: buffer B, width 16, write 16 bytes and read 16 lanes
        // ----------------------------------------------------------------
        write8(1'b1, 6'd16, 18'd0, 8'h20);
        write8(1'b1, 6'd16, 18'd8, 8'h28);
        read16(1'b1, 6'd16, 18'd0, 16'h0000);
        for (lane = 0; lane < 16; lane = lane + 1) begin
            exp_byte = 8'h20 + lane;
            checks = checks + 1;
            if (last_rsp[8*lane +: 8] !== exp_byte) begin
                $display("FAIL: T2 lane=%0d got=%0d expected=%0d",
                         lane, last_rsp[8*lane +: 8], exp_byte);
                errors = errors + 1;
            end
        end

        // ----------------------------------------------------------------
        // Test 3: simultaneous read A and write B (ping-pong)
        // A still has 0x10..0x1f at width 32.
        // B width16 bytes 0..7 are overwritten with 0x70..0x77.
        // ----------------------------------------------------------------
        @(negedge clk);
        rd_valid = 1'b1;
        rd_buffer = 1'b0;
        rd_width = 6'd32;
        rd_zero = 16'h0000;
        rd_addr = 288'd0;
        for (lane = 0; lane < 16; lane = lane + 1)
            rd_addr[18*lane +: 18] = lane;

        wr_valid = 1'b1;
        wr_buffer = 1'b1;
        wr_width = 6'd16;
        wr_mask = 8'hff;
        wr_addr = 144'd0;
        wr_data = 64'd0;
        for (lane = 0; lane < 8; lane = lane + 1) begin
            wr_addr[18*lane +: 18] = lane;
            wr_data[8*lane +: 8] = 8'h70 + lane;
        end

        @(posedge clk);
        checks = checks + 2;
        if (rd_ready !== 1'b1) begin
            $display("FAIL: T3 rd_ready low");
            errors = errors + 1;
        end
        if (wr_ready !== 1'b1) begin
            $display("FAIL: T3 wr_ready low during ping-pong");
            errors = errors + 1;
        end

        @(negedge clk);
        rd_valid = 1'b0;
        wr_valid = 1'b0;
        wr_mask = 8'd0;
        @(negedge clk);
        checks = checks + 1;
        if (rsp_valid !== 1'b1) begin
            $display("FAIL: T3 rsp_valid missing");
            errors = errors + 1;
        end
        for (lane = 0; lane < 16; lane = lane + 1) begin
            exp_byte = 8'h10 + lane;
            checks = checks + 1;
            if (rsp_data[8*lane +: 8] !== exp_byte) begin
                $display("FAIL: T3 read A lane=%0d got=%0d expected=%0d",
                         lane, rsp_data[8*lane +: 8], exp_byte);
                errors = errors + 1;
            end
        end

        // Verify the write to B took effect
        read16(1'b1, 6'd16, 18'd0, 16'h0000);
        for (lane = 0; lane < 8; lane = lane + 1) begin
            exp_byte = 8'h70 + lane;
            checks = checks + 1;
            if (last_rsp[8*lane +: 8] !== exp_byte) begin
                $display("FAIL: T3 write B lane=%0d got=%0d expected=%0d",
                         lane, last_rsp[8*lane +: 8], exp_byte);
                errors = errors + 1;
            end
        end

        // ----------------------------------------------------------------
        // Test 4: buffer A, width 8, write/read 8 lanes (upper zero)
        // ----------------------------------------------------------------
        write8(1'b0, 6'd8, 18'd0, 8'h40);
        read16(1'b0, 6'd8, 18'd0, 16'hff00);
        for (lane = 0; lane < 16; lane = lane + 1) begin
            if (lane < 8)
                exp_byte = 8'h40 + lane;
            else
                exp_byte = 8'd0;
            checks = checks + 1;
            if (last_rsp[8*lane +: 8] !== exp_byte) begin
                $display("FAIL: T4 lane=%0d got=%0d expected=%0d",
                         lane, last_rsp[8*lane +: 8], exp_byte);
                errors = errors + 1;
            end
        end

        // ----------------------------------------------------------------
        // Test 5: buffer B, width 4, write/read 16 lanes
        // ----------------------------------------------------------------
        write8(1'b1, 6'd4, 18'd0, 8'h50);
        write8(1'b1, 6'd4, 18'd8, 8'h58);
        read16(1'b1, 6'd4, 18'd0, 16'h0000);
        for (lane = 0; lane < 16; lane = lane + 1) begin
            exp_byte = 8'h50 + lane;
            checks = checks + 1;
            if (last_rsp[8*lane +: 8] !== exp_byte) begin
                $display("FAIL: T5 lane=%0d got=%0d expected=%0d",
                         lane, last_rsp[8*lane +: 8], exp_byte);
                errors = errors + 1;
            end
        end

        // ----------------------------------------------------------------
        // Test 6: buffer B, width 1, write/read 16 lanes
        // ----------------------------------------------------------------
        write8(1'b1, 6'd1, 18'd0, 8'h60);
        write8(1'b1, 6'd1, 18'd8, 8'h68);
        read16(1'b1, 6'd1, 18'd0, 16'h0000);
        for (lane = 0; lane < 16; lane = lane + 1) begin
            exp_byte = 8'h60 + lane;
            checks = checks + 1;
            if (last_rsp[8*lane +: 8] !== exp_byte) begin
                $display("FAIL: T6 lane=%0d got=%0d expected=%0d",
                         lane, last_rsp[8*lane +: 8], exp_byte);
                errors = errors + 1;
            end
        end

        // ----------------------------------------------------------------
        // Test 7: same-buffer read+write -> wr_ready must be low
        // ----------------------------------------------------------------
        @(negedge clk);
        rd_valid = 1'b1;
        rd_buffer = 1'b0;
        rd_width = 6'd32;
        rd_zero = 16'h0000;
        rd_addr = 288'd0;
        for (lane = 0; lane < 16; lane = lane + 1)
            rd_addr[18*lane +: 18] = lane;
        wr_valid = 1'b1;
        wr_buffer = 1'b0;
        wr_width = 6'd32;
        wr_mask = 8'h01;
        wr_addr = 144'd0;
        wr_addr[17:0] = 18'd0;
        wr_data = 64'd0;
        #1;
        checks = checks + 1;
        if (wr_ready !== 1'b0) begin
            $display("FAIL: T7 wr_ready should be low for same-buffer read/write");
            errors = errors + 1;
        end
        rd_valid = 1'b0;
        wr_valid = 1'b0;
        wr_mask = 8'd0;
        @(negedge clk);

        // ----------------------------------------------------------------
        // Test 8: bank conflict on read -> rd_ready low + access_error
        // Addresses 0, 1, 16 all map to bank 0 for width 32.
        // ----------------------------------------------------------------
        apply_reset();
        @(negedge clk);
        rd_valid = 1'b1;
        rd_buffer = 1'b0;
        rd_width = 6'd32;
        rd_zero = 16'hfff8; // only lanes 0,1,2 valid
        rd_addr = 288'd0;
        rd_addr[18*0 +: 18] = 18'd0;
        rd_addr[18*1 +: 18] = 18'd1;
        rd_addr[18*2 +: 18] = 18'd16;
        #1;
        checks = checks + 1;
        if (rd_ready !== 1'b1) begin
            $display("FAIL: T8 bad read should be accepted into the pipeline");
            errors = errors + 1;
        end
        @(posedge clk);
        @(negedge clk);
        rd_valid = 1'b0;
        rd_zero = 16'hffff;
        @(posedge clk);
        @(negedge clk);
        checks = checks + 2;
        if (access_error !== 1'b1) begin
            $display("FAIL: T8 access_error not set on bank conflict");
            errors = errors + 1;
        end
        if (rsp_valid !== 1'b0) begin
            $display("FAIL: T8 rsp_valid should stay low");
            errors = errors + 1;
        end

        // ----------------------------------------------------------------
        // Test 9: out-of-bounds write to buffer B (>= 8192)
        // ----------------------------------------------------------------
        apply_reset();
        @(negedge clk);
        wr_valid = 1'b1;
        wr_buffer = 1'b1;
        wr_width = 6'd16;
        wr_mask = 8'h01;
        wr_addr = 144'd0;
        wr_addr[17:0] = 18'd8192;
        wr_data = 64'd0;
        #1;
        checks = checks + 1;
        if (wr_ready !== 1'b1) begin
            $display("FAIL: T9 bad write should be accepted into the pipeline");
            errors = errors + 1;
        end
        @(posedge clk);
        @(negedge clk);
        wr_valid = 1'b0;
        wr_mask = 8'd0;
        @(posedge clk);
        @(negedge clk);
        checks = checks + 1;
        if (access_error !== 1'b1) begin
            $display("FAIL: T9 access_error not set on out-of-bounds write");
            errors = errors + 1;
        end

        // ----------------------------------------------------------------
        // Test 10: invalid width (3) -> rd_ready low + access_error
        // ----------------------------------------------------------------
        apply_reset();
        @(negedge clk);
        rd_valid = 1'b1;
        rd_buffer = 1'b0;
        rd_width = 6'd3;
        rd_zero = 16'h0000;
        rd_addr = 288'd0;
        #1;
        checks = checks + 1;
        if (rd_ready !== 1'b1) begin
            $display("FAIL: T10 bad read should be accepted into the pipeline");
            errors = errors + 1;
        end
        @(posedge clk);
        @(negedge clk);
        rd_valid = 1'b0;
        @(posedge clk);
        @(negedge clk);
        checks = checks + 1;
        if (access_error !== 1'b1) begin
            $display("FAIL: T10 access_error not set on invalid width");
            errors = errors + 1;
        end

        if (errors == 0)
            $display("ACTIVATION_BUFFER TB: PASS (%0d checks)", checks);
        else
            $display("ACTIVATION_BUFFER TB: FAIL (%0d errors / %0d checks)", errors, checks);
        $finish;
    end
endmodule
