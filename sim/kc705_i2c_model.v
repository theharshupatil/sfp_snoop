// =============================================================================
// kc705_i2c_model.v  -- SIMULATION ONLY (never add to Vivado)
//
// Behavioural model of everything the FPGA sees on IIC_SDA_MAIN / IIC_SCL_MAIN
// on the KC705:
//
//   FPGA ── PCA9548 mux @ 0x74 ──┬── CH4: SFP  A0h page @ 0x50 (ID)
//                                │        SFP  A2h page @ 0x51 (DDM)
//                                └── CH6: DDR3 SPD EEPROM @ 0x50  (trap!)
//
// * Mux powers up with all channels OFF. Writing a byte sets the control
//   register (bit n = channel n on). Reading returns the control register.
// * mux_reset_b low  -> control register cleared, mux ignores the bus.
// * Memory devices: first written byte after the address = register pointer,
//   reads auto-increment the pointer (each page has its own pointer).
// * Any write of DATA (beyond the pointer byte) to a memory device is counted
//   in `illegal_writes` and NOT stored -- your design must never do this.
// * If CH4 and CH6 are both on, 0x50 is claimed by two chips -> `contention`.
// * Unknown address -> NACK (nobody pulls SDA low).
//
// The testbench must put pull-ups on SDA and SCL (pullup primitives).
// Change live values from the testbench with set_rx_power() / set_los().
// =============================================================================
`timescale 1ns/1ps
module kc705_i2c_model (
    inout  wire sda,
    inout  wire scl,
    input  wire mux_reset_b
);
    // ---------------- open-drain driver ----------------
    reg sda_low = 1'b0;
    assign sda = sda_low ? 1'b0 : 1'bz;

    // ---------------- device state ----------------
    reg [7:0] mux_ctrl = 8'h00;
    reg [7:0] sfp_a0 [0:255];
    reg [7:0] sfp_a2 [0:255];
    reg [7:0] spd    [0:255];
    reg [7:0] ptr_a0 = 0, ptr_a2 = 0, ptr_spd = 0;

    // ---------------- scoreboard counters (read these from the TB) ----------
    integer illegal_writes = 0;   // data written to SFP/SPD memory (must stay 0)
    integer mux_writes     = 0;   // control bytes written to the mux
    integer contention     = 0;   // 0x50 addressed with CH4 and CH6 both on
    integer starts         = 0;   // START + repeated START conditions seen
    integer stops          = 0;   // STOP conditions seen
    integer nacked_addrs   = 0;   // address bytes nobody answered

    // ---------------- protocol state ----------------
    localparam ST_IDLE = 0, ST_ADDR = 1, ST_WDATA = 2, ST_RDATA = 3;
    localparam DEV_NONE = 0, DEV_MUX = 1, DEV_A0 = 2, DEV_A2 = 3, DEV_SPD = 4;

    integer st      = ST_IDLE;
    integer dev     = DEV_NONE;
    integer bitcnt  = 0;          // bits received in current byte (write dir)
    integer rbit    = 7;          // bit being driven (read dir)
    reg     in_ack  = 1'b0;       // we are inside the ACK clock we drive
    reg     in_mack = 1'b0;       // we are inside the master's ACK clock
    reg     mnack   = 1'b0;       // master answered NACK
    reg     acked   = 1'b0;
    reg     rw      = 1'b0;
    reg     first_byte = 1'b0;
    reg [7:0] shreg = 8'h00;
    reg [7:0] rbyte = 8'h00;

    // ---------------- memory contents ----------------
    integer i;
    task load_str(input integer base, input [8*16-1:0] s);
        integer k;
        for (k = 0; k < 16; k = k + 1) sfp_a0[base + k] = s[8*(15-k) +: 8];
    endtask

    initial begin
        for (i = 0; i < 256; i = i + 1) begin
            sfp_a0[i] = 8'h00;
            sfp_a2[i] = 8'h00;
            spd[i]    = 8'h92;            // DDR3 SPD: obviously-wrong data
        end
        // --- A0h (0x50): identification, SFF-8472 ---
        sfp_a0[0]  = 8'h03;               // identifier: SFP/SFP+
        load_str(20, "JNT NETWORKS    "); // vendor name   (bytes 20..35)
        load_str(40, "JNT-SFPP-10GERD8"); // part number   (bytes 40..55)
        sfp_a0[92] = 8'h68;               // DDM type: bit6 DDM, bit5 internal cal, bit3 avg power
        // --- A2h (0x51): diagnostics ---
        sfp_a2[38] = 8'h00; sfp_a2[39] = 8'h32;     // RX power low warning = 50  (5 uW, -23 dBm)
        sfp_a2[96] = 8'h1E; sfp_a2[97] = 8'h80;     // temperature 30.5 C
        sfp_a2[98] = 8'h80; sfp_a2[99] = 8'hE8;     // Vcc 3.300 V
        sfp_a2[100]= 8'h17; sfp_a2[101]= 8'h70;     // TX bias 12 mA
        sfp_a2[102]= 8'h27; sfp_a2[103]= 8'h10;     // TX power 1 mW
        sfp_a2[104]= 8'h13; sfp_a2[105]= 8'h88;     // RX power 500 uW (-3 dBm)
        sfp_a2[110]= 8'h00;                         // status: LOS = 0
    end

    task set_rx_power(input [15:0] v);
        begin sfp_a2[104] = v[15:8]; sfp_a2[105] = v[7:0]; end
    endtask

    task set_los(input b);
        begin sfp_a2[110] = (sfp_a2[110] & 8'hFD) | (b ? 8'h02 : 8'h00); end
    endtask

    // ---------------- mux reset ----------------
    always @(mux_reset_b) if (mux_reset_b !== 1'b1) mux_ctrl = 8'h00;

    // ---------------- helpers ----------------
    function [7:0] read_dev(input integer d);
        case (d)
            DEV_MUX: read_dev = mux_ctrl;
            DEV_A0 : begin read_dev = sfp_a0[ptr_a0];  ptr_a0  = ptr_a0  + 1; end
            DEV_A2 : begin read_dev = sfp_a2[ptr_a2];  ptr_a2  = ptr_a2  + 1; end
            DEV_SPD: begin read_dev = spd[ptr_spd];    ptr_spd = ptr_spd + 1; end
            default: read_dev = 8'hFF;
        endcase
    endfunction

    task decode_addr;   // called with shreg = address byte
        reg [6:0] a;
        begin
            a  = shreg[7:1];
            rw = shreg[0];
            dev = DEV_NONE;
            if (mux_reset_b === 1'b1) begin
                if (a == 7'h74) dev = DEV_MUX;
                else if (a == 7'h50) begin
                    if (mux_ctrl[4] && mux_ctrl[6]) begin
                        contention = contention + 1;
                        $display("[%0t] I2C MODEL: CONTENTION on 0x50 (CH4 and CH6 both on, ctrl=%02h)",
                                 $time, mux_ctrl);
                        dev = DEV_A0;
                    end else if (mux_ctrl[4]) dev = DEV_A0;
                    else if (mux_ctrl[6])     dev = DEV_SPD;
                end
                else if (a == 7'h51 && mux_ctrl[4]) dev = DEV_A2;
            end
            acked = (dev != DEV_NONE);
            if (!acked) nacked_addrs = nacked_addrs + 1;
            first_byte = 1'b1;
        end
    endtask

    task write_dev;     // called with shreg = data byte
        begin
            if (dev == DEV_MUX) begin
                mux_ctrl   = shreg;
                mux_writes = mux_writes + 1;
            end else if (first_byte) begin
                case (dev)
                    DEV_A0 : ptr_a0  = shreg;
                    DEV_A2 : ptr_a2  = shreg;
                    DEV_SPD: ptr_spd = shreg;
                endcase
            end else begin
                illegal_writes = illegal_writes + 1;
                $display("[%0t] I2C MODEL: ILLEGAL WRITE of %02h to device %0d -- design must only write the mux!",
                         $time, shreg, dev);
            end
            first_byte = 1'b0;
        end
    endtask

    // ---------------- START / STOP detection ----------------
    // Only real 1->0 / 0->1 transitions count (ignores the x->1 at power-up).
    reg sda_prev = 1'bx;
    always @(sda) begin
        if (scl === 1'b1 && sda_prev === 1'b1 && sda === 1'b0) begin   // START / repeated START
            starts  = starts + 1;
            st      = ST_ADDR;
            bitcnt  = 0;
            in_ack  = 0;
            in_mack = 0;
            sda_low = 0;
        end
        if (scl === 1'b1 && sda_prev === 1'b0 && sda === 1'b1) begin   // STOP
            stops   = stops + 1;
            st      = ST_IDLE;
            in_ack  = 0;
            in_mack = 0;
            sda_low = 0;
        end
        sda_prev = sda;
    end

    // ---------------- sample on SCL rising ----------------
    always @(posedge scl) begin
        if ((st == ST_ADDR || st == ST_WDATA) && !in_ack && bitcnt < 8) begin
            shreg  = {shreg[6:0], (sda === 1'b0) ? 1'b0 : 1'b1};
            bitcnt = bitcnt + 1;
        end
        if (st == ST_RDATA && in_mack)
            mnack = (sda === 1'b0) ? 1'b0 : 1'b1;
    end

    // ---------------- drive on SCL falling ----------------
    always @(negedge scl) begin
        case (st)
        ST_ADDR, ST_WDATA: begin
            if (!in_ack && bitcnt == 8) begin
                // byte complete -> process and drive ACK for the 9th clock
                if (st == ST_ADDR) decode_addr;
                else begin acked = 1'b1; write_dev; end
                sda_low = acked;
                in_ack  = 1'b1;
            end else if (in_ack) begin
                // end of ACK clock
                in_ack  = 1'b0;
                sda_low = 1'b0;
                bitcnt  = 0;
                if (!acked)                 st = ST_IDLE;   // ignore until next START
                else if (st == ST_ADDR && rw) begin
                    st      = ST_RDATA;
                    rbyte   = read_dev(dev);
                    rbit    = 7;
                    sda_low = ~rbyte[7];
                end else                    st = ST_WDATA;
            end
        end
        ST_RDATA: begin
            if (in_mack) begin
                in_mack = 1'b0;
                if (mnack) begin
                    st      = ST_IDLE;          // master said "last byte"
                    sda_low = 1'b0;
                end else begin
                    rbyte   = read_dev(dev);
                    rbit    = 7;
                    sda_low = ~rbyte[7];
                end
            end else if (rbit > 0) begin
                rbit    = rbit - 1;
                sda_low = ~rbyte[rbit];
            end else begin
                sda_low = 1'b0;                 // release for master ACK/NACK
                in_mack = 1'b1;
            end
        end
        default: ;
        endcase
    end
endmodule
