// =============================================================================
// tb_uart_tx.v  -- self-checking testbench for rtl/uart_tx.v
//   make sim_uart
// Checks: idle-high during/after reset, exact bit width, LSB-first data,
// stop bit, busy behaviour, start ignored while busy, back-to-back bytes.
// =============================================================================
`timescale 1ns/1ps
module tb_uart_tx;
    localparam integer CLKS_PER_BIT = 1736;          // real value: 200 MHz / 115200
    localparam real    CLK_NS       = 5.0;
    localparam real    BIT_NS       = CLKS_PER_BIT * CLK_NS;   // 8680 ns

    reg        clk = 0, rst = 1;
    reg  [7:0] data = 8'h00;
    reg        start = 0;
    wire       tx, busy;

    always #(CLK_NS/2) clk = ~clk;

    uart_tx #(.CLKS_PER_BIT(CLKS_PER_BIT)) dut (
        .clk(clk), .rst(rst), .data(data), .start(start), .tx(tx), .busy(busy)
    );

    uart_monitor #(.CLKS_PER_BIT(CLKS_PER_BIT), .CLK_NS(CLK_NS)) mon (.rx(tx));

    // ---------------- scoreboard ----------------
    reg [7:0] exp_q [0:31];
    integer   n_exp = 0, n_got = 0, errors = 0;

    always @(mon.byte_ev) begin
        if (n_got >= n_exp) begin
            $display("FAIL: unexpected extra byte %02h", mon.data); errors = errors + 1;
        end else if (mon.data !== exp_q[n_got]) begin
            $display("FAIL: byte %0d got %02h expected %02h", n_got, mon.data, exp_q[n_got]);
            errors = errors + 1;
        end else
            $display("  ok: byte %0d = %02h", n_got, mon.data);
        n_got = n_got + 1;
    end

    // send one byte: wait until idle, pulse start for one clock
    task send(input [7:0] b);
        begin
            @(posedge clk); while (busy) @(posedge clk);
            data  <= b;
            start <= 1'b1;
            @(posedge clk);
            start <= 1'b0;
            data  <= 8'hXX;              // data may change after start -> DUT must have latched it
            exp_q[n_exp] = b; n_exp = n_exp + 1;
        end
    endtask

    // ---------------- checks ----------------
    realtime t_fall, t_rise;
    integer  i;

    initial begin
        $dumpfile("build/tb_uart_tx.vcd");
        $dumpvars(0, tb_uart_tx);

        // 1. idle high during and after reset
        repeat (5) @(posedge clk);
        if (tx !== 1'b1) begin $display("FAIL: tx not 1 during reset (tx=%b)", tx); errors = errors + 1; end
        rst <= 0;
        repeat (20) @(posedge clk);
        if (tx !== 1'b1 || busy !== 1'b0) begin
            $display("FAIL: after reset expected tx=1 busy=0, got tx=%b busy=%b", tx, busy); errors = errors + 1;
        end

        // 2. 0x55 + exact start-bit width (start bit 0, then bit0 = 1)
        fork
            send(8'h55);
            begin @(negedge tx); t_fall = $realtime; @(posedge tx); t_rise = $realtime; end
        join
        if ((t_rise - t_fall) < BIT_NS - CLK_NS || (t_rise - t_fall) > BIT_NS + CLK_NS) begin
            $display("FAIL: start bit width %0t ns, expected %0t ns", t_rise - t_fall, BIT_NS);
            errors = errors + 1;
        end else
            $display("  ok: bit width = %0t ns (expected %0t)", t_rise - t_fall, BIT_NS);

        // 3. busy must be high during the frame
        @(posedge clk);
        if (busy !== 1'b1) begin $display("FAIL: busy low during frame"); errors = errors + 1; end

        // 4. start pulse while busy must be ignored
        #(BIT_NS * 3);
        @(posedge clk); data <= 8'hEE; start <= 1'b1; @(posedge clk); start <= 1'b0;

        // 5. more patterns, back-to-back
        send(8'hA3);
        send(8'h00);
        send(8'hFF);
        send(8'h0F);
        send(8'h80);
        send(8'h01);
        for (i = 0; i < 4; i = i + 1) send("H" + i);

        // wait for the last frame to finish
        @(posedge clk); while (busy) @(posedge clk);
        #(BIT_NS * 2);
        if (tx !== 1'b1) begin $display("FAIL: tx not idle-high at end"); errors = errors + 1; end

        // ---------------- verdict ----------------
        if (n_got != n_exp) begin
            $display("FAIL: received %0d bytes, expected %0d", n_got, n_exp); errors = errors + 1;
        end
        errors = errors + mon.framing_errors;
        if (errors == 0) $display("\n*** PASS tb_uart_tx (%0d bytes) ***\n", n_got);
        else             $display("\n*** FAIL tb_uart_tx: %0d error(s) ***\n", errors);
        $finish;
    end

    initial begin #50_000_000; $display("FAIL: timeout"); $finish; end
endmodule
