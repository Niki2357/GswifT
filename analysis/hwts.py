"""E13: split each RTT sample with NIC hardware timestamps on both hosts.

Each host captured the experiment traffic twice (scripts/run_e13_hostdelay.sh
with HWTS=1): once with software timestamps (tx.pcap, rx.pcap: the time the
kernel's packet tap saw the packet) and once with the NIC's receive
timestamps (tx_hw.pcap, rx_hw.pcap). phc2sys keeps each NIC clock on its own
host's system clock (offsets under 1 µs), so within one host the two
timestamps of a received packet can be subtracted. No cross-host clock
comparison is made.

For each new cumulative ACK number A (the matching rule of decomp.py):

  tx_rtt      sender tap: ACK A seen - data ending at A seen (sent)
  rx_hold     receiver: tap time - NIC arrival time of the data that A
              acknowledges (receive ring, interrupt, NAPI and GRO wait;
              for a GRO aggregate, measured from its first packet)
  turnaround  receiver tap: ACK A sent - that data seen
  ack_hold    sender: tap time - NIC arrival time of ACK A
  residual    tx_rtt - rx_hold - turnaround - ack_hold: sender transmit
              path below the tap, both wires, receiver transmit path

Outgoing packets carry no hardware timestamp (the capture records 0).

Usage: python3 -m analysis.hwts RUN_DIR [RUN_DIR ...]
       python3 -m analysis.hwts --root RESULTS_DATE_DIR
         (every e13_hostdelay run with hardware captures; writes
          tables/e13_hwts.csv, tables/e13_hwts_summary.csv and
          figs/e13_rtt_split.png)
"""
from __future__ import annotations

import bisect
import re
import sys
from pathlib import Path

import numpy as np
import pandas as pd

from analysis.decomp import DATA_PORTS, ack_delays, read_pcap

PCTS = (10, 50, 90, 99)
MSS = 1448


def _key(p: tuple) -> tuple:
    _t, _src, sport, dport, seq, ack, plen = p
    return (sport, dport, seq, ack, plen)


def hold_times(sw_path: Path, hw_path: Path, incoming_data: bool) -> pd.DataFrame:
    """sw - hw timestamp of each received packet, keyed for joining.

    incoming_data=True (receiver): rows (port, end, us, bytes) for data
    segments; False (sender): rows (port, ack, us) for ACKs.
    """
    hw: dict[tuple, float] = {}
    for p in read_pcap(hw_path):
        if p[0] > 0:
            hw.setdefault(_key(p), p[0])
    rows = []
    seen = set()
    for p in read_pcap(sw_path):
        t, _src, sport, dport, seq, ack, plen = p
        is_data = dport in DATA_PORTS and plen > 0
        if incoming_data != is_data or (not incoming_data and sport not in DATA_PORTS):
            continue
        h = hw.get(_key(p))
        if h is None:
            continue
        if incoming_data:
            end = (seq + plen) & 0xFFFFFFFF
            k = (sport, end)
            if k in seen:
                continue
            seen.add(k)
            rows.append((sport, end, (t - h) * 1e6, plen))
        else:
            k = (dport, ack)
            if k in seen:
                continue
            seen.add(k)
            rows.append((dport, ack, (t - h) * 1e6))
    cols = ["port", "end", "us", "bytes"] if incoming_data else ["port", "ack", "us"]
    return pd.DataFrame(rows, columns=cols)


def hold_by_ack(hold: pd.DataFrame, acks: pd.DataFrame) -> pd.DataFrame:
    """For each (port, ack), the receiver hold of the segment it covers
    (first segment end >= ack, as in decomp.ack_delays)."""
    rows = []
    for port, g in hold.groupby("port"):
        g = g.sort_values("end")
        ends, us, by = g["end"].tolist(), g["us"].tolist(), g["bytes"].tolist()
        for a in acks.loc[acks["port"] == port, "ack"]:
            i = bisect.bisect_left(ends, a)
            if i < len(ends):
                rows.append((port, a, us[i], by[i]))
    return pd.DataFrame(rows, columns=["port", "ack", "rx_hold", "agg_bytes"])


