#!/usr/bin/env python3
"""
sfp_parser.py -- serial-monitor parser for sfp_snoop

Reads the FPGA's UART lines, decodes them, prints them live in real units,
and logs everything to CSV. A second mode measures the SFP's DDM update
rate from a saved log.

Line formats understood (any order of fields, extra fields are kept):
    ID=JNT NETWORKS                       module vendor (sent once at startup)
    RX=1388 LOS=0 OK=1                    normal build
    N=002A RX=1388                        fast-poll build (N = 16-bit sample counter)
    T=0001F3A0 RX=1388                    fast-poll build with a us timestamp (32-bit)
    T=1E80 V=80E8 RX=1388 LOS=0 OK=1      extended build (temperature, Vcc)
    ERR                                   I2C transaction failed

All numeric fields are HEX, exactly as the FPGA sends them.

Usage
    pip install pyserial numpy matplotlib

    # 1) capture: live view + CSV
    python3 sfp_parser.py log --port /dev/cu.SLAB_USBtoUART --baud 921600 --out run1.csv
    python3 sfp_parser.py log --port COM5 --baud 115200 --out run1.csv        (Windows)

    # 2) measure DDM update rate from a fast-poll capture
    python3 sfp_parser.py rate run1.csv --poll-ms 0.5
    python3 sfp_parser.py rate run1.csv --plot

    # 2b) LIVE window: RX dBm vs time, stats, LOS strip, saves CSV at the same time
    python3 sfp_parser.py live --port /dev/cu.SLAB_USBtoUART --baud 921600 --out run2.csv
    python3 sfp_parser.py live --sim                      # demo without hardware
        keys in the window:  space = pause view   m = drop a marker (logged in CSV)
                             r = reset peak/min   s = save PNG   y = toggle auto-y   q = quit

    # 2c) re-plot a saved CSV (and optionally save a PNG)
    python3 sfp_parser.py plot run2.csv --png run2.png

    # 3) no hardware? generate fake fast-poll data and analyse it
    python3 sfp_parser.py sim --out fake.csv --update-ms 75 --poll-ms 0.5
    python3 sfp_parser.py rate fake.csv --poll-ms 0.5

Conversions (SFF-8472, internally calibrated):
    RX/TX power : raw * 0.1 uW           dBm = 10*log10(raw) - 40
    Temperature : signed 16-bit / 256 C
    Vcc         : raw * 100 uV
"""

import argparse
import csv
import math
import random
import sys
import time

# ----------------------------------------------------------------------------
# decoding
# ----------------------------------------------------------------------------

def power_uw(raw):
    return raw * 0.1


def power_dbm(raw):
    return 10.0 * math.log10(raw) - 40.0 if raw > 0 else float("-inf")


def temp_c(raw):
    if raw >= 0x8000:            # signed 16-bit
        raw -= 0x10000
    return raw / 256.0


def vcc_v(raw):
    return raw * 100e-6


def parse_line(line):
    """Return a dict for one UART line, or None for empty lines.

    {'kind': 'id'|'err'|'sample'|'unknown', 'raw': str, plus decoded fields}
    """
    line = line.strip()
    if not line:
        return None
    if line.startswith("ID="):
        return {"kind": "id", "raw": line, "vendor": line[3:].rstrip()}
    if line == "ERR":
        return {"kind": "err", "raw": line}

    fields = {}
    for tok in line.split():
        if "=" not in tok:
            return {"kind": "unknown", "raw": line}
        k, v = tok.split("=", 1)
        try:
            fields[k] = int(v, 16)
        except ValueError:
            return {"kind": "unknown", "raw": line}

    if "RX" not in fields:
        return {"kind": "unknown", "raw": line}

    s = {"kind": "sample", "raw": line}
    s["rx_raw"] = fields["RX"]
    s["rx_uw"] = power_uw(fields["RX"])
    s["rx_dbm"] = power_dbm(fields["RX"])
    if "N" in fields:
        s["n"] = fields["N"]
    # T is ambiguous: 4 hex digits in the extended build = temperature,
    # 8 hex digits in the fast-poll build = microsecond timestamp.
    if "T" in fields:
        t_txt = [t for t in line.split() if t.startswith("T=")][0][2:]
        if len(t_txt) > 4:
            s["t_us"] = fields["T"]
        else:
            s["temp_c"] = temp_c(fields["T"])
    if "V" in fields:
        s["vcc_v"] = vcc_v(fields["V"])
    if "TX" in fields:
        s["tx_dbm"] = power_dbm(fields["TX"])
    if "LOS" in fields:
        s["los"] = fields["LOS"]
    if "OK" in fields:
        s["ok"] = fields["OK"]
    return s


