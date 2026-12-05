// top.v -- KC705 board level. Spec: SPEC.md section 5.  Test: make sim_top
`timescale 1ns/1ps
module top #(
    // --- DDM update-rate experiment build (Dec 2026) ---
    // normal build: CLKS_PER_BIT = 1736 (115200), POLL_CYCLES = 20_000_000 (100 ms), TIMESTAMP = 0
    parameter integer CLKS_PER_BIT = 217,          // 921600 baud  (200e6 / 921600)
    parameter integer I2C_DIV      = 500,          // 100 kHz SCL
    parameter integer POLL_CYCLES  = 100_000,      // 0.5 ms wait -> ~1.4 ms per sample
    parameter integer START_DELAY  = 2_000_000,
    parameter integer RETRY_CYCLES = 200_000_000,
    parameter integer RST_CYCLES   = 200_000,      // 1 ms power-on reset
    parameter integer TIMESTAMP    = 1             // 1 = prefix RX lines with T=<us, 8 hex>
)(
    input  wire sysclk_p, sysclk_n,   // 200 MHz LVDS (AD12 / AD11)
    inout  wire iic_sda,              // L21
    inout  wire iic_scl,              // K21
    output wire iic_mux_reset_b,      // P23, tie to 1
    output wire uart_tx,              // K24 (board net is called USB_RX!)
    output wire led0                  // AB8 = power_ok
);

    wire clk;
    IBUFDS u_ibuf (.O(clk), .I(sysclk_p), .IB(sysclk_n));

    // ---------------- power-on reset ----------------
    localparam integer RW = (RST_CYCLES < 2) ? 1 : $clog2(RST_CYCLES);
    localparam [31:0]   RST_LAST32 = RST_CYCLES - 1;
    localparam [RW-1:0] RST_LAST   = RST_LAST32[RW-1:0];

    // no reset input exists: the counter starts from its configuration value
    reg [RW-1:0] por_cnt;
    reg          rst;
    initial begin
        por_cnt = {RW{1'b0}};
        rst     = 1'b1;
    end
    always @(posedge clk) begin
        if (por_cnt != RST_LAST) begin
            por_cnt <= por_cnt + 1'b1;
            rst     <= 1'b1;
        end else
            rst <= 1'b0;
    end

    // ---------------- microsecond timestamp ----------------
    // free-running, 200 clocks = 1 us, wraps every ~71.6 min; latched by
    // report_fmt on sample_valid so it marks when the sample was read
    reg [7:0]  us_div;
    reg [31:0] us_cnt;
    initial begin
        us_div = 8'd0;
        us_cnt = 32'd0;
    end
    always @(posedge clk) begin
        if (us_div == 8'd199) begin
            us_div <= 8'd0;
            us_cnt <= us_cnt + 1'b1;
        end else
            us_div <= us_div + 1'b1;
    end

    // ---------------- interconnect ----------------
    wire [2:0]   i2c_cmd;
    wire [7:0]   i2c_wdata, i2c_rdata;
    wire         i2c_cmd_valid, i2c_busy, i2c_done, i2c_ack_err;

    wire [127:0] vendor;
    wire         vendor_valid;
    wire [7:0]   ddm_type;
    wire [15:0]  rx_thresh, rx_power;
    wire         los, power_ok, sample_valid, err_pulse;

    wire [7:0]   tx_data;
    wire         tx_start, tx_busy;

    i2c_master #(.CLK_DIV(I2C_DIV)) u_i2c (
        .clk(clk), .rst(rst),
        .cmd(i2c_cmd), .wdata(i2c_wdata), .cmd_valid(i2c_cmd_valid),
        .busy(i2c_busy), .done(i2c_done), .rdata(i2c_rdata), .ack_err(i2c_ack_err),
        .sda(iic_sda), .scl(iic_scl)
    );

    sfp_ddm_reader #(
        .START_DELAY(START_DELAY), .POLL_CYCLES(POLL_CYCLES), .RETRY_CYCLES(RETRY_CYCLES)
    ) u_reader (
        .clk(clk), .rst(rst),
        .cmd(i2c_cmd), .wdata(i2c_wdata), .cmd_valid(i2c_cmd_valid),
        .busy(i2c_busy), .done(i2c_done), .rdata(i2c_rdata), .ack_err(i2c_ack_err),
        .vendor(vendor), .vendor_valid(vendor_valid),
        .ddm_type(ddm_type), .rx_thresh(rx_thresh),
        .rx_power(rx_power), .los(los), .power_ok(power_ok),
        .sample_valid(sample_valid), .err_pulse(err_pulse)
    );

    report_fmt #(.TIMESTAMP(TIMESTAMP)) u_fmt (
        .clk(clk), .rst(rst),
        .vendor(vendor), .vendor_valid(vendor_valid),
        .rx_power(rx_power), .los(los), .power_ok(power_ok),
        .sample_valid(sample_valid), .err_pulse(err_pulse), .us_cnt(us_cnt),
        .tx_data(tx_data), .tx_start(tx_start), .tx_busy(tx_busy)
    );

    uart_tx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_uart (
        .clk(clk), .rst(rst), .data(tx_data), .start(tx_start),
        .tx(uart_tx), .busy(tx_busy)
    );

    assign iic_mux_reset_b = 1'b1;
    assign led0            = power_ok;

    // ddm_type / rx_thresh are read for completeness but not used at board level
    wire unused_ok = &{1'b0, ddm_type, rx_thresh};

endmodule
