`timescale 1ns / 1ps

module axi_io_bridge #(
    parameter integer ADDR_WIDTH = 32
)(
    input wire s_axi_aclk,
    input wire s_axi_aresetn,
    input wire [ADDR_WIDTH-1:0] s_axi_awaddr,
    input wire [2:0] s_axi_awprot,
    input wire s_axi_awvalid,
    output wire s_axi_awready,
    input wire [31:0] s_axi_wdata,
    input wire [3:0] s_axi_wstrb,
    input wire s_axi_wvalid,
    output wire s_axi_wready,
    output reg [1:0] s_axi_bresp,
    output reg s_axi_bvalid,
    input wire s_axi_bready,
    input wire [ADDR_WIDTH-1:0] s_axi_araddr,
    input wire [2:0] s_axi_arprot,
    input wire s_axi_arvalid,
    output wire s_axi_arready,
    output reg [31:0] s_axi_rdata,
    output reg [1:0] s_axi_rresp,
    output reg s_axi_rvalid,
    input wire s_axi_rready,

    output wire mem_req_valid,
    input wire mem_req_ready,
    output reg mem_req_write,
    output reg [ADDR_WIDTH-1:0] mem_req_addr,
    output reg [31:0] mem_req_wdata,
    output reg [3:0] mem_req_wstrb,
    input wire mem_rsp_valid,
    output wire mem_rsp_ready,
    input wire [31:0] mem_rsp_rdata,
    input wire mem_rsp_error
);
    localparam IDLE = 2'd0, REQUEST = 2'd1, RESPONSE = 2'd2;
    localparam [ADDR_WIDTH-1:0] STATUS_ADDR = {ADDR_WIDTH{1'b1}} - 3;
    reg [1:0] state;
    reg fault;
    reg aw_pending, w_pending, ar_pending;
    reg [ADDR_WIDTH-1:0] awaddr_q, araddr_q;
    reg [31:0] wdata_q;
    reg [3:0] wstrb_q;
    wire write_active = (state != IDLE) && mem_req_write;
    wire read_active = (state != IDLE) && !mem_req_write;

    // AXI write address and data may arrive in either order.
    assign s_axi_awready = s_axi_aresetn && !aw_pending && !s_axi_bvalid && !write_active;
    assign s_axi_wready = s_axi_aresetn && !w_pending && !s_axi_bvalid && !write_active;
    assign s_axi_arready = s_axi_aresetn && !ar_pending && !s_axi_rvalid && !read_active;
    assign mem_req_valid = s_axi_aresetn && (state == REQUEST);
    assign mem_rsp_ready = s_axi_aresetn && (state == RESPONSE);

    always @(posedge s_axi_aclk) begin
        if (!s_axi_aresetn) begin
            state <= IDLE;
            fault <= 0;
            aw_pending <= 0;
            w_pending <= 0;
            ar_pending <= 0;
            awaddr_q <= 0;
            araddr_q <= 0;
            wdata_q <= 0;
            wstrb_q <= 0;
            s_axi_bresp <= 0;
            s_axi_bvalid <= 0;
            s_axi_rdata <= 0;
            s_axi_rresp <= 0;
            s_axi_rvalid <= 0;
            mem_req_write <= 0;
            mem_req_addr <= 0;
            mem_req_wdata <= 0;
            mem_req_wstrb <= 0;
        end else begin
            if (s_axi_bvalid && s_axi_bready) s_axi_bvalid <= 0;
            if (s_axi_rvalid && s_axi_rready) s_axi_rvalid <= 0;
            if (s_axi_awvalid && s_axi_awready) begin
                aw_pending <= 1;
                awaddr_q <= s_axi_awaddr;
            end
            if (s_axi_wvalid && s_axi_wready) begin
                w_pending <= 1;
                wdata_q <= s_axi_wdata;
                wstrb_q <= s_axi_wstrb;
            end
            if (s_axi_arvalid && s_axi_arready) begin
                ar_pending <= 1;
                araddr_q <= s_axi_araddr;
            end

            case (state)
                IDLE: begin
                    if (aw_pending && w_pending) begin
                        aw_pending <= 0;
                        w_pending <= 0;
                        if (awaddr_q[1:0] != 0) begin
                            s_axi_bresp <= 2'b10;
                            s_axi_bvalid <= 1;
                            fault <= 1;
                        end else if (awaddr_q == STATUS_ADDR) begin
                            if (wstrb_q[0] && wdata_q[0]) fault <= 0;
                            s_axi_bresp <= 0;
                            s_axi_bvalid <= 1;
                        end else begin
                            mem_req_write <= 1;
                            mem_req_addr <= awaddr_q;
                            mem_req_wdata <= wdata_q;
                            mem_req_wstrb <= wstrb_q;
                            state <= REQUEST;
                        end
                    end else if (ar_pending) begin
                        ar_pending <= 0;
                        if (araddr_q[1:0] != 0) begin
                            s_axi_rdata <= 0;
                            s_axi_rresp <= 2'b10;
                            s_axi_rvalid <= 1;
                            fault <= 1;
                        end else if (araddr_q == STATUS_ADDR) begin
                            s_axi_rdata <= {16'h494f, 8'h01, 7'd0, fault};
                            s_axi_rresp <= 0;
                            s_axi_rvalid <= 1;
                        end else begin
                            mem_req_write <= 0;
                            mem_req_addr <= araddr_q;
                            mem_req_wdata <= 0;
                            mem_req_wstrb <= 0;
                            state <= REQUEST;
                        end
                    end
                end
                REQUEST: if (mem_req_ready) state <= RESPONSE;
                RESPONSE: if (mem_rsp_valid) begin
                    if (mem_rsp_error) fault <= 1;
                    if (mem_req_write) begin
                        s_axi_bresp <= mem_rsp_error ? 2'b10 : 2'b00;
                        s_axi_bvalid <= 1;
                    end else begin
                        s_axi_rdata <= mem_rsp_rdata;
                        s_axi_rresp <= mem_rsp_error ? 2'b10 : 2'b00;
                        s_axi_rvalid <= 1;
                    end
                    state <= IDLE;
                end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
