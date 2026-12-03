// sfp_ddm_reader.v -- mux select, SFP ID, DDM polling. Spec: SPEC.md section 3.  Test: make sim_reader
`timescale 1ns/1ps
module sfp_ddm_reader #(
    parameter integer START_DELAY  = 2_000_000,    // 10 ms after reset before first I2C
    parameter integer POLL_CYCLES  = 20_000_000,   // 100 ms between samples
    parameter integer RETRY_CYCLES = 200_000_000   // 1 s wait after an error
)(
    input  wire         clk, rst,
    // --- to i2c_master ---
    output reg  [2:0]   cmd,
    output reg  [7:0]   wdata,
    output reg          cmd_valid,     // 1-cycle pulse, only when !busy
    input  wire         busy, done,
    input  wire [7:0]   rdata,
    input  wire         ack_err,
    // --- results ---
    output reg  [127:0] vendor,        // A0h bytes 20..35, byte 20 in [127:120]
    output reg          vendor_valid,  // 1-cycle pulse when vendor is updated
    output reg  [7:0]   ddm_type,      // A0h byte 92
    output reg  [15:0]  rx_thresh,     // A2h bytes 38..39 (RX power low warning)
    output reg  [15:0]  rx_power,      // A2h bytes 104..105, MSB first, 0.1 uW/LSB
    output reg          los,           // A2h byte 110 bit 1
    output reg          power_ok,      // !los && rx_power >= rx_thresh
    output reg          sample_valid,  // 1-cycle pulse per new sample
    output reg          err_pulse      // 1-cycle pulse when a transaction got a NACK
);

    localparam [2:0] CMD_START     = 3'd1,
                     CMD_WRITE     = 3'd2,
                     CMD_READ_ACK  = 3'd3,
                     CMD_READ_NACK = 3'd4,
                     CMD_STOP      = 3'd5;

    // ---------------- jobs ----------------
    localparam [2:0] J_MUX    = 3'd0,   // START E8 10 STOP (the only data write)
                     J_VENDOR = 3'd1,   // A0h 20..35
                     J_TYPE   = 3'd2,   // A0h 92
                     J_THRESH = 3'd3,   // A2h 38..39
                     J_LIVE   = 3'd4;   // A2h 104..110

    // ---------------- top-level states ----------------
    localparam [1:0] S_WAIT  = 2'd0,    // delay counter running
                     S_ISSUE = 2'd1,    // send the command for `step`
                     S_DONE  = 2'd2;    // wait for i2c_master done

    // sub-sequence steps (generic "read N bytes from D at R")
    //   0 START, 1 WRITE D, 2 WRITE R, 3 START, 4 WRITE D|1, 5 READ xN, 6 STOP
    // MUX job: 0 START, 1 WRITE E8, 2 WRITE 10, 6 STOP

    reg [1:0]   state;
    reg [2:0]   job;
    reg [2:0]   step;
    reg [4:0]   nleft;          // bytes still to read
    reg [31:0]  wcnt;           // delay counter
    reg         err_flag;       // current STOP closes a failed transaction
    reg [127:0] rbuf;           // collected bytes, newest in [7:0]

    // per-job device address (write form), register / data byte, byte count
    reg [7:0] j_dev, j_reg;
    reg [4:0] j_len;
    always @(*) begin
        case (job)
            J_MUX:    begin j_dev = 8'hE8; j_reg = 8'h10;  j_len = 5'd0;  end
            J_VENDOR: begin j_dev = 8'hA0; j_reg = 8'd20;  j_len = 5'd16; end
            J_TYPE:   begin j_dev = 8'hA0; j_reg = 8'd92;  j_len = 5'd1;  end
            J_THRESH: begin j_dev = 8'hA2; j_reg = 8'd38;  j_len = 5'd2;  end
            default:  begin j_dev = 8'hA2; j_reg = 8'd104; j_len = 5'd7;  end
        endcase
    end

    // live-sample decode from the 7-byte burst (bytes 104..110)
    wire [15:0] live_rx  = rbuf[55:40];
    wire        live_los = rbuf[1];      // byte 110 bit 1

    always @(posedge clk) begin
        if (rst) begin
            state        <= S_WAIT;
            job          <= J_MUX;
            step         <= 3'd0;
            nleft        <= 5'd0;
            wcnt         <= START_DELAY;
            err_flag     <= 1'b0;
            rbuf         <= 128'd0;
            cmd          <= 3'd0;
            wdata        <= 8'h00;
            cmd_valid    <= 1'b0;
            vendor       <= 128'd0;
            vendor_valid <= 1'b0;
            ddm_type     <= 8'h00;
            rx_thresh    <= 16'h0000;
            rx_power     <= 16'h0000;
            los          <= 1'b0;
            power_ok     <= 1'b0;
            sample_valid <= 1'b0;
            err_pulse    <= 1'b0;
        end else begin
            cmd_valid    <= 1'b0;
            vendor_valid <= 1'b0;
            sample_valid <= 1'b0;
            err_pulse    <= 1'b0;

            case (state)
                // ---------------- delays (start, poll, retry) ----------------
                S_WAIT: begin
                    if (wcnt != 32'd0)
                        wcnt <= wcnt - 1'b1;
                    else begin
                        step     <= 3'd0;
                        err_flag <= 1'b0;
                        state    <= S_ISSUE;
                    end
                end

                // ---------------- issue one i2c_master command ----------------
                S_ISSUE: begin
                    if (!busy) begin
                        cmd_valid <= 1'b1;
                        wdata     <= 8'h00;
                        case (step)
                            3'd0, 3'd3: cmd <= CMD_START;
                            3'd1:       begin cmd <= CMD_WRITE; wdata <= j_dev; end
                            3'd2:       begin cmd <= CMD_WRITE; wdata <= j_reg; end
                            3'd4:       begin cmd <= CMD_WRITE; wdata <= j_dev | 8'h01; end
                            3'd5:       cmd <= (nleft == 5'd1) ? CMD_READ_NACK : CMD_READ_ACK;
                            default:    cmd <= CMD_STOP;
                        endcase
                        state <= S_DONE;
                    end
                end

                // ---------------- command finished ----------------
                S_DONE: begin
                    if (done) begin
                        state <= S_ISSUE;
                        case (step)
                            3'd0: step <= 3'd1;
                            3'd3: step <= 3'd4;
                            3'd1, 3'd2, 3'd4: begin
                                if (ack_err) begin              // NACK -> STOP, then error
                                    err_flag <= 1'b1;
                                    step     <= 3'd6;
                                end else if (step == 3'd1)
                                    step <= 3'd2;
                                else if (step == 3'd2)
                                    step <= (j_len == 5'd0) ? 3'd6 : 3'd3;
                                else begin
                                    step  <= 3'd5;
                                    nleft <= j_len;
                                end
                            end
                            3'd5: begin
                                rbuf  <= {rbuf[119:0], rdata};
                                nleft <= nleft - 1'b1;
                                if (nleft == 5'd1) step <= 3'd6;
                            end
                            default: begin                      // STOP done: job finished
                                step <= 3'd0;
                                if (err_flag) begin
                                    err_pulse <= 1'b1;
                                    err_flag  <= 1'b0;
                                    job       <= J_MUX;         // restart from MUX
                                    wcnt      <= RETRY_CYCLES;
                                    state     <= S_WAIT;
                                end else begin
                                    case (job)
                                        J_MUX: job <= J_VENDOR;
                                        J_VENDOR: begin
                                            vendor       <= rbuf;
                                            vendor_valid <= 1'b1;
                                            job          <= J_TYPE;
                                        end
                                        J_TYPE: begin
                                            ddm_type <= rbuf[7:0];
                                            job      <= J_THRESH;
                                        end
                                        J_THRESH: begin
                                            rx_thresh <= rbuf[15:0];
                                            job       <= J_LIVE;
                                        end
                                        default: begin          // J_LIVE
                                            rx_power     <= live_rx;
                                            los          <= live_los;
                                            power_ok     <= !live_los && (live_rx >= rx_thresh);
                                            sample_valid <= 1'b1;
                                            job          <= J_LIVE;
                                            wcnt         <= POLL_CYCLES;
                                            state        <= S_WAIT;
                                        end
                                    endcase
                                end
                            end
                        endcase
                    end
                end

                default: state <= S_WAIT;
            endcase
        end
    end

endmodule
