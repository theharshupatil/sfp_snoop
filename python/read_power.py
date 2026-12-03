#!/usr/bin/env python3
"""Decode and display SFP+ SFF-8472 DDM telemetry streamed by the KC705 FPGA over UART.

Expected line format from report_fmt.v:
    T=1E80 V=80E8 B=1770 TX=2710 RX=1388 LOS=0 ERR=0
"""

import argparse
import math
import re
import sys
from typing import Dict, Iterable, Optional

LINE_RE = re.compile(
    r"T=([0-9A-Fa-f]{4})\s+"
    r"V=([0-9A-Fa-f]{4})\s+"
    r"B=([0-9A-Fa-f]{4})\s+"
    r"TX=([0-9A-Fa-f]{4})\s+"
    r"RX=([0-9A-Fa-f]{4})\s+"
    r"LOS=([01])\s+"
    r"ERR=([01])"
)


def uw_to_dbm(uw: float) -> float:
    """Convert optical power in microwatts to dBm."""
    if uw <= 0.0:
        return float("-inf")
    return 10.0 * math.log10(uw / 1000.0)


def parse_ddm_line(line: str) -> Optional[Dict[str, object]]:
    """Parse one FPGA telemetry line into physical SFF-8472 units."""
    m = LINE_RE.search(line.strip())
    if not m:
        return None

    t_raw = int(m.group(1), 16)
    if t_raw & 0x8000:
        t_raw -= 0x10000

    v_raw = int(m.group(2), 16)
    b_raw = int(m.group(3), 16)
    tx_raw = int(m.group(4), 16)
    rx_raw = int(m.group(5), 16)
    los = int(m.group(6))
    err = int(m.group(7))

    tx_uw = tx_raw * 0.1
    rx_uw = rx_raw * 0.1

    return {
        "temp_c": t_raw / 256.0,
        "vcc_v": v_raw * 100e-6,
        "tx_bias_ma": b_raw * 2e-3,
        "tx_uw": tx_uw,
        "tx_dbm": uw_to_dbm(tx_uw),
        "rx_uw": rx_uw,
        "rx_dbm": uw_to_dbm(rx_uw),
        "los": bool(los),
        "err": bool(err),
    }


def format_reading(data: Dict[str, object]) -> str:
    """Format parsed DDM dictionary as a human-readable status line."""
    if data["err"]:
        return "[ERROR] I2C NACK or SFP+ DDM not detected (ERR=1)"

    tx_dbm = f"{data['tx_dbm']:6.2f} dBm" if math.isfinite(data["tx_dbm"]) else "  -inf dBm"
    rx_dbm = f"{data['rx_dbm']:6.2f} dBm" if math.isfinite(data["rx_dbm"]) else "  -inf dBm"
    los_str = "LOS!" if data["los"] else "OK  "
    low_rx = " [LOW RX]" if data["rx_uw"] < 5.0 else ""

    return (
        f"Temp: {data['temp_c']:6.2f} C | "
        f"VCC: {data['vcc_v']:5.3f} V | "
        f"Bias: {data['tx_bias_ma']:6.2f} mA | "
        f"TX: {data['tx_uw']:7.1f} uW ({tx_dbm}) | "
        f"RX: {data['rx_uw']:7.1f} uW ({rx_dbm}) | "
        f"Link: {los_str}{low_rx}"
    )


def iter_serial_lines(port: str, baud: int) -> Iterable[str]:
    """Yield decoded text lines from a serial UART port."""
    try:
        import serial  # type: ignore
    except ImportError as exc:
        raise RuntimeError("pyserial is required for --port (pip install pyserial)") from exc

    with serial.Serial(port, baudrate=baud, timeout=2.0) as ser:
        while True:
            raw = ser.readline()
            if raw:
                yield raw.decode("ascii", errors="replace")


def main() -> int:
    parser = argparse.ArgumentParser(description="Read SFP+ DDM power telemetry from KC705 UART.")
    parser.add_argument("-p", "--port", help="Serial device (e.g. /dev/ttyUSB0 or /dev/cu.SLAB_USBtoUART)")
    parser.add_argument("-b", "--baud", type=int, default=115200, help="UART baud rate (default: 115200)")
    parser.add_argument("-i", "--input", help="Read lines from file or '-' for stdin")
    args = parser.parse_args()

    if args.input:
        lines: Iterable[str] = sys.stdin if args.input == "-" else open(args.input, "r", encoding="ascii")
    elif args.port:
        lines = iter_serial_lines(args.port, args.baud)
    else:
        parser.error("Provide --port <serial_dev> or --input <file|->")
        return 2

    try:
        for line in lines:
            parsed = parse_ddm_line(line)
            if parsed is not None:
                print(format_reading(parsed), flush=True)
    except KeyboardInterrupt:
        return 0
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
