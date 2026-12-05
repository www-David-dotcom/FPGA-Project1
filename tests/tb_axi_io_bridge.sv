`timescale 1ns / 1ps

module tb_axi_io_bridge;
    reg clk = 0;
    always #5 clk = !clk;
    reg resetn = 0;
    reg [31:0] awaddr = 0, wdata = 0, araddr = 0;
    reg [3:0] wstrb = 0;
    reg awvalid = 0, wvalid = 0, bready = 0, arvalid = 0, rready = 0;
    wire awready, wready, bvalid, arready, rvalid;
    wire [1:0] bresp, rresp;
    wire [31:0] rdata;
    wire req_valid, req_ready, req_write, rsp_valid, rsp_ready, rsp_error;
    wire [31:0] req_addr, req_wdata, rsp_rdata;
    wire [3:0] req_wstrb;
    wire ram_req_ready, ram_rsp_valid;
    integer cycle = 0;
    integer requests = 0;
    reg force_stall = 0;
    reg test_passed = 0;
    wire allow_req = !force_stall && ((cycle % 5) == 0);
    wire allow_rsp = (cycle % 7) == 0;
    assign req_ready = ram_req_ready && allow_req;
    assign rsp_valid = ram_rsp_valid && allow_rsp;

    axi_io_bridge dut (
        .s_axi_aclk(clk), .s_axi_aresetn(resetn),
        .s_axi_awaddr(awaddr), .s_axi_awprot(3'd0),
        .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(wstrb),
        .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(bready),
        .s_axi_araddr(araddr), .s_axi_arprot(3'd0),
        .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rresp(rresp),
        .s_axi_rvalid(rvalid), .s_axi_rready(rready),
        .mem_req_valid(req_valid), .mem_req_ready(req_ready),
        .mem_req_write(req_write), .mem_req_addr(req_addr),
        .mem_req_wdata(req_wdata), .mem_req_wstrb(req_wstrb),
        .mem_rsp_valid(rsp_valid), .mem_rsp_ready(rsp_ready),
        .mem_rsp_rdata(rsp_rdata), .mem_rsp_error(rsp_error)
    );
    io_demo_ram ram (
        .clk(clk), .resetn(resetn),
        .req_valid(req_valid && allow_req), .req_ready(ram_req_ready),
        .req_write(req_write), .req_addr(req_addr),
        .req_wdata(req_wdata), .req_wstrb(req_wstrb),
        .rsp_valid(ram_rsp_valid), .rsp_ready(rsp_ready && allow_rsp),
        .rsp_rdata(rsp_rdata), .rsp_error(rsp_error)
    );

    reg stalled = 0;
    reg [68:0] held_request;
    always @(posedge clk) begin
        cycle <= cycle + 1;
        if (resetn && req_valid && req_ready) requests <= requests + 1;
        if (resetn && stalled &&
            (!req_valid || {req_write, req_addr, req_wdata, req_wstrb} !== held_request))
            $fatal(1, "Backend request changed while stalled");
        stalled <= resetn && req_valid && !req_ready;
        held_request <= {req_write, req_addr, req_wdata, req_wstrb};
    end

    task automatic send_aw(input [31:0] address, input integer delay_cycles);
        repeat (delay_cycles) @(negedge clk);
        @(negedge clk);
        awaddr = address;
        awvalid = 1;
        do @(posedge clk); while (!awready);
        @(negedge clk);
        awvalid = 0;
    endtask

    task automatic send_w(input [31:0] data, input [3:0] strobe, input integer delay_cycles);
        repeat (delay_cycles) @(negedge clk);
        @(negedge clk);
        wdata = data;
        wstrb = strobe;
        wvalid = 1;
        do @(posedge clk); while (!wready);
        @(negedge clk);
        wvalid = 0;
    endtask

    task automatic write_word(input [31:0] address, input [31:0] data,
        input [3:0] strobe, input integer aw_delay, input integer w_delay,
        input [1:0] response);
        fork
            send_aw(address, aw_delay);
            send_w(data, strobe, w_delay);
        join
        wait (bvalid);
        repeat (4) begin
            @(negedge clk);
            if (!bvalid || bresp !== response) $fatal(1, "Write response/backpressure failure");
        end
        bready = 1;
        @(negedge clk);
        bready = 0;
    endtask

    task automatic read_word(input [31:0] address, input [31:0] expected, input [1:0] response);
        @(negedge clk);
        araddr = address;
        arvalid = 1;
        do @(posedge clk); while (!arready);
        @(negedge clk);
        arvalid = 0;
        wait (rvalid);
        repeat (4) begin
            @(negedge clk);
            if (!rvalid || rresp !== response || rdata !== expected)
                $fatal(1, "Read failure at %h: got %h/%h, expected %h/%h",
                    address, rdata, rresp, expected, response);
        end
        rready = 1;
        @(negedge clk);
        rready = 0;
    endtask

    task reset_bus;
        @(negedge clk);
        resetn = 0;
        awvalid = 0;
        wvalid = 0;
        arvalid = 0;
        bready = 0;
        rready = 0;
        repeat (3) @(negedge clk);
        if (bvalid || rvalid || req_valid || awready || wready || arready)
            $fatal(1, "Reset did not clear protocol state");
        resetn = 1;
    endtask

    integer before_count, strobe;
    reg [31:0] expected;
    integer lane;
    initial begin
        reset_bus();
        read_word(32'hfffffffc, 32'h494f0100, 0);
        write_word(0, 32'h817fff00, 4'hf, 0, 5, 0);
        read_word(0, 32'h817fff00, 0);
        write_word(4, 32'h01020304, 4'hf, 5, 0, 0);
        fork
            write_word(8, 32'h11223344, 4'hf, 0, 0, 0);
            read_word(4, 32'h01020304, 0);
        join
        read_word(8, 32'h11223344, 0);

        for (strobe = 0; strobe < 16; strobe = strobe + 1) begin
            write_word(12, 32'h11223344, 4'hf, 0, 0, 0);
            write_word(12, 32'haabbccdd, strobe[3:0], 2, 0, 0);
            expected = 32'h11223344;
            for (lane = 0; lane < 4; lane = lane + 1)
                if (strobe[lane]) expected[8*lane +: 8] = (32'haabbccdd >> (8*lane));
            read_word(12, expected, 0);
        end

        write_word(4092, 32'hcafefeed, 4'hf, 0, 0, 0);
        read_word(4092, 32'hcafefeed, 0);
        write_word(4096, 32'hdeadbeef, 4'hf, 0, 0, 2);
        read_word(4096, 0, 2);
        read_word(32'h80000000, 0, 2);
        read_word(0, 32'h817fff00, 0);
        before_count = requests;
        write_word(1, 32'hdeadbeef, 4'hf, 0, 0, 2);
        read_word(2, 0, 2);
        if (requests != before_count) $fatal(1, "Unaligned access reached backend");
        read_word(32'hfffffffc, 32'h494f0101, 0);
        write_word(32'hfffffffc, 1, 4'h0, 0, 0, 0);
        read_word(32'hfffffffc, 32'h494f0101, 0);
        write_word(32'hfffffffc, 1, 4'h1, 0, 0, 0);
        read_word(32'hfffffffc, 32'h494f0100, 0);
        if (requests != before_count) $fatal(1, "Status register reached backend");

        send_aw(16, 0);
        reset_bus();
        write_word(20, 32'h55667788, 4'hf, 3, 0, 0);
        read_word(20, 32'h55667788, 0);
        force_stall = 1;
        fork
            send_aw(24, 0);
            send_w(32'hdeadbeef, 4'hf, 0);
        join
        wait (req_valid);
        reset_bus();
        force_stall = 0;
        write_word(24, 32'h89abcdef, 4'hf, 0, 0, 0);
        read_word(24, 32'h89abcdef, 0);
        test_passed = 1;
        $display("IO_SIM_PASS: split channels, 16 strobes, stalls, errors, boundaries, reset");
        $finish;
    end

    initial begin
        #200000;
        $fatal(1, "Simulation timeout");
    end
endmodule
