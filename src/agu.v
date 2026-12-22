`timescale 1ns / 1ps

// address generation unit
// generates reading addresses. the buffers receive these adresses and return the actual values
// one invocation handles one tile (OC_LANES output channels * POS_LANES output positions)
// the controller starts another tile after this one finishes

// data layout is:
// activation : in_channel -> y -> x
// weights : out_channel -> in_channel -> ky -> kx

module agu #(
    parameter integer OC_LANES = 8,
    parameter integer POS_LANES = 16,
    parameter integer ADDR_WIDTH = 18
)(
    input wire clk,
    input wire rst,
    input wire start, // configuration inputs are captured on this rising edge

    // layer configuration
    input wire [7:0] cfg_in_h,
    input wire [7:0] cfg_in_w,
    input wire [7:0] cfg_in_channels,
    input wire [7:0] cfg_out_channels,
    input wire [7:0] cfg_out_h,
    input wire [7:0] cfg_out_w,
    input wire [2:0] cfg_kernel,
    input wire [1:0] cfg_stride,
    input wire [2:0] cfg_padding,

    // starting address of the layer's input & weight data
    input wire [ADDR_WIDTH-1:0] cfg_input_base,
    input wire [ADDR_WIDTH-1:0] cfg_weight_base,
    // first output channel handled by this tile
    input wire [7:0] cfg_channel_base,
    //first output position handled by this tile
    input wire [7:0] cfg_tile_y,
    input wire [7:0] cfg_tile_x,

    output reg busy,
    output reg done, // the final read request was accepted

    // a request is accepted at a rising edge only when req_valid & req_ready == 1
    output wire req_valid,
    input wire req_ready, // comes from the buffer. It means that the read request can be accepted

    // first & final request
    output wire req_first,
    output wire req_last,

    // activation lane p index -> p * ADDR_WIDTH +: ADDRE_WIDTH
    // weight lane m index -> m * ADDR_WIDTH +: ADDR_WIDTH
    output reg [POS_LANES * ADDR_WIDTH - 1 : 0] req_act_addr,
    output reg [OC_LANES * ADDR_WIDTH - 1 : 0] req_wgt_addr,

    // if req_zero[p] = 1 then it means let the buffer return 0
    // handles padding
    output reg [POS_LANES - 1 : 0] req_zero,

    // masks identify actual output positions/channels
    // 1 means this place exists (not returning zero)
    // manages the case that the last tile is not full
    output reg [POS_LANES - 1 : 0] position_mask,
    output reg [OC_LANES - 1 : 0] channel_mask
);
    integer h_q, w_q, cin_q, kernel_q;
    // current input channel, kernel row, and kernal column
    integer ic, ky, kx;

    // plane_q = input height * input width
    integer plane_q;
    // channel offset q = ic *plane_q
    integer channel_offset_q;
    // kernel offset q = ky * input_width + kx
    integer kernel_offset_q;

    // for output position (oy, ox)
    // (origin_y, origin_x) is where the input computation start
    // origin_y = oy * stride - padding
    // origin_x = ox * stride - padding
    // small signed values (at most about +/- 100)
    reg signed [11:0] origin_y_q [0:POS_LANES - 1];
    reg signed [11:0] origin_x_q [0:POS_LANES - 1];

    // precomputed flattened origin once per tile (only low ADDR_WIDTH bits are used)
    reg [17:0] input_start_q [0:POS_LANES - 1];
    // each output channel lane has its own weight address
    reg [ADDR_WIDTH - 1 : 0] weight_addr_q [0: OC_LANES - 1];

    // ---------------------------------------------------------------
    // Tile setup pipeline
    // The tile initialization used to compute all 16 positions in one
    // combinational loop with a serial row/col chain.  It is now split
    // into 4 short stages after capturing the configuration:
    //   INIT1: lane (row,col), position/channel masks, plane size, k^2
    //   INIT2: origin_y/origin_x per lane, weight count per channel
    //   INIT3: input_start per lane, weight channel offsets
    //   INIT4: weight addresses
    // ---------------------------------------------------------------
    localparam [2:0] S_IDLE  = 3'd0;
    localparam [2:0] S_INIT1 = 3'd1;
    localparam [2:0] S_INIT2 = 3'd2;
    localparam [2:0] S_INIT3 = 3'd3;
    localparam [2:0] S_INIT4 = 3'd4;
    localparam [2:0] S_RUN   = 3'd5;
    reg [2:0] init_state;
    reg init_done;

    // captured tile configuration
    reg [7:0] in_h_r, in_w_r, in_channels_r, out_channels_r, out_h_r, out_w_r;
    reg [2:0] kernel_r;
    reg [1:0] stride_r;
    reg [2:0] padding_r;
    reg [17:0] input_base_r, weight_base_r;
    reg [7:0] channel_base_r, tile_y_r, tile_x_r;

    reg [7:0] row_q [0:POS_LANES - 1];
    reg [7:0] col_q [0:POS_LANES - 1];
    reg [5:0] kernel_sq_q;
    reg [13:0] weight_count_q;
    reg [17:0] weight_prod_q [0:OC_LANES - 1];

    function [3:0] log2_pow2;
        input [7:0] w;
        begin
            case (w)
                8'd32: log2_pow2 = 4'd5;
                8'd16: log2_pow2 = 4'd4;
                8'd8:  log2_pow2 = 4'd3;
                8'd4:  log2_pow2 = 4'd2;
                8'd2:  log2_pow2 = 4'd1;
                default: log2_pow2 = 4'd0;
            endcase
        end
    endfunction

    wire [3:0] out_w_shift = log2_pow2(out_w_r);
    wire [7:0] out_w_mask = out_w_r - 8'd1;
    wire [17:0] width_bits = {10'd0, in_w_r};

    wire [15:0] lane_valid;
    wire [7:0] lane_row [0:POS_LANES - 1];
    wire [7:0] lane_col [0:POS_LANES - 1];
    wire signed [11:0] lane_y0 [0:POS_LANES - 1];
    wire signed [11:0] lane_x0 [0:POS_LANES - 1];
    wire [17:0] lane_input_start [0:POS_LANES - 1];

    genvar gl;
    generate
        for (gl = 0; gl < POS_LANES; gl = gl + 1) begin: gen_lane_setup
            wire [7:0] pos_sum;
            wire signed [11:0] row_s;
            wire signed [11:0] col_s;
            wire signed [11:0] stride_s;
            wire signed [11:0] pad_s;
            wire [17:0] y0_bits;
            wire [17:0] x0_bits;
            wire [17:0] yprod;

            assign pos_sum = tile_x_r + gl;
            assign lane_row[gl] = tile_y_r + (pos_sum >> out_w_shift);
            assign lane_col[gl] = pos_sum & out_w_mask;
            assign lane_valid[gl] = (lane_row[gl] < out_h_r) && (lane_col[gl] < out_w_r);

            assign row_s = $signed({4'b0000, row_q[gl]});
            assign col_s = $signed({4'b0000, col_q[gl]});
            assign stride_s = $signed({10'd0, stride_r});
            assign pad_s = $signed({9'd0, padding_r});
            assign lane_y0[gl] = row_s * stride_s - pad_s;
            assign lane_x0[gl] = col_s * stride_s - pad_s;

            // only the low 18 bits of the flattened address are needed;
            // two's-complement multiplication gives the correct low bits.
            assign y0_bits = {{6{origin_y_q[gl][11]}}, origin_y_q[gl]};
            assign x0_bits = {{6{origin_x_q[gl][11]}}, origin_x_q[gl]};
            assign yprod = y0_bits * width_bits;
            assign lane_input_start[gl] = input_base_r + yprod + x0_bits;
        end
    endgenerate

    wire [15:0] plane_w = {8'd0, in_h_r} * {8'd0, in_w_r};
    wire [5:0] kernel_sq_w = {3'd0, kernel_r} * {3'd0, kernel_r};
    wire [13:0] weight_count_w = {6'd0, in_channels_r} * {8'd0, kernel_sq_q};

    wire [8:0] ch_index [0:OC_LANES - 1];
    wire [OC_LANES - 1:0] ch_mask_w;
    wire [17:0] weight_ch [0:OC_LANES - 1];
    wire [17:0] weight_prod_w [0:OC_LANES - 1];

    genvar gm;
    generate
        for (gm = 0; gm < OC_LANES; gm = gm + 1) begin: gen_weight_setup
            assign ch_index[gm] = {1'b0, channel_base_r} + gm;
            assign ch_mask_w[gm] = (ch_index[gm] < {1'b0, out_channels_r});
            assign weight_ch[gm] = {10'd0, channel_base_r} + gm;
            assign weight_prod_w[gm] = weight_ch[gm] * {4'd0, weight_count_q};
        end
    endgenerate

    assign req_valid = busy && init_done && (!rst);
    assign req_first = req_valid && (ic == 0) && (ky == 0) && (kx == 0);
    assign req_last = req_valid && (ic == cin_q - 1) && (ky == kernel_q - 1) && (kx == kernel_q - 1);

    //temporary variables used during tile setup/request updates
    integer p, m;

    // sequential logic: store state at rising clock edges
    always @(posedge clk) begin
        if(rst) begin
            busy <= 0;
            done <= 0;
            h_q <= 0;
            w_q <= 0;
            cin_q <= 0;
            kernel_q <= 0;
            ic <= 0;
            ky <= 0;
            kx <= 0;
            plane_q <= 0;
            channel_offset_q <= 0;
            kernel_offset_q <= 0;
            position_mask <= 0;
            channel_mask <= 0;
            init_state <= S_IDLE;
            init_done <= 0;
            in_h_r <= 0; in_w_r <= 0; in_channels_r <= 0; out_channels_r <= 0;
            out_h_r <= 0; out_w_r <= 0;
            kernel_r <= 0; stride_r <= 0; padding_r <= 0;
            input_base_r <= 0; weight_base_r <= 0;
            channel_base_r <= 0; tile_y_r <= 0; tile_x_r <= 0;
            kernel_sq_q <= 0;
            weight_count_q <= 0;
            for (p = 0; p < POS_LANES; p=p+1) begin
                origin_y_q[p] <= 0;
                origin_x_q[p] <= 0;
                input_start_q[p] <= 0;
                row_q[p] <= 0;
                col_q[p] <= 0;
            end
            for(m = 0; m < OC_LANES; m=m+1) begin
                weight_addr_q[m] <= 0;
                weight_prod_q[m] <= 0;
            end
        end else begin
            done <= 0;

            // initialize the tile
            if (start && (!busy)) begin
                busy <= 1;
                init_done <= 0;
                init_state <= S_INIT1;

                // capture configuration so the init pipeline starts from registers
                in_h_r <= cfg_in_h;
                in_w_r <= cfg_in_w;
                in_channels_r <= cfg_in_channels;
                out_channels_r <= cfg_out_channels;
                out_h_r <= cfg_out_h;
                out_w_r <= cfg_out_w;
                kernel_r <= cfg_kernel;
                stride_r <= cfg_stride;
                padding_r <= cfg_padding;
                input_base_r <= cfg_input_base;
                weight_base_r <= cfg_weight_base;
                channel_base_r <= cfg_channel_base;
                tile_y_r <= cfg_tile_y;
                tile_x_r <= cfg_tile_x;

                h_q <= {24'd0, cfg_in_h};
                w_q <= {24'd0, cfg_in_w};
                cin_q <= {24'd0, cfg_in_channels};
                kernel_q <= {29'd0, cfg_kernel};

                ic <= 0;
                ky <= 0;
                kx <= 0;
                channel_offset_q <= 0;
                kernel_offset_q <= 0;
            end else if (init_state == S_INIT1) begin
                plane_q <= {16'd0, plane_w};
                kernel_sq_q <= kernel_sq_w;
                position_mask <= lane_valid;
                channel_mask <= ch_mask_w;
                for (p = 0; p < POS_LANES; p=p+1) begin
                    row_q[p] <= lane_row[p];
                    col_q[p] <= lane_col[p];
                end
                init_state <= S_INIT2;
            end else if (init_state == S_INIT2) begin
                for (p = 0; p < POS_LANES; p=p+1) begin
                    origin_y_q[p] <= lane_y0[p];
                    origin_x_q[p] <= lane_x0[p];
                end
                weight_count_q <= weight_count_w;
                init_state <= S_INIT3;
            end else if (init_state == S_INIT3) begin
                for (p = 0; p < POS_LANES; p=p+1)
                    input_start_q[p] <= lane_input_start[p];
                for (m = 0; m < OC_LANES; m=m+1)
                    weight_prod_q[m] <= weight_prod_w[m];
                init_state <= S_INIT4;
            end else if (init_state == S_INIT4) begin
                for (m = 0; m < OC_LANES; m=m+1)
                    weight_addr_q[m] <= weight_base_r + weight_prod_q[m];
                init_done <= 1;
                init_state <= S_RUN;
            end else if (req_valid && req_ready) begin
                // the cycle is busy and the request is ok
                // the accepted request uses the current addresses
                // the following update prepare addresses for the next request
                for(m = 0; m < OC_LANES; m=m+1) weight_addr_q[m] <= weight_addr_q[m] + 1'b1;

                // for each input channel -> kernel row -> kernel col, issue one request
                if(kx == kernel_q - 1) begin
                    kx <= 0;

                    if (ky == kernel_q - 1) begin
                        ky <= 0;
                        kernel_offset_q <= 0;

                        if(ic == cin_q - 1) begin
                            // final request of thie tile was accepted
                            busy <= 0;
                            done <= 1;
                            init_done <= 0;
                            init_state <= S_IDLE;
                        end else begin
                            ic <= ic + 1;
                            // move to the next input channel's image plane
                            channel_offset_q <= channel_offset_q + plane_q;
                        end
                    end else begin
                        ky <= ky + 1;
                        // at the end of a kernel row
                        // old offset = ky * W + (K - 1)
                        // new offset = (ky + 1) * W
                        // difference = W - (K - 1)
                        kernel_offset_q <= kernel_offset_q + w_q - (kernel_q - 1);
                    end
                end else begin
                    kx <= kx + 1;
                    kernel_offset_q <= kernel_offset_q + 1;
                end
            end
        end
    end

    // combinational logic: turn current state into current read requests
    integer a, b;
    integer iy, ix, address_value;

    // translate current status to address
    always @* begin // recompute whenever a reference input/state changes
        req_act_addr = 0;
        req_wgt_addr = 0;
        req_zero = {POS_LANES{1'b1}};

        iy = 0;
        ix = 0;
        address_value = 0;

        for(a = 0; a < POS_LANES; a= a+1) begin
            iy = origin_y_q[a] + ky;
            ix = origin_x_q[a] + kx;

            if(req_valid && position_mask[a] &&
                iy >= 0 && iy < h_q &&
                ix >= 0 && ix < w_q) begin
                    req_zero[a] = 0; // a valid memory, no need to let the buffer return 0
                    // should return input_base + channel_offset + kernel_offset
                    address_value = input_start_q[a] + channel_offset_q + kernel_offset_q;
                    req_act_addr[a*ADDR_WIDTH +: ADDR_WIDTH] = address_value[ADDR_WIDTH-1:0];
            end
        end

        for(b = 0; b < OC_LANES; b=b+1)begin
            if(req_valid && channel_mask[b]) req_wgt_addr[b * ADDR_WIDTH +: ADDR_WIDTH] = weight_addr_q[b];
        end
    end
endmodule
