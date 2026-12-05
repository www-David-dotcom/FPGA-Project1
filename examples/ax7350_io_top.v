`timescale 1ns / 1ps

module ax7350_io_top(input wire clk_50mhz);
    wire clk_in, clk_feedback, clk_feedback_buf, clk_raw, clk, locked;
    IBUF input_clock (.I(clk_50mhz), .O(clk_in));
    BUFG feedback_clock (.I(clk_feedback), .O(clk_feedback_buf));
    BUFG system_clock (.I(clk_raw), .O(clk));
    MMCME2_BASE #(
        .CLKIN1_PERIOD(20.0),
        .CLKFBOUT_MULT_F(20.0),
        .DIVCLK_DIVIDE(1),
        .CLKOUT0_DIVIDE_F(10.0)
    ) clock_generator (
        .CLKIN1(clk_in), .CLKFBIN(clk_feedback_buf), .CLKFBOUT(clk_feedback),
        .CLKOUT0(clk_raw), .LOCKED(locked), .PWRDWN(1'b0), .RST(1'b0)
    );

    (* ASYNC_REG = "TRUE" *) reg [3:0] reset_pipe = 0;
    always @(posedge clk or negedge locked) begin
        if (!locked) reset_pipe <= 0;
        else reset_pipe <= {reset_pipe[2:0], 1'b1};
    end
    // Keep asynchronous lock loss off BRAM enable/control combinational paths.
    reg resetn = 0;
    always @(posedge clk) resetn <= reset_pipe[3];
    wire [31:0] awaddr, wdata, araddr, rdata;
    wire [2:0] awprot, arprot;
    wire [3:0] wstrb;
    wire [1:0] bresp, rresp;
    wire awvalid, awready, wvalid, wready, bvalid, bready;
    wire arvalid, arready, rvalid, rready;
    wire req_valid, req_ready, req_write, rsp_valid, rsp_ready, rsp_error;
    wire [31:0] req_addr, req_wdata, rsp_rdata;
    wire [3:0] req_wstrb;

    jtag_axi_0 host (
        .aclk(clk), .aresetn(resetn),
        .m_axi_awaddr(awaddr), .m_axi_awprot(awprot),
        .m_axi_awvalid(awvalid), .m_axi_awready(awready),
        .m_axi_wdata(wdata), .m_axi_wstrb(wstrb),
        .m_axi_wvalid(wvalid), .m_axi_wready(wready),
        .m_axi_bresp(bresp), .m_axi_bvalid(bvalid), .m_axi_bready(bready),
        .m_axi_araddr(araddr), .m_axi_arprot(arprot),
        .m_axi_arvalid(arvalid), .m_axi_arready(arready),
        .m_axi_rdata(rdata), .m_axi_rresp(rresp),
        .m_axi_rvalid(rvalid), .m_axi_rready(rready)
    );
    axi_io_bridge io (
        .s_axi_aclk(clk), .s_axi_aresetn(resetn),
        .s_axi_awaddr(awaddr), .s_axi_awprot(awprot),
        .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(wstrb),
        .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(bready),
        .s_axi_araddr(araddr), .s_axi_arprot(arprot),
        .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rresp(rresp),
        .s_axi_rvalid(rvalid), .s_axi_rready(rready),
        .mem_req_valid(req_valid), .mem_req_ready(req_ready),
        .mem_req_write(req_write), .mem_req_addr(req_addr),
        .mem_req_wdata(req_wdata), .mem_req_wstrb(req_wstrb),
        .mem_rsp_valid(rsp_valid), .mem_rsp_ready(rsp_ready),
        .mem_rsp_rdata(rsp_rdata), .mem_rsp_error(rsp_error)
    );
    io_demo_ram storage (
        .clk(clk), .resetn(resetn),
        .req_valid(req_valid), .req_ready(req_ready), .req_write(req_write),
        .req_addr(req_addr), .req_wdata(req_wdata), .req_wstrb(req_wstrb),
        .rsp_valid(rsp_valid), .rsp_ready(rsp_ready),
        .rsp_rdata(rsp_rdata), .rsp_error(rsp_error)
    );
endmodule
