`timescale 1ns / 1ps

// Unit testbench for agu:
// - compares generated activation/weight addresses against a reference formula
// - checks padding (req_zero), position/channel masks, first/last, done
// - covers conv1 (edge tiles), conv2, conv3, conv4, and FC (partial tile/mask)
module tb_agu;
    reg clk;
    reg rst;
    reg start;

    reg [7:0] cfg_in_h;
    reg [7:0] cfg_in_w;
    reg [7:0] cfg_in_channels;
    reg [7:0] cfg_out_channels;
    reg [7:0] cfg_out_h;
    reg [7:0] cfg_out_w;
    reg [2:0] cfg_kernel;
    reg [1:0] cfg_stride;
    reg [2:0] cfg_padding;
    reg [17:0] cfg_input_base;
    reg [17:0] cfg_weight_base;
    reg [7:0] cfg_channel_base;
    reg [7:0] cfg_tile_y;
    reg [7:0] cfg_tile_x;

    wire busy;
    wire done;
    wire req_valid;
    reg req_ready;
    wire req_first;
    wire req_last;
    wire [287:0] req_act_addr;
    wire [143:0] req_wgt_addr;
    wire [15:0] req_zero;
    wire [15:0] position_mask;
    wire [7:0] channel_mask;

    integer errors;
    integer checks;

    agu #(
        .OC_LANES(8),
        .POS_LANES(16),
        .ADDR_WIDTH(18)
    ) dut (
        .clk(clk),
        .rst(rst),
        .start(start),
        .cfg_in_h(cfg_in_h),
        .cfg_in_w(cfg_in_w),
        .cfg_in_channels(cfg_in_channels),
        .cfg_out_channels(cfg_out_channels),
        .cfg_out_h(cfg_out_h),
        .cfg_out_w(cfg_out_w),
        .cfg_kernel(cfg_kernel),
        .cfg_stride(cfg_stride),
        .cfg_padding(cfg_padding),
        .cfg_input_base(cfg_input_base),
        .cfg_weight_base(cfg_weight_base),
        .cfg_channel_base(cfg_channel_base),
        .cfg_tile_y(cfg_tile_y),
        .cfg_tile_x(cfg_tile_x),
        .busy(busy),
        .done(done),
        .req_valid(req_valid),
        .req_ready(req_ready),
        .req_first(req_first),
        .req_last(req_last),
        .req_act_addr(req_act_addr),
        .req_wgt_addr(req_wgt_addr),
        .req_zero(req_zero),
        .position_mask(position_mask),
        .channel_mask(channel_mask)
    );

    always #5 clk = ~clk;

    task apply_reset;
    begin
        @(negedge clk);
        rst = 1'b1;
        start = 1'b0;
        req_ready = 1'b0;
        repeat (2) @(negedge clk);
        rst = 1'b0;
        @(negedge clk);
    end
    endtask

    // Run one tile and check every accepted request against the reference model.
    task run_tile;
        input integer tile_y_in;
        input integer tile_x_in;
        input integer channel_base_in;

        integer h_i, w_i, cin_i, cout_i, oh_i, ow_i;
        integer k_i, stride_i, pad_i, inbase_i, wbase_i;
        integer kk, total_beats, plane, wcnt;
        integer b, ic, ky, kx, rem;
        integer row, col, p, m;
        integer y0, x0, iy, ix;
        integer exp_addr, exp_waddr;
        integer setup_wait;
        reg [15:0] exp_zero;
        reg [15:0] exp_pmask;
        reg [7:0] exp_cmask;
    begin
        h_i = cfg_in_h;
        w_i = cfg_in_w;
        cin_i = cfg_in_channels;
        cout_i = cfg_out_channels;
        oh_i = cfg_out_h;
        ow_i = cfg_out_w;
        k_i = cfg_kernel;
        stride_i = cfg_stride;
        pad_i = cfg_padding;
        inbase_i = cfg_input_base;
        wbase_i = cfg_weight_base;

        kk = k_i * k_i;
        total_beats = cin_i * kk;
        plane = h_i * w_i;
        wcnt = cin_i * kk;

        cfg_tile_y = tile_y_in[7:0];
        cfg_tile_x = tile_x_in[7:0];
        cfg_channel_base = channel_base_in[7:0];

        @(negedge clk);
        start = 1'b1;
        req_ready = 1'b0;

        // One posedge with start=1 captures the config and starts the tile
        @(negedge clk);
        start = 1'b0;

        // Wait for the 4-stage tile setup pipeline (req_valid stays low during setup)
        setup_wait = 0;
        while ((req_valid !== 1'b1) && (setup_wait < 32)) begin
            @(negedge clk);
            setup_wait = setup_wait + 1;
        end

        for (b = 0; b < total_beats; b = b + 1) begin
            ic = b / kk;
            rem = b % kk;
            ky = rem / k_i;
            kx = rem % k_i;

            checks = checks + 1;
            if (req_valid !== 1'b1) begin
                $display("FAIL: req_valid low at beat %0d", b);
                errors = errors + 1;
            end
            checks = checks + 2;
            if (req_first !== (b == 0)) begin
                $display("FAIL: req_first mismatch at beat %0d got=%b", b, req_first);
                errors = errors + 1;
            end
            if (req_last !== (b == total_beats - 1)) begin
                $display("FAIL: req_last mismatch at beat %0d got=%b", b, req_last);
                errors = errors + 1;
            end

            // Build expected position lanes
            exp_zero = 16'hffff;
            exp_pmask = 16'h0000;
            row = tile_y_in;
            col = tile_x_in;

            for (p = 0; p < 16; p = p + 1) begin
                exp_addr = 0;
                if ((row < oh_i) && (col < ow_i)) begin
                    exp_pmask[p] = 1'b1;
                    y0 = row * stride_i - pad_i;
                    x0 = col * stride_i - pad_i;
                    iy = y0 + ky;
                    ix = x0 + kx;
                    if ((iy >= 0) && (iy < h_i) && (ix >= 0) && (ix < w_i)) begin
                        exp_zero[p] = 1'b0;
                        exp_addr = inbase_i + ic * plane +
                                   y0 * w_i + x0 + ky * w_i + kx;
                    end
                end
                if (col == ow_i - 1) begin
                    col = 0;
                    row = row + 1;
                end else begin
                    col = col + 1;
                end

                checks = checks + 1;
                if (req_act_addr[18*p +: 18] !== exp_addr[17:0]) begin
                    $display("FAIL: act addr beat=%0d lane=%0d got=%0d expected=%0d",
                             b, p, req_act_addr[18*p +: 18], exp_addr);
                    errors = errors + 1;
                end
            end

            checks = checks + 2;
            if (req_zero !== exp_zero) begin
                $display("FAIL: req_zero beat=%0d got=0x%04x expected=0x%04x",
                         b, req_zero, exp_zero);
                errors = errors + 1;
            end
            if (position_mask !== exp_pmask) begin
                $display("FAIL: position_mask beat=%0d got=0x%04x expected=0x%04x",
                         b, position_mask, exp_pmask);
                errors = errors + 1;
            end

            // Build expected weight lanes
            exp_cmask = 8'h00;
            for (m = 0; m < 8; m = m + 1) begin
                if ((channel_base_in + m) < cout_i) begin
                    exp_cmask[m] = 1'b1;
                    exp_waddr = wbase_i + (channel_base_in + m) * wcnt + b;
                end else begin
                    exp_waddr = 0;
                end
                checks = checks + 1;
                if (req_wgt_addr[18*m +: 18] !== exp_waddr[17:0]) begin
                    $display("FAIL: wgt addr beat=%0d lane=%0d got=%0d expected=%0d",
                             b, m, req_wgt_addr[18*m +: 18], exp_waddr);
                    errors = errors + 1;
                end
            end
            checks = checks + 1;
            if (channel_mask !== exp_cmask) begin
                $display("FAIL: channel_mask beat=%0d got=0x%02x expected=0x%02x",
                         b, channel_mask, exp_cmask);
                errors = errors + 1;
            end

            // Accept this request at the next posedge
            req_ready = 1'b1;
            @(negedge clk);
        end

        req_ready = 1'b0;
        checks = checks + 3;
        if (done !== 1'b1) begin
            $display("FAIL: done not high after last beat");
            errors = errors + 1;
        end
        if (busy !== 1'b0) begin
            $display("FAIL: busy still high after last beat");
            errors = errors + 1;
        end
        if (req_valid !== 1'b0) begin
            $display("FAIL: req_valid still high after last beat");
            errors = errors + 1;
        end
    end
    endtask

    initial begin
        clk = 1'b0;
        rst = 1'b1;
        start = 1'b0;
        req_ready = 1'b0;
        cfg_in_h = 8'd0;
        cfg_in_w = 8'd0;
        cfg_in_channels = 8'd0;
        cfg_out_channels = 8'd0;
        cfg_out_h = 8'd0;
        cfg_out_w = 8'd0;
        cfg_kernel = 3'd0;
        cfg_stride = 2'd0;
        cfg_padding = 3'd0;
        cfg_input_base = 18'd0;
        cfg_weight_base = 18'd0;
        cfg_channel_base = 8'd0;
        cfg_tile_y = 8'd0;
        cfg_tile_x = 8'd0;
        errors = 0;
        checks = 0;

        // ================================================================
        // Conv1: 32x32x1 -> 32x32x32, k=5, stride=1, pad=2
        // ================================================================
        apply_reset();
        cfg_in_h = 8'd32; cfg_in_w = 8'd32;
        cfg_in_channels = 8'd1; cfg_out_channels = 8'd32;
        cfg_out_h = 8'd32; cfg_out_w = 8'd32;
        cfg_kernel = 3'd5; cfg_stride = 2'd1; cfg_padding = 3'd2;
        cfg_input_base = 18'd0; cfg_weight_base = 18'd0;
        run_tile(0, 0, 0);    // top-left tile, exercises top/left padding
        apply_reset();
        run_tile(0, 16, 0);   // top-right tile, exercises right padding
        apply_reset();
        run_tile(31, 0, 0);   // bottom-left tile, exercises bottom padding

        // ================================================================
        // Conv2: 16x16x32 -> 16x16x64, k=3, stride=1, pad=1
        // ================================================================
        apply_reset();
        cfg_in_h = 8'd16; cfg_in_w = 8'd16;
        cfg_in_channels = 8'd32; cfg_out_channels = 8'd64;
        cfg_out_h = 8'd16; cfg_out_w = 8'd16;
        cfg_kernel = 3'd3; cfg_stride = 2'd1; cfg_padding = 3'd1;
        cfg_input_base = 18'd0; cfg_weight_base = 18'd800;
        run_tile(0, 0, 0);
        apply_reset();
        run_tile(15, 0, 0);   // bottom row, exercises bottom/right padding

        // ================================================================
        // Conv3: 16x16x64 -> 8x8x64, k=3, stride=2, pad=1
        // ================================================================
        apply_reset();
        cfg_in_h = 8'd16; cfg_in_w = 8'd16;
        cfg_in_channels = 8'd64; cfg_out_channels = 8'd64;
        cfg_out_h = 8'd8; cfg_out_w = 8'd8;
        cfg_kernel = 3'd3; cfg_stride = 2'd2; cfg_padding = 3'd1;
        cfg_input_base = 18'd0; cfg_weight_base = 18'd19232;
        run_tile(0, 0, 0);    // rows 0-1
        apply_reset();
        run_tile(6, 0, 0);    // rows 6-7

        // ================================================================
        // Conv4: 8x8x64 -> 4x4x128, k=3, stride=2, pad=1
        // 4x4 = 16 positions -> one tile covers all rows
        // ================================================================
        apply_reset();
        cfg_in_h = 8'd8; cfg_in_w = 8'd8;
        cfg_in_channels = 8'd64; cfg_out_channels = 8'd128;
        cfg_out_h = 8'd4; cfg_out_w = 8'd4;
        cfg_kernel = 3'd3; cfg_stride = 2'd2; cfg_padding = 3'd1;
        cfg_input_base = 18'd0; cfg_weight_base = 18'd56096;
        run_tile(0, 0, 0);

        // ================================================================
        // FC: 1x1x128 -> 1x1x10, treated as 1x1 conv
        // ================================================================
        apply_reset();
        cfg_in_h = 8'd1; cfg_in_w = 8'd1;
        cfg_in_channels = 8'd128; cfg_out_channels = 8'd10;
        cfg_out_h = 8'd1; cfg_out_w = 8'd1;
        cfg_kernel = 3'd1; cfg_stride = 2'd1; cfg_padding = 3'd0;
        cfg_input_base = 18'd0; cfg_weight_base = 18'd129824;
        run_tile(0, 0, 0);    // channels 0..7
        apply_reset();
        run_tile(0, 0, 8);    // channels 8..9, partial channel mask

        if (errors == 0)
            $display("AGU TB: PASS (%0d checks)", checks);
        else
            $display("AGU TB: FAIL (%0d errors / %0d checks)", errors, checks);
        $finish;
    end
endmodule
