// =============================================================================
// tb_top.v  -- full-chip testbench for rtl/top.v (uses sim/stubs/IBUFDS.v)
//   make sim_top
// What the laptop would see: ID line, then RX lines; LED follows power_ok;
// mux reset pin held high; nothing but the mux ever written.
// =============================================================================
`timescale 1ns/1ps
module tb_top;
    localparam real    CLK_NS       = 5.0;
    localparam integer CLKS_PER_BIT = 16;       // fast UART for sim (real: 1736)
    localparam integer I2C_DIV      = 10;       // fast I2C for sim  (real: 500)
    localparam integer POLL_CYCLES  = 40_000;   // (real: 20_000_000 = 100 ms)

    reg  sysclk_p = 0;
    wire sysclk_n = ~sysclk_p;
    always #(CLK_NS/2) sysclk_p = ~sysclk_p;

    wire iic_sda, iic_scl, iic_mux_reset_b, uart_tx, led0;
    pullup (iic_sda);
    pullup (iic_scl);

    top #(
        .CLKS_PER_BIT(CLKS_PER_BIT), .I2C_DIV(I2C_DIV),
        .POLL_CYCLES(POLL_CYCLES), .START_DELAY(200), .RETRY_CYCLES(40_000),
        .RST_CYCLES(100), .TIMESTAMP(0)
    ) dut (
        .sysclk_p(sysclk_p), .sysclk_n(sysclk_n),
        .iic_sda(iic_sda), .iic_scl(iic_scl), .iic_mux_reset_b(iic_mux_reset_b),
        .uart_tx(uart_tx), .led0(led0)
    );

    kc705_i2c_model bus (.sda(iic_sda), .scl(iic_scl), .mux_reset_b(iic_mux_reset_b));
    uart_monitor #(.CLKS_PER_BIT(CLKS_PER_BIT), .CLK_NS(CLK_NS)) mon (.rx(uart_tx));

    integer errors = 0;

    task expect_line(input [8*80-1:0] e);
        begin
            @(mon.line_ev);
            if (mon.last_line !== e) begin
                $display("FAIL: got \"%0s\"\n      exp \"%0s\"", mon.last_line, e); errors = errors + 1;
            end
        end
    endtask

    task wait_line(input [8*80-1:0] e);   // skip lines until e shows up
        integer n;
        begin
            n = 0;
            @(mon.line_ev);
            while (mon.last_line !== e && n < 10) begin n = n + 1; @(mon.line_ev); end
            if (mon.last_line !== e) begin $display("FAIL: never saw \"%0s\"", e); errors = errors + 1; end
        end
    endtask

    initial begin
        $dumpfile("build/tb_top.vcd");
        $dumpvars(0, tb_top);

        #1000;
        if (iic_mux_reset_b !== 1'b1) begin $display("FAIL: IIC_MUX_RESET_B not high"); errors = errors + 1; end

        expect_line("ID=JNT NETWORKS    ");
        expect_line("RX=1388 LOS=0 OK=1");
        if (led0 !== 1'b1) begin $display("FAIL: LED off with good power"); errors = errors + 1; end
        else $display("  ok: LED on");

        bus.set_rx_power(16'h0005);           // 0.5 uW, -33 dBm
        wait_line("RX=0005 LOS=0 OK=0");
        if (led0 !== 1'b0) begin $display("FAIL: LED on with low power"); errors = errors + 1; end
        else $display("  ok: LED off");

        bus.set_rx_power(16'h03E8);           // 100 uW, -10 dBm
        wait_line("RX=03E8 LOS=0 OK=1");

        if (bus.illegal_writes != 0) begin $display("FAIL: illegal writes"); errors = errors + 1; end
        if (bus.mux_writes != 1)     begin $display("FAIL: %0d mux writes, expected 1", bus.mux_writes); errors = errors + 1; end
        errors = errors + mon.framing_errors;

        if (errors == 0) $display("\n*** PASS tb_top ***\n");
        else             $display("\n*** FAIL tb_top: %0d error(s) ***\n", errors);
        $finish;
    end

    initial begin #100_000_000; $display("FAIL: timeout"); $finish; end
endmodule