def pretty(s):
    """One human-readable line for the live view."""
    if s["kind"] == "id":
        return f"  module : {s['vendor']}"
    if s["kind"] == "err":
        return "  ERR    : I2C transaction failed (FPGA will retry)"
    if s["kind"] == "unknown":
        return f"  ??     : {s['raw']}"
    parts = []
    if "n" in s:
        parts.append(f"N={s['n']:5d}")
    if "t_us" in s:
        parts.append(f"t={s['t_us'] / 1000:10.3f} ms")
    dbm = s["rx_dbm"]
    dbm_txt = "  -inf" if dbm == float("-inf") else f"{dbm:6.2f}"
    parts.append(f"RX {s['rx_uw']:8.1f} uW {dbm_txt} dBm")
    if "tx_dbm" in s:
        parts.append(f"TX {s['tx_dbm']:6.2f} dBm")
    if "temp_c" in s:
        parts.append(f"{s['temp_c']:5.1f} C")
    if "vcc_v" in s:
        parts.append(f"{s['vcc_v']:5.3f} V")
    if "los" in s:
        parts.append("LOS" if s["los"] else "   ")
    if "ok" in s:
        parts.append("OK" if s["ok"] else "--")
    return "  " + "  ".join(parts)


CSV_FIELDS = ["pc_time", "kind", "n", "t_us", "rx_raw", "rx_uw", "rx_dbm",
              "tx_dbm", "temp_c", "vcc_v", "los", "ok", "raw"]

# ----------------------------------------------------------------------------
# log mode
# ----------------------------------------------------------------------------

def cmd_log(args):
    try:
        import serial
    except ImportError:
        sys.exit("pyserial missing:  pip install pyserial")

    ser = serial.Serial(args.port, args.baud, timeout=1)
    print(f"Listening on {args.port} @ {args.baud} baud -> {args.out}   (Ctrl-C to stop)")

    n_lines = n_samples = n_err = n_bad = n_drop = 0
    last_n = None
    every = max(1, args.every)
    t0 = time.time()

    with open(args.out, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=CSV_FIELDS, extrasaction="ignore")
        w.writeheader()
        try:
            while True:
                b = ser.readline()
                if not b:
                    continue
                line = b.decode("ascii", errors="replace")
                s = parse_line(line)
                if s is None:
                    continue
                n_lines += 1
                s["pc_time"] = f"{time.time() - t0:.6f}"

                if s["kind"] == "sample":
                    n_samples += 1
                    if "n" in s:                       # detect UART drops
                        if last_n is not None:
                            gap = (s["n"] - last_n) & 0xFFFF
                            if gap != 1:
                                n_drop += (gap - 1) & 0xFFFF
                        last_n = s["n"]
                    if n_samples % every == 0:
                        print(pretty(s))
                else:
                    if s["kind"] == "err":
                        n_err += 1
                    if s["kind"] == "unknown":
                        n_bad += 1
                    print(pretty(s))
                w.writerow(s)
        except KeyboardInterrupt:
            pass

    dt = time.time() - t0
    print(f"\n{n_lines} lines, {n_samples} samples in {dt:.1f} s "
          f"({n_samples / max(dt, 1e-9):.0f} samples/s), {n_err} ERR, {n_bad} unparseable")
    if last_n is not None:
        print(f"dropped samples (N skips): {n_drop}"
              + ("   <-- UART can't keep up: raise baud or poll slower" if n_drop else ""))
    if n_bad:
        print("unparseable lines usually mean a baud mismatch between FPGA and PC")

# ----------------------------------------------------------------------------
# rate mode: DDM update period from a fast-poll capture
# ----------------------------------------------------------------------------

def load_samples(path):
    rows = []
    with open(path) as f:
        for r in csv.DictReader(f):
            if r["kind"] != "sample":
                continue
            rows.append(r)
    if not rows:
        sys.exit("no samples in file")
    return rows