def split(run: Path) -> pd.DataFrame:
    """Per-ACK table with every component (columns in µs)."""
    tx = ack_delays(run / "tx.pcap").rename(columns={"us": "tx_rtt"})
    rx = ack_delays(run / "rx.pcap").rename(columns={"us": "turnaround"})
    rxh = hold_times(run / "rx.pcap", run / "rx_hw.pcap", incoming_data=True)
    txh = hold_times(run / "tx.pcap", run / "tx_hw.pcap", incoming_data=False)
    txh = txh.rename(columns={"us": "ack_hold"})
    j = tx.merge(rx, on=["port", "ack"])
    j = j.merge(hold_by_ack(rxh, j[["port", "ack"]]), on=["port", "ack"])
    j = j.merge(txh, on=["port", "ack"])
    j["residual"] = j["tx_rtt"] - j["rx_hold"] - j["turnaround"] - j["ack_hold"]
    return j


LINE_BPS = 25e9
TRAIN_SLACK_US = 3.0
MAX_POS = 8


def trains(run: Path) -> dict[str, float]:
    """Back-to-back arrival trains at the receiver, from NIC timestamps.

    Consecutive data aggregates belong to one train when the next starts
    within the previous one's transmission time at line rate (+3 µs). The
    receive wait of the k-th aggregate of a train grows by a fixed step per
    position if the core drains slower than line rate; then one aggregate
    takes (arrival interval + step) to process, which gives the core's
    service rate for this flow.
    """
    hw = sorted((p for p in read_pcap(run / "rx_hw.pcap")
                 if p[0] > 0 and p[3] in DATA_PORTS and p[6] > 0), key=lambda p: p[0])
    if len(hw) < 100:
        return {}
    t = np.array([p[0] for p in hw]) * 1e6
    b = np.array([p[6] for p in hw], dtype=float)
    brk = np.diff(t) > b[:-1] * 8 / LINE_BPS * 1e6 + TRAIN_SLACK_US
    idx = np.r_[0, np.nonzero(brk)[0] + 1, len(t)]
    pos = np.concatenate([np.arange(idx[i + 1] - idx[i]) for i in range(len(idx) - 1)])
    sizes = np.array([b[idx[i]:idx[i + 1]].sum() for i in range(len(idx) - 1)])
    hold = hold_times(run / "rx.pcap", run / "rx_hw.pcap", incoming_data=True)
    where = {(p[2], (p[4] + p[6]) & 0xFFFFFFFF): k for k, p in enumerate(hw)}
    k = np.array([where.get((a, e), -1) for a, e in zip(hold["port"], hold["end"])])
    ok = k >= 0
    hp, hu = pos[k[ok]], hold["us"].to_numpy()[ok]
    row = {"train_kb_p50": float(np.median(sizes)) / 1e3,
           "train_kb_mean": float(sizes.mean()) / 1e3}
    med = []
    for q in range(MAX_POS):
        sel = hu[hp == q]
        v = float(np.median(sel)) if len(sel) >= 20 else np.nan
        row[f"wait_pos{q}"] = v
        med.append(v)
    xs = np.array([q for q, v in enumerate(med) if v == v])
    if len(xs) >= 3:
        step = float(np.polyfit(xs, np.array([med[q] for q in xs]), 1)[0])
        arrival = float(np.median(b)) * 8 / LINE_BPS * 1e6
        row["wait_step_us"] = step
        row["service_gbps"] = float(np.median(b)) * 8 / (arrival + step) / 1e3
    return row


def summarize(run: Path) -> dict[str, float]:
    row: dict[str, float] = {"run": run.name}
    need = ["tx.pcap", "rx.pcap", "tx_hw.pcap", "rx_hw.pcap"]
    if not all((run / f).exists() for f in need):
        return row
    j = split(run)
    row["matched"] = len(j)
    for c in ("tx_rtt", "rx_hold", "turnaround", "ack_hold", "residual"):
        if len(j):
            for p, v in zip(PCTS, np.percentile(j[c], PCTS)):
                row[f"{c}_p{p}"] = round(float(v), 1)
            row[f"{c}_mean"] = round(float(j[c].mean()), 1)
    if len(j):
        row["agg_pkts_p50"] = round(float(np.median(j["agg_bytes"])) / MSS, 1)
    row.update({k: round(v, 1) for k, v in trains(run).items()})
    return row


