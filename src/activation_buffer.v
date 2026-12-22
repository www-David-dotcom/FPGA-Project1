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
    // the "row" here is just a location of a byte
    // we use the following special rule 
    // to make sure for every of the 16 address requested by a tile
    // every bank has only 2 requested addresses, which are in different rows
    // therefore we can read in one beat instead of facing bank conflict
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

    // bit 0 controls port 0, bit 1 controls port 1
    reg[1:0] rden[0:7], wren[0:7]; //read/write enable bit rd/wren[bank][i] enables port i
    reg [11:0] ra0 [0:7], ra1 [0:7]; // read address. each address is 12 bits
    reg [11:0] wa0 [0:7], wa1 [0:7]; // write address
    reg [7:0] wd0 [0:7], wd1 [0:7]; // write data

    wire [7:0] a0 [0:7], a1 [0:7]; // readdata returned by ports 0 and 1 of buffer A
    wire [7:0] b0 [0:7], b1 [0:7]; // readdata returned by ports 0 and 1 of buffer B

    //remember where each requested lane's byte will come from
    // these selectors much be delayed with ram read
    reg [2:0] lane_bank[0:15], bank_q[0:15];
    reg lane_port[0:15], port_q[0:15];
    reg [15:0] zero_q;
    reg buffer_q;
    reg rd_bad, wr_bad;

    integer rc[0:7], wc[0:7];
    integer i, bank_number;
    reg [17:0] address;
    reg [14:0] location;

    always @* begin
        rd_bad = !valid_width(rd_width);
        wr_bad = !valid_width(wr_width);

        address = 0;
        location = 0;
        bank_number = 0;

        for(i = 0;i < 8; i=i+1) begin
            rc[i] = 0;
            wc[i] = 0;
            rden[i] = 0;
            wren[i] = 0;
            ra0[i] = 0;
            ra1[i] = 0;
            wa0[i] = 0;
            wa1[i] = 0;
            wd0[i] = 0;
            wd1[i] = 0;
        end

        // read routing
        // assign each activation lane to a bank and one of its 2 ports
        for(i = 0; i < 16; i = i + 1) begin
            lane_bank[i] = 0;
            lane_port[i] = 0;

            if(!rd_zero[i]) begin
                // get 18 bits of address
                address = rd_addr[18 * i +: 18];

                // check if out of bounds
                if(address >= (rd_buffer ? 18'd8192 : 18'd32768)) rd_bad = 1;

                // locate to get {row, bank}
                location = locate(address[14:0], rd_width);
                bank_number = {29'd0, location[2:0]};
                lane_bank[i] = location[2:0];

                //rc[bank] means how many read requests have already been allocated to this bank
                if(rc[bank_number] == 0) begin
                    // use port 0
                    rden[bank_number][0] = 1;
                    ra0[bank_number] = location[14:3];
                end else if (rc[bank_number] == 1) begin
                    // use port 1
                    lane_port[i] = 1;
                    rden[bank_number][1] = 1;
                    ra1[bank_number] = location[14:3];
                end else rd_bad = 1; // cannot finish in one beat

                rc[bank_number] = rc[bank_number] + 1;
            end
        end

        // write routing
        for (i=0; i<8; i=i+1) begin
            if (wr_mask[i]) begin
                // get an address
                address = wr_addr[18*i +: 18];

                //check it out of bounds
                if (address >= (wr_buffer ? 18'd8192 : 18'd32768)) wr_bad=1;

                // locate hte ports
                location = locate(address[14:0], wr_width);
                bank_number = {29'd0, location[2:0]};

                // wc[bank] means how many write requests have been already allocated to this bank
                if (wc[bank_number]==0) begin
                    // use port 0
                    wren[bank_number][0]=1;
                    wa0[bank_number]=location[14:3];
                    wd0[bank_number]=wr_data[8*i +: 8];

                end else if (wc[bank_number]==1) begin
                    // use port 1
                    wren[bank_number][1]=1;
                    wa1[bank_number]=location[14:3];
                    wd1[bank_number]=wr_data[8*i +: 8];

                    // Small RAM needs one even-row and one odd-row write.
                    // both even_mem and odd_mem has only 1 write port
                    // so when a bank writes 2 bytes in one beat,
                    // it must land in a even row and a odd row exactly
                    if (wr_buffer &&
                        wa0[bank_number][0]==location[3])
                        wr_bad=1;

                    // Never write the same byte from two ports together.
                    if (wa0[bank_number]==location[14:3])
                        wr_bad=1;

                end else begin
                    wr_bad=1;
                end

                wc[bank_number]=wc[bank_number]+1;
            end
        end
    end

    assign rd_ready = !rst && !rd_bad;

    // Read and write may proceed together on opposite buffers.
    // When both select the same buffer, reading takes priority.
    assign wr_ready = !rst && !wr_bad &&
                      (!rd_valid || rd_buffer!=wr_buffer);

    wire read_fire = rd_valid && rd_ready;
    wire write_fire = wr_valid && wr_ready;

    integer p;
    always @(posedge clk) begin
        if (rst) begin
            rsp_valid<=0;
            zero_q<=16'hffff;
            buffer_q<=0;
            access_error<=0;

            for (p=0; p<16; p=p+1) begin
                bank_q[p]<=0;
                port_q[p]<=0;
            end
        end else begin
            rsp_valid<=read_fire;

            if ((rd_valid && rd_bad) || (wr_valid && wr_bad))
                access_error<=1;

            if (read_fire) begin
                zero_q<=rd_zero;
                buffer_q<=rd_buffer;

                for (p=0; p<16; p=p+1) begin
                    bank_q[p]<=lane_bank[p];
                    port_q[p]<=lane_port[p];
                end
            end
        end
    end

    // Restore the original position-lane order after the bank reads.
    integer q;
    always @* begin
        rsp_data=0;

        for (q=0; q<16; q=q+1) begin
            if (!zero_q[q]) begin
                if (buffer_q) // RAM B 
                // get data according to the port num
                    rsp_data[8*q +: 8] =
                        port_q[q] ? b1[bank_q[q]] : b0[bank_q[q]];
                else // RAM A
                // get data according to the port num
                    rsp_data[8*q +: 8] =
                        port_q[q] ? a1[bank_q[q]] : a0[bank_q[q]];
            end
        end
    end

    genvar b;
    generate
        for (b=0; b<8; b=b+1) begin : gen_bank

            // Eight banks * 4096 bytes = 32768-byte buffer A.
            activation_bank #(
                .ROW_WIDTH(12),
                .USE_BRAM(1)
            ) large_ram (
                .clk(clk),
                .rd0_en(read_fire && !rd_buffer && rden[b][0]),
                .rd1_en(read_fire && !rd_buffer && rden[b][1]),
                .rd0_addr(ra0[b]),
                .rd1_addr(ra1[b]),
                .rd0_data(a0[b]),
                .rd1_data(a1[b]),
                .wr0_en(write_fire && !wr_buffer && wren[b][0]),
                .wr1_en(write_fire && !wr_buffer && wren[b][1]),
                .wr0_addr(wa0[b]),
                .wr1_addr(wa1[b]),
                .wr0_data(wd0[b]),
                .wr1_data(wd1[b])
            );

            // Eight banks * 1024 bytes = 8192-byte buffer B.
            activation_bank #(
                .ROW_WIDTH(10),
                .USE_BRAM(0)
            ) small_ram (
                .clk(clk),
                .rd0_en(read_fire && rd_buffer && rden[b][0]),
                .rd1_en(read_fire && rd_buffer && rden[b][1]),
                .rd0_addr(ra0[b][9:0]),
                .rd1_addr(ra1[b][9:0]),
                .rd0_data(b0[b]),
                .rd1_data(b1[b]),
                .wr0_en(write_fire && wr_buffer && wren[b][0]),
                .wr1_en(write_fire && wr_buffer && wren[b][1]),
                .wr0_addr(wa0[b][9:0]),
                .wr1_addr(wa1[b][9:0]),
                .wr0_data(wd0[b]),
                .wr1_data(wd1[b])
            );
        end
    endgenerate

    // Reset clears CONTROL, not stored activations.
    // Always write/load a tensor before reading its values.
endmodule