def sample_times_ms(rows, poll_ms):
    """Time of each sample in ms, from FPGA timestamp or counter (never PC time)."""
    if rows[0].get("t_us"):
        t, wrap, prev = [], 0, None
        for r in rows:
            v = int(r["t_us"])
            if prev is not None and v < prev:
                wrap += 1 << 32
            prev = v
            t.append((v + wrap) / 1000.0)
        return t, "FPGA us timestamp"
    if rows[0].get("n"):
        if poll_ms is None:
            sys.exit("file has N counters: give --poll-ms (FPGA poll period)")
        t, wrap, prev = [], 0, None
        for r in rows:
            v = int(r["n"])
            if prev is not None and v < prev:
                wrap += 1 << 16
            prev = v
            t.append((v + wrap) * poll_ms)
        return t, f"N counter x {poll_ms} ms"
    if poll_ms is not None:
        print("note: no N=/T= in the lines -> using sample index x --poll-ms. "
              "This assumes NO samples were dropped (can't be checked without N=/T=).")
        return [i * poll_ms for i in range(len(rows))], f"sample index x {poll_ms} ms"
    sys.exit("no N= or T= field in the samples: give --poll-ms (FPGA sample period) "
             "or add a counter on the FPGA. PC arrival times are too jittery (USB "
             "batching) to measure the update rate.")


