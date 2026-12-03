// =============================================================================
// tb_sfp_ddm_reader.v  -- self-checking testbench for rtl/sfp_ddm_reader.v
//   make sim_reader
// sfp_ddm_reader + i2c_master + KC705 bus model. Checks: init sequence (mux,
// vendor, DDM type, threshold), live RX power / LOS / power_ok decisions,
// threshold edge case, error recovery after the mux disappears, and that the
// only thing ever written is the mux control byte.
// =============================================================================
`timescale 1ns/1ps
module tb_sfp_ddm_reader;
    localparam real    CLK_NS       = 5.0;
    localparam integer CLK_DIV      = 10;        // fast I2C for sim
    localparam integer START_DELAY  = 200;
    localparam integer POLL_CYCLES  = 20_000;    // 100 us between samples in sim
    localparam integer RETRY_CYCLES = 20_000;

    reg  clk = 0, rst = 1;
    always #(CLK_NS/2) clk = ~clk;

    wire       sda, scl;
    reg        mux_reset_b = 1'b1;
    pullup (sda);
    pullup (scl);

    wire [2:0] cmd;  wire [7:0] wdata;  wire cmd_valid;
    wire       busy, done, ack_err;     wire [7:0] rdata;

    wire [127:0] vendor;  wire vendor_valid;
    wire [7:0]   ddm_type;
    wire [15:0]  rx_thresh, rx_power;
    wire         los, power_ok, sample_valid, err_pulse;

    i2c_master #(.CLK_DIV(CLK_DIV)) u_i2c (
        .clk(clk), .rst(rst),
        .cmd(cmd), .wdata(wdata), .cmd_valid(cmd_valid),
        .busy(busy), .done(done), .rdata(rdata), .ack_err(ack_err),
        .sda(sda), .scl(scl)
    );

    sfp_ddm_reader #(
        .START_DELAY(START_DELAY), .POLL_CYCLES(POLL_CYCLES), .RETRY_CYCLES(RETRY_CYCLES)
    ) dut (
        .clk(clk), .rst(rst),
        .cmd(cmd), .wdata(wdata), .cmd_valid(cmd_valid),
        .busy(busy), .done(done), .rdata(rdata), .ack_err(ack_err),
        .vendor(vendor), .vendor_valid(vendor_valid),
        .ddm_type(ddm_type), .rx_thresh(rx_thresh),
        .rx_power(rx_power), .los(los), .power_ok(power_ok),
        .sample_valid(sample_valid), .err_pulse(err_pulse)
    );

    kc705_i2c_model bus (.sda(sda), .scl(scl), .mux_reset_b(mux_reset_b));

    integer errors = 0, n_samples = 0, n_err = 0, n_vendor = 0;
    always @(posedge clk) begin
        if (sample_valid) n_samples = n_samples + 1;
        if (err_pulse)    n_err     = n_err + 1;
        if (vendor_valid) n_vendor  = n_vendor + 1;
    end

    task wait_sample;
        begin @(posedge clk); while (!sample_valid) @(posedge clk); end
    endtask

    // wait 2 samples so a change in the model is surely seen
    task check_sample(input [15:0] e_rx, input e_los, input e_ok, input [255:0] what);
        begin
            wait_sample; wait_sample;
            if (rx_power !== e_rx || los !== e_los || power_ok !== e_ok) begin
                $display("FAIL: %0s: rx=%04h los=%b ok=%b, expected rx=%04h los=%b ok=%b",
                         what, rx_power, los, power_ok, e_rx, e_los, e_ok);
                errors = errors + 1;
            end else
                $display("  ok: %0s: rx=%04h los=%b ok=%b", what, rx_power, los, power_ok);
        end
    endtask

    initial begin
        $dumpfile("build/tb_sfp_ddm_reader.vcd");
        $dumpvars(0, tb_sfp_ddm_reader);

        repeat (10) @(posedge clk);
        rst <= 0;

        // ---- init results ----
        @(posedge clk); while (!vendor_valid) @(posedge clk);
        if (vendor !== "JNT NETWORKS    ") begin
            $display("FAIL: vendor = \"%0s\"", vendor); errors = errors + 1;
        end else $display("  ok: vendor = \"%0s\"", vendor);

        wait_sample;
        if (bus.mux_ctrl !== 8'h10) begin $display("FAIL: mux ctrl = %02h", bus.mux_ctrl); errors = errors + 1; end
        else $display("  ok: mux set to CH4");
        if (ddm_type !== 8'h68) begin $display("FAIL: ddm_type = %02h", ddm_type); errors = errors + 1; end
        else $display("  ok: ddm_type = 68");
        if (rx_thresh !== 16'h0032) begin $display("FAIL: rx_thresh = %04h", rx_thresh); errors = errors + 1; end
        else $display("  ok: rx_thresh = 0032");

        // ---- live readings ----
        check_sample(16'h1388, 1'b0, 1'b1, "nominal -3 dBm");

        bus.set_rx_power(16'h0010);
        check_sample(16'h0010, 1'b0, 1'b0, "below threshold");

        bus.set_rx_power(16'h0032);
        check_sample(16'h0032, 1'b0, 1'b1, "exactly at threshold");

        bus.set_rx_power(16'hFFFF);
        check_sample(16'hFFFF, 1'b0, 1'b1, "full scale");

        bus.set_rx_power(16'h1388);
        bus.set_los(1'b1);
        check_sample(16'h1388, 1'b1, 1'b0, "LOS asserted");
        bus.set_los(1'b0);
        check_sample(16'h1388, 1'b0, 1'b1, "LOS cleared");

        // ---- error recovery: mux held in reset -> NACKs ----
        $display("  .. holding mux in reset");
        mux_reset_b = 1'b0;
        @(posedge clk); while (!err_pulse) @(posedge clk);
        $display("  ok: err_pulse on NACK");
        repeat (3 * RETRY_CYCLES) @(posedge clk);
        mux_reset_b = 1'b1;
        $display("  .. mux released");
        bus.set_rx_power(16'h0BB8);
        check_sample(16'h0BB8, 1'b0, 1'b1, "after recovery");
        if (bus.mux_ctrl !== 8'h10) begin $display("FAIL: mux not re-selected after recovery"); errors = errors + 1; end
        else $display("  ok: mux re-selected after recovery");

        // ---- scoreboard ----
        if (bus.illegal_writes != 0) begin $display("FAIL: %0d illegal writes", bus.illegal_writes); errors = errors + 1; end
        else $display("  ok: no writes except the mux");
        if (bus.contention != 0) begin $display("FAIL: bus contention"); errors = errors + 1; end
        if (n_vendor < 2) begin $display("FAIL: init not re-run after error (vendor_valid x%0d)", n_vendor); errors = errors + 1; end

        if (errors == 0) $display("\n*** PASS tb_sfp_ddm_reader (%0d samples, %0d mux writes) ***\n",
                                  n_samples, bus.mux_writes);
        else             $display("\n*** FAIL tb_sfp_ddm_reader: %0d error(s) ***\n", errors);
        $finish;
    end

    initial begin #100_000_000; $display("FAIL: timeout"); $finish; end
endmodule
