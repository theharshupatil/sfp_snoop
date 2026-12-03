// SIMULATION ONLY -- stand-in for the Xilinx IBUFDS primitive so Icarus /
// erilator can compile top.v. Never add this file to the Vivado project
// (Vivado has the real primitive built in).
`timescale 1ns/1ps
module IBUFDS #(
    parameter DIFF_TERM    = "FALSE",
    parameter IBUF_LOW_PWR = "TRUE",
    parameter IOSTANDARD   = "DEFAULT"
)(
    output wire O,
    input  wire I,
    input  wire IB
);
    assign O = I;
endmodule
