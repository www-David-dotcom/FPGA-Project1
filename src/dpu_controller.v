`timescale 1ns / 1ps

// this module runs the layers in order (conv1 -> maxpool -> conv2-4 -> avgpool -> fc)
// for every layer, split the output tensor into the 8 * 16 PE array tile

module dpu_controller #(
    parameter integer OC_LANES = 8,
    parameter integer POS_LANES = 16,
    parameter integer ADDR_WIDTH = 18 // byte address width used by AGU
)(
  input wire clk,
  input wire rst,
  input wire start, // when start is issued, the input image must already be loaded in to activation buffer B
  output reg busy,
  output reg done,

  // current layer index:
  // 0: conv1
  // 1: maxpool
  // 2: conv2
  // 3: conv3
  // 4: conv4
  // 5: avgpool
  // 6: fc
  output reg [2:0] layer_index,

  // conviguration outputs for AGU
  output reg [7:0] cfg_in_h,
  output reg [7:0] cfg_in_w,
  output reg [7:0] cfg_in_channels,
  output reg [7:0] cfg_out_channels,
  output reg [7:0] cfg_out_h,
  output reg [7:0] cfg_out_w,
  output reg [2:0] cfg_kernel,
  output reg [1:0] cfg_stride,
  output reg [2:0] cfg_padding,

  // starting local byte address of activation / weight
  output reg [ADDR_WIDTH-1:0] cfg_input_base,
  output reg [ADDR_WIDTH-1:0] cfg_weight_base,

  // first output channel and position of the current tile
  output wire [7:0] cfg_channel_base, // = oc_base
  output wire [7:0] cfg_tile_y, // start position (row coordinate)
  output wire [7:0] cfg_tile_x, // start position (column coordinate)
  output wire [15:0] cfg_position_base, // = pos_base (flattened)

  // config outputs for result writer
  output reg [4:0] cfg_shift, //requantize shift
  output reg cfg_relu, // whether to apply relu

  // buffer slection (0 = A, 1 = B)
  output reg src_buffer,
  output reg dst_buffer,

  // AGU control / status
  output reg agu_start,
  input wire agu_done,
  //result writer status
  input wire rw_done,
  // poling status
  output reg pool_start,
  input wire pool_done,
  output wire pool_is_avg
);
    //layer numbers
    localparam [2:0] LAYER_CONV1   = 3'd0;
    localparam [2:0] LAYER_MAXPOOL = 3'd1;
    localparam [2:0] LAYER_CONV2   = 3'd2;
    localparam [2:0] LAYER_CONV3   = 3'd3;
    localparam [2:0] LAYER_CONV4   = 3'd4;
    localparam [2:0] LAYER_AVGPOOL = 3'd5;
    localparam [2:0] LAYER_FC      = 3'd6;
    localparam [2:0] LAYER_DONE    = 3'd7;

    // FSM states
    localparam [2:0] S_IDLE = 3'd0;
    localparam [2:0] S_LAYER_START = 3'd1;
    localparam [2:0] S_TILE_START = 3'd2;
    localparam [2:0] S_WAIT_TILE = 3'd3;
    localparam [2:0] S_WAIT_POOL = 3'd4;
    reg [2:0] state;

    // tile counters
    reg [7:0] oc_base; // first output channel of the current tile (0, 8, 16, ...)
    reg [15:0] pos_base; // first flattened output position of the current tile (0, 16, 32, ...)

    reg agu_seen; // whether agu has already done (agu_done already happened)
    reg rw_seen; // whether result writing has already done (rw_done already happened)

    localparam [7:0] OC_STEP = OC_LANES;
    localparam [15:0] POS_STEP = POS_LANES;

    wire [15:0] total_positions;
    assign total_positions = {8'd0, cfg_out_h} * {8'd0, cfg_out_w};

    // decide whether there's another tile
    wire [15:0] next_pos_base;
    wire [7:0] next_oc_base;
    assign next_pos_base = pos_base + POS_STEP;
    assign next_oc_base = oc_base + OC_STEP;

    // pooling layers do not use AGU, PE or wgt bugger
    wire is_pool_layer;
    assign is_pool_layer = (layer_index == LAYER_MAXPOOL) || (layer_index == LAYER_AVGPOOL);
    assign pool_is_avg = (layer_index == LAYER_AVGPOOL);

    assign cfg_channel_base = oc_base;
    assign cfg_position_base = pos_base;

    // convert flattened position into (tile_y, tile_x)
    // e.g. for a 16 * 16 output tensor, position 17 means channel 1, (0, 0)
    reg [7:0] tile_y_value;
    reg [7:0] tile_x_value;

    always @* begin
        tile_y_value = 8'd0;
        tile_x_value = 8'd0;

        case(cfg_out_w)
            8'd32: begin
                tile_y_value = pos_base >> 5;          
                tile_x_value = {3'b000, pos_base[4:0]}; // mod 32
            end
            8'd16: begin
                tile_y_value = pos_base >> 4;          
                tile_x_value = {4'b0000, pos_base[3:0]};
            end
            8'd8: begin
                tile_y_value = pos_base >> 3;         
                tile_x_value = {5'b00000, pos_base[2:0]};
            end
            8'd4: begin
                tile_y_value = pos_base >> 2;          
                tile_x_value = {6'b000000, pos_base[1:0]};
            end
            8'd1: begin
                tile_y_value = pos_base[7:0];
                tile_x_value = 8'd0;
            end
            default: begin
                // Not used by this project, but keeps the code general.
                tile_y_value = pos_base / cfg_out_w;
                tile_x_value = pos_base % cfg_out_w;
            end
        endcase
    end

    assign cfg_tile_y = tile_y_value;
    assign cfg_tile_x = tile_x_value;



    // hard-coded layer configuration table
    //   conv1   : 32x32x1   -> 32x32x32,  5x5, s1, p2, shift 9, ReLU
    //   maxpool : 32x32x32  -> 16x16x32,  2x2, s2, p0
    //   conv2   : 16x16x32  -> 16x16x64,  3x3, s1, p1, shift 8, ReLU
    //   conv3   : 16x16x64  -> 8x8x64,    3x3, s2, p1, shift 8, ReLU
    //   conv4   : 8x8x64    -> 4x4x128,   3x3, s2, p1, shift 8, ReLU
    //   avgpool : 4x4x128   -> 1x1x128,   4x4, s1, p0
    //   fc      : 1x1x128   -> 1x1x10,    1x1, s1, p0, shift 6, no ReLU
    
    // Weight base addresses must match the logical layout used by
    // weight_buffer.v:
    //   conv1 : 0
    //   conv2 : 800
    //   conv3 : 19232
    //   conv4 : 56096
    //   fc    : 129824
    
    // Ping-pong buffers:
    //   input image -> B
    //   conv1   B -> A
    //   maxpool A -> B
    //   conv2   B -> A
    //   conv3   A -> B
    //   conv4   B -> A
    //   avgpool A -> B
    //   fc      B -> A  (final 10-byte result ends up in A)
    always @* begin
        cfg_in_h         = 8'd0;
        cfg_in_w         = 8'd0;
        cfg_in_channels  = 8'd0;
        cfg_out_channels = 8'd0;
        cfg_out_h        = 8'd0;
        cfg_out_w        = 8'd0;
        cfg_kernel       = 3'd0;
        cfg_stride       = 2'd0;
        cfg_padding      = 3'd0;
        cfg_input_base   = {ADDR_WIDTH{1'b0}};
        cfg_weight_base  = {ADDR_WIDTH{1'b0}};
        cfg_shift        = 5'd0;
        cfg_relu         = 1'b0;
        src_buffer       = 1'b0;
        dst_buffer       = 1'b0;

        case (layer_index)
            LAYER_CONV1: begin
                cfg_in_h         = 8'd32;
                cfg_in_w         = 8'd32;
                cfg_in_channels  = 8'd1;
                cfg_out_channels = 8'd32;
                cfg_out_h        = 8'd32;
                cfg_out_w        = 8'd32;
                cfg_kernel       = 3'd5;
                cfg_stride       = 2'd1;
                cfg_padding      = 3'd2;
                cfg_weight_base  = 0;
                cfg_shift        = 5'd9;
                cfg_relu         = 1'b1;
                src_buffer       = 1'b1; // read B
                dst_buffer       = 1'b0; // write A
            end

            LAYER_MAXPOOL: begin
                cfg_in_h         = 8'd32;
                cfg_in_w         = 8'd32;
                cfg_in_channels  = 8'd32;
                cfg_out_channels = 8'd32;
                cfg_out_h        = 8'd16;
                cfg_out_w        = 8'd16;
                cfg_kernel       = 3'd2;
                cfg_stride       = 2'd2;
                cfg_padding      = 3'd0;
                cfg_weight_base  = 0;
                cfg_shift        = 5'd0;
                cfg_relu         = 1'b0;
                src_buffer       = 1'b0; // read A
                dst_buffer       = 1'b1; // write B
            end

            LAYER_CONV2: begin
                cfg_in_h         = 8'd16;
                cfg_in_w         = 8'd16;
                cfg_in_channels  = 8'd32;
                cfg_out_channels = 8'd64;
                cfg_out_h        = 8'd16;
                cfg_out_w        = 8'd16;
                cfg_kernel       = 3'd3;
                cfg_stride       = 2'd1;
                cfg_padding      = 3'd1;
                cfg_weight_base  = 800;
                cfg_shift        = 5'd8;
                cfg_relu         = 1'b1;
                src_buffer       = 1'b1; // read B
                dst_buffer       = 1'b0; // write A
            end
             LAYER_CONV3: begin
                cfg_in_h         = 8'd16;
                cfg_in_w         = 8'd16;
                cfg_in_channels  = 8'd64;
                cfg_out_channels = 8'd64;
                cfg_out_h        = 8'd8;
                cfg_out_w        = 8'd8;
                cfg_kernel       = 3'd3;
                cfg_stride       = 2'd2;
                cfg_padding      = 3'd1;
                cfg_weight_base  = 19232;
                cfg_shift        = 5'd8;
                cfg_relu         = 1'b1;
                src_buffer       = 1'b0; // read A
                dst_buffer       = 1'b1; // write B
            end

            LAYER_CONV4: begin
                cfg_in_h         = 8'd8;
                cfg_in_w         = 8'd8;
                cfg_in_channels  = 8'd64;
                cfg_out_channels = 8'd128;
                cfg_out_h        = 8'd4;
                cfg_out_w        = 8'd4;
                cfg_kernel       = 3'd3;
                cfg_stride       = 2'd2;
                cfg_padding      = 3'd1;
                cfg_weight_base  = 56096;
                cfg_shift        = 5'd8;
                cfg_relu         = 1'b1;
                src_buffer       = 1'b1; // read B
                dst_buffer       = 1'b0; // write A
            end

            LAYER_AVGPOOL: begin
                cfg_in_h         = 8'd4;
                cfg_in_w         = 8'd4;
                cfg_in_channels  = 8'd128;
                cfg_out_channels = 8'd128;
                cfg_out_h        = 8'd1;
                cfg_out_w        = 8'd1;
                cfg_kernel       = 3'd4;
                cfg_stride       = 2'd1;
                cfg_padding      = 3'd0;
                cfg_weight_base  = 0;
                cfg_shift        = 5'd0;
                cfg_relu         = 1'b0;
                src_buffer       = 1'b0; // read A
                dst_buffer       = 1'b1; // write B
            end
            
            LAYER_FC: begin
                // The FC layer is treated as a 1x1 convolution:
                // 128 input channels, 10 output channels, 1x1 spatial size.
                cfg_in_h         = 8'd1;
                cfg_in_w         = 8'd1;
                cfg_in_channels  = 8'd128;
                cfg_out_channels = 8'd10;
                cfg_out_h        = 8'd1;
                cfg_out_w        = 8'd1;
                cfg_kernel       = 3'd1;
                cfg_stride       = 2'd1;
                cfg_padding      = 3'd0;
                cfg_weight_base  = 129824;
                cfg_shift        = 5'd6;
                cfg_relu         = 1'b0;
                src_buffer       = 1'b1; // read B
                dst_buffer       = 1'b0; // write A
            end

            default: begin
                // LAYER_DONE or invalid: keep safe zeros.
            end
        endcase
    end



    // main FSM
    always @(posedge clk) begin
        if (rst) begin
            state <= S_IDLE;
            busy <= 1'b0;
            done <= 1'b0;
            layer_index <= LAYER_CONV1;
            oc_base <= 8'd0;
            pos_base <= 16'd0;
            agu_start <= 1'b0;
            pool_start <= 1'b0;
            agu_seen <= 1'b0;
            rw_seen <= 1'b0;
        end else begin
            done <= 1'b0;
            agu_start <= 1'b0;
            pool_start <= 1'b0;

            case (state)
                S_IDLE: begin
                    busy <= 1'b0;
                    if (start) begin
                        busy <= 1'b1;
                        layer_index <= LAYER_CONV1;
                        oc_base     <= 8'd0;
                        pos_base    <= 16'd0;
                        agu_seen    <= 1'b0;
                        rw_seen     <= 1'b0;
                        state       <= S_LAYER_START;
                    end
                end
                S_LAYER_START: begin
                    // if layers are done, finish
                    // if it's pooling layer, start pooling
                    // if it's conv or fc layer, start first tile
                    if(layer_index == LAYER_DONE) begin
                        busy <= 1'b0;
                        done <= 1'b1;
                        state <= S_IDLE;
                    end else if(is_pool_layer) begin
                        pool_start <= 1'b1;
                        state <= S_WAIT_POOL;
                    end else begin
                        state <= S_TILE_START;
                    end
                end
                S_TILE_START: begin
                    // pulse agu_start for the current tile, then wait for it
                    agu_start <= 1'b1;
                    agu_seen <= 1'b0;
                    rw_seen <= 1'b0;
                    state <= S_WAIT_TILE;
                end
                S_WAIT_TILE: begin
                    // wait until AGU accepted its last request for this tile, AND result writer stored the tile
                    if (agu_done) agu_seen <= 1'b1;
                    if (rw_done) rw_seen <= 1'b1;

                    if((agu_seen || agu_done) && (rw_seen || rw_done)) begin
                        // move to the next tile
                        if(next_pos_base < total_positions) begin
                            pos_base <= next_pos_base;
                            state <= S_TILE_START;
                        end else begin
                            // all positions for this channel is finished
                            pos_base <= 16'd0;

                            if(next_oc_base < cfg_out_channels) begin
                                oc_base <= next_oc_base;
                                state <= S_TILE_START;
                            end else begin
                                // whole layer finished
                                oc_base <= 8'd0;
                                layer_index <= layer_index + 1'b1;
                                state <= S_LAYER_START;
                            end
                        end
                    end
                end
                S_WAIT_POOL: begin
                    if(pool_done) begin
                        layer_index <= layer_index + 1'b1;
                        state <= S_LAYER_START;
                    end
                end

                default: begin
                    state <= S_IDLE;
                end
            endcase
        end
    end
endmodule