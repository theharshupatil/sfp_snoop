// =============================================================================
// tb_report_fmt_ts.v -- report_fmt with TIMESTAMP=1
//   make sim_fmt_ts
// Checks the 31-char timestamped line, that the timestamp is the value at the
// sample_valid pulse (latched), and that the ID / ERR lines are unchanged.
// =============================================================================
`timescale 1ns/1ps
module tb_report_fmt_ts;
    localparam integer CLKS_PER_BIT = 16;
    localparam real    CLK_NS       = 5.0;

    reg clk = 0, rst = 1;
    always #(CLK_NS/2) clk = ~clk;

    reg  [127:0] vendor = 0;
    reg          vendor_valid = 0;
    reg  [15:0]  rx_power = 0;
    reg          los = 0, power_ok = 0, sample_valid = 0, err_pulse = 0;
    reg  [31:0]  us_cnt = 0;
    wire [7:0]   tx_data;
    wire         tx_start, tx_busy, tx;

    report_fmt #(.TIMESTAMP(1)) dut (
        .clk(clk), .rst(rst),
        .vendor(vendor), .vendor_valid(vendor_valid),
        .rx_power(rx_power), .los(los), .power_ok(power_ok),
        .sample_valid(sample_valid), .err_pulse(err_pulse), .us_cnt(us_cnt),
        .tx_data(tx_data), .tx_start(tx_start), .tx_busy(tx_busy)
    );
    uart_tx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_tx (
        .clk(clk), .rst(rst), .data(tx_data), .start(tx_start), .tx(tx), .busy(tx_busy)
    );
    uart_monitor #(.CLKS_PER_BIT(CLKS_PER_BIT), .CLK_NS(CLK_NS)) mon (.rx(tx));

    integer errors = 0;
    task settle; repeat (4 * CLKS_PER_BIT) @(posedge clk); endtask
    task expect_line(input [8*80-1:0] e);
        begin
            @(mon.line_ev);
            if (mon.last_line !== e) begin
                $display("FAIL: got \"%0s\"\n      exp \"%0s\"", mon.last_line, e); errors = errors + 1;
            end else $display("  ok: \"%0s\"", e);
        end
    endtask
    task pulse_sample(input [31:0] ts, input [15:0] r, input l, input ok);
        begin
            settle; @(posedge clk);
            us_cnt <= ts; rx_power <= r; los <= l; power_ok <= ok; sample_valid <= 1'b1;
            @(posedge clk);
            sample_valid <= 1'b0;
            us_cnt <= 32'hDEADBEEF;                  // counter keeps running -> must have been latched
            rx_power <= 16'hXXXX; los <= 1'bx; power_ok <= 1'bx;
        end
    endtask

    initial begin
        $dumpfile("build/tb_report_fmt_ts.vcd");
        $dumpvars(0, tb_report_fmt_ts);
        repeat (10) @(posedge clk); rst <= 0;

        fork
            begin settle; @(posedge clk); vendor <= "JNT NETWORKS    "; vendor_valid <= 1;
                  @(posedge clk); vendor_valid <= 0; end
            expect_line("ID=JNT NETWORKS    ");
        join
        fork pulse_sample(32'h0001F3A0, 16'h1388, 0, 1); expect_line("T=0001F3A0 RX=1388 LOS=0 OK=1"); join
        fork pulse_sample(32'hFFFFFFFF, 16'h000E, 1, 0); expect_line("T=FFFFFFFF RX=000E LOS=1 OK=0"); join
        fork pulse_sample(32'h00000000, 16'hABCD, 0, 0); expect_line("T=00000000 RX=ABCD LOS=0 OK=0"); join
        fork begin settle; @(posedge clk); err_pulse <= 1; @(posedge clk); err_pulse <= 0; end
             expect_line("ERR"); join

        errors = errors + mon.framing_errors;
        if (errors == 0) $display("\n*** PASS tb_report_fmt_ts ***\n");
        else             $display("\n*** FAIL tb_report_fmt_ts: %0d error(s) ***\n", errors);
        $finish;
    end
    initial begin #20_000_000; $display("FAIL: timeout"); $finish; end
endmodule
