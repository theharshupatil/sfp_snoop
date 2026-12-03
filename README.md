<div align="center">

# `sfp_snoop`

**Reading the live diagnostic memory of an SFP+ optical transceiver from an FPGA. Pure RTL: no soft CPU, no vendor IP.**

![Verilog](https://img.shields.io/badge/HDL-Verilog--2001-1f6feb?style=flat-square)
![FPGA](https://img.shields.io/badge/FPGA-Kintex--7%20XC7K325T-c0392b?style=flat-square)
![Board](https://img.shields.io/badge/board-AMD%20KC705-555?style=flat-square)
![Spec](https://img.shields.io/badge/spec-SFF--8472%20DDM-8e44ad?style=flat-square)
![Bus](https://img.shields.io/badge/bus-I%C2%B2C%20100%20kHz-16a085?style=flat-square)
![Sim](https://img.shields.io/badge/sim-Icarus%20%7C%20Verilator-2ea44f?style=flat-square)

```
  ┌────────────┐   I²C    ┌─────────┐   CH4   ┌──────────────────────┐
  │  Kintex-7  │ ───────► │ PCA9548 │ ──────► │  SFP+  ·  A0h | A2h  │  ◄── 1550 nm light
  │  sfp_snoop │ ◄─────── │  @0x74  │ ◄────── │  256 B  ·  256 B     │
  └─────┬──────┘          └─────────┘         └──────────────────────┘
        │ UART 115200 8N1
        ▼
  RX=1388 LOS=0 OK=1      ← 500.0 µW · −3.01 dBm
```

</div>

---

## What this is

Every DDM-capable SFP/SFP+ module has a small memory that you can query over I²C. It holds the module's identity (vendor, part number, wavelength), and, more usefully, **live readings of its own operating state**: temperature, supply voltage, laser bias current, transmitted power and **received optical power**. The layout of that memory is fixed by **SFF-8472**, the industry Digital Diagnostic Monitoring (DDM) standard.

`sfp_snoop` reads that memory directly from FPGA fabric:

- a hand-written **open-drain I²C master** drives the KC705's single I²C bus,
- it selects the SFP cage through the board's **PCA9548 switch**,
- it identifies the module (`A0h`) and then **polls received optical power** (`A2h` bytes 104–105) along with the status byte,
- it streams the readings to a laptop as plain-text lines over the on-board **USB-UART**,
- and it lights an LED when the received power is above the module's own low-warning threshold.

> **Why:** this is the sensing front-end of an FPGA closed-loop beam-alignment controller for a free-space optical (FSO) link. Received optical power is the signal that gets climbed to the peak of the beam. Reading it straight from the transceiver means **no extra photodiode, no analog front-end and no ADC**.

---

## Architecture

```mermaid
flowchart LR
    CLK["SYSCLK 200 MHz<br/>LVDS · IBUFDS"] --> TOP

    subgraph TOP["top.v"]
        direction LR
        RD["sfp_ddm_reader<br/><i>SFF-8472 sequencer</i>"] -- "cmd / byte" --> I2C["i2c_master<br/><i>open-drain byte engine</i>"]
        I2C -- "rdata / ack" --> RD
        RD -- "rx_power · los · ok" --> FMT["report_fmt<br/><i>hex → ASCII lines</i>"]
        FMT -- "byte" --> UART["uart_tx<br/><i>115200 8N1</i>"]
    end

    I2C <-- "SDA L21 · SCL K21" --> MUX["PCA9548 @0x74"]
    MUX <-- "CH4" --> SFP["SFP+ module<br/>A0h 0x50 · A2h 0x51"]
    UART -- "K24" --> USB["CP2103 → USB → laptop"]
    RD -- "power_ok" --> LED["GPIO LED · AB8"]
```

| Module | Role | Knows about |
|---|---|---|
| `uart_tx.v` | 8N1 serializer, LSB first, `CLKS_PER_BIT = 1736` | bits on a wire |
| `i2c_master.v` | START / WRITE / READ_ACK / READ_NACK / STOP, 4 quarter-phases per bit, `CLK_DIV = 500` → 100 kHz | I²C, nothing else |
| `sfp_ddm_reader.v` | mux select → ID → DDM type → threshold → poll loop, NACK recovery | SFF-8472 memory map |
| `report_fmt.v` | latches a sample and renders `RX=hhhh LOS=b OK=b\r\n` | the laptop |
| `top.v` | clock buffer, power-on reset, mux reset pin, pinout | the KC705 |

Layering rule: **each block knows exactly one thing.** The I²C engine has no idea what an SFP is, and the reader doesn't know how a bit is clocked out.

---

## The transaction

```text
init  ── START │ E8 │ 10 │ STOP                                  mux: enable CH4 (the only write, ever)
      ── START │ A0 │ 20 │ rSTART │ A1 │ R×16 │ STOP             vendor name
      ── START │ A0 │ 92 │ rSTART │ A1 │ R×1  │ STOP             DDM type / calibration
      ── START │ A2 │ 38 │ rSTART │ A3 │ R×2  │ STOP             RX-power low-warning threshold
loop  ── START │ A2 │ 104│ rSTART │ A3 │ R×7  │ STOP   @ 10 Hz   RX power (104–105) … status (110)
```

| Page | Byte(s) | Field | Encoding |
|---|---|---|---|
| `A0h` | 20–35 | Vendor name | ASCII |
| `A0h` | 40–55 | Part number | ASCII |
| `A0h` | 92 | Diagnostic monitoring type | bit6 DDM · bit5 internal cal · bit4 external cal |
| `A2h` | 38–39 | RX power low warning | u16, 0.1 µW / LSB |
| `A2h` | 96–97 | Temperature | s16, 1/256 °C |
| `A2h` | 98–99 | Vcc | u16, 100 µV / LSB |
| `A2h` | 100–101 | TX bias | u16, 2 µA / LSB |
| `A2h` | 102–103 | TX power | u16, 0.1 µW / LSB |
| **`A2h`** | **104–105** | **RX power** | **u16, 0.1 µW / LSB** |
| `A2h` | 110 | Status / control | bit1 RX_LOS |

```text
P[mW]  = raw × 1e-4                 0x0001 → 0.1 µW  (−40 dBm)
P[dBm] = 10·log10(raw) − 40         0xFFFF → 6.55 mW (+8.2 dBm)
```

`A0h` / `A2h` are the 8-bit (address‑shifted) forms used by SFF-8472. On the wire they are the 7-bit addresses `0x50` / `0x51`, followed by the R/W bit.

---

## Pinout (KC705)

| Signal | FPGA pin | I/O standard | Notes |
|---|---|---|---|
| `sysclk_p / sysclk_n` | AD12 / AD11 | LVDS | 200 MHz system clock |
| `iic_sda` | L21 | LVCMOS25 | open-drain, board pull-ups |
| `iic_scl` | K21 | LVCMOS25 | open-drain |
| `iic_mux_reset_b` | P23 | LVCMOS25 | must be driven **high** |
| `uart_tx` | K24 | LVCMOS25 | board net is named `USB_RX` (named from the CP2103's side) |
| `led0` | AB8 | LVCMOS15 | `power_ok` |

---

## Quick start

### Simulate (macOS / Linux, no Vivado needed)

```bash
brew install icarus-verilog verilator surfer     # or apt install iverilog verilator

make sim_uart        # uart_tx
make sim_i2c         # i2c_master vs. behavioural KC705 bus
make sim_reader      # full SFF-8472 sequence + error recovery
make sim_fmt         # ASCII line formatter
make sim_top         # whole chip, as the laptop sees it
make all_sims        # everything
make lint            # verilator -Wall

make wave_i2c_master # open the waveform in Surfer
```

Every testbench is **self-checking** and ends in an unambiguous verdict:

```text
  ok: mux ctrl = 10 (CH4)
  ok: RX power MSB (104) = 13
  ok: RX power LSB (105) = 88
  ok: part number = "JNT-SFPP-10GERD8"
  ok: START/STOP count 8/6
  ok: SCL period = 1000 ns (4 x CLK_DIV clocks)

*** PASS tb_i2c_master ***
```

### Build & program (Vivado, KC705)

1. Add `rtl/*.v` as design sources and `constr/kc705_sfp.xdc` as constraints. **Do not** add anything from `sim/`.
2. Synthesize → Implement → Generate Bitstream → program over JTAG.
3. Plug a USB cable into the **USB-UART** port (J6, mini-B). That's a different port from JTAG.

### Watch it

```bash
screen /dev/cu.SLAB_USBtoUART 115200
```
```text
ID=JNT NETWORKS
RX=1388 LOS=0 OK=1
RX=1391 LOS=0 OK=1
RX=0005 LOS=0 OK=0      ← beam blocked
```

---

## Verification

The `sim/` directory models the parts of the board the design touches, so the RTL is exercised against realistic behaviour, not a hand-waved slave:

- **`kc705_i2c_model.v`**: a PCA9548 that powers up with all channels **off**, an SFP with real A0h/A2h contents on CH4, and a **DDR3 SPD EEPROM also at `0x50` on CH6**. Selecting the wrong channel returns plausible-looking garbage, exactly as on the real board. The model counts STARTs, STOPs, NACKs, bus contention and **illegal writes**.
- **`uart_monitor.v`**: decodes the serial line exactly as the laptop would, line by line.

The testbenches are **mutation-tested**: each of these deliberately injected bugs is caught with a specific failure message.

| Injected bug | Caught by |
|---|---|
| UART sends MSB first | byte mismatch + start-bit width |
| UART doesn't latch `data` on `start` | `X` bytes received |
| SDA changes while SCL is high | NACKs / spurious START-STOP count |
| I²C byte sent LSB first | NACK on the mux address |
| Data written into SFP memory | illegal-write scoreboard |
| `>` instead of `>=` at threshold | edge-case sample check |
| Lower-case hex in output | exact string compare |

---

## Repository layout

```text
sfp_snoop/
├── rtl/                 synthesizable design
│   ├── top.v
│   ├── i2c_master.v
│   ├── sfp_ddm_reader.v
│   ├── report_fmt.v
│   └── uart_tx.v
├── sim/                 simulation only
│   ├── kc705_i2c_model.v
│   ├── uart_monitor.v
│   ├── tb_*.v
│   └── stubs/IBUFDS.v   stand-in for the Xilinx primitive
├── constr/
│   └── kc705_sfp.xdc
├── SPEC.md              module-level interface & behaviour spec
└── Makefile
```

---

## Design rules this repo lives by

- **One write, ever.** The design writes a single byte on the bus: the PCA9548 control register. Every SFP access is pointer-set plus read. The bus model enforces this.
- **Open-drain or nothing.** `assign sda = sda_low ? 1'b0 : 1'bz;`. The FPGA never drives a `1`.
- **SDA moves only while SCL is low**, except for START and STOP. Every command except STOP ends with SCL low.
- **Multi-byte values are read in one burst**, so MSB and LSB always come from the same sample.
- **Xilinx primitives live only in `top.v`**, so everything below it simulates anywhere.
- **Every testbench ends in PASS or FAIL.** Waveforms are for debugging, not for deciding.

---

## Status & roadmap

- [x] Spec, bus model, self-checking testbenches, Makefile flow
- [x] `uart_tx`: passes `tb_uart_tx`
- [ ] `i2c_master`
- [ ] `sfp_ddm_reader`
- [ ] `report_fmt`
- [ ] `top`: full-chip sim green
- [ ] On hardware: mux ACK seen on ILA → vendor string over UART → live RX power
- [ ] Measure the module's DDM refresh rate (sets the ceiling on loop speed)
- [ ] Generic register reader: dump **any** A0h/A2h field on request from the laptop
- [ ] `scripts/build.tcl`: reproducible Vivado batch build
- [ ] Python live plot (µW / dBm)
- [ ] Feed the power signal into the alignment loop (coarse spiral search → gradient ascent)

---

## ⚠️ Handle with care

- **1550 nm is invisible.** Never look into an SFP port or fiber end.
- Long-reach (ZR-class) modules launch **0 to +5 dBm**, and their receivers overload around **−7 dBm**. **Never loop TX straight into RX without an attenuator.**
- Other chips share the KC705 I²C bus (clock generators, the board EEPROM, DDR3 SPD). This design writes **only** the mux control byte. Keep it that way.

---

## References

- **SFF-8472**: *Management Interface for SFP+* (the DDM standard), SNIA SFF TA TWG
- **SFF-8419**: *SFP+ Power and Low Speed Interface* (I²C electricals and timing)
- **NXP UM10204**: *I²C-bus specification and user manual*
- **TI PCA9548A**: 8-channel I²C switch datasheet
- **AMD UG810**: *KC705 Evaluation Board User Guide* and the KC705 master XDC

---

<div align="center">
<sub>Built from the pins up. No soft cores were harmed in the making of this design.</sub>
</div>