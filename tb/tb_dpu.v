`timescale 1ns / 1ps

// full model simulation testbench

module tb_dpu;
    reg clk;
    reg rst;

    // 100 Mhz clock
    always #5 clk = ~clk;

    reg start;
    wire busy;
    wire done;
    wire [2:0] current_layer;

    // simple 1-byte io interface (just for simulation)
    reg host_wr_valid;
    wire host_wr_ready;
    reg host_wr_buffer;
    reg [5:0] host_wr_width;
    reg [14:0] host_wr_addr;
    reg [7:0] host_wr_data;
    reg host_rd_valid;
    wire host_rd_ready;
    reg host_rd_buffer;
    reg [5:0] host_rd_width;
    reg [14:0] host_rd_addr;
    wire host_rd_rsp_valid;
    wire [7:0] host_rd_data;

    // ext_* io wire between dpu_io_adapter and dpu_top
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
    wire[5:0] ext_rd_width;
    wire [287:0] ext_rd_addr;
    wire [15:0] ext_rd_zero;
    wire ext_rd_rsp_valid;
    wire [127:0] ext_rd_rsp_data;

    // dbg data
    wire act_error;
    wire wgt_error;

    // storage for 1 input image and 1 output result
    reg [7:0] input_bytes [0:1023];
    reg [7:0] expected_bytes [0:9];
    reg [7:0] output_bytes [0:9];

    // img_failed[i] means image i has the wrong results
    reg img_failed [1:8];

    integer img;
    integer i;
    integer fd;
    integer ch;
    integer timeout;
    integer fail_count;
    integer first_fail;
    integer signed_out;
    integer signed_exp;
    reg image_pass;

    // 160 bytes is enough for the dataset path strings below
    reg [8*160-1:0] path;

    localparam MAX_WAIT_CYCLES = 2000000;
    localparam NUM_IMAGES = 8;

    // accelerator + swappable host io adapter
    dpu_top #(
        .MEM_DIR("mem")
    ) dut (
        .clk(clk),
        .rst(rst),
        .start(start),
        .busy(busy),
        .done(done),
        .current_layer(current_layer),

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

        .act_error(act_error),
        .wgt_error(wgt_error)
    );

    dpu_io_adapter u_adapter (
        .host_wr_valid(host_wr_valid),
        .host_wr_ready(host_wr_ready),
        .host_wr_buffer(host_wr_buffer),
        .host_wr_width(host_wr_width),
        .host_wr_addr(host_wr_addr),
        .host_wr_data(host_wr_data),

        .host_rd_valid(host_rd_valid),
        .host_rd_ready(host_rd_ready),
        .host_rd_buffer(host_rd_buffer),
        .host_rd_width(host_rd_width),
        .host_rd_addr(host_rd_addr),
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

    // reset accelerator
    task apply_reset;
    begin
        @(negedge clk);
        rst = 1'b1;
        host_wr_valid = 1'b0;
        host_rd_valid = 1'b0;
        start = 1'b0;
        repeat (3) @(negedge clk);
        rst = 1'b0;
        @(negedge clk);
    end
    endtask

    // write 1 byte into activation buffer
    task host_write_byte;
        input buffer_sel;
        input [5:0] width_value;
        input [14:0] address_value;
        input [7:0] data_value;
    begin
        @(negedge clk);
        host_wr_valid = 1'b1;
        host_wr_buffer = buffer_sel;
        host_wr_width = width_value;
        host_wr_addr = address_value;
        host_wr_data = data_value;

        @(posedge clk);
        while (!host_wr_ready) begin
            @(posedge clk);
        end

        @(negedge clk);
        host_wr_valid = 1'b0;
    end
    endtask

    // read 1 byte from activation buffer
    task host_read_byte;
        input buffer_sel;
        input [5:0] width_value;
        input [14:0] address_value;
        output [7:0] data_out;
    begin
        @(negedge clk);
        host_rd_valid = 1'b1;
        host_rd_buffer = buffer_sel;
        host_rd_width = width_value;
        host_rd_addr = address_value;

        @(posedge clk);
        while (!host_rd_ready) begin
            @(posedge clk);
        end

        @(negedge clk);
        host_rd_valid = 1'b0;

        while (!host_rd_rsp_valid) begin
            @(negedge clk);
        end
        data_out = host_rd_data;
    end
    endtask

    initial begin
        clk = 1'b0;
        rst = 1'b1;
        start = 1'b0;

        host_wr_valid = 1'b0;
        host_wr_buffer = 1'b1;
        host_wr_width = 6'd32;
        host_wr_addr = 15'd0;
        host_wr_data = 8'd0;

        host_rd_valid = 1'b0;
        host_rd_buffer = 1'b0;
        host_rd_width = 6'd1;
        host_rd_addr = 15'd0;

        fail_count = 0;
        for (i = 1; i <= NUM_IMAGES; i = i + 1)
            img_failed[i] = 1'b0;

        for (img = 1; img <= NUM_IMAGES; img = img + 1) begin
            apply_reset();

            // load input image bytes
            $sformat(path,
                     "Final Project Description and Data Description/data/im%0d/conv1.input.dat",
                     img);
            fd = $fopen(path, "rb");
            if (fd == 0) begin
                $display("ERROR: cannot open %0s", path);
                $finish;
            end
            for (i = 0; i < 1024; i = i + 1) begin
                ch = $fgetc(fd);
                if (ch < 0) begin
                    $display("ERROR: input file is shorter than 1024 bytes");
                    $finish;
                end
                input_bytes[i] = ch[7:0];
            end
            $fclose(fd);

            // load expected output logits
            $sformat(path,
                     "Final Project Description and Data Description/data/im%0d/fc.output.dat",
                     img);
            fd = $fopen(path, "rb");
            if (fd == 0) begin
                $display("ERROR: cannot open %0s", path);
                $finish;
            end
            for (i = 0; i < 10; i = i + 1) begin
                ch = $fgetc(fd);
                if (ch < 0) begin
                    $display("ERROR: output file is shorter than 10 bytes");
                    $finish;
                end
                expected_bytes[i] = ch[7:0];
            end
            $fclose(fd);

            // write input into activation buffer B (width 32)
            for (i = 0; i < 1024; i = i + 1) begin
                host_write_byte(1'b1, 6'd32, i[14:0], input_bytes[i]);
            end

            // start model
            @(negedge clk);
            start = 1'b1;
            @(negedge clk);
            start = 1'b0;

            timeout = 0;
            while (!done && (timeout < MAX_WAIT_CYCLES)) begin
                @(posedge clk);
                timeout = timeout + 1;
            end

            image_pass = (done === 1'b1) &&
                         (timeout < MAX_WAIT_CYCLES) &&
                         (act_error === 1'b0) &&
                         (wgt_error === 1'b0);

            // read all 10 output logits from activation buffer A (width 1)
            for (i = 0; i < 10; i = i + 1) begin
                host_read_byte(1'b0, 6'd1, i[14:0], output_bytes[i]);
            end

            // compare the whole output logit vector, not just argmax
            for (i = 0; i < 10; i = i + 1) begin
                if (output_bytes[i] !== expected_bytes[i])
                    image_pass = 1'b0;
            end

            if (image_pass) begin
                $display("im%0d: PASS", img);
            end else begin
                fail_count = fail_count + 1;
                img_failed[img] = 1'b1;
                $display("im%0d: FAIL", img);
            end

            // print full logits (signed 8-bit) for every image
            $write("  got:");
            for (i = 0; i < 10; i = i + 1) begin
                if (output_bytes[i] >= 8'h80)
                    signed_out = output_bytes[i] - 256;
                else
                    signed_out = output_bytes[i];
                $write(" %0d", signed_out);
            end
            $write("\n");

            $write("  exp:");
            for (i = 0; i < 10; i = i + 1) begin
                if (expected_bytes[i] >= 8'h80)
                    signed_exp = expected_bytes[i] - 256;
                else
                    signed_exp = expected_bytes[i];
                $write(" %0d", signed_exp);
            end
            $write("\n");
        end

        if (fail_count == 0) begin
            $display("ALL PASS");
        end else begin
            $write("FAIL: ");
            first_fail = 1;
            for (i = 1; i <= NUM_IMAGES; i = i + 1) begin
                if (img_failed[i]) begin
                    if (!first_fail)
                        $write(", ");
                    $write("%0d", i);
                    first_fail = 0;
                end
            end
            $write("\n");
        end

        $finish;
    end

endmodule
