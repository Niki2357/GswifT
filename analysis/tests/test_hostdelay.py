"""Tests for the E13 host-counter parsing on synthetic snapshots."""

import pytest

from analysis import hostdelay


def snap(t: float, cpu0: list[int], cpu1: list[int], squeeze: int, txb: float) -> str:
    return "\n".join([
        f"== time {t}",
        "== stat",
        "cpu  0 0 0 0 0 0 0 0 0 0",
        "cpu0 " + " ".join(map(str, cpu0)) + " 0 0",
        "cpu1 " + " ".join(map(str, cpu1)) + " 0 0",
        "== softnet",
        f"00000010 00000000 {squeeze:08x} 0 0",
        "00000010 00000000 00000000 0 0",
        "== irq",
        "== ethtool",
        f"     tx_bytes_phy: {txb}",
        "     rx_out_of_buffer: 0",
        "== qdisc",
    ])


def test_interval_core_fractions() -> None:
    # cpu0: 50 busy (20 of them softirq) of 100; cpu1: idle
    a = hostdelay.parse_snap(snap(0.0, [0] * 8, [0] * 8, 0, 0))
    b = hostdelay.parse_snap(snap(1.0, [30, 0, 0, 50, 0, 0, 20, 0], [0, 0, 0, 100, 0, 0, 0, 0],
                                  16, 125e6))
    r = hostdelay.interval(a, b)
    assert r["busiest_core"] == pytest.approx(0.5)
    assert r["softirq_core"] == pytest.approx(0.2)
    assert r["cores_busy"] == pytest.approx(0.5)
    assert r["squeeze_per_s"] == pytest.approx(16)
    assert r["tx_bps"] == pytest.approx(1e9)


def test_full_rate_drops_setup_intervals(tmp_path) -> None:
    rates = [0, 1e8, 1.25e9, 1.25e9, 1.2e9, 1e7]
    total = 0.0
    for i, r in enumerate(rates):
        total += r
        busy = [i, 0, 0, 100 * i, 0, 0, 0, 0]
        for host in ("tx", "rx"):
            (tmp_path / f"host_{host}_{i:02d}.txt").write_text(snap(float(i), busy, busy, 0, total))
    tx = hostdelay.host_series(tmp_path, "tx")
    rx = hostdelay.host_series(tmp_path, "rx")
    ftx, frx = hostdelay.full_rate(tx, rx)
    assert len(ftx) == 3 and len(frx) == 3
    assert ftx["tx_bps"].min() >= 0.8 * 1e10


def test_parse_softirq() -> None:
    text = "\n".join([
        "@pkts[3]: 1000", "@pkts[7]: 10", "@polls[3]: 100", "@polls[7]: 10",
        "@rx_ns[3]: 2000000", "@rx_ns[7]: 50000", "elapsed_ns 4000000",
    ])
    r = hostdelay.parse_softirq(text)
    assert r["netrx_core"] == pytest.approx(0.5)
    assert r["netrx_ns_per_pkt"] == pytest.approx(2000)
    assert r["pkts_per_poll"] == pytest.approx(10)
    assert hostdelay.parse_softirq("") == {}
    alt = text.replace("elapsed_ns 4000000", "@first: 1000000\n@last: 5000000")
    assert hostdelay.parse_softirq(alt)["netrx_core"] == pytest.approx(0.5)
