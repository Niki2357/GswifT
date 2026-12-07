"""E8: classify open-loop RPC runs as stable or collapsed.

    python3 -m analysis.collapse results/2026-11-20c

Definition. The generator is open loop: requests arrive by a Poisson process
at the offered rate whether or not earlier ones have finished, and a request
that finds all connections busy waits in the client's pending queue. A run has
*collapsed* when the transport sustains a lower rate than the offered one, so
the pending queue, and with it every request's client-side wait, grows for the
rest of the run instead of returning to zero. Latency then measures how long
the run lasted, not the network, which is why collapsed slowdowns reach 10^5.

Detection, from rpc.csv (one row per measured RPC, in completion order):

* The wait of each RPC (scheduled arrival -> request sent) is grouped into
  20 consecutive slices of the run.
* collapsed: the median wait of the final slice exceeds WAIT_THRESHOLD_US.
  Stable runs never queue for long (final-slice median <= 0.3 ms in all
  2026-11-20c runs) and collapsed ones end with seconds of backlog, so the
  outcome does not depend on the exact threshold between them.
* onset: the start of the first slice whose median wait exceeds the threshold
  and stays above it, as a fraction of the run.
* sustained fraction: for a FIFO queue that grows linearly, the wait of a
  request arriving at time t is (lambda/mu - 1) t + c, so the wait slope s
  against arrival time gives mu / lambda = 1 / (1 + s). Arrival time is taken
  from the arrival_ms column when rpc_load wrote one; older files lack it,
  and then arrival time is the row's position times the measured duration,
  which assumes completion order follows arrival order (true for the FIFO
  pending queue up to the requests in flight).

Writes tables/e8_collapse.csv (per run) and tables/e8_collapse_summary.csv.
"""
from __future__ import annotations

import sys
from dataclasses import dataclass
from pathlib import Path

import numpy as np
import pandas as pd

from analysis.loaders import load_meta

N_SLICES = 20
WAIT_THRESHOLD_US = 10_000.0  # 10 ms


@dataclass(frozen=True)
class Verdict:
    collapsed: bool
    onset: float          # fraction of the run, nan if stable
    final_wait_ms: float  # median wait of the last slice
    sustained: float      # estimated mu / lambda, 1.0 if stable


def slice_medians(wait_us: np.ndarray, n_slices: int = N_SLICES) -> np.ndarray:
    """Median of each of n_slices consecutive, equal-count slices."""
    if len(wait_us) < n_slices:
        return np.full(n_slices, np.nan)
    return np.array([np.median(s) for s in np.array_split(wait_us, n_slices)])


def classify(wait_us: np.ndarray, duration_s: float,
             threshold_us: float = WAIT_THRESHOLD_US,
             arrival_s: np.ndarray | None = None) -> Verdict:
    """Apply the collapse definition to one run.

    wait_us is in completion order; with arrival_s the rows are put in
    arrival order and the slope uses the real arrival times.
    """
    wait = np.asarray(wait_us, dtype=float)
    have_t = arrival_s is not None and len(arrival_s) == len(wait)
    if have_t:
        order = np.argsort(arrival_s, kind="stable")
        wait = wait[order]
    med = slice_medians(wait)
    if np.isnan(med).all():
        return Verdict(False, float("nan"), float("nan"), float("nan"))
    final_ms = float(med[-1] / 1e3)
    if med[-1] <= threshold_us:
        return Verdict(False, float("nan"), final_ms, 1.0)
    above = med > threshold_us
    # first slice from which the wait stays above the threshold
    start = len(above) - int(np.argmin(above[::-1])) if not above.all() else 0
    onset = start / len(med)
    if have_t:
        t = slice_medians(np.asarray(arrival_s, dtype=float)[order])
    else:
        t = (np.arange(len(med)) + 0.5) / len(med) * duration_s
    if len(med) - start >= 2:
        slope = float(np.polyfit(t[start:], med[start:] / 1e6, 1)[0])
    else:
        slope = float("nan")
    sustained = 1.0 / (1.0 + slope) if slope == slope and slope > -1 else float("nan")
    return Verdict(True, onset, final_ms, sustained)


def run_table(root: Path) -> pd.DataFrame:
    rows = []
    for run in sorted((root / "e8_workload").glob("*")):
        f = run / "rpc.csv"
        if not f.exists() or f.stat().st_size == 0:
            continue
        meta = load_meta(run / "meta.txt")
        df = pd.read_csv(f)
        arrival = df["arrival_ms"].to_numpy() / 1e3 if "arrival_ms" in df else None
        v = classify(df["wait_us"].to_numpy(), float(meta.get("duration_s", 20)),
                     arrival_s=arrival)
        rows.append({
            "run": run.name,
            "bn": meta.get("bn_kind", "ifb"),
            "rate": meta.get("bn_rate", "10gbit"),
            "workload": meta.get("workload", "?"),
            "load": float(meta.get("load", "nan")),
            "conns": int(float(meta.get("conns", 128))),
            "variant": meta.get("variant", "?"),
            "rep": int(float(meta.get("rep", 1))),
            "collapsed": v.collapsed,
            "onset": round(v.onset, 2),
            "final_wait_ms": round(v.final_wait_ms, 2),
            "sustained": round(v.sustained, 3),
        })
    return pd.DataFrame(rows)


def summarize(df: pd.DataFrame) -> pd.DataFrame:
    keys = ["bn", "rate", "conns", "workload", "load", "variant"]
    g = df.groupby(keys)
    out = g.agg(runs=("collapsed", "size"), collapsed=("collapsed", "sum"),
                onset_min=("onset", "min"), onset_max=("onset", "max"),
                sustained_med=("sustained", "median")).reset_index()
    out["collapsed"] = out["collapsed"].astype(int)
    return out


def main(argv: list[str]) -> None:
    root = Path(argv[1] if len(argv) > 1 else "results/2026-11-20c")
    df = run_table(root)
    if df.empty:
        sys.exit(f"no e8_workload runs under {root}")
    (root / "tables").mkdir(exist_ok=True)
    df.to_csv(root / "tables/e8_collapse.csv", index=False)
    s = summarize(df)
    s.to_csv(root / "tables/e8_collapse_summary.csv", index=False)
    with pd.option_context("display.width", 200, "display.max_rows", 200):
        print(s.to_string(index=False))


if __name__ == "__main__":
    main(sys.argv)
