"""E3: per-configuration incast summary (round time and retransmissions).

    python3 -m analysis.incast_summary results/2026-12-06 [more roots...]

Round completion time = the slowest flow's completion in each round; reports
the median over repeats of each run's p50 and p99, and retransmitted
segments as a percentage of segments sent (nstat deltas). Writes
tables/e3_incast_summary.csv under each root.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

import numpy as np
import pandas as pd

from analysis.loaders import load_meta, load_nstat


def run_row(run: Path) -> dict | None:
    f = run / "incast.csv"
    if not f.exists() or f.stat().st_size == 0:
        return None
    df = pd.read_csv(f)
    r = df.groupby("round")["fct_us"].max() / 1e3
    ns = load_nstat(run / "nstat.txt")
    meta = load_meta(run / "meta.txt")
    out = ns.get("TcpOutSegs", np.nan)
    return {
        "config": re.sub(r"-r\d+$", "", run.name),
        "variant": meta.get("variant"), "flows": int(meta.get("flows", 0)),
        "bottleneck": meta.get("bottleneck", "ifb"), "bn_limit": meta.get("bn_limit"),
        "rto_min": meta.get("rto_min"),
        "round_p50_ms": r.median(), "round_p99_ms": r.quantile(0.99),
        "retx_pct": 100 * ns.get("TcpRetransSegs", 0) / out if out else np.nan,
        "timeouts": ns.get("TcpExtTCPTimeouts", 0),
    }


def main(argv: list[str]) -> None:
    for root in map(Path, argv[1:]):
        rows = [r for d in sorted((root / "e3_incast").glob("*")) if (r := run_row(d))]
        if not rows:
            continue
        df = pd.DataFrame(rows)
        keys = ["config", "variant", "flows", "bottleneck", "bn_limit", "rto_min"]
        s = df.groupby(keys, dropna=False).agg(
            runs=("round_p99_ms", "size"), round_p50_ms=("round_p50_ms", "median"),
            round_p99_ms=("round_p99_ms", "median"), retx_pct=("retx_pct", "median"),
            timeouts=("timeouts", "median")).reset_index().round(2)
        (root / "tables").mkdir(exist_ok=True)
        s.to_csv(root / "tables/e3_incast_summary.csv", index=False)
        print(root, len(s), "configurations")


if __name__ == "__main__":
    main(sys.argv)
