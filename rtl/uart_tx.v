// uart_tx.v -- send one byte, 8N1, LSB first. Spec: SPEC.md section 1.  Test: make sim_uart
`timescale 1ns/1ps
module uart_tx #(parameter CLKS_PER_BIT = 1736)   // 200e6 / 115200
(
    input  wire       clk,
    input  wire       rst,
    input  wire [7:0] data,
    input  wire       start,     // 1-cycle pulse; ignored while busy
    output reg        tx,        // line; idle = 1
    output wire       busy       // 1 from the cycle after start until stop bit ends
);

    localparam integer CW = (CLKS_PER_BIT < 2) ? 1 : $clog2(CLKS_PER_BIT);
    localparam [CW-1:0] LAST = CLKS_PER_BIT - 1;

    localparam [1:0] S_IDLE  = 2'd0,
                     S_START = 2'd1,
                     S_DATA  = 2'd2,
                     S_STOP  = 2'd3;

    reg [1:0]    state;
    reg [CW-1:0] cnt;       // bit timer
    reg [2:0]    bit_idx;   // data bit being sent
    reg [7:0]    shreg;     // latched byte, shifted right (LSB first)

    assign busy = (state != S_IDLE);

    always @(posedge clk) begin
        if (rst) begin
            state   <= S_IDLE;
            cnt     <= {CW{1'b0}};
            bit_idx <= 3'd0;
            shreg   <= 8'h00;
            tx      <= 1'b1;
        end else begin
            case (state)
                S_IDLE: begin
                    tx      <= 1'b1;
                    cnt     <= {CW{1'b0}};
                    bit_idx <= 3'd0;
                    if (start) begin
                        shreg <= data;          // latch: data may change after the pulse
                        tx    <= 1'b0;          // start bit
                        state <= S_START;
                    end
                end

                S_START: begin
                    if (cnt == LAST) begin
                        cnt   <= {CW{1'b0}};
                        tx    <= shreg[0];
                        state <= S_DATA;
                    end else
                        cnt <= cnt + 1'b1;
                end

                S_DATA: begin
                    if (cnt == LAST) begin
                        cnt <= {CW{1'b0}};
                        if (bit_idx == 3'd7) begin
                            tx    <= 1'b1;      // stop bit
                            state <= S_STOP;
                        end else begin
                            bit_idx <= bit_idx + 1'b1;
                            shreg   <= {1'b0, shreg[7:1]};
                            tx      <= shreg[1];
                        end
                    end else
                        cnt <= cnt + 1'b1;
                end

                S_STOP: begin
                    if (cnt == LAST) begin
                        cnt   <= {CW{1'b0}};
                        state <= S_IDLE;
                    end else
                        cnt <= cnt + 1'b1;
                end

                default: begin
                    state <= S_IDLE;
                    tx    <= 1'b1;
                end
            endcase
        end
    end

endmodule
