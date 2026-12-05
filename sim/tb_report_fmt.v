// =============================================================================
// tb_report_fmt.v  -- self-checking testbench for rtl/report_fmt.v (+ uart_tx)
//   make sim_fmt
// Checks exact line formats, upper-case hex, that inputs are latched at the
// event, and that an event arriving while a line is being sent is dropped.
// =============================================================================
`timescale 1ns/1ps
module tb_report_fmt;
    localparam integer CLKS_PER_BIT = 16;          // fast UART for sim
    localparam real    CLK_NS       = 5.0;

    reg clk = 0, rst = 1;
    always #(CLK_NS/2) clk = ~clk;

    reg  [127:0] vendor       = 0;
    reg          vendor_valid = 0;
    reg  [15:0]  rx_power     = 0;
    reg          los = 0, power_ok = 0, sample_valid = 0, err_pulse = 0;
    wire [7:0]   tx_data;
    wire         tx_start, tx_busy, tx;

    report_fmt dut (
        .clk(clk), .rst(rst),
        .vendor(vendor), .vendor_valid(vendor_valid),
        .rx_power(rx_power), .los(los), .power_ok(power_ok),
        .sample_valid(sample_valid), .err_pulse(err_pulse), .us_cnt(32'd0),
        .tx_data(tx_data), .tx_start(tx_start), .tx_busy(tx_busy)
    );

    uart_tx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_tx (
        .clk(clk), .rst(rst), .data(tx_data), .start(tx_start), .tx(tx), .busy(tx_busy)
    );

    uart_monitor #(.CLKS_PER_BIT(CLKS_PER_BIT), .CLK_NS(CLK_NS)) mon (.rx(tx));

    integer errors = 0;

    task expect_line(input [8*80-1:0] e);
        begin
            @(mon.line_ev);
            if (mon.last_line !== e) begin
                $display("FAIL: got \"%0s\"\n      exp \"%0s\"", mon.last_line, e); errors = errors + 1;
            end
        end
    endtask

    // events are spaced a few bit-times apart (real design: 100 ms apart)
    task settle; repeat (4 * CLKS_PER_BIT) @(posedge clk); endtask

    task pulse_sample(input [15:0] r, input l, input ok);
        begin
            settle;
            @(posedge clk);
            rx_power <= r; los <= l; power_ok <= ok; sample_valid <= 1'b1;
            @(posedge clk);
            sample_valid <= 1'b0;
            rx_power <= 16'hXXXX; los <= 1'bx; power_ok <= 1'bx;   // must have been latched
        end
    endtask

    integer lines_before;

    initial begin
        $dumpfile("build/tb_report_fmt.vcd");
        $dumpvars(0, tb_report_fmt);
        repeat (10) @(posedge clk);
        rst <= 0;
        repeat (10) @(posedge clk);

        // 1. ID line
        fork
            begin
                settle;
                @(posedge clk); vendor <= "JNT NETWORKS    "; vendor_valid <= 1'b1;
                @(posedge clk); vendor_valid <= 1'b0; vendor <= 128'hX;
            end
            expect_line("ID=JNT NETWORKS    ");
        join

        // 2. sample lines
        fork pulse_sample(16'h1388, 1'b0, 1'b1); expect_line("RX=1388 LOS=0 OK=1"); join
        fork pulse_sample(16'hABCD, 1'b1, 1'b0); expect_line("RX=ABCD LOS=1 OK=0"); join
        fork pulse_sample(16'h0000, 1'b0, 1'b0); expect_line("RX=0000 LOS=0 OK=0"); join
        fork pulse_sample(16'hF09E, 1'b0, 1'b1); expect_line("RX=F09E LOS=0 OK=1"); join

        // 3. error line
        fork
            begin settle; @(posedge clk); err_pulse <= 1'b1; @(posedge clk); err_pulse <= 1'b0; end
            expect_line("ERR");
        join

        // 4. second event while busy must be dropped (exactly one line comes out)
        lines_before = mon.nlines;
        pulse_sample(16'h1111, 1'b0, 1'b1);       // starts a ~20-char line
        pulse_sample(16'h2222, 1'b0, 1'b1);       // arrives mid-line -> must be dropped
        repeat (40 * 10 * CLKS_PER_BIT) @(posedge clk);
        if (mon.nlines != lines_before + 1 || mon.last_line !== "RX=1111 LOS=0 OK=1") begin
            $display("FAIL: busy-drop: %0d new line(s), last \"%0s\"", mon.nlines - lines_before, mon.last_line);
            errors = errors + 1;
        end else $display("  ok: event during busy line was dropped");

        errors = errors + mon.framing_errors;
        if (errors == 0) $display("\n*** PASS tb_report_fmt (%0d lines) ***\n", mon.nlines);
        else             $display("\n*** FAIL tb_report_fmt: %0d error(s) ***\n", errors);
        $finish;
    end

    initial begin #20_000_000; $display("FAIL: timeout"); $finish; end
endmodule
