# Results summary: 2026-12-07-ifbq1000b

## E3: incast fan-in sweep

Median (min-max) over n repeats.

| rto_min | fanin | variant | n | qct_us_p50 | qct_us_p99 | retrans_pct | timeouts | drops | frac_ack_pct |
|---|---|---|---|---|---|---|---|---|---|
| default | 64 | cubic | 3 | 3.42e+03 (3.3e+03-3.57e+03) | 4.14e+03 (3.69e+03-4.81e+03) | 0 (0-0) | 0 (0-0) | 0 (0-0) |  |
| default | 64 | dctcp | 3 | 3.65e+03 (3.57e+03-3.86e+03) | 4.19e+03 (4.1e+03-4.76e+03) | 0 (0-0) | 0 (0-0) | 0 (0-0) |  |
| default | 64 | swift-fix | 3 | 2.18e+04 (2.18e+04-2.19e+04) | 2.42e+04 (2.4e+04-2.47e+04) | 0 (0-0) | 0 (0-0) | 0 (0-0) | 91.7 (91.5-91.9) |
| default | 256 | cubic | 3 | 1.35e+04 (1.34e+04-1.36e+04) | 1.49e+04 (1.47e+04-1.74e+04) | 0.00198 (0.00193-0.00307) | 0 (0-0) | 0 (0-0) |  |
| default | 256 | dctcp | 3 | 2.05e+04 (2.02e+04-2.11e+04) | 2.58e+04 (2.26e+04-2.69e+04) | 0.00129 (0.000681-0.00206) | 0 (0-0) | 0 (0-0) |  |
| default | 256 | swift-fix | 3 | 7.46e+04 (7.36e+04-7.48e+04) | 7.78e+04 (7.56e+04-9.3e+04) | 0 (0-0.0744) | 0 (0-0) | 0 (0-0) | 99.5 (99.4-99.5) |

<details><summary>Every run</summary>

| run | rep | variant | rto_min | fanin | qct_us_p50 | qct_us_p99 | fct_us_p99 | retrans_pct | timeouts | drops | queue_us_p99 | frac_ack_pct |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| cubic-n64-r1 | 1 | cubic | default | 64 | 3.57e+03 | 4.81e+03 | 4.51e+03 | 0 | 0 | 0 | 1.09e+03 |  |
| cubic-n64-r2 | 2 | cubic | default | 64 | 3.42e+03 | 3.69e+03 | 3.57e+03 | 0 | 0 | 0 | 658 |  |
| cubic-n64-r3 | 3 | cubic | default | 64 | 3.3e+03 | 4.14e+03 | 3.81e+03 | 0 | 0 | 0 | 915 |  |
| dctcp-n64-r1 | 1 | dctcp | default | 64 | 3.86e+03 | 4.76e+03 | 4.27e+03 | 0 | 0 | 0 | 106 |  |
| dctcp-n64-r2 | 2 | dctcp | default | 64 | 3.65e+03 | 4.1e+03 | 4e+03 | 0 | 0 | 0 | 229 |  |
| dctcp-n64-r3 | 3 | dctcp | default | 64 | 3.57e+03 | 4.19e+03 | 4.06e+03 | 0 | 0 | 0 | 263 |  |
| swift-fix-n64-r1 | 1 | swift-fix | default | 64 | 2.18e+04 | 2.42e+04 | 2.24e+04 | 0 | 0 | 0 | 4.9 | 91.5 |
| swift-fix-n64-r2 | 2 | swift-fix | default | 64 | 2.19e+04 | 2.4e+04 | 2.28e+04 | 0 | 0 | 0 | 7.27 | 91.7 |
| swift-fix-n64-r3 | 3 | swift-fix | default | 64 | 2.18e+04 | 2.47e+04 | 2.27e+04 | 0 | 0 | 0 | 4.84 | 91.9 |
| cubic-n256-r1 | 1 | cubic | default | 256 | 1.36e+04 | 1.47e+04 | 1.39e+04 | 0.00193 | 0 | 0 | 6.83e+03 |  |
| cubic-n256-r2 | 2 | cubic | default | 256 | 1.35e+04 | 1.74e+04 | 1.55e+04 | 0.00198 | 0 | 0 | 6.97e+03 |  |
| cubic-n256-r3 | 3 | cubic | default | 256 | 1.34e+04 | 1.49e+04 | 1.38e+04 | 0.00307 | 0 | 0 | 7.09e+03 |  |
| dctcp-n256-r1 | 1 | dctcp | default | 256 | 2.05e+04 | 2.69e+04 | 2.6e+04 | 0.00129 | 0 | 0 | 517 |  |
| dctcp-n256-r2 | 2 | dctcp | default | 256 | 2.02e+04 | 2.26e+04 | 2.19e+04 | 0.00206 | 0 | 0 | 662 |  |
| dctcp-n256-r3 | 3 | dctcp | default | 256 | 2.11e+04 | 2.58e+04 | 2.41e+04 | 0.000681 | 0 | 0 | 481 |  |
| swift-fix-n256-r1 | 1 | swift-fix | default | 256 | 7.46e+04 | 9.3e+04 | 9.02e+04 | 0.0744 | 0 | 0 | 25 | 99.5 |
| swift-fix-n256-r2 | 2 | swift-fix | default | 256 | 7.36e+04 | 7.56e+04 | 7.42e+04 | 0 | 0 | 0 | 13.6 | 99.5 |
| swift-fix-n256-r3 | 3 | swift-fix | default | 256 | 7.48e+04 | 7.78e+04 | 7.65e+04 | 0 | 0 | 0 | 5.62 | 99.4 |

</details>
