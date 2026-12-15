`timescale 1ns / 1ps

// only 1 bute per handshake is supported (for the tb side)
// write: use lane 0 of the 8-lane write port
// read: use lane 0 of the 17-lane read port, all other lanes return 0

module dpu_io_adapter(
    input wire host_wr_valid,
    output wire host_wr_ready,
    input wire host_wr_buffer, // 0 = A, 1 = B
    input wire [5:0] host_wr_width,
    input wire [14:0] host_wr_addr,
    input wire [7:0] host_wr_data,

    input wire host_rd_valid,
    output wire host_rd_ready,
    input wire host_rd_buffer, // 0 = A, 1 = B
    input wire [5:0] host_rd_width,
    input wire [14:0] host_rd_addr,
    output wire host_rd_rsp_valid,
    output wire [7:0] host_rd_data,

    // 8-lane write port to dpu_top.ext_wr_*
    output wire ext_wr_valid,
    input wire ext_wr_ready,
    output wire ext_wr_buffer,
    output wire [5:0] ext_wr_width,
    output wire [143:0] ext_wr_addr,
    output wire [63:0] ext_wr_data,
    output wire [7:0] ext_wr_mask,

    // 8-lane read port to dpu_top.ext_rd_*
    output wire ext_rd_valid,
    input wire ext_rd_ready,
    output wire ext_rd_buffer,
    output wire [5:0] ext_rd_width,
    output wire [287:0] ext_rd_addr,
    output wire [15:0] ext_rd_zero,
    input wire ext_rd_rsp_valid,
    input wire [127:0] ext_rd_rsp_data,
);
    // write path: one byte -> lane 0 of the 8-lane write port
    assign ext_wr_valid = host_wr_valid;
    assign host_wr_ready = ext_wr_ready;
    assign ext_wr_buffer = host_wr_buffer;
    assign ext_wr_width = host_wr_width;
    
    // only zero 0 has a real address, the other 7 lanes are zero
    // so 144 bits total = 126 zero bits + lane 0
    assign ext_wr_addr = {126'd0, 3'd0, host_wr_addr};
    // only lane 0 has a real data byte
    assign ext_wr_data = {56'd0, host_wr_data};
    // only write lane 0
    assign ext_wr_mask = 8'h01;

    // read path: one byte -> lane 0 of the 16-lane read port
    assign ext_rd_valid = host_rd_valid;
    assign host_rd_ready = ext_rd_ready;
    assign ext_rd_buffer = host_rd_buffer;
    assign ext_rd_width = host_rd_width;

    // lane 0 address; other lanes are 0
    // so 288 bits = 270 zero bits + 18 bit lane 0
    assign ext_rd_addr = {270'd0, 3'd0, host_rd_addr};

    // lane 0 is 0, other should return 1
    assign ext_rd_zero = 16'hfffe;
    // dpu top returns 16 bytes, we only use lane 0
    assign host_rd_rsp_valid = ext_rd_rsp_valid;
    assign host_rd_data = ext_rd_rsp_data[7:0];
endmodule