PARTS = [("rx_hold", "receiver: NIC to kernel", "#2a78d6"),
         ("turnaround", "receiver: kernel and TCP (and emulator)", "#eb6834"),
         ("ack_hold", "sender: NIC to kernel (ACK)", "#1baf7a"),
         ("residual", "transmit paths and wires", "#8c8c8c")]


def config_of(name: str) -> str:
    return re.sub(r"-r\d+$", "", name)


def plot_split(s: pd.DataFrame, out: Path) -> None:
    """Stacked medians per configuration (knob none, one flow)."""
    from analysis import figures  # noqa: F401
    import matplotlib.pyplot as plt

    d = s[s["config"].str.contains(r"-n1-.*-none")].copy()
    if d.empty:
        return
    d["label"] = d["config"].str.replace(r"-none.*$", "", regex=True).str.replace("-n1-", " ")
    bn_order = {"nobn": 0, "ifb": 1, "veth": 2}
    rate = d["label"].str.extract(r" ([\d.]+)G")[0].astype(float).fillna(99)
    d = d.assign(_b=d["label"].str.split().str[0].map(bn_order), _r=rate).sort_values(["_b", "_r"])
    d["label"] = d["label"].str.replace("nobn", "no bn")
    fig, ax = plt.subplots(figsize=(6.0, 3.2))
    bottom = np.zeros(len(d))
    for col, label, color in PARTS:
        v = d[f"{col}_p50"].clip(lower=0).to_numpy()
        ax.bar(d["label"], v, bottom=bottom, color=color, label=label, width=0.7,
               edgecolor="white", linewidth=1)
        bottom += v
    ax.plot(d["label"], d["tx_rtt_p50"], "k_", markersize=14, label="RTT at sender tap")
    ax.set_ylabel("Median (µs)")
    ax.tick_params(axis="x", rotation=45, labelsize=7)
    ax.legend(fontsize=6.5, loc="upper left")
    fig.tight_layout()
    fig.savefig(out)
    plt.close(fig)


def main_root(root: Path) -> int:
    runs = sorted(d for d in (root / "e13_hostdelay").glob("*")
                  if (d / "rx_hw.pcap").exists() and (d / "tx_hw.pcap").exists())
    df = pd.DataFrame([summarize(r) for r in runs])
    if df.empty:
        print("no runs with hardware captures")
        return 1
    df["config"] = df["run"].map(config_of)
    (root / "tables").mkdir(exist_ok=True)
    df.to_csv(root / "tables/e13_hwts.csv", index=False)
    num = [c for c in df.columns if c not in ("run", "config")]
    s = df.groupby("config", sort=False)[num].median().reset_index()
    s.to_csv(root / "tables/e13_hwts_summary.csv", index=False)
    (root / "figs").mkdir(exist_ok=True)
    plot_split(s, root / "figs/e13_rtt_split.png")
    cols = ["config", "matched"] + [f"{c}_p50" for c in
                                    ("tx_rtt", "rx_hold", "turnaround", "ack_hold", "residual")] \
        + ["rx_hold_p90", "agg_pkts_p50", "train_kb_p50", "wait_pos0", "wait_pos3",
           "wait_pos7", "wait_step_us", "service_gbps"]
    with pd.option_context("display.width", 250):
        print(s[[c for c in cols if c in s]].to_string(index=False))
    return 0


def main(argv: list[str]) -> int:
    if argv[:1] == ["--root"]:
        return main_root(Path(argv[1]))
    df = pd.DataFrame([summarize(Path(a)) for a in argv])
    cols = ["run", "matched"] + [f"{c}_p50" for c in
                                 ("tx_rtt", "rx_hold", "turnaround", "ack_hold", "residual")] \
        + ["rx_hold_p90", "agg_pkts_p50"]
    with pd.option_context("display.width", 250):
        print(df[[c for c in cols if c in df]].to_string(index=False))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
