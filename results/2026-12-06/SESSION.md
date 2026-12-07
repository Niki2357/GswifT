# Session 2026-12-06 (session 4): final-report follow-ups

Purpose: answer the instructor's final-report feedback.

1. Separate the emulated bottleneck's effect on delay from what is inherent
   to the hosts, and explain why delay grows with rate.
2. The same separation for incast.
3. Define "RPC collapse" and how it is detected.

## Environment

| | |
|---|---|
| Nodes | 2 x c6525-25g, CloudLab Utah: amd232 = node0 (sender), amd210 = node1 (receiver); different machines from session 3 |
| CPU / NIC | AMD EPYC 7302P 16-core; ConnectX-5 25 GbE (mlx5, fw 16.28.4512), MTU 1500, hardware RX timestamps for all packets |
| OS / kernel | Ubuntu 22.04.2, HWE kernel 6.8.0-149 (same build as session 3) |
| Tuning | `setup_node.sh` / `tune.sh` on both; governor performance; coalescing off (rx-usecs 0); quickack route |
| Baseline | 64 B TCP RTT p1 37.1 / p50 38.6 / p99 53.5 / p99.9 69.8 µs (`session/baseline.txt`) |
| Harness | session-3 final harness (one iperf3 process per flow, byte-bounded FIFO, per-run tcp_ecn, 1 MB HTB bucket) |

## Folders

| Folder | Contents |
|---|---|
| `2026-12-06` | E13 (path RTT vs rate, hardware-timestamp split, host knobs, bpftrace softirq), E3 incast with and without the bottleneck (same session), E8 RPC load sweep (no bottleneck, veth, IFB at 80%, 25 Gb/s no-emulator, veth without shaping), E14 queue sojourn, E14b transmit-call latency |
| `2026-12-06b` | incast without bottleneck, with the aggregator's CPU time (`agg.log`) |
| `2026-12-06-buf1000`, `-buf10000` | incast through IFB with 1,000- and 10,000-packet buffers |

## What ran

| Exp | Runs | Purpose |
|---|---|---|
| E13a | 1 flow at 0.5-12 Gb/s and max, 8 flows at 1-16 Gb/s and max; no bottleneck / IFB / veth; 3 repeats | delay at a fixed rate with and without the emulator |
| E13b | subset with dual captures (software + NIC hardware timestamps) on both hosts, 2 repeats | split each RTT sample (analysis/hwts.py) |
| E13c | 3 and 6 Gb/s, knobs: receiver/sender CPU frequency caps, IRQ/app placement, CPU hog, GRO off, GSO 16 KB; 3 repeats (+1 with captures) | test hypotheses for the growth with rate |
| E13d | bpftrace NET_RX softirq time per CPU (SOFTIRQ=1), 2 repeats | exact core load (kernel counters are tick-sampled) |
| E3 | 5 variants x N = 32-256, no bottleneck (default and 5 ms RTO, 3 repeats) and IFB (2 repeats); deeper IFB buffers | incast without the emulator |
| E8 | 3 variants x 2 workloads x 30-90% load; no bottleneck, veth (2 repeats); IFB 80%; 25 Gb/s-relative load without emulator; veth without shaping | where collapse happens |
| E14 / E14b | RPC with per-packet qdisc sojourn and transmit-call latency (bpftrace) | what inflates Swift's RTT in collapse |

## Outcomes (details in reports/final/paper.md, Sections 6.2, 6.4, 6.5)

1. Delay grows with rate with no bottleneck: one flow 64 µs at 1 Gb/s to
   180 µs at 8 Gb/s and 350 µs at 15.4 Gb/s. It follows the per-flow rate:
   8 flows at 8 Gb/s total stay at 57 µs. The emulator adds 13-74 µs
   (IFB/veth) on top, growing with rate.
2. Hardware-timestamp split: the growth is all in the receiver's
   NIC-to-kernel wait (29 µs at 0.5 Gb/s to 175 µs at max); receiver TCP
   4-7 µs, sender ACK path 3-4 µs, transmit paths and wires 20-35 µs.
   The emulators add 25-35 µs after the receiver's packet tap.
3. Mechanism: data arrives in line-rate trains of 64 KB TSO segments whose
   length grows with rate (131 KB at 1 Gb/s to 655 KB at 6 Gb/s, from
   iperf3's ~1 ms releases); the wait grows with position in the train
   (28 / 70 / 90-120 µs for the 1st / 4th / 8th segment): the receive core
   drains one flow at ~16-18 Gb/s (8-9 Gb/s at 1.5 GHz). bpftrace: busiest
   core NET_RX load 13% at 2 Gb/s to 97% at the single-flow maximum,
   700-850 ns per packet. A slower sender breaks up trains and gives the
   lowest RTT; a CPU hog on the IRQ core has no effect; app on another core
   lowers the drain rate to 11-12 Gb/s.
4. Incast without bottleneck: zero retransmissions in 120 runs, all
   variants within 10%, p99 1.6 / 3.3 / 6.5 / 13 ms at N = 32-256 (10x
   faster than the best IFB result); limited by the single-threaded
   receiving application (85-100% of a core). Deeper IFB buffers remove loss;
   Cubic then fastest (35 ms at N = 256), DCTCP/Swift ~92 ms with Swift RTT
   ~4 ms against a ~0.6 ms queue (unexplained).
5. RPC collapse (defined in analysis/collapse.py): none without a
   bottleneck at 30-90% load; with veth, Swift alone collapses from 60-70%
   load and sustains ~half; IFB fails at 80% for every algorithm this
   session (DCTCP sustained 18%). At 25 Gb/s-relative load without emulator
   all algorithms hit the same host ceiling (~10.5 Gb/s short-RPC mix,
   ~16 Gb/s web-search).
6. Collapse mechanism: the qdisc queue is genuinely empty in collapse
   (sojourn p99 6 µs) while 26% of Swift's RTT samples exceed 200 µs; veth
   without shaping never collapses; collapsed Swift sends single packets
   (330k buffers/s of 1.5 KB vs DCTCP's 9 KB aggregates) and uses 5.5
   cores of receive softirq. Shaper triggers, per-packet receive cost
   sustains (metastable).

## Corrections to earlier sessions

- E8 "achieved" rate included RPCs completed during the 30 s drain; collapsed
  Swift sustains about half the offered load, not all of it.
- The 10 ms queue monitor cannot show sub-millisecond queues; E14 measures
  sojourn per packet.
- tc's packet counts are GSO segments, not skbs, so "1,429 B per packet"
  says nothing about aggregation; E14b counts transmit calls instead.
- /proc/stat per-core softirq time is tick-sampled on this kernel
  (CONFIG_IRQ_TIME_ACCOUNTING off, NO_HZ_FULL) and misses short softirqs;
  use bpftrace (`scripts/softirq.bt`).
- Ubuntu 22.04's bpftrace 0.14 cannot attach BEGIN/END probes; scripts use
  first/last event timestamps instead.

## Raw data

Captures (`*.pcap`, about 16 GB), traces, rpc.csv, qmon, snapshots,
incast.csv and bpftrace dumps are local only (gitignored). Tables and
figures are committed.
