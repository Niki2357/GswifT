"""Figure: load delivered vs offered on the veth bottleneck (short-RPC mix).

Run from the repo root: python3 reports/final/latex/fig_collapse.py
"""
from pathlib import Path

import matplotlib.pyplot as plt
import pandas as pd

OUT = Path("reports/final/latex/figs/collapse.pdf")
SERIES = [("cubic", "Cubic", "#d9622b", "-"), ("dctcp", "DCTCP", "#1b9e77", "-"),
          ("swift-t200", "Swift", "#2a6fdb", "-"),
          ("swift-t200m4", "Swift, 4-packet floor", "#2a6fdb", "--")]


def delivered() -> pd.DataFrame:
    s4 = pd.read_csv("results/2026-12-06/tables/e8_collapse_summary.csv")
    s4 = s4[(s4.bn == "veth") & (s4.workload == "rpcmix")][["load", "variant", "sustained_med"]]
    e14 = pd.read_csv("results/2026-12-07/tables/e14.csv")
    m4 = (e14[(e14.workload == "rpcmix") & (e14.variant == "swift-t200m4")]
          .groupby(["load", "variant"])["sustained"].median().reset_index()
          .rename(columns={"sustained": "sustained_med"}))
    df = pd.concat([s4, m4], ignore_index=True)
    return df.assign(delivered=df.load * df.sustained_med * 100, offered=df.load * 100)


def main() -> None:
    df = delivered()
    fig, ax = plt.subplots(figsize=(3.4, 2.3))
    ax.plot([25, 95], [25, 95], color="#999999", lw=0.8, ls=":", label="offered")
    for key, label, color, ls in SERIES:
        d = df[df.variant == key].sort_values("offered")
        ax.plot(d.offered, d.delivered, color=color, ls=ls, lw=1.6, marker="o", ms=3.5,
                label=label)
    ax.set_xlabel("Offered load (% of 10 Gb/s)")
    ax.set_ylabel("Delivered load (%)")
    ax.set_xlim(25, 95)
    ax.set_ylim(0, 130)
    ax.set_yticks([0, 25, 50, 75, 100])
    ax.grid(alpha=0.3, lw=0.5)
    ax.spines[["top", "right"]].set_visible(False)
    ax.legend(fontsize=7, frameon=False, loc="upper left")
    fig.tight_layout()
    fig.savefig(OUT)


if __name__ == "__main__":
    main()
