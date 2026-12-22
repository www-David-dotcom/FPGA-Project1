`timescale 1ns / 1ps

// the top level module that connects every block of DPU

// it exposes a generitc "external access port" to the activation buffer:
// ext_wr_*: native 8-lane write port
// ext_rd_*: native 16-lane read port

module dpu_top #(
    parameter MEM_DIR = "mem" // path to the weight files
)(
    input wire clk,
    input wire rst,

    input wire start,
    output wire busy,
    output wire done,

    // which layer is running right now
    output wire [2:0] current_layer,

    // external write port to the activation buffer
    input wire ext_wr_valid,
    output wire ext_wr_ready,
    input wire ext_wr_buffer, // 0 = A, 1 = B
    input wire [5:0] ext_wr_width, 
    input wire [143:0] ext_wr_addr, // 8 lanes * 18-bit address
    input wire [63:0] ext_wr_data, // 8 bytes
    input wire [7:0] ext_wr_mask, // which lanes are written

    // external read port from activation buffer
    input  wire ext_rd_valid,
    output wire ext_rd_ready,
    input  wire ext_rd_buffer, // 0 = A, 1 = B
    input  wire [5:0] ext_rd_width,
    input  wire [287:0] ext_rd_addr,   // 16 lanes * 18-bit address
    input  wire [15:0] ext_rd_zero,   // bit=1 means "return zero for this lane"
    output wire ext_rd_rsp_valid,
    output wire [127:0] ext_rd_rsp_data,

    output wire act_error,
    output wire wgt_error
);
    //controller wires
    wire ctrl_busy;
    wire ctrl_done;
    wire [2:0] ctrl_layer_index;

    wire [7:0] ctrl_in_h;
    wire [7:0] ctrl_in_w;
    wire [7:0] ctrl_in_channels;
    wire [7:0] ctrl_out_channels;
    wire [7:0] ctrl_out_h;
    wire [7:0] ctrl_out_w;
    wire [2:0] ctrl_kernel;
    wire [1:0] ctrl_stride;
    wire [2:0] ctrl_padding;
    wire [17:0] ctrl_input_base;
    wire [17:0] ctrl_weight_base;
    wire [7:0] ctrl_channel_base;
    wire [7:0] ctrl_tile_y;
    wire [7:0] ctrl_tile_x;
    wire [15:0] ctrl_position_base;

    wire [4:0] ctrl_shift;
    wire ctrl_relu;
    wire ctrl_src_buffer;
    wire ctrl_dst_buffer;

    wire ctrl_agu_start;
    wire agu_done;
    wire rw_done;
    wire pool_start;
    wire pool_done;
    wire pool_is_avg;

    assign busy = ctrl_busy;
    assign done = ctrl_done;
    assign current_layer = ctrl_layer_index;

    // AGU wires
    wire agu_req_valid;
    wire agu_req_ready;
    wire agu_req_first;
    wire agu_req_last;
    wire [287:0] agu_req_act_addr;
    wire [143:0] agu_req_wgt_addr;
    wire [15:0] agu_req_zero_vec;
    wire [15:0] agu_position_mask;
    wire [7:0] agu_channel_mask;
    wire agu_busy_unused;

    // wgt buffer wires
    wire wgt_req_valid;
    wire wgt_req_ready;
    wire wgt_rsp_valid;
    wire [63:0] wgt_rsp_data;

    // activation buffer wires
    wire act_rd_valid;
    wire act_rd_ready;
    wire act_rd_buffer;
    wire [5:0] act_rd_width;
    wire [287:0] act_rd_addr;
    wire [15:0] act_rd_zero;
    wire act_rsp_valid;
    wire [127:0] act_rsp_data;

    wire act_wr_valid;
    wire act_wr_ready;
    wire act_wr_buffer;
    wire [5:0] act_wr_width;
    wire [143:0] act_wr_addr;
    wire [63:0] act_wr_data;
    wire [7:0] act_wr_mask;

    // pooling wires
    wire pool_busy;
    wire pool_rd_valid;
    wire pool_rd_ready;
    wire pool_rd_buffer;
    wire[5:0] pool_rd_width;
    wire [287:0] pool_rd_addr;
    wire[15:0] pool_rd_zero;
    wire pool_wr_valid;
    wire pool_wr_ready;
    wire pool_wr_buffer;
    wire [5:0] pool_wr_width;
    wire [143:0] pool_wr_addr;
    wire [63:0] pool_wr_data;
    wire[7:0] pool_wr_mask;

    //pe array wires
    // activation_buffer read latency is 2 cycles; weight_buffer read latency
    // is 5 cycles. The activation response is delayed 3 cycles for the PE
    // path so that it aligns with the weight response.
    wire pe_in_valid;
    reg [2:0] act_rsp_valid_p;
    reg [127:0] act_rsp_data_p0;
    reg [127:0] act_rsp_data_p1;
    reg [127:0] act_rsp_data_p2;
    reg [4:0] pe_first_p;
    reg [4:0] pe_last_p;
    wire pe_out_valid;
    wire[4095:0] pe_out_sums;

    //result writer wires
    wire rw_in_ready_unused;
    wire rw_wr_valid;
    wire rw_wr_ready;
    wire rw_wr_buffer;
    wire [5:0] rw_wr_width;
    wire [143:0] rw_wr_addr;
    wire [63:0] rw_wr_data;
    wire [7:0] rw_wr_mask;

    // read port select
    // - external: when the model is idle
    // - pool: during a pooling layer
    // -agu: during all conv / fc layer
    wire sel_host_rd = (!ctrl_busy);
    wire sel_pool_rd = (ctrl_busy && pool_busy);
    wire sel_agu_rd = (ctrl_busy && !pool_busy);

    //read port mux: send the selected one to activation buffer
    reg act_rd_valid_mux;
    reg act_rd_buffer_mux;
    reg [5:0] act_rd_width_mux;
    reg [287:0] act_rd_addr_mux;
    reg [15:0] act_rd_zero_mux;
    assign act_rd_valid  = act_rd_valid_mux;
    assign act_rd_buffer = act_rd_buffer_mux;
    assign act_rd_width  = act_rd_width_mux;
    assign act_rd_addr   = act_rd_addr_mux;
    assign act_rd_zero   = act_rd_zero_mux;

    always @* begin
        act_rd_valid_mux = 1'b0;
        act_rd_buffer_mux = 1'b0;
        act_rd_width_mux = 6'd0;
        act_rd_addr_mux = 288'd0;
        act_rd_zero_mux = 16'hffff;

        if (sel_host_rd)begin
            act_rd_valid_mux = ext_rd_valid;
            act_rd_buffer_mux = ext_rd_buffer;
            act_rd_width_mux = ext_rd_width;
            act_rd_addr_mux = ext_rd_addr;
            act_rd_zero_mux = ext_rd_zero;
        end else if (sel_pool_rd) begin
            act_rd_valid_mux  = pool_rd_valid;
            act_rd_buffer_mux = pool_rd_buffer;
            act_rd_width_mux  = pool_rd_width;
            act_rd_addr_mux   = pool_rd_addr;
            act_rd_zero_mux   = pool_rd_zero;
        end else begin
            // valid is decided by both activation and weight buffer ready 
            // (because the same read beat must be accepted by both buffers together)
            act_rd_valid_mux  = agu_req_valid && wgt_req_ready;
            act_rd_buffer_mux = ctrl_src_buffer;
            act_rd_width_mux  = ctrl_in_w[5:0];
            act_rd_addr_mux   = agu_req_act_addr;
            act_rd_zero_mux   = agu_req_zero_vec;
        end
    end

    // external read handshake and response pipeline
    wire ext_rd_fire = (ext_rd_valid && ext_rd_ready);
    reg ext_rd_pending_q;
    reg ext_rd_pending_q2;
    assign ext_rd_ready = (sel_host_rd && act_rd_ready);
    assign ext_rd_rsp_valid = (ext_rd_pending_q2 && act_rsp_valid);
    assign ext_rd_rsp_data = act_rsp_data;

    // AGU <-> bugger handshake
    // one buffer valid is decided by the another buffer ready
    assign wgt_req_valid = (agu_req_valid && act_rd_ready && sel_agu_rd);
    // agu request is ready only if both buffers are ready
    assign agu_req_ready = (sel_agu_rd && act_rd_ready && wgt_req_ready); 

    // write port selects
    // - external: when idle
    // - pooling: while pooling is busy
    // - result_writer: during conv / fc layers
    wire sel_ext_wr = (!ctrl_busy);
    wire sel_pool_wr = (ctrl_busy && pool_busy);

    reg act_wr_valid_mux;
    reg act_wr_buffer_mux;
    reg [5:0] act_wr_width_mux;
    reg [143:0] act_wr_addr_mux;
    reg [63:0] act_wr_data_mux;
    reg [7:0] act_wr_mask_mux;

    assign act_wr_valid = act_wr_valid_mux;
    assign act_wr_buffer = act_wr_buffer_mux;
    assign act_wr_width = act_wr_width_mux;
    assign act_wr_addr = act_wr_addr_mux;
    assign act_wr_data = act_wr_data_mux;
    assign act_wr_mask = act_wr_mask_mux;

    always @* begin
        act_wr_valid_mux = 1'b0;
        act_wr_buffer_mux = 1'b0;
        act_wr_width_mux = 6'd0;
        act_wr_addr_mux = 144'd0;
        act_wr_data_mux = 64'd0;
        act_wr_mask_mux = 8'd0;

        if (sel_ext_wr) begin
            // External port owns the write port.
            act_wr_valid_mux = ext_wr_valid;
            act_wr_buffer_mux = ext_wr_buffer;
            act_wr_width_mux = ext_wr_width;
            act_wr_addr_mux = ext_wr_addr;
            act_wr_data_mux = ext_wr_data;
            act_wr_mask_mux = ext_wr_mask;
        end else if (sel_pool_wr) begin
            // Pooling module owns the write port.
            act_wr_valid_mux = pool_wr_valid;
            act_wr_buffer_mux = pool_wr_buffer;
            act_wr_width_mux = pool_wr_width;
            act_wr_addr_mux = pool_wr_addr;
            act_wr_data_mux = pool_wr_data;
            act_wr_mask_mux = pool_wr_mask;
        end else begin
            // result_writer owns the write port.
            act_wr_valid_mux = rw_wr_valid;
            act_wr_buffer_mux = rw_wr_buffer;
            act_wr_width_mux = rw_wr_width;
            act_wr_addr_mux = rw_wr_addr;
            act_wr_data_mux = rw_wr_data;
            act_wr_mask_mux = rw_wr_mask;
        end
    end

    assign ext_wr_ready  = sel_ext_wr && act_wr_ready;
    assign pool_wr_ready = sel_pool_wr && act_wr_ready;
    assign rw_wr_ready   = ctrl_busy && !pool_busy && act_wr_ready;
    assign pool_rd_ready = sel_pool_rd && act_rd_ready;

    // pipeline alignment for PE data/first/last flags
    // weight buffer response arrives 5 cycles after the request handshake;
    // activation response (2 cycles) is delayed by 3 more cycles to match.
    wire agu_req_fire = agu_req_valid && agu_req_ready;
    always @(posedge clk) begin
        if(rst) begin
            act_rsp_valid_p <= 3'd0;
            act_rsp_data_p0 <= 128'd0;
            act_rsp_data_p1 <= 128'd0;
            act_rsp_data_p2 <= 128'd0;
            pe_first_p <= 5'd0;
            pe_last_p <= 5'd0;
        end else begin
            act_rsp_valid_p <= {act_rsp_valid_p[1:0], act_rsp_valid};
            act_rsp_data_p0 <= act_rsp_data;
            act_rsp_data_p1 <= act_rsp_data_p0;
            act_rsp_data_p2 <= act_rsp_data_p1;
            pe_first_p <= {pe_first_p[3:0], (agu_req_fire ? agu_req_first : 1'b0)};
            pe_last_p  <= {pe_last_p[3:0],  (agu_req_fire ? agu_req_last  : 1'b0)};
        end
    end
    assign pe_in_valid = (act_rsp_valid_p[2] && wgt_rsp_valid);

    // external read pending pipeline (activation buffer read latency is 2)
    always @(posedge clk) begin
        if(rst) begin
            ext_rd_pending_q <= 1'b0;
            ext_rd_pending_q2 <= 1'b0;
        end else begin
            ext_rd_pending_q <= ext_rd_fire;
            ext_rd_pending_q2 <= ext_rd_pending_q;
        end
    end

    // instantiate all the components
    dpu_controller #(
        .OC_LANES(8),
        .POS_LANES(16),
        .ADDR_WIDTH(18)
    ) u_controller (
        .clk(clk),
        .rst(rst),
        .start(start),
        .busy(ctrl_busy),
        .done(ctrl_done),
        .layer_index(ctrl_layer_index),

        .cfg_in_h(ctrl_in_h),
        .cfg_in_w(ctrl_in_w),
        .cfg_in_channels(ctrl_in_channels),
        .cfg_out_channels(ctrl_out_channels),
        .cfg_out_h(ctrl_out_h),
        .cfg_out_w(ctrl_out_w),
        .cfg_kernel(ctrl_kernel),
        .cfg_stride(ctrl_stride),
        .cfg_padding(ctrl_padding),
        .cfg_input_base(ctrl_input_base),
        .cfg_weight_base(ctrl_weight_base),
        .cfg_channel_base(ctrl_channel_base),
        .cfg_tile_y(ctrl_tile_y),
        .cfg_tile_x(ctrl_tile_x),
        .cfg_position_base(ctrl_position_base),
        .cfg_shift(ctrl_shift),
        .cfg_relu(ctrl_relu),
        .src_buffer(ctrl_src_buffer),
        .dst_buffer(ctrl_dst_buffer),

        .agu_start(ctrl_agu_start),
        .agu_done(agu_done),
        .rw_done(rw_done),
        .pool_start(pool_start),
        .pool_done(pool_done),
        .pool_is_avg(pool_is_avg)
    );
    agu #(
        .OC_LANES(8),
        .POS_LANES(16),
        .ADDR_WIDTH(18)
    ) u_agu (
        .clk(clk),
        .rst(rst),
        .start(ctrl_agu_start),

        .cfg_in_h(ctrl_in_h),
        .cfg_in_w(ctrl_in_w),
        .cfg_in_channels(ctrl_in_channels),
        .cfg_out_channels(ctrl_out_channels),
        .cfg_out_h(ctrl_out_h),
        .cfg_out_w(ctrl_out_w),
        .cfg_kernel(ctrl_kernel),
        .cfg_stride(ctrl_stride),
        .cfg_padding(ctrl_padding),
        .cfg_input_base(ctrl_input_base),
        .cfg_weight_base(ctrl_weight_base),
        .cfg_channel_base(ctrl_channel_base),
        .cfg_tile_y(ctrl_tile_y),
        .cfg_tile_x(ctrl_tile_x),

        .busy(agu_busy_unused),
        .done(agu_done),
        .req_valid(agu_req_valid),
        .req_ready(agu_req_ready),
        .req_first(agu_req_first),
        .req_last(agu_req_last),
        .req_act_addr(agu_req_act_addr),
        .req_wgt_addr(agu_req_wgt_addr),
        .req_zero(agu_req_zero_vec),
        .position_mask(agu_position_mask),
        .channel_mask(agu_channel_mask)
    );
    weight_buffer #(
        .MEM_DIR(MEM_DIR)
    ) u_weight_buffer (
        .clk(clk),
        .rst(rst),
        .req_valid(wgt_req_valid),
        .req_ready(wgt_req_ready),
        .req_addr(agu_req_wgt_addr),
        .req_mask(agu_channel_mask),
        .rsp_valid(wgt_rsp_valid),
        .rsp_data(wgt_rsp_data),
        .address_error(wgt_error)
    );
    activation_buffer u_activation_buffer (
        .clk(clk),
        .rst(rst),

        .rd_valid(act_rd_valid),
        .rd_ready(act_rd_ready),
        .rd_buffer(act_rd_buffer),
        .rd_width(act_rd_width),
        .rd_addr(act_rd_addr),
        .rd_zero(act_rd_zero),
        .rsp_valid(act_rsp_valid),
        .rsp_data(act_rsp_data),

        .wr_valid(act_wr_valid),
        .wr_ready(act_wr_ready),
        .wr_buffer(act_wr_buffer),
        .wr_width(act_wr_width),
        .wr_addr(act_wr_addr),
        .wr_data(act_wr_data),
        .wr_mask(act_wr_mask),

        .access_error(act_error)
    );
    pooling u_pooling (
        .clk(clk),
        .rst(rst),
        .start(pool_start),
        .busy(pool_busy),
        .done(pool_done),

        .cfg_in_h(ctrl_in_h),
        .cfg_in_w(ctrl_in_w),
        .cfg_in_channels(ctrl_in_channels),
        .cfg_out_h(ctrl_out_h),
        .cfg_out_w(ctrl_out_w),
        .cfg_stride(ctrl_stride),
        .cfg_src_buffer(ctrl_src_buffer),
        .cfg_dst_buffer(ctrl_dst_buffer),
        .cfg_is_avg(pool_is_avg),

        .rd_valid(pool_rd_valid),
        .rd_ready(pool_rd_ready),
        .rd_buffer(pool_rd_buffer),
        .rd_width(pool_rd_width),
        .rd_addr(pool_rd_addr),
        .rd_zero(pool_rd_zero),
        .rsp_valid(act_rsp_valid),
        .rsp_data(act_rsp_data),

        .wr_valid(pool_wr_valid),
        .wr_ready(pool_wr_ready),
        .wr_buffer(pool_wr_buffer),
        .wr_width(pool_wr_width),
        .wr_addr(pool_wr_addr),
        .wr_data(pool_wr_data),
        .wr_mask(pool_wr_mask)
    );
    pe_array #(
        .OC_LANES(8),
        .POS_LANES(16)
    ) u_pe_array (
        .clk(clk),
        .rst(rst),
        .in_valid(pe_in_valid),
        .in_first(pe_first_p[4]),
        .in_last(pe_last_p[4]),
        .in_channel_mask(agu_channel_mask),
        .in_position_mask(agu_position_mask),
        .in_activations(act_rsp_data_p2),
        .in_weights(wgt_rsp_data),
        .out_valid(pe_out_valid),
        .out_sums(pe_out_sums)
    );
    result_writer u_result_writer (
        .clk(clk),
        .rst(rst),
        .in_valid(pe_out_valid),
        .in_ready(rw_in_ready_unused),
        .in_sums(pe_out_sums),
        .in_channel_mask(agu_channel_mask),
        .in_position_mask(agu_position_mask),

        .cfg_out_h(ctrl_out_h),
        .cfg_out_w(ctrl_out_w),
        .cfg_channel_base(ctrl_channel_base),
        .cfg_position_base(ctrl_position_base),
        .cfg_buffer(ctrl_dst_buffer),
        .cfg_shift(ctrl_shift),
        .cfg_relu(ctrl_relu),

        .busy(),
        .done(rw_done),
        .wr_valid(rw_wr_valid),
        .wr_ready(rw_wr_ready),
        .wr_buffer(rw_wr_buffer),
        .wr_width(rw_wr_width),
        .wr_addr(rw_wr_addr),
        .wr_data(rw_wr_data),
        .wr_mask(rw_wr_mask)
    );
endmodule