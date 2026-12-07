# Session 2026-12-07 (session 4, day 2): optional follow-ups

Purpose: two optional runs left open by session 4 (2026-12-06).

1. Does a larger window floor stop Swift's RPC collapse on veth?
2. Why do DCTCP and Swift need 3x Cubic's time with a deep IFB buffer, when
   Swift's RTT (~4 ms) was far above the queue the 10 ms monitor showed
   (~0.6 ms)?

## Environment

Same nodes and setup as `results/2026-12-06/SESSION.md`: 2 x c6525-25g,
CloudLab Utah, amd232 = node0 (sender), amd210 = node1 (receiver); Ubuntu
22.04.2, kernel 6.8.0-149; `setup_node.sh` / `tune.sh` applied on both on
2026-12-06 and the nodes not rebooted since; session-4 baseline 64 B TCP RTT
p50 38.6 / p99 53.5 µs.

## Folders

| Folder | Contents |
|---|---|
| `2026-12-07` | E3 incast at a 10,000-packet buffer with per-packet IFB sojourn (N = 64, 256); E14 veth RPC with Swift's window floor at 4 (`swift-t200m4`) against the default and DCTCP; E14b transmit latency (default floor only) |
| `2026-12-07-buf100` | the same incast at a 100-packet buffer, N = 256 (DCTCP, Swift all fixes) |
| `2026-12-07-softirq` | the deep-buffer incast with every softirq vector per core (`scripts/softirq_all.bt`), N = 256 |
| `2026-12-07-ifbq1000` | the same with IFB's transmit queue at 1,000 (one repeat); E8 RPC through IFB with that queue |
| `2026-12-07-ifbq1000b` | deep-buffer incast with IFB queue 1,000, N = 64 and 256, three repeats |
| `2026-12-07-ifbq1000-buf100` | 100-packet buffer with IFB queue 1,000, two repeats |

## Outcomes (paper Sections 5.2, 6.4, 6.5, 9)

1. Window floor 4 on veth: Swift sustains 0.88 / 0.71 / 0.61 of the
   offered short-RPC load at 60 / 80 / 90% against 0.59 / 0.46 / 0.41 with
   the default floor (web-search similar), but every run still collapses;
   26-33% of RTT samples stay above target and the qdisc stays empty.
2. Deep-buffer incast: the IFB queue is real (sojourn ~6 ms per packet at
   N = 256; the 10 ms monitor averaged it away). IFB forwarded ~115k
   buffers/s for every algorithm: Cubic's ~7.6 KB GRO aggregates give
   7.4 Gb/s, single 1.4 KB packets from DCTCP / Swift 1.2 Gb/s. CPU is not
   the limit (busiest core at most 6% tasklet, 6% NET_RX).
3. The cap is IFB's transmit queue (`txqueuelen`, default 32). At 1,000:
   DCTCP's median round at N = 256 falls from 109 to 21 ms with an empty
   queue (sojourn p50 3 µs); Cubic reaches line rate (13.5 ms). At a
   100-packet buffer Swift (all fixes) stops losing packets (18% before)
   and Cubic falls to 6% retransmissions (21%).
4. Swift stays at 75 ms at N = 256 with an empty bottleneck queue: RTT
   ~3 ms against 100 µs target, window at its minimum, pacing-limited to
   ~1.8 Gb/s. Not located.
5. RPC through IFB with queue 1,000 (short-RPC mix, 2 repeats): Cubic and
   DCTCP sustain the full load at 60% and 80% (with queue 32 at 80%: 0.82
   and 0.18); Swift collapses (0.35, 0.26), as on veth. The session-4
   "IFB fails at 80% for every algorithm" was the 32-buffer queue.

## Failures and fixes

- `--min-snd-cwnd 8` is out of range (the module allows 1-4); the first
  remedy attempt aborted and was rerun with 4 only.
- Queued scripts started with nohup lost the forwarded ssh agent and could
  not reach node1; a waiter loop then matched its own parent shell's command
  line and never started. Final runs used an ssh ControlMaster from node0
  to node1, removed at the end of the session.
- `scripts/qsojourn.bt` counts NET_RX only and missed IFB's tasklet;
  `scripts/softirq_all.bt` records every vector.
- `bottleneck.sh` now takes `IFB_QLEN`; the queue was restored to 32 after
  each test.

## Raw data

qsojourn.txt, incast.csv, rpc.csv, traces, qmon, snapshots and host
counters are local only (gitignored). Tables are committed.
