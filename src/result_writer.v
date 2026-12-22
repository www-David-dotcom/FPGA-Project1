`timescale 1ns / 1ps

// save one completed 8 channel * 16 position PE tile
// also requantize and write up to 8 consecutive positions per accpeted write

module result_writer(
    input wire clk,
    input wire rst,

    input wire in_valid,
    output wire in_ready,
    input wire [4095:0] in_sums, // 8 * 16 * 32 bits
    input wire [7:0] in_channel_mask, // one bit per real output channel
    input wire [15:0] in_position_mask, // one bit per real output position

    input wire [7:0] cfg_out_h, // height of the complete output tensor
    input wire [7:0] cfg_out_w, // width of the output tensro
    input wire [7:0] cfg_channel_base, // absolute channel number of PE channel 0
    input wire [15:0] cfg_position_base, // flattened position of PE position 0
    input wire cfg_buffer, // destination (A = 0, B = 1)
    input wire [4:0] cfg_shift, //requantize shift value
    input wire cfg_relu, // whether relu should be implemneted

    output reg busy,
    output reg done,

    output wire wr_valid,
    input wire wr_ready,
    output wire wr_buffer,
    output wire [5:0] wr_width, // tensor width used by the buffer's bank mapping
    output reg [143:0] wr_addr, // 8 separate 18-bit byte addresses
    output wire [63:0] wr_data, // 8 separate 8-bit quantized output values
    output reg [7:0] wr_mask
);
    reg [4095:0] sums_q;
    reg [7:0] channel_mask_q;
    reg [15:0] position_mask_q;
    reg [15:0] plane_q;
    reg [15:0] position_base_q;
    reg [7:0] channel_base_q;
    reg buffer_q;
    reg [5:0] width_q;
    reg [4:0] shift_q;
    reg relu_q;

    // each channel needs two groups:
    // positions 0 to 7 then positions 8 to 15
    // because we are only allowed to write 8 items per write
    reg [2:0] channel_q;
    reg half_q; // 0 is first half, 1 is second half

    assign in_ready = ((!rst) && (!busy));
    assign wr_buffer = buffer_q;
    assign wr_width = width_q;
    assign wr_valid = ((!rst) && busy && (|wr_mask)); // |wr_mask means reduction or (it is 1 if any mask bit is 1)
    wire write_fire = (wr_valid && wr_ready);

    // create 8 copies of the requantize module
    genvar g;
    generate
        for(g = 0; g < 8; g = g + 1) begin: gen_quantizer
            wire signed [31:0] selected_sum;

            // index = channel * 16 + position
            // position = half * 8 + g
            assign selected_sum = sums_q[32 * (channel_q * 16 + half_q * 8 + g) +:32];

            requantize u_quantizer(
                .in_sum(selected_sum),
                .in_shift(shift_q),
                .relu_enable(relu_q),
                .out_data(wr_data[8 * g +: 8])
            );
        end
    endgenerate

    // temporary calcaulation variables, used only in combinational logic
    integer lane;
    integer position_index;
    integer absolute_channel;
    integer address_value;
    
    // prepare the address and mask for the current half of 8 bytes
    always @* begin
        wr_addr = 0;
        wr_mask = 0;
        position_index = 0;
        absolute_channel = 0;
        address_value = 0;

        // Make both operands 32 bits, so their widths are explicit.
        absolute_channel = {24'd0, channel_base_q} + {29'd0, channel_q};

        // each lane writes a consecutive position WITHIN the same channel
        for (lane = 0; lane < 8; lane = lane + 1) begin
            position_index = half_q * 8 + lane;

            // ignoring unused channels and positions
            if(busy && channel_mask_q[channel_q] && position_mask_q[position_index]) begin
                wr_mask[lane] = 1'b1;

                // tensor layout is c -> y -> x
                // Zero-extension preserves each unsigned size/address value.
                address_value = absolute_channel * {16'd0, plane_q} +
                                {16'd0, position_base_q} + position_index;
                // pack this lane's address into the flattened address list
                // then activation buffer translates it into bank and row using `locate`
                wr_addr[18 * lane +: 18] = address_value[17:0];
            end
        end
    end

    // store a tile
    always @(posedge clk) begin
        if(rst) begin
            busy <= 1'b0;
            done <= 1'b0;
            sums_q <= 0;
            channel_mask_q <= 0;
            position_mask_q <= 0;
            plane_q <= 0;
            position_base_q <= 0;
            channel_base_q <= 0;
            buffer_q <= 0;
            width_q <= 0;
            shift_q <= 0;
            relu_q <= 0;
            channel_q <= 0;
            half_q <= 0;
        end else begin
            done <= 1'b0;

            if(in_valid && in_ready) begin
                // capture all tile inputs together at the same rising edge
                sums_q <= in_sums;
                channel_mask_q <= in_channel_mask;
                position_mask_q <= in_position_mask;

                plane_q <= {8'd0, cfg_out_h} * {8'd0, cfg_out_w};
                position_base_q <= cfg_position_base;
                channel_base_q <= cfg_channel_base;
                buffer_q <= cfg_buffer;

                // max supported width is 32, so we set to 6 bits here
                width_q <= cfg_out_w[5:0];
                shift_q <= cfg_shift;
                relu_q <= cfg_relu;

                //begin with channel 0, positions 0 to 7
                channel_q <= 0;
                half_q <= 0;
                busy <= 1'b1;
            end else if(busy) begin
                // advance after an accepted write or skip an empty group
                if((wr_mask == 8'd0) || write_fire)begin
                    // circulate the half
                    if(!half_q) begin
                        half_q <= 1'b1;
                    end else begin
                        half_q <= 1'b0;

                        if (channel_q == 3'd7) begin
                            busy <= 1'b0;
                            done <= 1'b1;
                        end else begin
                            channel_q <= channel_q + 1'b1;
                        end
                    end
                end
            end
        end
    end
endmodule
