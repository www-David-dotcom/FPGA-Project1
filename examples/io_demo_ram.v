`timescale 1ns / 1ps

// Test storage only; the accelerator must supply its own banked memory backend.
module io_demo_ram #(
    parameter integer ADDR_WIDTH = 32,
    parameter integer RAM_ADDR_WIDTH = 12
)(
    input wire clk,
    input wire resetn,
    input wire req_valid,
    output wire req_ready,
    input wire req_write,
    input wire [ADDR_WIDTH-1:0] req_addr,
    input wire [31:0] req_wdata,
    input wire [3:0] req_wstrb,
    output reg rsp_valid,
    input wire rsp_ready,
    output reg [31:0] rsp_rdata,
    output reg rsp_error
);
    (* ram_style = "block" *) reg [31:0] ram [0:(1 << (RAM_ADDR_WIDTH-2))-1];
    wire address_ok = ((req_addr >> RAM_ADDR_WIDTH) == 0) && (req_addr[1:0] == 0);
    wire [RAM_ADDR_WIDTH-3:0] word_index = req_addr[RAM_ADDR_WIDTH-1:2];
    assign req_ready = resetn && (!rsp_valid || rsp_ready);
    integer lane;

    always @(posedge clk) begin
        if (!resetn) begin
            rsp_valid <= 0;
            rsp_error <= 0;
        end else begin
            if (rsp_valid && rsp_ready) rsp_valid <= 0;
            if (req_valid && req_ready) begin
                rsp_valid <= 1;
                rsp_error <= !address_ok;
            end
        end
    end

    // Keep reset off the RAM data path so Vivado can infer a block RAM.
    always @(posedge clk) begin
        if (req_valid && req_ready) begin
            if (address_ok) begin
                rsp_rdata <= ram[word_index];
                if (req_write) begin
                    for (lane = 0; lane < 4; lane = lane + 1)
                        if (req_wstrb[lane])
                            ram[word_index][8*lane +: 8] <= req_wdata[8*lane +: 8];
                end
            end else rsp_rdata <= 0;
        end
    end
endmodule
