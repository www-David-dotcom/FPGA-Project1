// maxpool: 32 * 32 * 32 -> 16 * 16 * 32, 2 * 2 window, stride 2
// avgpool: 4 * 4 * 128, -> 1 * 1 * 128, 4 * 4 window, stride 1
`timescale 1ns / 1ps

// it just reads inputs from src buffer and writes results to dst buffer

module pooling (
    input wire clk,
    input wire rst,

    // start or status signals from dpu_controller
    input wire start,
    output reg busy,
    output reg done,

    // Layer configuration
    input  wire [7:0] cfg_in_h,
    input  wire [7:0] cfg_in_w,
    input  wire [7:0] cfg_in_channels,
    input  wire [7:0] cfg_out_h,
    input  wire [7:0] cfg_out_w,
    input  wire [1:0] cfg_stride,
    input  wire       cfg_src_buffer, // 0 = A, 1 = B
    input  wire       cfg_dst_buffer, // 0 = A, 1 = B
    input  wire       cfg_is_avg,     // 0 = maxpool, 1 = avgpool

    // read port to activation buffer
    output reg rd_valid,
    input wire rd_ready,
    output reg rd_buffer,
    output reg [5:0] rd_width,
    output reg [287:0] rd_addr, // 16 * 18-bite address
    output reg [15:0] rd_zero,

    // read response from activation buffer
    input wire rsp_valid,
    input wire [127:0] rsp_data, // 16 bytes

    //write port to activation_buffer
    output reg wr_valid,
    input wire wr_ready,
    output reg wr_buffer,
    output reg [5:0] wr_width,
    output reg [143:0] wr_addr, // 8 lanes * 18-bit byte address
    output reg [63:0] wr_data, // 8 bytes
    output reg [7:0] wr_mask // bit = 1 means "write this lane"
);

    // FSM states
    localparam [3:0] S_IDLE = 4'd0;
    localparam [3:0] S_MAX_TOP = 4'd1; // issue read for top row
    localparam [3:0] S_MAX_TOP_W = 4'd2; // wait for top row response
    localparam [3:0] S_MAX_BOT = 4'd3; // issue read for bottom row
    localparam [3:0] S_MAX_BOT_W = 4'd4; // wait bottom row response
    localparam [3:0] S_MAX_WR = 4'd5; 
    localparam [3:0] S_AVG_RD = 4'd6; // issue one 16-byte read for one channel
    localparam [3:0] S_AVG_RD_W = 4'd7; // wait read response
    localparam [3:0] S_AVG_WR = 4'd8; // write one avg result

    reg [3:0] state;

    // captured configuration
    reg [7:0] in_h_q;
    reg [7:0] in_w_q;
    reg [7:0] in_ch_q;
    reg [7:0] out_h_q;
    reg [7:0] out_w_q;
    reg [1:0] stride_q;
    reg src_q;
    reg dst_q;

    // loop conters
    // ch_counter: current input/output channel
    // oy_counter: current output row
    // x_group: 0 means left 8 positions and 1 means right 8 positions
    // we need this because the maxpool output width is 16 but we only process 8 output positions at a time

    // avgpool processes one channel ata time (ch_counter : current channel (0 to 127))
    reg [7:0] ch_counter;
    reg [7:0] oy_counter;
    reg [7:0] x_group;

    //data storage
    //maxpool keeps the top-row 16 bytes while it reads the bottom row
    reg [127:0] top_data;
    // final 8 bytes to write for MaxPool
    reg [63:0] max_data_q;
    // one byte result for AvgPool
    reg [7:0] avg_result_q;

    // maxpool result:
    // top_data lane i = input pixel (top row, colmn x_start + i)
    // rsp_data lane i = input pixel (bottom row, column x_start + i)
    //for output position g (0 to 7):
    // its 2 * 2 window is columns 2g and 2g + 1 in both rows
    reg [63:0] max_result_comb;
    reg [7:0] t0, t1, b0, b1, m0, m1;
    integer g;

    always @* begin
        // maxpool logit for 2 * 2 kernel
        max_result_comb = 64'd0;
        t0 = 8'd0; t1 = 8'd0; b0 = 8'd0; b1 = 8'd0; m0 = 8'd0; m1= 8'd0;

        for(g = 0; g < 8; g = g + 1) begin
            //each byte is 8 bits. Two top-row pixels per output = 16 bits
            t0 = top_data[16 * g +: 8];
            t1 = top_data[16 * g + 8 +: 8];
            b0 = rsp_data[16 * g +: 8];
            b1 = rsp_data[16 * g + 8 +: 8];

            m0 = ((t0 >= t1)? t0: t1);
            m1 = ((b0 >= b1)? b0: b1);
            max_result_comb[8*g +: 8] = ((m0 > m1)? m0 : m1);
        end
    end

    // avgpool sum
    // sum all the 16 bytes returned by the read request
    // note that input are all non-negative after relu
    // so we can use unsigned addition
    reg [15:0] avg_sum_comb;
    integer k;
    always @* begin
        avg_sum_comb = 16'd0;
        for (k = 0; k < 16; k = k + 1) begin
            avg_sum_comb = avg_sum_comb + {8'd0, rsp_data[8 * k +: 8]};
        end
    end 

    // Registered base addresses. They are updated incrementally when the
    // counters advance, so the address outputs no longer contain multiplications.
    reg [17:0] base_top_q;
    reg [17:0] base_out_q;
    reg [17:0] base_avg_q;
    reg [7:0] x_step_q;
    reg [7:0] row_delta_q;
    reg [15:0] in_plane_q;
    reg need_derive_q;
    integer lane;

    always @* begin
        rd_valid = 1'b0;
        rd_buffer = src_q;
        rd_width = in_w_q[5:0];
        rd_addr = 288'd0;
        rd_zero = 16'hffff; // all lanes disabled

        wr_valid = 1'b0;
        wr_buffer = dst_q;
        wr_width = out_w_q[5:0];
        wr_addr = 144'd0;
        wr_data = 64'd0;
        wr_mask = 8'd0;

        // address generation logic
        case (state)
            // maxpool: read 16 consecutive bytes from the top row
            S_MAX_TOP: begin
                rd_valid = 1'b1;
                rd_buffer = src_q;
                rd_width = in_w_q[5:0];
                rd_zero = 16'h0000; // all 16 lanes are real data
                for(lane = 0; lane < 16; lane = lane + 1) begin
                    rd_addr[18 * lane +: 18] = base_top_q + lane;
                end
            end 
            // maxpool: read the matching 16 bytes from the bottom row
            S_MAX_BOT: begin
                rd_valid = 1'b1;
                rd_buffer = src_q;
                rd_width = in_w_q[5:0];
                rd_zero = 16'h0000;
                for (lane = 0; lane < 16; lane = lane + 1) begin
                    rd_addr[18 * lane +: 18] = base_top_q + in_w_q + lane;
                end
            end
            //maxpool: write the 8 computed bytes
            S_MAX_WR: begin
                wr_valid = 1'b1;
                wr_buffer = dst_q;
                wr_width = out_w_q[5:0];
                wr_data = max_data_q;
                wr_mask = 8'hff; // all 8 lanes are valid
                for(lane = 0; lane < 8; lane = lane + 1) begin
                    wr_addr[18 * lane +: 18] = base_out_q + lane;
                end
            end
            
            // avgpool: read all 16 bytes of one channel in one request
            S_AVG_RD: begin
                rd_valid = 1'b1;
                rd_buffer = src_q;
                rd_width = in_w_q[5:0];
                rd_zero = 16'h0000;
                for (lane = 0; lane < 16; lane = lane + 1) begin
                    rd_addr[18 * lane +: 18] = base_avg_q + lane;
                end
            end
            // avg pool: write 1 result byte
            S_AVG_WR: begin
                wr_valid  = 1'b1;
                wr_buffer = dst_q;
                wr_width  = out_w_q[5:0];
                wr_data   = {56'd0, avg_result_q};
                wr_mask   = 8'h01; // only lane 0 is used
                wr_addr[17:0] = {10'd0, ch_counter};
            end
            default: begin
                // pass
            end
        endcase
    end

    // FSM State Transition Logic
    always @(posedge clk) begin
        if(rst) begin
            busy         <= 1'b0;
            done         <= 1'b0;
            state        <= S_IDLE;

            in_h_q       <= 8'd0;
            in_w_q       <= 8'd0;
            in_ch_q      <= 8'd0;
            out_h_q      <= 8'd0;
            out_w_q      <= 8'd0;
            stride_q     <= 2'd0;
            src_q        <= 1'b0;
            dst_q        <= 1'b0;

            ch_counter   <= 8'd0;
            oy_counter   <= 8'd0;
            x_group      <= 8'd0;

            top_data     <= 128'd0;
            max_data_q   <= 64'd0;
            avg_result_q <= 8'd0;
            base_top_q   <= 18'd0;
            base_out_q   <= 18'd0;
            base_avg_q   <= 18'd0;
            x_step_q     <= 8'd0;
            row_delta_q  <= 8'd0;
            in_plane_q   <= 16'd0;
            need_derive_q <= 1'b0;
        end else begin
            done <= 1'b0;

            // compute the few config-derived constants one cycle after start
            if (need_derive_q) begin
                in_plane_q  <= {8'd0, in_h_q} * {8'd0, in_w_q};
                x_step_q    <= {3'd0, stride_q, 3'b000};
                row_delta_q <= stride_q *
                    (in_w_q - (((out_w_q >> 3) - 8'd1) << 3));
                need_derive_q <= 1'b0;
            end

            case (state)
                S_IDLE: begin
                    busy <= 1'b0;

                    if(start) begin
                        busy       <= 1'b1;
                        in_h_q     <= cfg_in_h;
                        in_w_q     <= cfg_in_w;
                        in_ch_q    <= cfg_in_channels;
                        out_h_q    <= cfg_out_h;
                        out_w_q    <= cfg_out_w;
                        stride_q   <= cfg_stride;
                        src_q      <= cfg_src_buffer;
                        dst_q      <= cfg_dst_buffer;
                        ch_counter <= 8'd0;
                        oy_counter <= 8'd0;
                        x_group    <= 8'd0;
                        base_top_q <= 18'd0;
                        base_out_q <= 18'd0;
                        base_avg_q <= 18'd0;
                        need_derive_q <= 1'b1;
                        if (cfg_is_avg)
                            state <= S_AVG_RD;
                        else
                            state <= S_MAX_TOP;
                    end
                end

                // maxpool read 2 rows
                S_MAX_TOP: begin
                    if(rd_ready) state <= S_MAX_TOP_W;
                end
                S_MAX_TOP_W: begin
                    if(rsp_valid) begin
                        top_data <= rsp_data;
                        state <= S_MAX_BOT;
                    end
                end
                S_MAX_BOT: begin
                    if(rd_ready) state <= S_MAX_BOT_W;
                end
                S_MAX_BOT_W: begin
                    // bottom row arrived too. now we can compute
                    if(rsp_valid) begin
                        max_data_q <= max_result_comb;
                        state <= S_MAX_WR;
                    end
                end

                // write the 8 maxpool results
                S_MAX_WR: begin
                    if(wr_ready) begin
                        base_out_q <= base_out_q + 18'd8;
                        if((x_group + 8'd1) < (out_w_q >> 3))
                            base_top_q <= base_top_q + {10'd0, x_step_q};
                        else
                            base_top_q <= base_top_q + {10'd0, row_delta_q};
                        // next group in the same output row?
                        if((x_group + 8'd1) < (out_w_q >> 3)) begin
                            x_group <= x_group + 8'd1;
                            state <= S_MAX_TOP;
                        end else begin
                            x_group <= 8'd0;

                            // next output row?
                            if((oy_counter + 8'd1) < out_h_q) begin
                                oy_counter <= oy_counter + 8'd1;
                                state <= S_MAX_TOP;
                            end else begin
                                oy_counter <= 8'd0;

                                // next channel?
                                if((ch_counter + 8'd1) < in_ch_q) begin
                                    ch_counter <= ch_counter + 8'd1;
                                    state <= S_MAX_TOP;
                                end else begin
                                    // all channels/rows/groups have been done
                                    busy <= 1'b0;
                                    done <= 1'b1;
                                    state <= S_IDLE;
                                end
                            end
                        end
                    end
                end

                // avgpool: read  -> calculate -> write
                S_AVG_RD: begin
                    if(rd_ready) state <= S_AVG_RD_W;
                end
                S_AVG_RD_W: begin
                    if(rsp_valid) begin
                        avg_result_q <= avg_sum_comb[11:4]; // right shift 4 = divide by 16
                        state <= S_AVG_WR;
                    end
                end
                S_AVG_WR: begin
                    if(wr_ready) begin
                        if((ch_counter + 8'd1) < in_ch_q) begin
                            ch_counter <= ch_counter + 8'd1;
                            base_avg_q <= base_avg_q + {2'd0, in_plane_q};
                            state <= S_AVG_RD;
                        end else begin
                            busy <= 1'b0;
                            done <= 1'b1;
                            state <= S_IDLE;
                        end
                    end 
                end

                default: begin
                    state <= S_IDLE;
                end
            endcase
        end
    end
endmodule