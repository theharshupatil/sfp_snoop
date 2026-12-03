// =============================================================================
// uart_monitor.v  -- SIMULATION ONLY
// Listens to a UART line (8N1, LSB first) like the laptop would.
//   * every received byte  -> `data`, `nbytes`++, event `byte_ev`
//   * every '\n'-terminated line -> `last_line` (without \r\n), `nlines`++,
//     event `line_ev`. Lines are right-aligned so you can compare directly
//     with a string literal:   if (mon.last_line == "RX=1388 LOS=0 OK=1") ...
//   * bad stop bit -> `framing_errors`++
// =============================================================================
`timescale 1ns/1ps
module uart_monitor #(
    parameter integer CLKS_PER_BIT = 1736,
    parameter real    CLK_NS       = 5.0      // 200 MHz
)(
    input wire rx
);
    localparam real BIT_NS = CLKS_PER_BIT * CLK_NS;

    reg [7:0]      data           = 8'h00;
    integer        nbytes         = 0;
    integer        nlines         = 0;
    integer        framing_errors = 0;
    reg [8*80-1:0] line           = 0;
    reg [8*80-1:0] last_line      = 0;
    event          byte_ev, line_ev;

    integer k;
    initial begin
        forever begin
            @(negedge rx);
            #(BIT_NS / 2.0);                       // middle of start bit
            if (rx === 1'b0) begin
                for (k = 0; k < 8; k = k + 1) begin
                    #(BIT_NS);
                    data[k] = rx;                  // LSB first
                end
                #(BIT_NS);                         // middle of stop bit
                if (rx !== 1'b1) begin
                    framing_errors = framing_errors + 1;
                    $display("[%0t] UART MONITOR: framing error (stop bit = %b)", $time, rx);
                end
                nbytes = nbytes + 1;
                -> byte_ev;
                if (data == 8'h0A) begin
                    last_line = line;
                    line      = 0;
                    nlines    = nlines + 1;
                    $display("[%0t] UART line %0d: \"%0s\"", $time, nlines, last_line);
                    -> line_ev;
                end else if (data != 8'h0D) begin
                    line = {line[8*79-1:0], data};
                end
            end
        end
    end
endmodule
