// report_fmt.v -- events -> ASCII lines over uart_tx. Spec: SPEC.md section 4.  Test: make sim_fmt
`timescale 1ns/1ps
module report_fmt (
    input  wire         clk, rst,
    input  wire [127:0] vendor,
    input  wire         vendor_valid,
    input  wire [15:0]  rx_power,
    input  wire         los, power_ok,
    input  wire         sample_valid,
    input  wire         err_pulse,
    output reg  [7:0]   tx_data,     // to uart_tx.data
    output reg          tx_start,    // to uart_tx.start (1-cycle pulse)
    input  wire         tx_busy      // from uart_tx.busy
);

    localparam integer NB = 21;                 // longest line: "ID=" + 16 + CR LF
    localparam [7:0]   CR = 8'h0D, LF = 8'h0A;

    localparam [1:0] S_IDLE    = 2'd0,
                     S_SEND    = 2'd1,          // pulse tx_start
                     S_WAIT_HI = 2'd2,          // wait for tx_busy to rise
                     S_WAIT_LO = 2'd3;          // wait for tx_busy to fall

    reg [1:0]      state;
    reg [8*NB-1:0] line;     // first char in the top byte, shifted left per char
    reg [4:0]      left;     // chars still to send

    function [7:0] hex(input [3:0] n);
        hex = (n < 4'd10) ? (8'h30 + {4'h0, n}) : (8'h37 + {4'h0, n});
    endfunction

    always @(posedge clk) begin
        if (rst) begin
            state    <= S_IDLE;
            line     <= {8*NB{1'b0}};
            left     <= 5'd0;
            tx_data  <= 8'h00;
            tx_start <= 1'b0;
        end else begin
            tx_start <= 1'b0;

            case (state)
                // build the whole line from the inputs (latched here)
                S_IDLE: begin
                    if (err_pulse) begin
                        line  <= {"ERR", CR, LF, 128'd0};
                        left  <= 5'd5;
                        state <= S_SEND;
                    end else if (vendor_valid) begin
                        line  <= {"ID=", vendor, CR, LF};
                        left  <= 5'd21;
                        state <= S_SEND;
                    end else if (sample_valid) begin
                        line  <= {"RX=", hex(rx_power[15:12]), hex(rx_power[11:8]),
                                         hex(rx_power[7:4]),   hex(rx_power[3:0]),
                                  " LOS=", (los      ? "1" : "0"),
                                  " OK=",  (power_ok ? "1" : "0"),
                                  CR, LF, 8'h00};
                        left  <= 5'd20;
                        state <= S_SEND;
                    end
                end

                S_SEND: begin
                    tx_data  <= line[8*NB-1 -: 8];
                    tx_start <= 1'b1;
                    state    <= S_WAIT_HI;
                end

                S_WAIT_HI: begin
                    if (tx_busy) state <= S_WAIT_LO;
                end

                S_WAIT_LO: begin
                    if (!tx_busy) begin
                        line <= {line[8*NB-9:0], 8'h00};
                        left <= left - 1'b1;
                        state <= (left == 5'd1) ? S_IDLE : S_SEND;
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
