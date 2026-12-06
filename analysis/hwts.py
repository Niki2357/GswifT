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
"""
from __future__ import annotations

import bisect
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
    return row


def main(argv: list[str]) -> int:
    df = pd.DataFrame([summarize(Path(a)) for a in argv])
    cols = ["run", "matched"] + [f"{c}_p50" for c in
                                 ("tx_rtt", "rx_hold", "turnaround", "ack_hold", "residual")] \
        + ["rx_hold_p90", "agg_pkts_p50"]
    with pd.option_context("display.width", 250):
        print(df[[c for c in cols if c in df]].to_string(index=False))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
