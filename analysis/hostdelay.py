"""E13: path RTT at a fixed offered rate, with the host counters behind it.

    python3 -m analysis.hostdelay results/2026-12-06

For each run of scripts/run_e13_hostdelay.sh: the module's RTT percentiles
(the window never binds, so they measure the path at that rate), goodput,
and from the per-second host snapshots (snaps/host_{tx,rx}_<i>.txt) the CPU
and NIC counters while the flow ran at full rate:

  busiest_core   busy fraction of the most loaded core (all non-idle time)
  softirq_core   softirq fraction of the core with the most softirq time
  cores_busy     sum of busy fractions over all cores
  squeeze_per_s  softnet time_squeeze events per second (NAPI ran out of
                 budget or time with packets still waiting)
  rx_nobuf_per_s NIC drops for lack of receive buffers per second

"Full rate" = snapshot intervals where the sender's NIC transmitted at least
80% of the run's highest one-second rate, so setup and teardown are excluded.

Writes tables/e13.csv (per run) and tables/e13_summary.csv (median over
repeats per bottleneck, flows, offered rate, knob).
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

import numpy as np
import pandas as pd

from analysis.loaders import load_iperf, load_meta, load_trace

FULL_RATE_FRACTION = 0.8


def parse_snap(text: str) -> dict:
    """One host_snap.sh output -> time, per-CPU jiffies, softnet, NIC counters."""
    out: dict = {"cpu": {}, "softnet": [], "eth": {}}
    section = ""
    for line in text.splitlines():
        if line.startswith("== "):
            parts = line.split()
            section = parts[1]
            if section == "time" and len(parts) > 2:
                out["t"] = float(parts[2])
            continue
        if section == "stat" and line.startswith("cpu"):
            f = line.split()
            if f[0] != "cpu":
                v = [int(x) for x in f[1:9]]
                out["cpu"][int(f[0][3:])] = v
        elif section == "softnet" and line.strip():
            out["softnet"].append([int(x, 16) for x in line.split()[:3]])
        elif section == "ethtool" and ":" in line:
            k, v = line.split(":", 1)
            try:
                out["eth"][k.strip()] = float(v)
            except ValueError:
                pass
    return out


def interval(a: dict, b: dict) -> dict[str, float]:
    """Counters over one interval between two snapshots of one host."""
    dt = b.get("t", 0) - a.get("t", 0)
    if dt <= 0:
        return {}
    busy, soft = [], []
    for c, va in a["cpu"].items():
        vb = b["cpu"].get(c)
        if vb is None:
            continue
        d = [y - x for x, y in zip(va, vb)]
        tot = sum(d)
        if tot <= 0:
            continue
        idle = d[3] + d[4]
        busy.append(1 - idle / tot)
        soft.append(d[6] / tot)
    sq = sum(rb[2] - ra[2] for ra, rb in zip(a["softnet"], b["softnet"]))
    eth = {k: (b["eth"].get(k, v) - v) / dt for k, v in a["eth"].items()}
    return {
        "dt": dt,
        "busiest_core": max(busy) if busy else np.nan,
        "softirq_core": max(soft) if soft else np.nan,
        "cores_busy": sum(busy) if busy else np.nan,
        "squeeze_per_s": sq / dt,
        "rx_nobuf_per_s": eth.get("rx_out_of_buffer", 0.0),
        "tx_bps": eth.get("tx_bytes_phy", 0.0) * 8,
        "rx_bps": eth.get("rx_bytes_phy", 0.0) * 8,
    }


def host_series(snap_dir: Path, host: str) -> pd.DataFrame:
    files = sorted(snap_dir.glob(f"host_{host}_*.txt"))
    snaps = [parse_snap(f.read_text()) for f in files]
    rows = [interval(a, b) for a, b in zip(snaps, snaps[1:])]
    return pd.DataFrame([r for r in rows if r])


def full_rate(tx: pd.DataFrame, rx: pd.DataFrame) -> tuple[pd.DataFrame, pd.DataFrame]:
    """Keep the intervals where the sender NIC ran near its peak rate."""
    n = min(len(tx), len(rx))
    if n == 0:
        return tx.iloc[:0], rx.iloc[:0]
    tx, rx = tx.iloc[:n].reset_index(drop=True), rx.iloc[:n].reset_index(drop=True)
    keep = tx["tx_bps"] >= FULL_RATE_FRACTION * tx["tx_bps"].max()
    return tx[keep], rx[keep]


def parse_softirq(text: str) -> dict[str, float]:
    """bpftrace scripts/softirq.bt output -> busiest core's NET_RX share,
    its NET_RX ns per packet, and packets per NAPI poll on that core."""
    maps: dict[str, dict[int, float]] = {"rx_ns": {}, "pkts": {}, "polls": {}}
    elapsed = 0.0
    for line in text.splitlines():
        m = re.match(r"@(rx_ns|pkts|polls)\[(\d+)\]: (\d+)", line)
        if m:
            maps[m[1]][int(m[2])] = float(m[3])
        elif line.startswith("elapsed_ns"):
            elapsed = float(line.split()[1])
        else:
            m2 = re.match(r"@(first|last): (\d+)", line)
            if m2:
                maps.setdefault(m2[1], {})[0] = float(m2[2])
    if not elapsed and maps.get("first") and maps.get("last"):
        elapsed = maps["last"][0] - maps["first"][0]
    if not maps["rx_ns"] or elapsed <= 0:
        return {}
    cpu = max(maps["rx_ns"], key=maps["rx_ns"].get)
    pk = maps["pkts"].get(cpu, 0.0)
    po = maps["polls"].get(cpu, 0.0)
    return {
        "netrx_core": maps["rx_ns"][cpu] / elapsed,
        "netrx_ns_per_pkt": maps["rx_ns"][cpu] / pk if pk else np.nan,
        "pkts_per_poll": pk / po if po else np.nan,
        "netrx_cores": sum(maps["rx_ns"].values()) / elapsed,
    }


def run_row(run: Path) -> dict:
    meta = load_meta(run / "meta.txt")
    row: dict = {
        "run": run.name,
        "bn": meta.get("bottleneck", "?"),
        "flows": int(float(meta.get("flows", 1))),
        "offered": meta.get("offered", "?"),
        "knob": meta.get("knob", "none"),
        "rep": int(float(meta.get("rep", 1))),
    }
    ip = load_iperf(run / "iperf.json")
    row["goodput_gbps"] = round(ip.goodput_bps / 1e9, 2) if ip else np.nan
    tr = load_trace(run / "trace.csv")
    if tr is not None and len(tr):
        r = tr[(tr["type"] == 0) & (tr["rtt_us"] > 0)]["rtt_us"]
        for p in (10, 50, 90, 99):
            row[f"rtt_p{p}"] = round(float(np.percentile(r, p)), 1) if len(r) else np.nan
    for host in ("tx", "rx"):
        f = run / f"softirq_{host}.txt"
        if f.exists():
            for k, v in parse_softirq(f.read_text()).items():
                row[f"{host}_{k}"] = round(v, 3)
    snaps = run / "snaps"
    if snaps.is_dir():
        tx, rx = full_rate(host_series(snaps, "tx"), host_series(snaps, "rx"))
        row["full_rate_s"] = round(float(tx["dt"].sum()), 1) if len(tx) else 0.0
        for host, df in (("tx", tx), ("rx", rx)):
            for k in ("busiest_core", "softirq_core", "cores_busy", "squeeze_per_s",
                      "rx_nobuf_per_s"):
                row[f"{host}_{k}"] = round(float(df[k].mean()), 3) if len(df) else np.nan
    return row


def _rate_key(s: str) -> float:
    m = re.match(r"([\d.]+)G", str(s))
    return float(m[1]) if m else 1e9


SERIES = [  # (bn, flows, label, color, linestyle)
    ("nobn", 1, "no bottleneck, 1 flow", "#2a78d6", "-"),
    ("nobn", 8, "no bottleneck, 8 flows", "#2a78d6", "--"),
    ("ifb", 1, "IFB, 1 flow", "#eb6834", "-"),
    ("ifb", 8, "IFB, 8 flows", "#eb6834", "--"),
    ("veth", 1, "veth, 1 flow", "#1baf7a", "-"),
]


def plot_rate(df: pd.DataFrame, out: Path) -> None:
    """Median module RTT against offered rate (knob none), one line per setup."""
    from analysis import figures  # noqa: F401  (applies the shared style)
    import matplotlib.pyplot as plt

    d = df[(df["knob"] == "none") & (df["offered"] != "max")].copy()
    d["rate"] = d["offered"].map(_rate_key)
    fig, ax = plt.subplots(figsize=(5.2, 3.2))
    for bn, flows, label, color, ls in SERIES:
        g = d[(d["bn"] == bn) & (d["flows"] == flows)]
        if g.empty:
            continue
        m = g.groupby("rate")["rtt_p50"].agg(["median", "min", "max"]).reset_index()
        ax.plot(m["rate"], m["median"], ls, color=color, marker="o", label=label)
        ax.fill_between(m["rate"], m["min"], m["max"], color=color, alpha=0.12, lw=0)
    ax.set_xlabel("Offered rate (Gb/s)")
    ax.set_ylabel("Module RTT, median (µs)")
    ax.set_ylim(bottom=0)
    ax.legend(fontsize=7)
    fig.tight_layout()
    fig.savefig(out)
    plt.close(fig)


def main(argv: list[str]) -> None:
    root = Path(argv[1] if len(argv) > 1 else ".")
    runs = sorted(d for d in (root / "e13_hostdelay").glob("*") if (d / "meta.txt").exists())
    if not runs:
        sys.exit(f"no e13_hostdelay runs under {root}")
    df = pd.DataFrame([run_row(r) for r in runs])
    (root / "tables").mkdir(exist_ok=True)
    df.to_csv(root / "tables/e13.csv", index=False)
    keys = ["bn", "flows", "offered", "knob"]
    num = [c for c in df.columns if c not in keys + ["run", "rep"]]
    s = df.groupby(keys)[num].median().reset_index()
    s["n"] = df.groupby(keys).size().values
    s = s.sort_values(["knob", "bn", "flows"], key=lambda c: c if c.name != "offered" else c)
    s = s.iloc[np.lexsort((s["offered"].map(_rate_key), s["flows"], s["bn"], s["knob"]))]
    s.to_csv(root / "tables/e13_summary.csv", index=False)
    (root / "figs").mkdir(exist_ok=True)
    plot_rate(df, root / "figs/e13_rtt_vs_rate.png")
    with pd.option_context("display.width", 250, "display.max_rows", 300,
                           "display.max_columns", 40):
        print(s.to_string(index=False))


if __name__ == "__main__":
    main(sys.argv)
