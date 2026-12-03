// i2c_master.v -- byte-level I2C engine (open-drain). Spec: SPEC.md section 2.  Test: make sim_i2c
`timescale 1ns/1ps
module i2c_master #(parameter CLK_DIV = 500)   // clocks per QUARTER bit: 200e6/(4*500) = 100 kHz SCL
(
    input  wire       clk,
    input  wire       rst,
    input  wire [2:0] cmd,         // command code, see table
    input  wire [7:0] wdata,       // byte for CMD_WRITE
    input  wire       cmd_valid,   // 1-cycle pulse; accepted only when !busy
    output wire       busy,        // high while a command runs
    output reg        done,        // 1-cycle pulse when the command finishes (busy low by then)
    output reg  [7:0] rdata,       // byte from CMD_READ_*, valid when done
    output reg        ack_err,     // after CMD_WRITE: 1 = slave NACKed (nobody home)
    inout  wire       sda,         // open-drain
    inout  wire       scl          // open-drain
);

    localparam [2:0] CMD_START     = 3'd1,
                     CMD_WRITE     = 3'd2,
                     CMD_READ_ACK  = 3'd3,
                     CMD_READ_NACK = 3'd4,
                     CMD_STOP      = 3'd5;

    reg sda_low, scl_low;
    assign sda = sda_low ? 1'b0 : 1'bz;     // open-drain: pull low or release
    assign scl = scl_low ? 1'b0 : 1'bz;
    wire   sda_in = sda;
    wire   scl_in = scl;

    // ---------------- input synchronisers (lines are asynchronous) ----------
    reg [1:0] sda_sync, scl_sync;
    always @(posedge clk) begin
        if (rst) begin
            sda_sync <= 2'b11;
            scl_sync <= 2'b11;
        end else begin
            sda_sync <= {sda_sync[0], (sda_in === 1'b0) ? 1'b0 : 1'b1};
            scl_sync <= {scl_sync[0], (scl_in === 1'b0) ? 1'b0 : 1'b1};
        end
    end
    wire sda_s = sda_sync[1];
    wire scl_s = scl_sync[1];

    // ---------------- quarter-bit timing ----------------
    localparam integer CW = (CLK_DIV < 2) ? 1 : $clog2(CLK_DIV);
    localparam [CW-1:0] DIV_LAST = CLK_DIV - 1;

    reg          running;
    reg [2:0]    cur;       // command being executed
    reg [7:0]    wbyte;     // latched wdata
    reg [1:0]    q;         // quarter Q0..Q3
    reg [3:0]    bitn;      // bit 0..8 (8 = ACK bit) for WRITE/READ
    reg [CW-1:0] cnt;       // clocks inside the quarter

    assign busy = running;

    wire is_write = (cur == CMD_WRITE);
    wire is_read  = (cur == CMD_READ_ACK) || (cur == CMD_READ_NACK);
    wire is_bits  = is_write || is_read;

    // clock stretching: in Q2 SCL has been released; if a slave holds it low, wait
    wire stretch  = is_bits && (q == 2'd2) && !scl_s;

    always @(posedge clk) begin
        if (rst) begin
            running <= 1'b0;
            cur     <= 3'd0;
            wbyte   <= 8'h00;
            q       <= 2'd0;
            bitn    <= 4'd0;
            cnt     <= {CW{1'b0}};
            done    <= 1'b0;
            rdata   <= 8'h00;
            ack_err <= 1'b0;
            sda_low <= 1'b0;
            scl_low <= 1'b0;
        end else begin
            done <= 1'b0;

            if (!running) begin
                if (cmd_valid && cmd >= CMD_START && cmd <= CMD_STOP) begin
                    running <= 1'b1;
                    cur     <= cmd;
                    wbyte   <= wdata;
                    q       <= 2'd0;
                    bitn    <= 4'd0;
                    cnt     <= {CW{1'b0}};
                    if (cmd == CMD_WRITE) ack_err <= 1'b0;
                end
            end else begin
                // ---- action at the first clock of each quarter ----
                if (cnt == {CW{1'b0}}) begin
                    case (cur)
                        CMD_START: case (q)
                            2'd0: sda_low <= 1'b0;          // release SDA (SCL low or idle-high)
                            2'd1: scl_low <= 1'b0;          // release SCL
                            2'd2: sda_low <= 1'b1;          // SDA falls while SCL high = START
                            2'd3: scl_low <= 1'b1;          // SCL low
                        endcase
                        CMD_STOP: case (q)
                            2'd0: begin scl_low <= 1'b1; sda_low <= 1'b1; end
                            2'd1: scl_low <= 1'b0;          // release SCL
                            2'd2: sda_low <= 1'b0;          // SDA rises while SCL high = STOP
                            default: ;
                        endcase
                        default: case (q)                   // WRITE / READ_ACK / READ_NACK bit
                            2'd0: begin
                                if (bitn < 4'd8)
                                    sda_low <= is_write ? ~wbyte[3'd7 - bitn[2:0]] : 1'b0;
                                else
                                    sda_low <= (cur == CMD_READ_ACK);   // master ACK, else release
                            end
                            2'd1: scl_low <= 1'b0;
                            2'd2: ;                                     // sample at end of Q2
                            2'd3: scl_low <= 1'b1;
                        endcase
                    endcase
                end

                // ---- end of quarter ----
                if (stretch) begin
                    cnt <= cnt;                                     // hold while slave stretches
                end else if (cnt == DIV_LAST) begin
                    cnt <= {CW{1'b0}};

                    if (is_bits && q == 2'd2) begin                 // sample SDA mid SCL-high
                        if (bitn < 4'd8) begin
                            if (is_read) rdata <= {rdata[6:0], sda_s};
                        end else if (is_write)
                            ack_err <= sda_s;
                    end

                    if (q == 2'd3) begin
                        if (is_bits && bitn < 4'd8) begin
                            bitn <= bitn + 1'b1;
                            q    <= 2'd0;
                        end else begin
                            running <= 1'b0;
                            done    <= 1'b1;
                        end
                    end else
                        q <= q + 1'b1;
                end else
                    cnt <= cnt + 1'b1;
            end
        end
    end

endmodule
