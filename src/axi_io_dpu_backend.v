`timescale 1ns / 1ps

// AXI IO bridge backend for the DPU.
//
// The IO bridge (axi_io_bridge.v) issues 32-bit word requests on mem_req_*.
// The DPU (dpu_top.v) exposes a byte-wide host port through dpu_io_adapter.v.
// This backend serializes each 32-bit word access into four byte accesses
// (little-endian) and provides a small control/status register.
//
// Byte address map (word addresses are always 4-byte aligned):
//   0x0000_0000 .. 0x0000_03FF  input image in activation buffer B,
//                               buffer width = 32 (matches AGU conv1 input)
//   0x0001_0000 .. 0x0001_000F  FC result in activation buffer A,
//                               buffer width = 1  (10 result bytes at +0..+9)
//   0x0002_0000                 control / status register
//
// Control register (write, only WSTRB[0] is used):
//   bit 0 = 1 : start the whole network (ignored with SLVERR if already busy)
//   bit 1 = 1 : clear the sticky done bit
//
// Status register (read):
//   bit 0     : busy
//   bit 1     : done (sticky until the next start or clear)
//   bit 4:2   : current layer index
//   bit 5     : activation buffer access error (sticky)
//   bit 6     : weight buffer address error (sticky)
//
// The built-in bridge status register at address 0xffff_fffc is handled
// inside axi_io_bridge.v and never reaches this backend.

module axi_io_dpu_backend #(
    parameter MEM_DIR = "mem"
)(
    input wire clk,
    input wire resetn,

    input wire req_valid,
    output wire req_ready,
    input wire req_write,
    input wire [31:0] req_addr,
    input wire [31:0] req_wdata,
    input wire [3:0] req_wstrb,

    output reg rsp_valid,
    input wire rsp_ready,
    output reg [31:0] rsp_rdata,
    output reg rsp_error
);
    localparam [31:0] INPUT_BASE  = 32'h0000_0000;
    localparam [31:0] INPUT_END   = 32'h0000_0400; // 1024 bytes
    localparam [31:0] OUTPUT_BASE = 32'h0001_0000;
    localparam [31:0] OUTPUT_END  = 32'h0001_0010; // 16 bytes (10 + padding)
    localparam [31:0] CTRL_ADDR   = 32'h0002_0000;

    localparam [2:0] S_IDLE    = 3'd0;
    localparam [2:0] S_WR      = 3'd1;
    localparam [2:0] S_RD_REQ  = 3'd2;
    localparam [2:0] S_RD_WAIT = 3'd3;
    localparam [2:0] S_RESP    = 3'd4;

    reg [2:0] state;
    reg [1:0] lane;
    reg buf_q;
    reg [5:0] width_q;
    reg [14:0] local_addr_q;
    reg [31:0] wdata_q;
    reg [3:0] wstrb_q;
    reg [31:0] rdata_q;
    reg start_q;
    reg done_sticky;

    // ---- host-side byte interface (through dpu_io_adapter) ----
    wire host_wr_valid;
    wire host_wr_ready;
    reg [7:0] wr_byte;
    wire host_rd_valid;
    wire host_rd_ready;
    wire host_rd_rsp_valid;
    wire [7:0] host_rd_data;

    // ext_* ports between adapter and dpu_top
    wire ext_wr_valid;
    wire ext_wr_ready;
    wire ext_wr_buffer;
    wire [5:0] ext_wr_width;
    wire [143:0] ext_wr_addr;
    wire [63:0] ext_wr_data;
    wire [7:0] ext_wr_mask;

    wire ext_rd_valid;
    wire ext_rd_ready;
    wire ext_rd_buffer;
    wire [5:0] ext_rd_width;
    wire [287:0] ext_rd_addr;
    wire [15:0] ext_rd_zero;
    wire ext_rd_rsp_valid;
    wire [127:0] ext_rd_rsp_data;

    // DPU status
    wire dpu_busy;
    wire dpu_done;
    wire [2:0] dpu_current_layer;
    wire dpu_act_error;
    wire dpu_wgt_error;

    wire [14:0] cur_addr = local_addr_q + {13'd0, lane};

    assign host_wr_valid = (state == S_WR) && wstrb_q[lane];
    assign host_rd_valid = (state == S_RD_REQ);

    always @* begin
        case (lane)
            2'd0: wr_byte = wdata_q[7:0];
            2'd1: wr_byte = wdata_q[15:8];
            2'd2: wr_byte = wdata_q[23:16];
            default: wr_byte = wdata_q[31:24];
        endcase
    end

    dpu_io_adapter u_adapter (
        .host_wr_valid(host_wr_valid),
        .host_wr_ready(host_wr_ready),
        .host_wr_buffer(buf_q),
        .host_wr_width(width_q),
        .host_wr_addr(cur_addr),
        .host_wr_data(wr_byte),

        .host_rd_valid(host_rd_valid),
        .host_rd_ready(host_rd_ready),
        .host_rd_buffer(buf_q),
        .host_rd_width(width_q),
        .host_rd_addr(cur_addr),
        .host_rd_rsp_valid(host_rd_rsp_valid),
        .host_rd_data(host_rd_data),

        .ext_wr_valid(ext_wr_valid),
        .ext_wr_ready(ext_wr_ready),
        .ext_wr_buffer(ext_wr_buffer),
        .ext_wr_width(ext_wr_width),
        .ext_wr_addr(ext_wr_addr),
        .ext_wr_data(ext_wr_data),
        .ext_wr_mask(ext_wr_mask),

        .ext_rd_valid(ext_rd_valid),
        .ext_rd_ready(ext_rd_ready),
        .ext_rd_buffer(ext_rd_buffer),
        .ext_rd_width(ext_rd_width),
        .ext_rd_addr(ext_rd_addr),
        .ext_rd_zero(ext_rd_zero),
        .ext_rd_rsp_valid(ext_rd_rsp_valid),
        .ext_rd_rsp_data(ext_rd_rsp_data)
    );

    dpu_top #(
        .MEM_DIR(MEM_DIR)
    ) u_dpu_top (
        .clk(clk),
        .rst(~resetn),
        .start(start_q),
        .busy(dpu_busy),
        .done(dpu_done),
        .current_layer(dpu_current_layer),

        .ext_wr_valid(ext_wr_valid),
        .ext_wr_ready(ext_wr_ready),
        .ext_wr_buffer(ext_wr_buffer),
        .ext_wr_width(ext_wr_width),
        .ext_wr_addr(ext_wr_addr),
        .ext_wr_data(ext_wr_data),
        .ext_wr_mask(ext_wr_mask),

        .ext_rd_valid(ext_rd_valid),
        .ext_rd_ready(ext_rd_ready),
        .ext_rd_buffer(ext_rd_buffer),
        .ext_rd_width(ext_rd_width),
        .ext_rd_addr(ext_rd_addr),
        .ext_rd_zero(ext_rd_zero),
        .ext_rd_rsp_valid(ext_rd_rsp_valid),
        .ext_rd_rsp_data(ext_rd_rsp_data),

        .act_error(dpu_act_error),
        .wgt_error(dpu_wgt_error)
    );

    assign req_ready = (state == S_IDLE) && !rsp_valid;

    wire in_input  = (req_addr >= INPUT_BASE)  && (req_addr < INPUT_END);
    wire in_output = (req_addr >= OUTPUT_BASE) && (req_addr < OUTPUT_END);
    wire is_ctrl   = (req_addr == CTRL_ADDR);

    always @(posedge clk) begin
        if (!resetn) begin
            state <= S_IDLE;
            lane <= 2'd0;
            buf_q <= 1'b0;
            width_q <= 6'd1;
            local_addr_q <= 15'd0;
            wdata_q <= 32'd0;
            wstrb_q <= 4'd0;
            rdata_q <= 32'd0;
            start_q <= 1'b0;
            done_sticky <= 1'b0;
            rsp_valid <= 1'b0;
            rsp_rdata <= 32'd0;
            rsp_error <= 1'b0;
        end else begin
            start_q <= 1'b0;
            if (rsp_valid && rsp_ready)
                rsp_valid <= 1'b0;
            if (dpu_done)
                done_sticky <= 1'b1;

            case (state)
                S_IDLE: begin
                    if (req_valid && req_ready) begin
                        rsp_error <= 1'b0;
                        rsp_rdata <= 32'd0;
                        wdata_q <= req_wdata;
                        wstrb_q <= req_wstrb;
                        lane <= 2'd0;

                        if (is_ctrl) begin
                            if (req_write) begin
                                if (req_wstrb[0] && req_wdata[0]) begin
                                    if (dpu_busy || start_q) begin
                                        rsp_error <= 1'b1;
                                    end else begin
                                        start_q <= 1'b1;
                                        done_sticky <= 1'b0;
                                    end
                                end else if (req_wstrb[0] && req_wdata[1]) begin
                                    done_sticky <= 1'b0;
                                end
                            end else begin
                                rsp_rdata <= {25'd0, dpu_wgt_error, dpu_act_error,
                                              dpu_current_layer, done_sticky, dpu_busy};
                            end
                            rsp_valid <= 1'b1;
                            state <= S_RESP;
                        end else if (in_input || in_output) begin
                            if (dpu_busy || start_q) begin
                                rsp_error <= 1'b1;
                                rsp_valid <= 1'b1;
                                state <= S_RESP;
                            end else begin
                                // input: buffer B (1), width 32
                                // output: buffer A (0), width 1
                                buf_q <= in_input;
                                width_q <= in_input ? 6'd32 : 6'd1;
                                if (in_input)
                                    local_addr_q <= req_addr[14:0];
                                else
                                    local_addr_q <= req_addr - OUTPUT_BASE;
                                if (req_write)
                                    state <= S_WR;
                                else
                                    state <= S_RD_REQ;
                            end
                        end else begin
                            rsp_error <= 1'b1;
                            rsp_valid <= 1'b1;
                            state <= S_RESP;
                        end
                    end
                end

                S_WR: begin
                    if (!wstrb_q[lane] || host_wr_ready) begin
                        if (lane == 2'd3) begin
                            rsp_valid <= 1'b1;
                            state <= S_RESP;
                        end else begin
                            lane <= lane + 2'd1;
                        end
                    end
                end

                S_RD_REQ: begin
                    if (host_rd_ready)
                        state <= S_RD_WAIT;
                end

                S_RD_WAIT: begin
                    if (host_rd_rsp_valid) begin
                        case (lane)
                            2'd0: rdata_q[7:0]   <= host_rd_data;
                            2'd1: rdata_q[15:8]  <= host_rd_data;
                            2'd2: rdata_q[23:16] <= host_rd_data;
                            default: ;
                        endcase
                        if (lane == 2'd3) begin
                            rsp_rdata <= {host_rd_data, rdata_q[23:0]};
                            rsp_valid <= 1'b1;
                            state <= S_RESP;
                        end else begin
                            lane <= lane + 2'd1;
                            state <= S_RD_REQ;
                        end
                    end
                end

                S_RESP: begin
                    if (rsp_ready)
                        state <= S_IDLE;
                end

                default: state <= S_IDLE;
            endcase
        end
    end
endmodule
