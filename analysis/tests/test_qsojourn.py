"""Tests for the bpftrace sojourn and softirq-vector parsing."""

import pytest

from analysis import qsojourn

TEXT = "\n".join([
    "@first: 1000000000", "@last: 3000000000", "@n: 4000",
    "@ns[3, 2]: 200000000", "@ns[6, 5]: 1800000000", "@ns[6, 7]: 100000000",
    "", "@sojourn_us: ",
    "[2K, 4K)    1000 |@@@@|", "[4K, 8K)    3000 |@@@@@@@@@@@@|", "",
])


def test_parse_hist_k_buckets() -> None:
    rows = qsojourn.parse_hist(TEXT)
    assert rows == [(2048.0, 4096.0, 1000), (4096.0, 8192.0, 3000)]
    assert qsojourn.hist_stats(rows)["soj_p50_bucket"] == "4096-8192"


def test_parse_softirq_vec() -> None:
    r = qsojourn.parse_softirq_vec(TEXT)
    assert r["tasklet_busiest"] == pytest.approx(0.9)
    assert r["tasklet_cores"] == pytest.approx(0.95)
    assert r["netrx_busiest"] == pytest.approx(0.1)
    assert r["dequeues_per_s"] == pytest.approx(2000)
    assert r["tasklet_ns_per_dequeue"] == pytest.approx(1.9e9 / 4000)
    assert qsojourn.parse_softirq_vec("") == {}