def cmd_rate(args):
    import numpy as np

    rows = load_samples(args.csv)
    t, src = sample_times_ms(rows, args.poll_ms)
    rx = [int(r["rx_raw"]) for r in rows]

    # dropped samples
    if rows[0].get("n"):
        ns = [int(r["n"]) for r in rows]
        drops = sum(((b - a) & 0xFFFF) - 1 for a, b in zip(ns, ns[1:]) if ((b - a) & 0xFFFF) != 1)
    else:
        drops = 0

    t = np.array(t)
    poll = np.median(np.diff(t))
    change_t = [t[i] for i in range(1, len(rx)) if rx[i] != rx[i - 1]]
    print(f"samples      : {len(rx)}  over {t[-1] - t[0]:.1f} ms   (time from {src})")
    print(f"poll period  : {poll:.3f} ms (median)")
    print(f"value changes: {len(change_t)}")
    if drops:
        print(f"WARNING      : {drops} samples dropped (N skips) -- gaps may be overestimated")
    if len(change_t) < 5:
        sys.exit("too few changes: wiggle the fiber a little / add natural noise, capture longer")

    gaps = np.diff(change_t)
    # true period T: smallest RECURRING gap. Ignore rare short outliers by
    # taking a low percentile, then refine with the mean of gaps near it.
    lo = np.percentile(gaps, 10)
    near = gaps[np.abs(gaps - lo) <= max(2 * poll, 0.1 * lo)]
    T = float(np.mean(near)) if len(near) else float(lo)
    mult = np.round(gaps / T)

    print(f"\nupdate period T ~ {T:.2f} ms  (+/- {poll:.2f} ms)  ->  {1000.0 / T:.1f} Hz")
    print("gap histogram (multiples of T = updates that produced an identical value):")
    for k in range(1, int(min(mult.max(), 6)) + 1):
        c = int(np.sum(mult == k))
        print(f"   {k}T  ({k * T:7.2f} ms): {c:5d}  " + "#" * min(60, c * 60 // max(1, len(gaps))))
    if np.any(mult > 6):
        print(f"   >6T              : {int(np.sum(mult > 6)):5d}")
    if T < 5 * poll:
        print(f"\nnote: T is only {T / poll:.1f} polls long -- poll faster for a sharper estimate")

    if args.plot:
        import matplotlib.pyplot as plt
        fig, ax = plt.subplots(2, 1, figsize=(10, 7))
        ax[0].step(t - t[0], [power_dbm(v) for v in rx], where="post")
        ax[0].set_xlabel("time (ms)")
        ax[0].set_ylabel("RX power (dBm)")
        ax[0].set_title("raw samples (steps = module updates)")
        ax[1].hist(gaps, bins=200)
        ax[1].axvline(T, color="r", ls="--", label=f"T = {T:.1f} ms")
        ax[1].set_xlabel("time between value changes (ms)")
        ax[1].set_ylabel("count")
        ax[1].legend()
        plt.tight_layout()
        plt.show()

# ----------------------------------------------------------------------------
# sim mode: fake fast-poll capture to test the analysis without hardware
# ----------------------------------------------------------------------------

def cmd_sim(args):
    random.seed(args.seed)
    t = 0.0
    next_update = 0.0
    value = args.mean
    n = 0
    with open(args.out, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=CSV_FIELDS, extrasaction="ignore")
        w.writeheader()
        while t < args.seconds * 1000:
            if t >= next_update:                       # module refreshes its register
                value = max(0, int(round(random.gauss(args.mean, args.noise))))
                next_update += args.update_ms
            line = f"N={n & 0xFFFF:04X} RX={value:04X}"
            s = parse_line(line)
            s["pc_time"] = f"{t / 1000:.6f}"
            w.writerow(s)
            n += 1
            t += args.poll_ms
    print(f"wrote {n} fake samples to {args.out} (true update period {args.update_ms} ms)")


# ----------------------------------------------------------------------------
# live mode: one window, RX dBm vs time, logging to CSV at the same time
# ----------------------------------------------------------------------------

def _sim_lines(stop, rate_hz=200.0, update_ms=75.0):
    """Fake FPGA output for --sim: a beam being slowly 'aligned', with LOS dropouts."""
    n, t0, val, next_up = 0, time.time(), 0, 0.0
    yield "ID=SIMULATED SFP  "
    while not stop.is_set():
        t = time.time() - t0
        if t * 1000 >= next_up:
            # Gaussian beam sweep: power peaks every 20 s, plus noise; blocked 25-28 s
            x = ((t % 20.0) - 10.0) / 3.0
            dbm = -6.0 - 25.0 * (1 - math.exp(-x * x)) + random.gauss(0, 0.15)
            if 25.0 <= (t % 40.0) <= 28.0:
                dbm = -60.0
            val = 0 if dbm < -40 else int(round(10 ** ((dbm + 40) / 10)))
            next_up += update_ms
        los = 1 if val < 10 else 0
        ok = 1 if (not los and val >= 0x32) else 0
        yield f"N={n & 0xFFFF:04X} RX={val:04X} LOS={los} OK={ok}"
        n += 1
        time.sleep(1.0 / rate_hz)


def cmd_live(args):
    import collections
    import queue
    import threading
    import matplotlib.pyplot as plt
    from matplotlib.animation import FuncAnimation

    q = queue.Queue()
    stop = threading.Event()
    t0 = time.time()

    # ---------------- background reader: never blocks the GUI ----------------
    def reader():
        if args.sim:
            for line in _sim_lines(stop):
                q.put((time.time() - t0, line))
            return
        try:
            import serial
        except ImportError:
            q.put((0.0, "__FATAL__ pyserial missing:  pip install pyserial"))
            return
        try:
            ser = serial.Serial(args.port, args.baud, timeout=0.2)
        except Exception as e:                                   # noqa: BLE001
            q.put((0.0, f"__FATAL__ cannot open {args.port}: {e}"))
            return
        while not stop.is_set():
            b = ser.readline()
            if b:
                q.put((time.time() - t0, b.decode("ascii", errors="replace")))
        ser.close()

    threading.Thread(target=reader, daemon=True).start()

    # ---------------- state ----------------
    maxpts = args.max_points
    ts = collections.deque(maxlen=maxpts)
    dbm = collections.deque(maxlen=maxpts)
    los_t = collections.deque(maxlen=maxpts)
    los_v = collections.deque(maxlen=maxpts)
    st = {"vendor": "?", "n": 0, "err": 0, "bad": 0, "drops": 0, "last_n": None,
          "peak": -math.inf, "peak_t": None, "min": math.inf, "paused": False,
          "auto_y": args.ylim is None, "marks": [], "last": None, "fatal": None,
          "rate_n": 0, "rate_t": time.time(), "rate": 0.0}

    f = open(args.out, "w", newline="")
    w = csv.DictWriter(f, fieldnames=CSV_FIELDS, extrasaction="ignore")
    w.writeheader()

    # ---------------- figure: one window ----------------
    fig = plt.figure(figsize=(12, 7))
    try:
        fig.canvas.manager.set_window_title("sfp_snoop live")
    except Exception:                                            # noqa: BLE001
        pass
    gs = fig.add_gridspec(2, 1, height_ratios=[6, 1], hspace=0.08)
    ax = fig.add_subplot(gs[0])
    axs = fig.add_subplot(gs[1], sharex=ax)

    (line_rx,) = ax.plot([], [], lw=1.2, color="#1f6feb", label="RX power")
    peak_ln = ax.axhline(-math.inf, color="#2ea44f", ls=":", lw=1, label="peak hold")
    for lvl, lab, col in args.levels:
        ax.axhline(lvl, color=col, ls="--", lw=0.8, alpha=0.7)
        ax.text(1.002, lvl, f" {lab}", transform=ax.get_yaxis_transform(),
                va="center", fontsize=8, color=col)
    ax.set_ylabel("RX power (dBm)")
    ax.grid(True, alpha=0.3)
    ax.legend(loc="lower left", fontsize=8)
    plt.setp(ax.get_xticklabels(), visible=False)
    info = ax.text(0.01, 0.98, "", transform=ax.transAxes, va="top", ha="left",
                   family="monospace", fontsize=9,
                   bbox=dict(boxstyle="round", fc="white", alpha=0.85))
    (los_line,) = axs.step([], [], where="post", color="#c0392b", lw=1)
    axs.set_ylim(-0.2, 1.2)
    axs.set_yticks([0, 1])
    axs.set_yticklabels(["light", "LOS"])
    axs.set_xlabel("time (s)")
    axs.grid(True, alpha=0.3)
    if args.ylim:
        ax.set_ylim(*args.ylim)

    # ---------------- keyboard ----------------
    def on_key(ev):
        if ev.key == " ":
            st["paused"] = not st["paused"]
        elif ev.key == "m":
            t = time.time() - t0
            k = len(st["marks"]) + 1
            st["marks"].append(t)
            ax.axvline(t, color="#8e44ad", lw=1, alpha=0.8)
            ax.text(t, 1.0, f" M{k}", transform=ax.get_xaxis_transform(),
                    color="#8e44ad", fontsize=8, va="top")
            w.writerow({"pc_time": f"{t:.6f}", "kind": "mark", "raw": f"M{k}"})
            f.flush()
            print(f"  marker M{k} at t={t:.2f} s")
        elif ev.key == "r":
            st["peak"], st["peak_t"], st["min"] = -math.inf, None, math.inf
        elif ev.key == "s":
            name = args.out.rsplit(".", 1)[0] + time.strftime("_%H%M%S.png")
            fig.savefig(name, dpi=150)
            print(f"  saved {name}")
        elif ev.key == "y":
            st["auto_y"] = not st["auto_y"]

    fig.canvas.mpl_connect("key_press_event", on_key)

    # ---------------- per-frame update ----------------
    def ingest():
        while True:
            try:
                tpc, line = q.get_nowait()
            except queue.Empty:
                break
            if line.startswith("__FATAL__"):
                st["fatal"] = line[10:]
                continue
            s = parse_line(line)
            if s is None:
                continue
            s["pc_time"] = f"{tpc:.6f}"
            w.writerow(s)
            if s["kind"] == "id":
                st["vendor"] = s["vendor"]
            elif s["kind"] == "err":
                st["err"] += 1
            elif s["kind"] == "unknown":
                st["bad"] += 1
            else:
                st["n"] += 1
                st["rate_n"] += 1
                if "n" in s:
                    if st["last_n"] is not None:
                        gap = (s["n"] - st["last_n"]) & 0xFFFF
                        if gap != 1:
                            st["drops"] += (gap - 1) & 0xFFFF
                    st["last_n"] = s["n"]
                d = s["rx_dbm"] if s["rx_raw"] > 0 else args.floor
                ts.append(tpc)
                dbm.append(d)
                st["last"] = s
                if d > st["peak"]:
                    st["peak"], st["peak_t"] = d, tpc
                st["min"] = min(st["min"], d)
                if "los" in s:
                    los_t.append(tpc)
                    los_v.append(s["los"])
        f.flush()

    def update(_frame):
        ingest()
        now = time.time()
        if now - st["rate_t"] >= 1.0:
            st["rate"] = st["rate_n"] / (now - st["rate_t"])
            st["rate_n"], st["rate_t"] = 0, now
        if st["paused"] or not ts:
            if st["fatal"]:
                info.set_text("ERROR: " + st["fatal"])
            return line_rx, los_line, peak_ln, info

        # decimate for drawing only (CSV keeps everything)
        step = max(1, len(ts) // args.draw_points)
        x = list(ts)[::step]
        y = list(dbm)[::step]
        line_rx.set_data(x, y)
        los_line.set_data(list(los_t)[::step], list(los_v)[::step])
        peak_ln.set_ydata([st["peak"], st["peak"]])

        tmax = ts[-1]
        ax.set_xlim(max(0.0, tmax - args.window), max(args.window, tmax) + 0.5)
        if st["auto_y"]:
            win = [v for t, v in zip(x, y) if t >= tmax - args.window]
            if win:
                lo, hi = min(win), max(win)
                pad = max(1.0, 0.1 * (hi - lo))
                ax.set_ylim(lo - pad, hi + pad)

        win = [v for t, v in zip(x, y) if t >= tmax - args.window]
        s = st["last"]
        cur = dbm[-1]
        cur_uw = 10 ** (cur / 10) * 1000
        txt = (f"module  {st['vendor']}\n"
               f"RX now  {cur:7.2f} dBm  ({cur_uw:9.2f} uW)  raw {s['rx_raw']:04X}\n"
               f"window  min {min(win):6.2f}  mean {sum(win) / len(win):6.2f}  "
               f"max {max(win):6.2f} dBm  (last {args.window:.0f} s)\n"
               f"peak    {st['peak']:7.2f} dBm at t={st['peak_t']:.1f} s   "
               f"[{cur - st['peak']:+.2f} dB from peak]\n"
               f"rate    {st['rate']:6.0f} samples/s   total {st['n']}   "
               f"drops {st['drops']}   ERR {st['err']}   bad {st['bad']}")
        if "los" in s:
            txt += f"\nstatus  {'LOS' if s['los'] else 'light'}   OK={s.get('ok', '?')}"
        if st["paused"]:
            txt += "\n[PAUSED]"
        info.set_text(txt)
        return line_rx, los_line, peak_ln, info

    anim = FuncAnimation(fig, update, interval=args.refresh_ms, cache_frame_data=False)
    fig._sfp_anim = anim            # keep a reference so it isn't garbage-collected

    if args.test_frames:            # headless self-test
        for i in range(args.test_frames):
            time.sleep(args.refresh_ms / 1000)
            update(i)
        fig.savefig(args.out.rsplit(".", 1)[0] + ".png", dpi=100)
    else:
        print(f"Logging to {args.out}.  Keys: space pause | m marker | r reset peak | "
              f"s save PNG | y auto-y | q quit")
        plt.show()

    stop.set()
    f.close()
    print(f"{st['n']} samples saved to {args.out}  (drops {st['drops']}, ERR {st['err']})")


def cmd_plot(args):
    import matplotlib.pyplot as plt
    rows = list(csv.DictReader(open(args.csv)))
    smp = [r for r in rows if r["kind"] == "sample"]
    if not smp:
        sys.exit("no samples in file")
    t = [float(r["pc_time"]) for r in smp]
    d = [float(r["rx_dbm"]) if float(r["rx_dbm"]) != -math.inf else args.floor for r in smp]
    fig, (ax, axs) = plt.subplots(2, 1, sharex=True, figsize=(12, 6),
                                  gridspec_kw={"height_ratios": [5, 1]})
    ax.plot(t, d, lw=1, color="#1f6feb")
    ax.set_ylabel("RX power (dBm)")
    ax.grid(True, alpha=0.3)
    vendor = next((r["raw"][3:] for r in rows if r["kind"] == "id"), "?")
    ax.set_title(f"{args.csv}  ·  module {vendor.strip()}  ·  "
                 f"min {min(d):.2f} / mean {sum(d) / len(d):.2f} / max {max(d):.2f} dBm")
    for r in rows:
        if r["kind"] == "mark":
            x = float(r["pc_time"])
            ax.axvline(x, color="#8e44ad", lw=1)
            ax.text(x, 1.0, f" {r['raw']}", transform=ax.get_xaxis_transform(),
                    color="#8e44ad", fontsize=8, va="top")
    if smp[0].get("los"):
        axs.step(t, [int(r["los"] or 0) for r in smp], where="post", color="#c0392b")
    axs.set_yticks([0, 1])
    axs.set_yticklabels(["light", "LOS"])
    axs.set_xlabel("time (s)")
    axs.grid(True, alpha=0.3)
    plt.tight_layout()
    if args.png:
        fig.savefig(args.png, dpi=150)
        print(f"saved {args.png}")
    else:
        plt.show()


def _level(txt):
    """--level -7:overload:red   ->  (-7.0, 'overload', 'red')"""
    parts = txt.split(":")
    return (float(parts[0]), parts[1] if len(parts) > 1 else parts[0],
            parts[2] if len(parts) > 2 else "gray")

# ----------------------------------------------------------------------------

def main():
    p = argparse.ArgumentParser(description="sfp_snoop serial parser")
    sub = p.add_subparsers(dest="cmd", required=True)

    a = sub.add_parser("log", help="read serial port, show live, save CSV")
    a.add_argument("--port", required=True, help="/dev/cu.SLAB_USBtoUART or COM5")
    a.add_argument("--baud", type=int, default=115200)
    a.add_argument("--out", default="sfp_log.csv")
    a.add_argument("--every", type=int, default=1,
                   help="print every Nth sample (use ~100 for fast-poll builds)")
    a.set_defaults(func=cmd_log)

    r = sub.add_parser("rate", help="measure DDM update period from a CSV log")
    r.add_argument("csv")
    r.add_argument("--poll-ms", type=float, default=None,
                   help="FPGA poll period in ms (needed if lines have N= not T=)")
    r.add_argument("--plot", action="store_true")
    r.set_defaults(func=cmd_rate)

    lv = sub.add_parser("live", help="live window: RX dBm vs time + CSV logging")
    lv.add_argument("--port", help="/dev/cu.SLAB_USBtoUART or COM5")
    lv.add_argument("--baud", type=int, default=115200)
    lv.add_argument("--out", default=time.strftime("sfp_%Y%m%d_%H%M%S.csv"))
    lv.add_argument("--sim", action="store_true", help="fake data, no hardware needed")
    lv.add_argument("--window", type=float, default=30.0, help="seconds shown")
    lv.add_argument("--ylim", type=float, nargs=2, metavar=("LO", "HI"),
                    help="fixed y range in dBm (default: auto)")
    lv.add_argument("--floor", type=float, default=-45.0,
                    help="dBm drawn for raw=0 (no light)")
    lv.add_argument("--level", dest="levels", type=_level, action="append",
                    default=None, metavar="DBM:LABEL:COLOR",
                    help="reference line, repeatable, e.g. --level -7:overload:red")
    lv.add_argument("--refresh-ms", type=int, default=100)
    lv.add_argument("--max-points", type=int, default=200_000)
    lv.add_argument("--draw-points", type=int, default=5000)
    lv.add_argument("--test-frames", type=int, default=0, help=argparse.SUPPRESS)
    lv.set_defaults(func=cmd_live)

    pl = sub.add_parser("plot", help="plot a saved CSV")
    pl.add_argument("csv")
    pl.add_argument("--png", help="save to PNG instead of showing")
    pl.add_argument("--floor", type=float, default=-45.0)
    pl.set_defaults(func=cmd_plot)

    s = sub.add_parser("sim", help="write a fake fast-poll capture")
    s.add_argument("--out", default="fake.csv")
    s.add_argument("--update-ms", type=float, default=75.0)
    s.add_argument("--poll-ms", type=float, default=0.5)
    s.add_argument("--seconds", type=float, default=20.0)
    s.add_argument("--mean", type=int, default=0x0594)
    s.add_argument("--noise", type=float, default=3.0, help="LSB noise (std dev)")
    s.add_argument("--seed", type=int, default=1)
    s.set_defaults(func=cmd_sim)

    args = p.parse_args()
    if args.cmd == "live":
        if not args.sim and not args.port:
            p.error("live needs --port (or --sim)")
        if args.levels is None:      # default reference lines (FTLX1370 datasheet)
            args.levels = [(0.5, "max RX +0.5", "red"),
                           (-14.2, "DDM rated -14.2", "orange"),
                           (-17.0, "LOS clear -17", "gray")]
    args.func(args)


if __name__ == "__main__":
    main()
