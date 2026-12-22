`timescale 1ns / 1ps

// Unit testbench for weight_buffer:
// - checks the packed logical address map for all layers
// - checks lane/bank mapping, masked lanes, FC partial channel tile
// - checks boundary addresses and invalid-address errors
module tb_weight_buffer;
    reg clk;
    reg rst;

    reg req_valid;
    wire req_ready;
    reg [143:0] req_addr;
    reg [7:0] req_mask;

    wire rsp_valid;
    wire [63:0] rsp_data;
    wire address_error;

    integer errors;
    integer checks;

    // Packed weight bytes from the original data files:
    // conv1 (800), conv2 (18432), conv3 (36864), conv4 (73728), fc (1280)
    reg [7:0] expected [0:131103];

    reg [143:0] test_addrs;

    weight_buffer #(
        .MEM_DIR("mem")
    ) dut (
        .clk(clk),
        .rst(rst),
        .req_valid(req_valid),
        .req_ready(req_ready),
        .req_addr(req_addr),
        .req_mask(req_mask),
        .rsp_valid(rsp_valid),
        .rsp_data(rsp_data),
        .address_error(address_error)
    );

    always #5 clk = ~clk;

    function [143:0] linear_addrs;
        input integer base;
        input integer increment;
        integer lane;
        begin
            linear_addrs = 144'd0;
            for (lane = 0; lane < 8; lane = lane + 1)
                linear_addrs[18*lane +: 18] = base + lane * increment;
        end
    endfunction

    task load_expected;
        input [8*200-1:0] filename;
        input integer offset;
        input integer length;
        integer f;
        integer j;
        integer c;
    begin
        f = $fopen(filename, "rb");
        if (f == 0) begin
            $display("ERROR: cannot open %0s", filename);
            $finish;
        end
        for (j = 0; j < length; j = j + 1) begin
            c = $fgetc(f);
            if (c < 0) begin
                $display("ERROR: file too short: %0s", filename);
                $finish;
            end
            expected[offset + j] = c[7:0];
        end
        $fclose(f);
    end
    endtask

    task apply_reset;
    begin
        @(negedge clk);
        rst = 1'b1;
        req_valid = 1'b0;
        req_addr = 144'd0;
        req_mask = 8'd0;
        repeat (2) @(negedge clk);
        rst = 1'b0;
        @(negedge clk);
    end
    endtask

    task check_request;
        input [143:0] addrs;
        input [7:0] mask;
        integer lane;
        integer addr;
        reg [7:0] exp_byte;
    begin
        @(negedge clk);
        req_valid = 1'b1;
        req_addr = addrs;
        req_mask = mask;

        @(posedge clk);
        checks = checks + 1;
        if (req_ready !== 1'b1) begin
            $display("FAIL: request not ready, mask=0x%02x addr0=%0d",
                     mask, addrs[17:0]);
            errors = errors + 1;
        end

        @(negedge clk);
        req_valid = 1'b0;
        req_mask = 8'd0;

        // weight_buffer read latency is 5 cycles
        repeat (4) @(negedge clk);
        checks = checks + 1;
        if (rsp_valid !== 1'b1) begin
            $display("FAIL: rsp_valid missing");
            errors = errors + 1;
        end

        for (lane = 0; lane < 8; lane = lane + 1) begin
            if (mask[lane]) begin
                addr = addrs[18*lane +: 18];
                exp_byte = expected[addr];
            end else begin
                exp_byte = 8'd0;
            end
            checks = checks + 1;
            if (rsp_data[8*lane +: 8] !== exp_byte) begin
                $display("FAIL: data mismatch lane=%0d mask=0x%02x addr=%0d got=%0d expected=%0d",
                         lane, mask, addrs[18*lane +: 18],
                         rsp_data[8*lane +: 8], exp_byte);
                errors = errors + 1;
            end
        end
    end
    endtask

    initial begin
        clk = 1'b0;
        rst = 1'b1;
        req_valid = 1'b0;
        req_addr = 144'd0;
        req_mask = 8'd0;
        errors = 0;
        checks = 0;

        // Load expected bytes from the original datasets
        load_expected("Final Project Description and Data Description/data/parameters/conv1.dat", 0, 800);
        load_expected("Final Project Description and Data Description/data/parameters/conv2.dat", 800, 18432);
        load_expected("Final Project Description and Data Description/data/parameters/conv3.dat", 19232, 36864);
        load_expected("Final Project Description and Data Description/data/parameters/conv4.dat", 56096, 73728);
        load_expected("Final Project Description and Data Description/data/parameters/fc.dat", 129824, 1280);

        apply_reset();

        // Conv1: oc 0..7 at terms 0, 12, 24
        check_request(linear_addrs(0, 25), 8'hff);
        check_request(linear_addrs(12, 25), 8'hff);
        check_request(linear_addrs(24, 25), 8'hff);
        // Conv1: next channel group oc 8..15
        check_request(linear_addrs(200, 25), 8'hff);

        // Conv2: first and last term
        check_request(linear_addrs(800, 288), 8'hff);
        check_request(linear_addrs(800 + 287, 288), 8'hff);

        // Conv3: first and last term
        check_request(linear_addrs(19232, 576), 8'hff);
        check_request(linear_addrs(19232 + 575, 576), 8'hff);

        // Conv4: first and last term
        check_request(linear_addrs(56096, 576), 8'hff);
        check_request(linear_addrs(56096 + 575, 576), 8'hff);

        // FC: oc 0..7 full tile
        check_request(linear_addrs(129824, 128), 8'hff);
        check_request(linear_addrs(129824 + 127, 128), 8'hff);
        // FC: last channel group oc 8,9 -> only lanes 0,1 masked on
        check_request(linear_addrs(129824 + 8*128, 128), 8'h03);
        check_request(linear_addrs(129824 + 8*128 + 127, 128), 8'h03);

        // Masked lanes test: conv1 oc0 and oc2 only (lanes 0 and 2)
        check_request(linear_addrs(5, 25), 8'h05);

        // Boundary single-lane accesses
        test_addrs = 144'd0;
        test_addrs[18*7 +: 18] = 18'd799;   // last conv1 byte, oc=31 -> lane 7
        check_request(test_addrs, 8'h80);

        test_addrs = 144'd0;
        test_addrs[18*0 +: 18] = 18'd800;   // first conv2 byte, oc=0 -> lane 0
        check_request(test_addrs, 8'h01);

        test_addrs = 144'd0;
        test_addrs[18*7 +: 18] = 18'd19231; // last conv2 byte, oc=63 -> lane 7
        check_request(test_addrs, 8'h80);

        test_addrs = 144'd0;
        test_addrs[18*0 +: 18] = 18'd19232; // first conv3 byte
        check_request(test_addrs, 8'h01);

        test_addrs = 144'd0;
        test_addrs[18*7 +: 18] = 18'd56095; // last conv3 byte, oc=63 -> lane 7
        check_request(test_addrs, 8'h80);

        test_addrs = 144'd0;
        test_addrs[18*0 +: 18] = 18'd56096; // first conv4 byte
        check_request(test_addrs, 8'h01);

        test_addrs = 144'd0;
        test_addrs[18*7 +: 18] = 18'd129823; // last conv4 byte, oc=127 -> lane 7
        check_request(test_addrs, 8'h80);

        test_addrs = 144'd0;
        test_addrs[18*0 +: 18] = 18'd129824; // first fc byte
        check_request(test_addrs, 8'h01);

        test_addrs = 144'd0;
        test_addrs[18*1 +: 18] = 18'd131103; // last fc byte, oc=9 -> lane 1
        check_request(test_addrs, 8'h02);

        // Invalid address: 131104 is out of range
        apply_reset();
        @(negedge clk);
        req_valid = 1'b1;
        test_addrs = 144'd0;
        test_addrs[17:0] = 18'd131104;
        req_addr = test_addrs;
        req_mask = 8'h01;
        #1;
        checks = checks + 1;
        if (req_ready !== 1'b1) begin
            $display("FAIL: out-of-range address should enter the decode pipeline");
            errors = errors + 1;
        end
        @(posedge clk);
        @(negedge clk);
        req_valid = 1'b0;
        req_mask = 8'd0;
        repeat (4) @(negedge clk);
        checks = checks + 1;
        if (address_error !== 1'b1) begin
            $display("FAIL: out-of-range did not set address_error");
            errors = errors + 1;
        end

        // Invalid lane mapping: oc=0 byte placed in lane 1
        apply_reset();
        @(negedge clk);
        req_valid = 1'b1;
        test_addrs = 144'd0;
        test_addrs[18*1 +: 18] = 18'd0; // oc=0 belongs to lane 0, not lane 1
        req_addr = test_addrs;
        req_mask = 8'h02;
        #1;
        checks = checks + 1;
        if (req_ready !== 1'b1) begin
            $display("FAIL: wrong-lane address should enter the decode pipeline");
            errors = errors + 1;
        end
        @(posedge clk);
        @(negedge clk);
        req_valid = 1'b0;
        req_mask = 8'd0;
        repeat (4) @(negedge clk);
        checks = checks + 1;
        if (address_error !== 1'b1) begin
            $display("FAIL: wrong-lane did not set address_error");
            errors = errors + 1;
        end

        if (errors == 0)
            $display("WEIGHT_BUFFER TB: PASS (%0d checks)", checks);
        else
            $display("WEIGHT_BUFFER TB: FAIL (%0d errors / %0d checks)", errors, checks);
        $finish;
    end
endmodule
