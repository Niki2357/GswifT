"""Tests for the RPC collapse classifier on synthetic wait series."""

import numpy as np
import pytest

from analysis import collapse


def test_stable_run_with_short_bursts() -> None:
    rng = np.random.default_rng(1)
    wait = np.where(rng.random(10_000) < 0.05, 200.0, 0.0)  # occasional 0.2 ms
    v = collapse.classify(wait, duration_s=20)
    assert not v.collapsed
    assert v.sustained == 1.0
    assert np.isnan(v.onset)


def test_linear_growth_from_start() -> None:
    # lambda / mu = 2: wait grows by 1 s per second of run
    t = np.linspace(0, 20, 20_000)
    v = collapse.classify(t * 1e6, duration_s=20)
    assert v.collapsed
    assert v.onset == 0.0
    assert v.sustained == pytest.approx(0.5, abs=0.02)


def test_onset_halfway() -> None:
    t = np.linspace(0, 20, 20_000)
    wait = np.where(t < 10, 0.0, (t - 10) * 0.25e6)  # mu / lambda = 0.8 after 10 s
    v = collapse.classify(wait, duration_s=20)
    assert v.collapsed
    assert v.onset == pytest.approx(0.55, abs=0.06)
    assert v.sustained == pytest.approx(0.8, abs=0.03)


def test_transient_burst_that_recovers_is_stable() -> None:
    wait = np.zeros(20_000)
    wait[5_000:7_000] = 50_000.0  # 50 ms backlog that drains
    assert not collapse.classify(wait, duration_s=20).collapsed


def test_too_few_rows() -> None:
    v = collapse.classify(np.zeros(5), duration_s=20)
    assert not v.collapsed
    assert np.isnan(v.final_wait_ms)


def test_uses_arrival_times_when_given() -> None:
    # rows shuffled out of arrival order; real arrival times recover the slope
    rng = np.random.default_rng(2)
    t = np.sort(rng.uniform(0, 20, 20_000))
    wait = t * 1e6  # lambda / mu = 2
    perm = rng.permutation(len(t))
    v = collapse.classify(wait[perm], duration_s=20, arrival_s=t[perm])
    assert v.collapsed
    assert v.sustained == pytest.approx(0.5, abs=0.02)
