`timescale 1ns / 1ps

// convolution weights are stored in 8 rom banks, implemented using BRAM
// fc weights are storedin 8 rom banks, implemented using lut
// bank = output_channel % 8
// this rom is applied for both convolution and fc

// one bank
module weight_rom_bank #(
    parameter integer BANK = 0,
    parameter MEM_DIR = "mem"
)(
    input wire clk,
    input wire en,
    input wire use_fc, 
    input wire [13:0] conv_addr,
    input wire [7:0] fc_addr,
    output wire [7:0] data
);
    (* rom_style = "block"*)
    reg [7:0] conv_rom [0:16383];

    (* rom_style = "distributed" *)
    reg [7:0] fc_rom [0:255];

    reg [7:0] conv_q, fc_q;
    reg fc_select_q;

    // ASCII '0' is 48
    // BANK=0 to 7 selects bank0.mem through bank7.mem
    localparam [7:0] DIGIT = 8'd48 + BANK[7:0];

    //initialize memory contents during FPGA configuration
    initial begin
        $readmemh(
            {MEM_DIR, "/conv_bank", DIGIT, ".mem"},
            conv_rom
        );
        $readmemh(
            {MEM_DIR, "/fc_bank", DIGIT, ".mem"},
            fc_rom
        );
    end

    // address is sampled at the rising edge. The selected byte becomes available after that edge
    always @(posedge clk) begin
        if(en)begin
            fc_select_q <= use_fc;

            if(use_fc) fc_q <= fc_rom[fc_addr];
            else conv_q <= conv_rom[conv_addr];
        end
    end
    assign data = (fc_select_q?fc_q:conv_q);
endmodule


// the whole wgt buffer ROM
// 8 weight banks
// 1 weight per outchannel lane per cycle
// byte layout:
// Conv1: 0 to 799
// Conv2: 800 to 19231
// Conv3: 19232 to 56095
// Conv4; 56096 to 129823
// FC: 129824 to 131103

// a request is accepted when (req_valid && req_ready) at rising edge
// rsp_valid and rsp_data appear together after that edge

module weight_buffer #(
    parameter MEM_DIR = "mem"
)(
    input wire clk,
    input wire rst,

    input wire req_valid,
    output wire req_ready,

    // 8 logical addresses, each 18 bits width
    input wire [143:0] req_addr,
    input wire [7:0] req_mask,

    output reg rsp_valid,
    output wire [63:0] rsp_data,

    output reg address_error
);
    reg [13:0] conv_row [0:7];
    reg [7:0] fc_row [0:7];
    reg [7:0] fc_select;

    reg bad_address;
    reg [7:0] mask_q;

    wire fire = (req_valid && req_ready);

    integer lane;
    integer addr, offset, dot_length;
    integer row_base, oc, term, row;

    always @* begin
        bad_address = 0;
        fc_select = 0;
        addr = 0;
        offset = 0;
        dot_length = 1;
        row_base = 0;
        oc = 0;
        term = 0;
        row = 0;

        for (lane = 0; lane < 8; lane = lane + 1) begin
            conv_row[lane] = 0;
            fc_row[lane] = 0;

            if(req_mask[lane]) begin
                addr = {14'd0, req_addr[18*lane +: 18]};

                offset = addr;
                dot_length = 25;
                row_base = 0;

                if(addr >= 131104) bad_address = 1;
                else begin

                    // identify the layer from its logical address range
                    if(addr >= 129824) begin
                        //fc 
                        offset = addr - 129824;
                        dot_length = 128;
                        fc_select[lane] = 1;
                    end else if (addr >= 56096) begin
                        // conv4
                        offset = addr - 56096;
                        dot_length = 576;
                        row_base = 7012;
                    end else if (addr >= 19232) begin
                        // conv3
                        offset = addr - 19232;
                        dot_length = 576;
                        row_base = 2404;
                    end else if(addr >= 800) begin
                        // conv2
                        offset = addr - 800;
                        dot_length = 288;
                        row_base = 100;
                    end

                    // each output channel owns dot_length weight bytes
                    // oc: output channel number
                    // term: position within that channel's weights
                    if(fc_select[lane]) begin
                        oc = offset / 128;
                        term = offset % 128;
                    end else if(dot_length == 25) begin
                        oc = offset / 25;
                        term = offset % 25;
                    end else if (dot_length == 288) begin
                        oc = offset / 288;
                        term = offset % 288;
                    end else begin
                        oc = offset / 576;
                        term = offset % 576;
                    end 

                    // lane m reads bank m. 
                    // requires channel tiles beginning at multiples of 8
                    if ((oc % 8) != lane) bad_address = 1;
                    
                    // channels 0, 8, 16... share bank 0
                    // oc/ 8 selects the channel group inside that bank
                    row = row_base + (oc / 8) * dot_length + term;
                    
                    conv_row[lane] = row[13:0];
                    fc_row[lane] = row[7:0];
                end
            end
        end
    end

    assign req_ready = (!rst && !bad_address);

    always @(posedge clk) begin
        if (rst) begin
            rsp_valid <= 0;
            mask_q <= 0;
            address_error <= 0;
        end else begin
            rsp_valid <= fire;

            if(fire) mask_q <= req_mask;
            if(req_valid && bad_address) address_error <= 1;
        end
    end

    genvar b;
    generate
        for (b = 0; b < 8; b = b + 1)begin: gen_bank
            wire [7:0] value;

            weight_rom_bank #(
                .BANK(b),
                .MEM_DIR(MEM_DIR)
            )bank(
                .clk(clk),
                .en(fire && req_mask[b]),
                .use_fc(fc_select[b]),
                .conv_addr(conv_row[b]),
                .fc_addr(fc_row[b]),
                .data(value)
            );

            // disabled lanes produce 0
            assign rsp_data[8*b +: 8] = (mask_q[b]?value:8'd0);
        end
    endgenerate
endmodule
