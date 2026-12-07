"""E14: bottleneck queue sojourn per packet (bpftrace) during RPC runs.

    python3 -m analysis.qsojourn results/2026-12-06

Also E3 incast runs with QSOJ=1 (tables/e3_qsojourn.csv), including the
per-vector softirq load of scripts/softirq_all.bt.

Parses scripts/qsojourn.bt output (log2 histogram of enqueue-to-dequeue
time at the bottleneck qdisc) and joins it with the RPC collapse verdict
and Swift's RTT samples. Writes tables/e14.csv and prints medians per
configuration.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

import numpy as np
import pandas as pd

from analysis.collapse import classify
from analysis.loaders import load_meta, load_trace

BUCKET = re.compile(r"^\[(\d+)(?:, (\d+)([KM]?))?\)?\]?\s+(\d+)")
UNIT = {"": 1, "K": 1024, "M": 1024 * 1024}


def parse_hist(text: str) -> list[tuple[float, float, int]]:
    """Rows (low_us, high_us, count) of the @sojourn_us histogram."""
    rows, on = [], False
    for line in text.splitlines():
        if line.startswith("@sojourn_us"):
            on = True
            continue
        if on:
            if not line.startswith("["):
                if rows:
                    break
                continue
            m = re.match(r"\[(\d+)([KM]?)(?:, (\d+)([KM]?))?[\])]\s+(\d+)", line)
            if not m:
                continue
            lo = int(m[1]) * UNIT[m[2]]
            hi = int(m[3]) * UNIT[m[4]] if m[3] else lo + 1
            rows.append((float(lo), float(hi), int(m[5])))
    return rows


def hist_stats(rows: list[tuple[float, float, int]]) -> dict[str, float]:
    if not rows:
        return {}
    n = sum(c for _, _, c in rows)
    cum, out = 0, {}
    mids = [(lo + hi) / 2 if hi > lo + 1 else lo for lo, hi, _ in rows]
    for q in (50, 90, 99):
        target, cum = n * q / 100, 0
        for (lo, hi, c), mid in zip(rows, mids):
            cum += c
            if cum >= target:
                out[f"soj_p{q}_bucket"] = f"{lo:.0f}-{hi:.0f}"
                out[f"soj_p{q}_us"] = mid
                break
    out["soj_frac_over_64us"] = sum(c for lo, _, c in rows if lo >= 64) / n
    out["soj_mean_us"] = sum(c * m for (_, _, c), m in zip(rows, mids)) / n
    return out


VEC = {3: "netrx", 6: "tasklet"}


def parse_softirq_vec(text: str) -> dict[str, float]:
    """scripts/softirq_all.bt: busiest-core and total load per softirq vector
    (NET_RX = 3, TASKLET = 6, where IFB runs), and qdisc dequeues per second."""
    f, l = re.search(r"^@first: (\d+)", text, re.M), re.search(r"^@last: (\d+)", text, re.M)
    if not (f and l) or int(l[1]) <= int(f[1]):
        return {}
    win = int(l[1]) - int(f[1])
    out: dict[str, float] = {}
    for vec, name in VEC.items():
        ns = [int(v) for v in re.findall(rf"^@ns\[{vec}, \d+\]: (\d+)", text, re.M)]
        out[f"{name}_busiest"] = max(ns, default=0) / win
        out[f"{name}_cores"] = sum(ns) / win
        out[f"{name}_ns"] = float(sum(ns))
    n = re.search(r"^@n: (\d+)", text, re.M)
    if n and int(n[1]):
        out["dequeues_per_s"] = int(n[1]) / (win / 1e9)
        out["tasklet_ns_per_dequeue"] = out["tasklet_ns"] / int(n[1])
    return out


def incast_row(run: Path) -> dict:
    """E3 with QSOJ=1: round times, IFB sojourn and (if recorded) softirq load."""
    meta = load_meta(run / "meta.txt")
    row: dict = {"run": run.name, "variant": meta.get("variant"),
                 "flows": int(meta.get("flows", 0)), "bn_limit": meta.get("bn_limit")}
    inc = run / "incast.csv"
    if inc.exists():
        r = pd.read_csv(inc).groupby("round")["fct_us"].max() / 1e3
        row["round_p50_ms"], row["round_p99_ms"] = float(r.median()), float(r.quantile(0.99))
        row["goodput_gbps"] = row["flows"] * 65536 * 8 / (row["round_p50_ms"] / 1e3) / 1e9
    f = run / "qsojourn.txt"
    if f.exists():
        text = f.read_text()
        row.update(hist_stats(parse_hist(text)))
        row.update({k: v for k, v in parse_softirq_vec(text).items() if not k.endswith("_ns")})
    return row


def run_row(run: Path) -> dict:
    meta = load_meta(run / "meta.txt")
    row: dict = {"run": run.name, "bn": meta.get("bottleneck", "?"),
                 "workload": meta.get("workload"), "load": float(meta.get("load", "nan")),
                 "variant": meta.get("variant")}
    f = run / "qsojourn.txt"
    if f.exists():
        text = f.read_text()
        row.update(hist_stats(parse_hist(text)))
        m = re.search(r"@sum_us: (\d+)", text)
        n = re.search(r"@n: (\d+)", text)
        if m and n and int(n[1]):
            row["soj_mean_exact_us"] = int(m[1]) / int(n[1])
    rpc = run / "rpc.csv"
    if rpc.exists():
        df = pd.read_csv(rpc)
        arr = df["arrival_ms"].to_numpy() / 1e3 if "arrival_ms" in df else None
        v = classify(df["wait_us"].to_numpy(), float(meta.get("duration_s", 20)), arrival_s=arr)
        row["collapsed"], row["sustained"] = v.collapsed, v.sustained
    tr = load_trace(run / "trace.csv")
    if tr is not None and len(tr):
        r = tr[(tr["type"] == 0) & (tr["rtt_us"] > 0)]["rtt_us"]
        row["rtt_p50"], row["rtt_p90"] = float(r.median()), float(r.quantile(0.9))
        row["rtt_over_target"] = float((r > 200).mean())
    return row


def xmit_row(run: Path) -> dict:
    """E14b: transmit-call latency at the veth device and buffers per second."""
    meta = load_meta(run / "meta.txt")
    text = (run / "xmitlat.txt").read_text() if (run / "xmitlat.txt").exists() else ""
    st = hist_stats(parse_hist(text.replace("@xmit_us", "@sojourn_us")))
    n = re.search(r"@n: (\d+)", text)
    f, l = re.search(r"@first: (\d+)", text), re.search(r"@last: (\d+)", text)
    row = {"run": run.name, "variant": meta.get("variant"), "shape": meta.get("shape"),
           "load": meta.get("load"), "workload": meta.get("workload"),
           "xmit_p50": st.get("soj_p50_bucket"), "xmit_p99": st.get("soj_p99_bucket")}
    if n and f and l and int(l[1]) > int(f[1]):
        row["buffers_per_s"] = int(n[1]) / ((int(l[1]) - int(f[1])) / 1e9)
    df = pd.read_csv(run / "rpc.csv")
    v = classify(df["wait_us"].to_numpy(), float(meta.get("duration_s", 20)),
                 arrival_s=df["arrival_ms"].to_numpy() / 1e3)
    row["collapsed"], row["sustained"] = v.collapsed, v.sustained
    row["bytes_per_buffer"] = (float(meta.get("load", 0)) * 10e9 * v.sustained / 8
                               / row["buffers_per_s"]) if row.get("buffers_per_s") else np.nan
    return row


def main(argv: list[str]) -> None:
    root = Path(argv[1] if len(argv) > 1 else ".")
    inc = sorted(d for d in (root / "e3_incast").glob("*") if (d / "qsojourn.txt").exists())
    if inc:
        (root / "tables").mkdir(exist_ok=True)
        df = pd.DataFrame([incast_row(r) for r in inc])
        df.to_csv(root / "tables/e3_qsojourn.csv", index=False)
        with pd.option_context("display.width", 250, "display.max_columns", 30):
            print(df.round(2).to_string(index=False))
        if not (root / "e14_rpcqueue").exists():
            return
    runs = sorted(d for d in (root / "e14_rpcqueue").glob("*") if (d / "meta.txt").exists())
    df = pd.DataFrame([run_row(r) for r in runs])
    (root / "tables").mkdir(exist_ok=True)
    df.to_csv(root / "tables/e14.csv", index=False)
    keys = ["bn", "workload", "load", "variant"]
    num = [c for c in df.columns if c not in keys + ["run"] and df[c].dtype != object]
    s = df.groupby(keys)[num].median().reset_index()
    with pd.option_context("display.width", 250, "display.max_columns", 30):
        print(s.round(3).to_string(index=False))
    xr = sorted(d for d in (root / "e14b_xmit").glob("*")
                if (d / "meta.txt").exists() and (d / "rpc.csv").exists())
    if xr:
        x = pd.DataFrame([xmit_row(r) for r in xr])
        x.to_csv(root / "tables/e14b.csv", index=False)
        print(x.round(2).to_string(index=False))


if __name__ == "__main__":
    main(sys.argv)
