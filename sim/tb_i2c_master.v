// =============================================================================
// tb_i2c_master.v  -- self-checking testbench for rtl/i2c_master.v
//   make sim_i2c
// Drives the command interface by hand (like sfp_ddm_reader will) against the
// KC705 bus model. Checks: ACK/NACK, mux write + readback, burst read with
// repeated START, ASCII part number, START/STOP counts (catches SDA glitches
// while SCL is high), SCL period, no illegal writes.
// =============================================================================
`timescale 1ns/1ps
module tb_i2c_master;
    localparam integer CLK_DIV = 50;       // sim: 1 MHz SCL (real design: 500 -> 100 kHz)
    localparam real    CLK_NS  = 5.0;

    // command codes -- must match rtl/i2c_master.v
    localparam [2:0] CMD_START     = 3'd1,
                     CMD_WRITE     = 3'd2,
                     CMD_READ_ACK  = 3'd3,
                     CMD_READ_NACK = 3'd4,
                     CMD_STOP      = 3'd5;

    reg        clk = 0, rst = 1;
    reg  [2:0] cmd = 0;
    reg  [7:0] wdata = 0;
    reg        cmd_valid = 0;
    wire       busy, done, ack_err;
    wire [7:0] rdata;
    wire       sda, scl;
    reg        mux_reset_b = 1'b1;

    pullup (sda);                         // board pull-ups
    pullup (scl);

    always #(CLK_NS/2) clk = ~clk;

    i2c_master #(.CLK_DIV(CLK_DIV)) dut (
        .clk(clk), .rst(rst),
        .cmd(cmd), .wdata(wdata), .cmd_valid(cmd_valid),
        .busy(busy), .done(done), .rdata(rdata), .ack_err(ack_err),
        .sda(sda), .scl(scl)
    );

    kc705_i2c_model bus (.sda(sda), .scl(scl), .mux_reset_b(mux_reset_b));

    integer errors = 0;
    reg [7:0] got_data;
    reg       got_nack;

    // issue one command and wait for done
    task do_cmd(input [2:0] c, input [7:0] d);
        begin
            @(posedge clk); while (busy) @(posedge clk);
            cmd <= c; wdata <= d; cmd_valid <= 1'b1;
            @(posedge clk);
            cmd_valid <= 1'b0;
            @(posedge clk); while (!done) @(posedge clk);
            got_data = rdata;
            got_nack = ack_err;
        end
    endtask

    task expect_ack(input [255:0] what);
        if (got_nack) begin $display("FAIL: NACK on %0s", what); errors = errors + 1; end
    endtask

    task expect_byte(input [7:0] e, input [255:0] what);
        if (got_data !== e) begin
            $display("FAIL: %0s read %02h expected %02h", what, got_data, e); errors = errors + 1;
        end else $display("  ok: %0s = %02h", what, got_data);
    endtask

    // ---------------- SCL period measurement ----------------
    // shortest gap between SCL rising edges = one bit inside a byte = 4 x CLK_DIV clocks
    realtime t_prev = 0, period = 1.0e12;
    integer  n_per = 0;
    always @(posedge scl) begin
        if (t_prev != 0 && ($realtime - t_prev) < period) begin
            period = $realtime - t_prev; n_per = n_per + 1;
        end
        t_prev = $realtime;
    end

    integer i;
    reg [8*16-1:0] pn;

    initial begin
        $dumpfile("build/tb_i2c_master.vcd");
        $dumpvars(0, tb_i2c_master);

        repeat (10) @(posedge clk);
        if (sda !== 1'b1 || scl !== 1'b1) begin
            $display("FAIL: bus not idle-high during reset (sda=%b scl=%b)", sda, scl); errors = errors + 1;
        end
        rst <= 0;
        repeat (10) @(posedge clk);

        // 1. SFP not reachable before mux is set -> NACK
        do_cmd(CMD_START, 0);
        do_cmd(CMD_WRITE, 8'hA2);
        if (!got_nack) begin $display("FAIL: SFP answered before mux select"); errors = errors + 1; end
        else $display("  ok: SFP NACKs before mux select");
        do_cmd(CMD_STOP, 0);

        // 2. select CH4 on the mux: START, E8, 10, STOP
        do_cmd(CMD_START, 0);
        do_cmd(CMD_WRITE, 8'hE8); expect_ack("mux addr (write)");
        do_cmd(CMD_WRITE, 8'h10); expect_ack("mux ctrl byte");
        do_cmd(CMD_STOP, 0);
        if (bus.mux_ctrl !== 8'h10) begin $display("FAIL: mux ctrl = %02h", bus.mux_ctrl); errors = errors + 1; end
        else $display("  ok: mux ctrl = 10 (CH4)");

        // 3. read back mux: START, E9, READ_NACK, STOP
        do_cmd(CMD_START, 0);
        do_cmd(CMD_WRITE, 8'hE9);  expect_ack("mux addr (read)");
        do_cmd(CMD_READ_NACK, 0);  expect_byte(8'h10, "mux readback");
        do_cmd(CMD_STOP, 0);

        // 4. RX power: START A2 68 | START A3 READ_ACK READ_NACK | STOP
        do_cmd(CMD_START, 0);
        do_cmd(CMD_WRITE, 8'hA2);  expect_ack("A2h addr (write)");
        do_cmd(CMD_WRITE, 8'd104); expect_ack("reg ptr 104");
        do_cmd(CMD_START, 0);                              // repeated START
        do_cmd(CMD_WRITE, 8'hA3);  expect_ack("A2h addr (read)");
        do_cmd(CMD_READ_ACK, 0);   expect_byte(8'h13, "RX power MSB (104)");
        do_cmd(CMD_READ_NACK, 0);  expect_byte(8'h88, "RX power LSB (105)");
        do_cmd(CMD_STOP, 0);

        // 5. part number, 16-byte burst from A0h byte 40
        do_cmd(CMD_START, 0);
        do_cmd(CMD_WRITE, 8'hA0);  expect_ack("A0h addr (write)");
        do_cmd(CMD_WRITE, 8'd40);  expect_ack("reg ptr 40");
        do_cmd(CMD_START, 0);
        do_cmd(CMD_WRITE, 8'hA1);  expect_ack("A0h addr (read)");
        for (i = 0; i < 16; i = i + 1) begin
            do_cmd(i == 15 ? CMD_READ_NACK : CMD_READ_ACK, 0);
            pn = {pn[8*15-1:0], got_data};
        end
        do_cmd(CMD_STOP, 0);
        if (pn !== "JNT-SFPP-10GERD8") begin
            $display("FAIL: part number read as \"%0s\"", pn); errors = errors + 1;
        end else $display("  ok: part number = \"%0s\"", pn);

        // 6. nobody at 0x53 -> NACK, then bus must still work
        do_cmd(CMD_START, 0);
        do_cmd(CMD_WRITE, 8'hA6);
        if (!got_nack) begin $display("FAIL: no NACK from empty address 0x53"); errors = errors + 1; end
        else $display("  ok: NACK from empty address 0x53");
        do_cmd(CMD_STOP, 0);

        // ---------------- bus-level checks ----------------
        repeat (100) @(posedge clk);
        if (sda !== 1'b1 || scl !== 1'b1) begin
            $display("FAIL: bus not released after STOP (sda=%b scl=%b)", sda, scl); errors = errors + 1;
        end
        // 6 transactions: 8 STARTs (2 repeated), 6 STOPs. Extra ones = SDA glitch while SCL high.
        if (bus.starts != 8 || bus.stops != 6) begin
            $display("FAIL: saw %0d STARTs / %0d STOPs, expected 8 / 6 (SDA changing while SCL high?)",
                     bus.starts, bus.stops); errors = errors + 1;
        end else $display("  ok: START/STOP count 8/6");
        if (bus.illegal_writes != 0) begin $display("FAIL: illegal writes"); errors = errors + 1; end
        if (n_per == 0 || period < 4*CLK_DIV*CLK_NS - CLK_NS || period > 4*CLK_DIV*CLK_NS + CLK_NS) begin
            $display("FAIL: SCL period %0t ns, expected %0t ns", period, 4*CLK_DIV*CLK_NS); errors = errors + 1;
        end else $display("  ok: SCL period = %0t ns (4 x CLK_DIV clocks)", period);

        if (errors == 0) $display("\n*** PASS tb_i2c_master ***\n");
        else             $display("\n*** FAIL tb_i2c_master: %0d error(s) ***\n", errors);
        $finish;
    end

    initial begin #20_000_000; $display("FAIL: timeout (is done ever pulsing?)"); $finish; end
endmodule
