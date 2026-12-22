// the file contains 2 modules:
// activation_bank: the actual memory
// activation_buffer: distributes requests among 8 banks and return bytes in the original lane order

`timescale 1ns / 1ps

// the AGU will give 16 activation address in a row to the weight buffer
// the activation buffer will extract the bytes according to the address
// then it willgo to the PE array as 16 columns of activations 
// (PE array is 8 * 16, the 8 comes from weight and the 16 comes from activation)
// if there's only 1 RAM, one beat can only read 1 bute, which needs 16 beats to get 16 position lanes
// so we use 
// 8 banks * 2 read ports per bank
// so we need a fixed rule when we write to scatter the byte to 8 banks
// (the `locate` function)



//activations:
// input picture (32 * 32 * 1) 1024 B -> buffer B
// conv1 output (32 * 32 * 32) 32768 B -> buffer A
// maxpool output (16 * 16 * 32) 8192 B -> buffer B
// conv2 output (16 * 16 * 64) 16384 B -> buffer A
// conv3 output (8 * 8 * 64) 4096 B -> buffer B
// conv4 output (4 * 4 * 128) 2048 B  -> buffer A
// fc input 1 * 1 * 128 128 B  -> buffer B
// Using the 2 buffers in turns can do ping-pong actions
// which means reading from a buffer while writing to another

module activation_bank #(
    parameter integer ROW_WIDTH = 12,
    parameter integer USE_BRAM = 1
)(
    input wire clk,

    // read
    input wire rd0_en, rd1_en,
    input wire [ROW_WIDTH-1:0] rd0_addr, rd1_addr,
    output reg [7:0] rd0_data, rd1_data,

    // write
    input wire wr0_en, wr1_en,
    input wire [ROW_WIDTH-1:0] wr0_addr, wr1_addr,
    input wire [7:0] wr0_data, wr1_data
);
    generate
        if (USE_BRAM != 0) begin: gen_bram
            // dual port RAM. 2 independently addressed ports
            (* ram_style = "block" *)
            reg [7:0] mem [0: (1 << ROW_WIDTH) - 1];

            // One address bus and one clocked process per port lets Vivado
            // infer a true dual-port Block RAM (two write ports allowed).
            wire [ROW_WIDTH-1:0] addr0 = wr0_en ? wr0_addr : rd0_addr;
            wire [ROW_WIDTH-1:0] addr1 = wr1_en ? wr1_addr : rd1_addr;
            always @(posedge clk) begin
                if (wr0_en)
                    mem[addr0] <= wr0_data;
                else
                    rd0_data <= mem[addr0];
            end
            always @(posedge clk) begin
                if (wr1_en)
                    mem[addr1] <= wr1_data;
                else
                    rd1_data <= mem[addr1];
            end
        end else begin: gen_lutram
            // the small buffer uses distributed ram in LUTs
            // split even and odd rows so an accepted write group can write one byte to each half in the same cycle.
            // each half has 1 writer and 2 readers
            (*ram_style = "distributed" *)
            reg[7:0] even_mem [0: (1 << (ROW_WIDTH - 1)) - 1];

            (*ram_style = "distributed" *)
            reg [7:0] odd_mem [0: (1 << (ROW_WIDTH - 1)) - 1];

            always @(posedge clk) begin
                // write even mems
                if (wr0_en && !wr0_addr[0]) even_mem[wr0_addr[ROW_WIDTH-1:1]] <= wr0_data;
                else if(wr1_en && !wr1_addr[0]) even_mem[wr1_addr[ROW_WIDTH - 1 : 1]] <= wr1_data;
                // write odd mems
                if (wr0_en && wr0_addr[0]) odd_mem[wr0_addr[ROW_WIDTH-1:1]] <= wr0_data;
                else if (wr1_en && wr1_addr[0]) odd_mem[wr1_addr[ROW_WIDTH-1:1]] <= wr1_data;

                // register the read outputs
                if (rd0_en)
                    rd0_data <= (rd0_addr[0] ? odd_mem[rd0_addr[ROW_WIDTH-1:1]] : even_mem[rd0_addr[ROW_WIDTH-1:1]]);

                if (rd1_en)
                    rd1_data <= (rd1_addr[0] ? odd_mem[rd1_addr[ROW_WIDTH-1:1]] : even_mem[rd1_addr[ROW_WIDTH-1:1]]);
            end
        end
    endgenerate
endmodule


// ping-pong activation storage
// buffer: A = 0 (32 kib) bram B = 1 (8 kib) distributedRAM
//set AGU cfg_input_base=0, select A or B separately
// write and reach each tensor using its actual width
// start convolution position tiles at flattened positions 0, 16, 32, ...
// write groups of up to 8 consecutive bytes starting at 0, 8, 16...
// the parent reads or writes a particular buffer during a cycle.
// reading A while writing B or vice versa is both allowed


// read: up to 16 bytes per req
// write: up to 8 bytes per req
// stored values are already quantized 8-bit activations

// Balanced one-hot OR mux: selects the WIDTH-bit value from a 16-bit one-hot vector.
module onehot_or_mux16 #(
    parameter integer WIDTH = 12
)(
    input wire [15:0] sel,
    input wire [16*WIDTH-1:0] data,
    output wire [WIDTH-1:0] out
);
    wire [WIDTH-1:0] l0 [0:15];
    wire [WIDTH-1:0] l1 [0:7];
    wire [WIDTH-1:0] l2 [0:3];
    wire [WIDTH-1:0] l3 [0:1];
    genvar i;
    generate
        for (i = 0; i < 16; i = i + 1) begin: s0
            assign l0[i] = sel[i] ? data[WIDTH*i +: WIDTH] : {WIDTH{1'b0}};
        end
        for (i = 0; i < 8; i = i + 1) begin: s1
            assign l1[i] = l0[2*i] | l0[2*i+1];
        end
        for (i = 0; i < 4; i = i + 1) begin: s2
            assign l2[i] = l1[2*i] | l1[2*i+1];
        end
        for (i = 0; i < 2; i = i + 1) begin: s3
            assign l3[i] = l2[2*i] | l2[2*i+1];
        end
    endgenerate
    assign out = l3[0] | l3[1];
endmodule


module activation_buffer(
    input wire clk,
    input wire rst,

    // read
    input wire rd_valid,
    output wire rd_ready,
    input wire rd_buffer, // 0 = A, 1 = B
    input wire [5:0] rd_width, // 1 / 4 / 8 / 16 / 32
    input wire [287:0] rd_addr,// 16 * 18 bits
    input wire [15:0] rd_zero, // whether each lane returns 0

    // response
    output reg rsp_valid,
    output reg [127:0] rsp_data, // 16 * 8 bits

    // write
    input wire wr_valid,
    output wire wr_ready,
    input wire wr_buffer, // 0 = A, 1 = B
    input wire [5:0] wr_width,
    input wire [143:0] wr_addr, // 8 * 18 bits
    input wire [63:0] wr_data, // 8 * 8 bits
    input wire [7:0] wr_mask, // which lanes are to be written

    output reg access_error
);
    // translate one logical address into {row, bank}
    function [14:0] locate;
        input [14:0] address;
        input [5:0] width;
        reg [2:0] bank;
        reg [11:0] row;
        begin
            row = {address[14:4], address[0]};
            case (width)
                32: bank = {address[3] ^ address[6], address[2:1]};
                16: bank = {address[3] ^ address[5], address[2:1]};
                8: begin
                    bank = {address[4], address[2:1]};
                    row = {address[14:5], address[3], address[0]};
                end
                default: bank = address[3:1]; // for width 4 or 1
            endcase
            locate = {row, bank};
        end
    endfunction

    function valid_width;
        input [5:0] width;
        begin
            valid_width = (width == 1 || width == 4 || width == 8 || width == 16 || width == 32);
        end
    endfunction

    // ---------------------------------------------------------------
    // Input pipeline stage.
    // Requests are accepted every cycle and decoded/committed one cycle later.
    // This keeps all external address-generation logic off the buffer's
    // decode/RAM timing paths, for every caller (AGU, pooling, host).
    // Read latency is 2 cycles from handshake to rsp_valid.
    // ---------------------------------------------------------------
    reg rd_valid_q;
    reg rd_buffer_q;
    reg [5:0] rd_width_q;
    reg [287:0] rd_addr_q;
    reg [15:0] rd_zero_q;

    reg wr_valid_q;
    reg wr_buffer_q;
    reg [5:0] wr_width_q;
    reg [143:0] wr_addr_q;
    reg [63:0] wr_data_q;
    reg [7:0] wr_mask_q;

    // Read and write may proceed together on opposite buffers.
    // Reading takes priority when both target the same buffer.
    assign rd_ready = !rst;
    assign wr_ready = !rst && (!rd_valid || (rd_buffer != wr_buffer));

    wire rd_capture = rd_valid && rd_ready;
    wire wr_capture = wr_valid && wr_ready;

    always @(posedge clk) begin
        if (rst) begin
            rd_valid_q <= 1'b0;
            rd_buffer_q <= 1'b0;
            rd_width_q <= 6'd0;
            rd_addr_q <= 288'd0;
            rd_zero_q <= 16'hffff;
            wr_valid_q <= 1'b0;
            wr_buffer_q <= 1'b0;
            wr_width_q <= 6'd0;
            wr_addr_q <= 144'd0;
            wr_data_q <= 64'd0;
            wr_mask_q <= 8'd0;
        end else begin
            rd_valid_q <= rd_capture;
            if (rd_capture) begin
                rd_buffer_q <= rd_buffer;
                rd_width_q <= rd_width;
                rd_addr_q <= rd_addr;
                rd_zero_q <= rd_zero;
            end
            wr_valid_q <= wr_capture;
            if (wr_capture) begin
                wr_buffer_q <= wr_buffer;
                wr_width_q <= wr_width;
                wr_addr_q <= wr_addr;
                wr_data_q <= wr_data;
                wr_mask_q <= wr_mask;
            end
        end
    end

    // ---------------------------------------------------------------
    // Parallel read/write decode (no serial lane-count chains).
    // ---------------------------------------------------------------
    wire [7:0] a0 [0:7], a1 [0:7]; // read data from buffer A banks
    wire [7:0] b0 [0:7], b1 [0:7]; // read data from buffer B banks

    reg [2:0] bank_q [0:15];
    reg [15:0] port_q;
    reg [15:0] zero_q;
    reg buffer_q;

    // ---------------- read decode ----------------
    wire rd_width_ok = valid_width(rd_width_q);
    wire [17:0] rd_limit = rd_buffer_q ? 18'd8192 : 18'd32768;
    wire [15:0] rd_act = ~rd_zero_q;
    wire [15*16-1:0] rd_loc_flat; // 16 lanes of {row[11:0], bank[2:0]}
    wire [16*12-1:0] rd_row_all;
    genvar rl;
    generate
        for (rl = 0; rl < 16; rl = rl + 1) begin: gen_rd_lane
            assign rd_loc_flat[15*rl +: 15] = locate(rd_addr_q[18*rl +: 15], rd_width_q);
            assign rd_row_all[12*rl +: 12]  = rd_loc_flat[15*rl + 3 +: 12];
        end
    endgenerate

    // previous-lane same-bank masks
    wire [16*16-1:0] rd_prev_flat;
    genvar rpi, rpj;
    generate
        for (rpi = 0; rpi < 16; rpi = rpi + 1) begin: gen_rd_prev_i
            for (rpj = 0; rpj < 16; rpj = rpj + 1) begin: gen_rd_prev_j
                if (rpj < rpi) begin: gen_lt
                    assign rd_prev_flat[16*rpi + rpj] =
                        rd_act[rpj] &&
                        (rd_loc_flat[15*rpj +: 3] == rd_loc_flat[15*rpi +: 3]);
                end else begin: gen_ge
                    assign rd_prev_flat[16*rpi + rpj] = 1'b0;
                end
            end
        end
    endgenerate

    wire [15:0] rd_first, rd_second, rd_two;
    genvar rr;
    generate
        for (rr = 0; rr < 16; rr = rr + 1) begin: gen_rd_rank
            wire [15:0] prev = rd_prev_flat[16*rr +: 16];
            wire [15:0] p1 = prev | (prev << 1);
            wire [15:0] p2 = p1 | (p1 << 2);
            wire [15:0] p3 = p2 | (p2 << 4);
            wire [15:0] p4 = p3 | (p3 << 8);
            wire [15:0] p_excl = p4 << 1;
            wire any_prev = |prev;
            assign rd_two[rr] = |(prev & p_excl);
            assign rd_first[rr] = rd_act[rr] && !any_prev;
            assign rd_second[rr] = rd_act[rr] && any_prev && !rd_two[rr];
        end
    endgenerate

    wire [3*16-1:0] rd_lane_bank_flat;
    wire [15:0] rd_lane_port;
    generate
        for (rl = 0; rl < 16; rl = rl + 1) begin: gen_rd_meta
            assign rd_lane_bank_flat[3*rl +: 3] =
                rd_act[rl] ? rd_loc_flat[15*rl +: 3] : 3'd0;
            assign rd_lane_port[rl] = rd_second[rl];
        end
    endgenerate

    wire [7:0] rd_bank_en0, rd_bank_en1;
    wire [11:0] rd_bank_row0 [0:7];
    wire [11:0] rd_bank_row1 [0:7];
    genvar rb, rk;
    generate
        for (rb = 0; rb < 8; rb = rb + 1) begin: gen_rd_bank
            localparam [2:0] BID = rb;
            wire [15:0] eq_b;
            for (rk = 0; rk < 16; rk = rk + 1) begin: gen_rd_bank_eq
                assign eq_b[rk] = (rd_loc_flat[15*rk +: 3] == BID);
            end
            wire [15:0] sel0 = rd_first & eq_b;
            wire [15:0] sel1 = rd_second & eq_b;
            assign rd_bank_en0[rb] = |sel0;
            assign rd_bank_en1[rb] = |sel1;
            onehot_or_mux16 #(.WIDTH(12)) u_row0 (
                .sel(sel0), .data(rd_row_all), .out(rd_bank_row0[rb])
            );
            onehot_or_mux16 #(.WIDTH(12)) u_row1 (
                .sel(sel1), .data(rd_row_all), .out(rd_bank_row1[rb])
            );
        end
    endgenerate

    wire [15:0] rd_oob;
    generate
        for (rl = 0; rl < 16; rl = rl + 1) begin: gen_rd_oob
            assign rd_oob[rl] = rd_act[rl] &&
                                (rd_addr_q[18*rl +: 18] >= rd_limit);
        end
    endgenerate

    wire rd_bad = !rd_width_ok || (|rd_oob) || (|(rd_act & rd_two));
    wire rd_commit = rd_valid_q && !rd_bad;

    // ---------------- write decode ----------------
    wire wr_width_ok = valid_width(wr_width_q);
    wire [17:0] wr_limit = wr_buffer_q ? 18'd8192 : 18'd32768;
    wire [7:0] wr_act = wr_mask_q;
    wire [15*8-1:0] wr_loc_flat;
    wire [16*12-1:0] wr_row_all;
    wire [16*8-1:0] wr_data_all;
    genvar wl;
    generate
        for (wl = 0; wl < 8; wl = wl + 1) begin: gen_wr_lane
            assign wr_loc_flat[15*wl +: 15] = locate(wr_addr_q[18*wl +: 15], wr_width_q);
            assign wr_row_all[12*wl +: 12]  = wr_loc_flat[15*wl + 3 +: 12];
            assign wr_data_all[8*wl +: 8]   = wr_data_q[8*wl +: 8];
        end
    endgenerate
    assign wr_row_all[16*12-1:8*12] = 96'd0;
    assign wr_data_all[16*8-1:8*8]  = 64'd0;

    wire [8*8-1:0] wr_prev_flat;
    genvar wpi, wpj;
    generate
        for (wpi = 0; wpi < 8; wpi = wpi + 1) begin: gen_wr_prev_i
            for (wpj = 0; wpj < 8; wpj = wpj + 1) begin: gen_wr_prev_j
                if (wpj < wpi) begin: gen_lt
                    assign wr_prev_flat[8*wpi + wpj] =
                        wr_act[wpj] &&
                        (wr_loc_flat[15*wpj +: 3] == wr_loc_flat[15*wpi +: 3]);
                end else begin: gen_ge
                    assign wr_prev_flat[8*wpi + wpj] = 1'b0;
                end
            end
        end
    endgenerate

    wire [7:0] wr_first, wr_second, wr_two;
    genvar wrr;
    generate
        for (wrr = 0; wrr < 8; wrr = wrr + 1) begin: gen_wr_rank
            wire [7:0] prev = wr_prev_flat[8*wrr +: 8];
            wire [7:0] q1 = prev | (prev << 1);
            wire [7:0] q2 = q1 | (q1 << 2);
            wire [7:0] q3 = q2 | (q2 << 4);
            wire [7:0] q_excl = q3 << 1;
            wire any_prev = |prev;
            assign wr_two[wrr] = |(prev & q_excl);
            assign wr_first[wrr] = wr_act[wrr] && !any_prev;
            assign wr_second[wrr] = wr_act[wrr] && any_prev && !wr_two[wrr];
        end
    endgenerate

    wire [7:0] wr_bank_en0, wr_bank_en1;
    wire [11:0] wr_bank_row0 [0:7];
    wire [11:0] wr_bank_row1 [0:7];
    wire [7:0] wr_bank_data0 [0:7];
    wire [7:0] wr_bank_data1 [0:7];
    wire [7:0] wr_extra_bad;
    genvar wb, wk;
    generate
        for (wb = 0; wb < 8; wb = wb + 1) begin: gen_wr_bank
            localparam [2:0] BID = wb;
            wire [7:0] eq_b;
            for (wk = 0; wk < 8; wk = wk + 1) begin: gen_wr_bank_eq
                assign eq_b[wk] = (wr_loc_flat[15*wk +: 3] == BID);
            end
            wire [15:0] sel0 = {8'd0, (wr_first & eq_b)};
            wire [15:0] sel1 = {8'd0, (wr_second & eq_b)};
            assign wr_bank_en0[wb] = |sel0;
            assign wr_bank_en1[wb] = |sel1;
            onehot_or_mux16 #(.WIDTH(12)) u_row0 (
                .sel(sel0), .data(wr_row_all), .out(wr_bank_row0[wb])
            );
            onehot_or_mux16 #(.WIDTH(12)) u_row1 (
                .sel(sel1), .data(wr_row_all), .out(wr_bank_row1[wb])
            );
            onehot_or_mux16 #(.WIDTH(8)) u_data0 (
                .sel(sel0), .data(wr_data_all), .out(wr_bank_data0[wb])
            );
            onehot_or_mux16 #(.WIDTH(8)) u_data1 (
                .sel(sel1), .data(wr_data_all), .out(wr_bank_data1[wb])
            );
            wire same_row = (wr_bank_row0[wb] == wr_bank_row1[wb]);
            wire same_parity = (wr_bank_row0[wb][0] == wr_bank_row1[wb][0]);
            assign wr_extra_bad[wb] = sel1 != 16'd0 &&
                (same_row || (wr_buffer_q && same_parity));
        end
    endgenerate

    wire [7:0] wr_oob;
    generate
        for (wl = 0; wl < 8; wl = wl + 1) begin: gen_wr_oob
            assign wr_oob[wl] = wr_act[wl] &&
                                (wr_addr_q[18*wl +: 18] >= wr_limit);
        end
    endgenerate

    wire wr_bad = !wr_width_ok || (|wr_oob) || (|(wr_act & wr_two)) || (|wr_extra_bad);
    wire wr_commit = wr_valid_q && !wr_bad;

    // ---------------------------------------------------------------
    // Bank instantiations (large = BRAM A, small = distributed RAM B)
    // ---------------------------------------------------------------
    genvar b;
    generate
        for (b = 0; b < 8; b = b + 1) begin: gen_bank
            activation_bank #(
                .ROW_WIDTH(12),
                .USE_BRAM(1)
            ) large_ram (
                .clk(clk),
                .rd0_en(rd_commit && !rd_buffer_q && rd_bank_en0[b]),
                .rd1_en(rd_commit && !rd_buffer_q && rd_bank_en1[b]),
                .rd0_addr(rd_bank_row0[b]),
                .rd1_addr(rd_bank_row1[b]),
                .rd0_data(a0[b]),
                .rd1_data(a1[b]),
                .wr0_en(wr_commit && !wr_buffer_q && wr_bank_en0[b]),
                .wr1_en(wr_commit && !wr_buffer_q && wr_bank_en1[b]),
                .wr0_addr(wr_bank_row0[b]),
                .wr1_addr(wr_bank_row1[b]),
                .wr0_data(wr_bank_data0[b]),
                .wr1_data(wr_bank_data1[b])
            );
            activation_bank #(
                .ROW_WIDTH(10),
                .USE_BRAM(0)
            ) small_ram (
                .clk(clk),
                .rd0_en(rd_commit && rd_buffer_q && rd_bank_en0[b]),
                .rd1_en(rd_commit && rd_buffer_q && rd_bank_en1[b]),
                .rd0_addr(rd_bank_row0[b][9:0]),
                .rd1_addr(rd_bank_row1[b][9:0]),
                .rd0_data(b0[b]),
                .rd1_data(b1[b]),
                .wr0_en(wr_commit && wr_buffer_q && wr_bank_en0[b]),
                .wr1_en(wr_commit && wr_buffer_q && wr_bank_en1[b]),
                .wr0_addr(wr_bank_row0[b][9:0]),
                .wr1_addr(wr_bank_row1[b][9:0]),
                .wr0_data(wr_bank_data0[b]),
                .wr1_data(wr_bank_data1[b])
            );
        end
    endgenerate

    // register read response metadata one cycle after decode
    integer p;
    always @(posedge clk) begin
        if (rst) begin
            rsp_valid <= 1'b0;
            zero_q <= 16'hffff;
            buffer_q <= 1'b0;
            port_q <= 16'd0;
            access_error <= 1'b0;
            for (p = 0; p < 16; p = p + 1)
                bank_q[p] <= 3'd0;
        end else begin
            rsp_valid <= rd_commit;
            if ((rd_valid_q && rd_bad) || (wr_valid_q && wr_bad))
                access_error <= 1'b1;
            if (rd_commit) begin
                zero_q <= rd_zero_q;
                buffer_q <= rd_buffer_q;
                port_q <= rd_lane_port;
                for (p = 0; p < 16; p = p + 1)
                    bank_q[p] <= rd_lane_bank_flat[3*p +: 3];
            end
        end
    end

    // Restore the original position-lane order after the bank reads.
    integer q;
    always @* begin
        rsp_data = 128'd0;
        for (q = 0; q < 16; q = q + 1) begin
            if (!zero_q[q]) begin
                if (buffer_q)
                    rsp_data[8*q +: 8] = port_q[q] ? b1[bank_q[q]] : b0[bank_q[q]];
                else
                    rsp_data[8*q +: 8] = port_q[q] ? a1[bank_q[q]] : a0[bank_q[q]];
            end
        end
    end
endmodule
