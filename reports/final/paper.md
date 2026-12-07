# GSwifT: Swift Congestion Control in the Linux Kernel

Ethan Kim, Gregory Park, Niki Hu, Xiaomeng Ye, Raymond Zhao
Georgia Tech, Fall 2026. Code and data: https://github.com/Niki2357/GswifT

> DRAFT (2026-12-07). Structure follows Ousterhout, "A Linux Kernel
> Implementation of the Homa Transport Protocol" (ATC 2021), as requested in
> the report-2 feedback. Numbers come from `results/2026-11-20b` (E7, E9),
> `results/2026-11-20c` (session 3) and `results/2026-12-06*` (session 4:
> E13, E14, incast and RPC without the emulated bottleneck) as stated.

## Abstract

Swift is the delay-based congestion control behind Google's datacenter RPC
stack. It relies on NIC timestamps, an OS-bypass transport and a microsecond
pacer, none of which a stock Linux host has. We implement Swift, with
MSwift's multipath extensions, as a BPF congestion control for unmodified
Linux TCP and measure what survives. The control law is cheap (131 ns per
ACK) and, with a 200 µs target, matches DCTCP's utilization through a
10 Gb/s bottleneck with no loss and a bounded queue. But most of what a
Linux sender measures is host time. With the emulated bottleneck removed,
NIC hardware timestamps place the delay that grows with rate in the
receiver's NIC-to-kernel path: a flow arrives in line-rate trains that its
one receive core drains at about 17 Gb/s. The emulator adds 13-74 µs on
top. Sub-packet windows for incast need three Linux-specific fixes, after
which Swift matches Cubic and DCTCP with a short minimum RTO; without the
emulated bottleneck, two-host incast loses nothing and no algorithm
differs. MSwift's median filter helps only with multi-packet windows; its
reordering tolerance works at any window. Near its delay floor Swift is
bistable, and per-flow targets fix it. Under open-loop RPC load Swift
collapses from 60-70% load on the veth bottleneck: the shaper starts it,
and a loop in which small paced flights defeat receive batching sustains
it. Finally, four common emulation shortcuts each changed our results by
up to an order of magnitude.

## 1 Introduction

Swift [Kumar et al., SIGCOMM 2020] is the delay-based congestion control
Google runs in its datacenters. It keeps end-to-end delay near a target with
AIMD on the congestion window, splits delay into fabric and endpoint parts,
lets the window fall below one packet for large incasts, and scales its target
with path length and flow count. Google reports that it holds tail latency low
at high utilization. The published system, however, runs on Pony Express, an
OS-bypass transport inside the Snap networking stack, with NIC hardware
timestamps and fine-grained pacing. None of these is available to an
application on a stock Linux host.

This paper asks how much of Swift survives when it is implemented as an
ordinary Linux TCP congestion control, with the kernel's software RTT samples
as its only delay signal. The question has the same shape as the one
Ousterhout asked for Homa [ATC 2021]: a protocol evaluated in a specialized
setting, re-implemented inside the general-purpose kernel to see which
benefits hold and what the kernel costs. Our answer differs in where the cost
lands. Homa/Linux kept Homa's benefits and was limited by software overheads.
For Swift, software overheads become part of the control signal itself:
host delay is most of what a Linux sender measures, and the controller
cannot tell it apart from congestion.

We make five contributions.

1. **An implementation.** GSwifT is Swift's Algorithm 1 with flow-based
   target scaling, MSwift's median filter and reordering tolerance
   [Gerstein et al., 2025], and fractional windows enforced by pacing,
   written as a BPF `struct_ops` congestion control that loads into
   unmodified Ubuntu kernels (Section 3).
2. **What Linux forces on a delay-based controller** (Section 4): where the
   RTT sample comes from, how a sub-packet window must be expressed and how
   accurately Linux paces it, why a lost lone packet costs 200 ms and how to
   avoid it from inside the module, how Linux's loss recovery overrides the
   controller under reordering, and how to fit flow scaling into the
   verifier's budget. Each is backed by a measurement.
3. **An evaluation by aspect** (Section 6): delay-signal fidelity, with
   the emulator's contribution separated from the hosts' and the host part
   explained mechanistically,
   steady-state throughput and latency against the target, open-loop RPC
   workloads with a precise definition of collapse and its cause, incast
   with and without the emulated bottleneck, and multipath spraying,
   against Cubic and DCTCP, with repeated runs.
4. **Per-flow target diversity.** Near its delay floor Swift is bistable;
   drawing each flow's target from a small range removes the instability
   (Section 6.3).
5. **Methodology lessons** (Sections 5.4, 5.2): four flaws in common
   emulation setups that each change Swift's results by up to an order of
   magnitude, and a measurement of how much delay a software bottleneck adds
   by itself.

## 2 Background: Swift and MSwift

**Swift's control law.** Swift compares each RTT sample with a target delay.
Below the target it grows the window additively, by `ai / cwnd` per
acknowledged packet (about `ai` packets per RTT). Above the target it cuts
multiplicatively, in proportion to how far the delay overshoots:

    cwnd <- cwnd * max(1 - beta * (delay - target) / delay, 1 - max_mdf)

and it cuts at most once per RTT, so one burst of late ACKs causes one cut,
not many. A retransmission timeout also cuts, and repeated timeouts reset
the window to its minimum.

**Targets.** The target is a base value plus two scaling terms: one per
network hop on the path, so longer paths tolerate more queuing, and one
proportional to `1/sqrt(cwnd)` (flow-based scaling), so that when many flows
share a bottleneck the ones with small windows get a larger target and the
aggregate queue stays bounded while flows stay fair.

**Fabric and endpoint delay.** Swift's RTT is measured with NIC timestamps,
and the receiver reports how long each packet waited in its own host. Swift
runs two windows, one driven by fabric delay and one by endpoint delay, and
sends with the smaller. A busy receiver therefore slows its senders without
being mistaken for network congestion.

**Below one packet.** For incasts of thousands of flows even one packet per
flow per RTT overflows a switch buffer. Swift lets the window fall to a
small fraction of a packet and enforces it by pacing: one packet every
`RTT / cwnd`.

**Deployment context.** Swift runs in Pony Express, a transport in Google's
Snap user-space networking stack, with NIC hardware timestamps and a
software pacer polling at microsecond granularity. Google reports
throughput near line rate with tail RPC latency close to the base RTT.

**MSwift.** When packets of one flow are sprayed over many paths and a
fraction q of them crosses a congested path, every slow sample triggers a
Swift decrease. Gerstein, Silberstein and Keslassy show that Swift's
throughput then falls roughly as `1/sqrt(q)`. MSwift reacts to the median of
the last `H = max(cwnd/2, 1)` samples instead of the latest one, which
ignores the slow minority until q approaches 1/2, and adds reordering
tolerance: decrease only after k consecutive over-target samples.

## 3 GSwifT design

GSwifT is a TCP congestion control written in BPF and attached through
`struct_ops`, the interface Linux has offered for congestion controls written
as BPF programs since kernel 5.6. It needs no kernel changes and loads into a
stock Ubuntu 22.04 kernel (6.8). A user-space loader, `swiftctl`, sets the
parameters, registers the algorithm under the name `swift`, and streams
telemetry; applications select it per socket with `TCP_CONGESTION` like any
built-in algorithm.

**One algorithm, two builds.** The control law lives in one C header of pure
functions over a per-socket state struct (`src/swift_core.h`). It obeys BPF's
rules (no floating point, no unbounded loops, no recursion), so the same file
compiles into the kernel module and into a user-space test binary that checks
it against hand-computed cases on every build (101,433 checks). Windows and
factors are Q16 fixed point.

**Mapping Swift onto Linux's hooks.**

| Swift mechanism | GSwifT |
|---|---|
| Delay sample | `rate_sample.rtt_us`, per ACK, in `cong_control` |
| Target | `base + hops * h + fs(cwnd)`; per-destination hop count from a BPF map; options: plus the flow's minimum RTT (`--target-floor`), plus a per-flow random offset (`--target-jitter`) |
| Flow scaling `fs(cwnd)` | lookup table filled by the loader, read with one bounded array access (Section 4.5) |
| Additive increase | `cwnd += ai * acked / cwnd` (or `ai * acked` below one packet) |
| Multiplicative decrease | as in Section 2, at most once per smoothed RTT |
| Window below one packet | Q16 window in module state; Linux gets `max(m, floor(cwnd))`, `m` = 1 by default (`--min-snd-cwnd`); below `m` the rate is set through `sk_pacing_rate` and TCP's internal pacing |
| Retransmission timeout | `cwnd_event(CA_EVENT_LOSS)`: decrease; reset to the minimum after three in a row |
| Fast recovery | `set_state(TCP_CA_Recovery)`: decrease by `max_mdf`, once per RTT |
| Minimum RTO | optionally set per socket at connection start (`--rto-min`, via `bpf_setsockopt`) |
| MSwift median, reordering tolerance | median of the last `min(cwnd/2, 16)` samples; decrease after k consecutive over-target samples |
| Fabric/endpoint split | not implemented (Section 9) |

**State.** 72 bytes per socket: the Q16 window, the time of the last
decrease, the last target and delay, a sampling counter, the timeout count,
the hop count, the per-flow target offset, the MSwift ring (16 samples of 16
bits) and the flow's RTT floor. Linux reserves 104 bytes.

**Telemetry.** Every Nth ACK, and every decrease, timeout and recovery,
emits a 64-byte record through a BPF ring buffer: time, RTT sample, delay
used, target, window, Linux's integer window, pacing rate, packets in
flight. Global counters are read at exit.

**Defaults.** Base target 100 µs, `ai` = 1, `beta` = 0.8, `max_mdf` = 0.5,
minimum window 0.01 packets, initial window 10, flow scaling off.

## 4 Implementation challenges

As the Homa paper does for its obstacles, we describe what Linux forced, what
we did, and what it costs.

### 4.1 The delay signal is mostly host time

Linux gives a congestion control one RTT sample per ACK
(`rate_sample.rtt_us`), measured from when TCP handed the segment down to
when it processes the ACK. On an idle path the network accounts for about
3 µs of a 47 µs RTT (report 1, PTP measurement). Under load the sample grows
with the sender's own load even when no network queue exists: from 64 µs at
1 Gb/s to 350 µs for an unlimited flow. Section 6.2 locates the growth in
the receiver's path from NIC to kernel and explains it; a TCP congestion
control can neither observe that delay nor separate it from network
queuing. Swift avoids
this with NIC timestamps and the endpoint/fabric split; GSwifT has neither.

### 4.2 Linux's window is an integer, and pacing must make up the rest

Linux's congestion window is an integer of at least one. GSwifT keeps a Q16
window in its own state, gives Linux `max(1, floor(cwnd))`, and enforces the
fraction with `sk_pacing_rate` and TCP's internal pacing, which a BPF
congestion control may set only on kernels 6.0 and later.

How faithfully Linux paces turned out to depend on the kernel build. On our
first two kernels (Ubuntu 6.8.0-138 and mainline 6.8.0) sub-packet pacing
delivered about 1.8x the requested rate, and the module halved its request
to compensate. On Ubuntu 6.8.0-149 the pacer is exact: with the window pinned
at 0.05 to 0.9 packets, 45 runs delivered 0.94 to 1.04 times the rate the
module set (E9). The halving now made every fractional window send at half
its intended rate, so it is off by default and available as `--pace-halve`.
Pacing accuracy has to be measured on each kernel.

### 4.3 A lost lone packet costs the minimum RTO

With one packet in flight, Linux's tail-loss probe waits `2 * srtt +
rto_min` (200 ms) before probing, to allow for a delayed ACK. A fractional
window always has one packet in flight, so every drop costs about 200 ms
(E6 packet capture, report 2). GSwifT now offers two fixes from inside the
module: it can lower the socket's minimum RTO at connection start
(`bpf_setsockopt(TCP_BPF_RTO_MIN)`, which also shortens the probe), and it
can keep two packets in flight below two packets per RTT, sent as one
two-segment burst per pacing gap, so that a single loss is repaired by SACK
(`--min-snd-cwnd 2`). Section 6.5 shows that incast needs both.

### 4.4 Linux's loss recovery acts before the controller

Linux treats reordering as loss: sprayed packets trigger fast recovery,
which cuts the window regardless of the delay signal. MSwift's filter only
matters once recovery tolerates reordering (RACK off, `tcp_reordering` 64),
which is a host-wide setting rather than something the module controls.

### 4.5 The verifier and the per-socket budget

Flow-based scaling needs `1/sqrt(cwnd)` on every ACK. Our branch-free,
fully unrolled integer square root exceeded the verifier's one-million
instruction budget, so earlier versions compiled flow scaling out. GSwifT
now has the loader compute the scaling term once for 592 window buckets
(steps of 1/256 packet below one packet, 1/32 up to 8, 1/2 up to 64, each at
its bucket's midpoint) and store the table in the configuration map; the BPF
program does one bounded array read. The table stays within 4 µs of the
exact formula (unit test). Per-socket state must fit in 104 bytes, which caps
MSwift's median window at 16 samples of 16 bits.

## 5 Methodology

### 5.1 Testbeds

Three sessions on CloudLab Utah, two nodes each, connected through the
cluster switch at 25 Gb/s:

| Session | Nodes | CPU / NIC | Kernel | 64 B RTT p50 / p99 |
|---|---|---|---|---|
| 1 (Nov 9) | 2 x c6525-25g | AMD EPYC 7302P / ConnectX-5 | Ubuntu 6.8.0-138 | 42.2 / 55.3 µs |
| 2 (Nov 10) | 2 x xl170 | Intel E5-2640 v4 / ConnectX-4 Lx | mainline 6.8.0 | 38.5 / 53.9 µs |
| 3 (Nov 20) | 2 x c6525-25g | AMD EPYC 7302P / ConnectX-5 | Ubuntu 6.8.0-149 | 38.3 / 51.3 µs |
| 4 (Dec 6) | 2 x c6525-25g (other nodes) | AMD EPYC 7302P / ConnectX-5 | Ubuntu 6.8.0-149 | 38.6 / 53.5 µs |

All results come from sessions 3 and 4, which used the corrected harness of
Section 5.4; session 4 answers the questions raised by the session-3
results (separating emulator from host, incast and RPC without the
emulator). Session 4 reproduced session 3's IFB incast results within
10-20% on different nodes. MTU 1500, interrupt coalescing off, quick ACKs on
the experiment route, `tcp_slow_start_after_idle` 0, CPU governor
`performance` on the sender.

### 5.2 Emulated bottleneck

With two nodes there is no shared switch bottleneck, so we build one on the
receiver. All traffic arriving at the receiver is redirected through an IFB
device, rate-limited to 10 Gb/s by HTB with a 1 MB token bucket, and queued
in a single FIFO: `fq_codel` with one flow queue, CoDel disabled,
`drop_batch 1`, bounded at the byte equivalent of 300 packets (100 for
incast). Packets queued longer than 50 µs are CE-marked; only DCTCP
negotiates ECN. A monitor samples the FIFO backlog every 10 ms; where
sub-millisecond queues matter, bpftrace times each packet's stay instead.
IFB's own transmit queue was left at its default of 32 buffers, which, as
Section 6.5 shows, caps IFB at about 115,000 buffers per second. For E11 and
some RPC runs we also use a second design: the receiver's applications run
in a network namespace behind a veth pair, and the same HTB and FIFO shape
the veth egress, which avoids IFB's single-threaded receive path.

**What the emulator cannot do.** Two-ended captures show that the IFB and
HTB path itself adds delay that the FIFO backlog does not show: about 80 µs
when Swift holds the queue near empty at a 100 µs target, about 35 µs at
300 µs, against 4-6 µs of receiver turnaround without the bottleneck. With a
smaller token bucket (256-512 KB) HTB throttled often enough that this
hidden delay collapsed Swift under an RPC load it handled easily without
HTB. Targets below about 150 µs therefore measure the emulator rather than
Swift; Section 6.3 tests them without a bottleneck and with the veth design,
and Section 6.2 measures the emulators' added delay at each rate (13-74 µs
at 1-8 Gb/s, Table 6.2a). Throughput-wise, IFB also saturates under the
80% RPC load (Section 6.4), so IFB results at that load are not used.
HTB occasionally passed 2-6% above its configured rate (two of about 40
baseline runs).

### 5.3 Workloads and metrics

- **Bulk:** 8 flows, one iperf3 process per flow, 15 s, with a 64-byte
  request/response probe whose responses cross the bottleneck (RPC latency).
- **Incast:** N connections each return 64 KB at the same moment, 100 rounds;
  round completion time is the slowest flow's.
- **RPC workloads:** an open-loop generator with Poisson arrivals over 128
  persistent connections (one outstanding RPC per connection); response
  sizes from the DCTCP web-search distribution truncated at 1 MB (mean
  386 KB, as Homa's W5) or a synthetic short-RPC mix (half under 1 KB, mean
  37 KB); load is the response bytes as a fraction of the bottleneck.
  Slowdown is latency divided by the unloaded 64 B RTT plus transmission
  time at 10 Gb/s. Latency runs from the RPC's scheduled arrival, so it
  includes time spent waiting for a free connection.
- **RPC collapse** (defined here, applied in Section 6.4). The generator is
  open loop: RPCs arrive at the offered rate whether or not earlier ones have
  finished, and an RPC that finds all 128 connections busy waits in the
  client's queue. A run has *collapsed* when the transport sustains less
  than the offered rate, so that queue, and every later RPC's wait, grows
  until the run ends instead of draining. We detect it from each RPC's
  client-side wait: the run is split into 20 consecutive slices, and it has
  collapsed if the median wait in the last slice exceeds 10 ms
  (`analysis/collapse.py`). The two regimes are far apart, so the threshold
  does not matter: in every stable run the last slice's median wait was at
  most 0.3 ms, and in every collapsed run it was seconds and still growing.
  For a queue that grows linearly, the slope of the wait against arrival
  time, s, gives the sustained fraction of the offered load as 1 / (1 + s);
  the onset is the first slice from which the wait stays above the
  threshold. In collapse, latency measures the length of the run rather
  than the network, which is why collapsed slowdowns reach 10^5, so we
  report the regime and the sustained fraction instead of slowdown.
- **Spraying:** a tc-BPF classifier at the receiver's bottleneck sends each
  data packet, independently with probability q, through a netem path that
  adds 300 or 1000 µs; GRO is off so each wire packet is a separate choice
  (1 Gb/s bottleneck).
- **Telemetry:** per-ACK module records, nstat counters, qdisc counters,
  and for E7 header captures on both hosts.

### 5.4 Four harness pitfalls

Our first two sessions and the start of the third used a harness with four
flaws. We found them while explaining Swift's collapse at low targets; the
evidence is in `results/2026-11-20`.

1. **A single-threaded traffic generator couples flows.** iperf3 3.9 drives
   all `-P` streams from one thread with blocking writes. When one Swift flow
   drops to a window of 0.01 packets (one packet every ~30 ms), its full send
   buffer blocks the writes of every other stream. At a 100 µs target no flow
   was sending in 77% of 1 ms intervals. With one process per flow, Swift's
   utilization at 100 µs doubled (7-12% to 18-23%, three interleaved
   repeats); Cubic and DCTCP were unaffected.
2. **An skb-counted buffer is not a packet-counted buffer.** The FIFO runs
   after GRO, and its 300-packet limit counted GRO aggregates of 5-55 KB, so
   the buffer held up to about 16 MB. Turning GRO off fixes the accounting
   but caps the IFB path at 2.9 Gb/s, so we keep GRO on and bound the FIFO
   in bytes (`memory_limit`, 2,180 bytes of skb memory per 1,514-byte
   packet, measured): Cubic now fills it to 319 µs with 0.8% retransmissions.
3. **A global ECN setting changes the loss-based baseline.** We enabled
   `tcp_ecn=1` for DCTCP. Applications choose the congestion control after
   `connect()`, so DCTCP's own ECN request never reaches the SYN and only the
   global setting enabled ECN, for every algorithm: our "Cubic" halved its
   window on the 50 µs marks meant for DCTCP and filled 80% of the link.
   The sender's `tcp_ecn` is now set per run, 1 only for DCTCP; Cubic fills
   96%.
4. **iperf3's receiver-side rate can be wrong.** In 6 of 45 pacing runs the
   receiver-side duration was inflated (18 s for an 8 s test) while the byte
   count was right, under-reporting goodput 2.2x. We compute goodput from
   received bytes over the sender's duration.

These flaws affect the Cubic and Swift numbers in our progress reports.

### 5.5 Repetition and statistics

Each sweep repeats its configurations 2-5 times with the repeat loop
outermost, so repeats of one configuration are spread over the session and
interleaved with the alternatives. We report medians with the min-max range
in parentheses.

## 6 Evaluation

### 6.1 Basic latency and throughput

| | Value |
|---|---|
| Unloaded 64 B TCP RTT (p1 / p50 / p99) | 37.0 / 38.3 / 51.3 µs |
| Swift, 8 flows, no bottleneck (sender NIC 25 Gb/s), any target 50-300 µs | 22.5-23.6 Gb/s |
| 8 flows through the 10 Gb/s bottleneck: Cubic / DCTCP / Swift (200 µs) | 95.7% / 96.9% / 95.5% |
| Bottleneck queue p99: Cubic / DCTCP / Swift (200 µs) | 391 / 160 / 174 µs |
| 64 B RPC p99 under that load: Cubic / DCTCP / Swift (200 µs) | 519 / 453 / 455 µs |
| Retransmitted segments: Cubic / DCTCP / Swift | 0.79% / 0.01% / 0% |

### 6.2 Delay-signal fidelity: host or emulator?

Section 4.1 showed that most of a Linux RTT sample is host time that grows
with load. This section separates what the emulated bottleneck adds from
what is inherent to the hosts, and tests why the host part grows with rate
(E13, session 4).

**Method.** Bulk flows run at a fixed offered rate (iperf3 `-b`) with Swift's
target out of reach, so the window never limits the flow and the module's
RTT samples measure the path. We compare no bottleneck (the 25 Gb/s NIC is
the only limit), the IFB bottleneck and the veth bottleneck, both at
10 Gb/s, so below 10 Gb/s the bottleneck FIFO never queues. Three
interleaved repeats per point.

**Table 6.2a: median module RTT (µs) at a fixed offered rate.**

| Offered rate | 0.5 | 1 | 2 | 3 | 4 | 6 | 8 | 12 Gb/s |
|---|---|---|---|---|---|---|---|---|
| No bottleneck, 1 flow | 68 | 64 | 87 | 97 | 116 | 170 | 180 | 247 |
| No bottleneck, 8 flows | | 61 | 61 | | 59 | 59 | 57 | 80 |
| IFB, 1 flow | 81 | 77 | 115 | 129 | 149 | 201 | 239 | |
| IFB, 8 flows | | 78 | 74 | | 78 | 82 | 98 | |
| veth, 1 flow | 86 | 86 | 135 | 144 | 158 | 196 | 254 | |

**The delay grows with rate without any bottleneck** (64 µs at 1 Gb/s to
180 µs at 8 Gb/s and 350 µs at one flow's maximum of 15.4 Gb/s), **it follows
the rate of each flow, not the total** (eight flows carrying 8 Gb/s see
57 µs), and **the emulators add a smaller, rate-dependent delay on top**
(IFB 13-59 µs, veth 22-74 µs from 1 to 8 Gb/s) that the FIFO backlog does
not show (Figure `figs/e13_rtt_vs_rate.png`).

**Where in the hosts?** The ConnectX-5 NICs timestamp every received packet.
Each host captures the traffic twice, at the kernel's packet tap and with
the NIC's receive timestamps, with the NIC clock kept on the system clock by
`phc2sys` (offset under 1 µs). The difference of the two timestamps of one
packet, on one host, is its wait between wire and kernel. Each ACK's RTT
then splits into the receiver's NIC-to-kernel wait (receive ring,
interrupt, NAPI, GRO), the receiver's kernel and TCP time, the sender's
NIC-to-kernel wait for the ACK, and a remainder made of both transmit paths
and wires (`analysis/hwts.py`, `figs/e13_rtt_split.png`).

**Table 6.2b: where one flow's RTT goes (medians of two repeats, µs).**

| Setup, rate | RTT | Receiver NIC to kernel | Receiver kernel and TCP | Sender NIC to kernel | Transmit paths and wires |
|---|---|---|---|---|---|
| No bottleneck, 0.5 Gb/s | 65 | 29 | 7 | 4 | 18 |
| No bottleneck, 3 Gb/s | 100 | 62 | 5 | 4 | 21 |
| No bottleneck, 8 Gb/s | 184 | 138 | 4 | 4 | 37 |
| No bottleneck, 15 Gb/s (max) | 216 | 175 | 13 | 3 | 21 |
| No bottleneck, 8 flows, 8 Gb/s total | 79 | 26 | 7 | 4 | 30 |
| IFB, 6 Gb/s | 213 | 135 | 39 | 4 | 31 |
| veth, 6 Gb/s (no bottleneck: 128) | 220 | 137 | 33 | 4 | 39 |

The growth with rate is almost entirely in **the time a data packet waits in
the receiver between the NIC and the protocol stack**: 29 µs at 0.5 Gb/s,
175 µs at 15 Gb/s, and 26 µs for eight flows at 8 Gb/s. The other parts are
roughly constant. The emulators run after the packet tap, adding 25-35 µs
to the receiver's kernel time, and their work on the same core also raises
the receive wait (135 against 91 µs at 6 Gb/s).

**Why does the receive wait grow with a flow's rate?** A flow does not
arrive as an even stream. The sender emits *trains* of back-to-back 64 KB
TSO segments at line rate, and in these runs train length is proportional
to rate because iperf3 releases about 1 ms of data at a time: 131 KB at
1 Gb/s, 262 KB at 3 Gb/s, 655 KB at 6 Gb/s. Within a train each segment
waits longer than the one before (Table 6.2c). A 64 KB segment arrives in
21 µs at 25 Gb/s but takes the receiving core longer to process, so the
backlog grows by a fixed step per segment; arrival time plus step gives the
core's drain rate for the flow, about 17 Gb/s, consistent with the
15.4 Gb/s one unlimited flow reaches.

**Table 6.2c: receive wait by position in a train (one flow, no bottleneck
unless stated).**

| Setting | Wait, 1st / 4th / 8th segment (µs) | Step per segment | Drain rate |
|---|---|---|---|
| 3 Gb/s, defaults | 29 / 71 / 90 | 8.7 µs | 17.6 Gb/s |
| 6 Gb/s, defaults | 28 / 68 / 96 | 8.4 | 17.8 |
| 3 Gb/s, receiver at 1.5 GHz | 61 / 223 / 339 | 41 | 8.4 |
| 6 Gb/s, application on another core | 31 / 113 / 210 | 26 | 11.2 |
| 3 / 6 Gb/s, sender at 1.5 GHz | 41 / 38 (no trains) | | |
| 8 flows, 8 Gb/s total | 29 / 20 / 21 | none | |
| IFB / veth, 6 Gb/s | 33 / 83 / 136, 30 / 82 / 146 | 15 / 16 | 14.8 / 14.0 |

We tested four explanations by changing one factor at a time (module RTT,
three repeats).

| Change (one flow, no bottleneck) | RTT, 3 Gb/s | RTT, 6 Gb/s |
|---|---|---|
| Defaults | 102 µs | 162 µs |
| Receiver cores at 2.4 / 1.5 GHz (from 3.0) | 137 / 240 | 225 / 240 (rate falls to 5.2 Gb/s) |
| Sender cores at 1.5 GHz | 86 | 91 |
| Receiver GRO off | 281 | 690 |
| Application on the interrupt core / another core | 91 / 130 | 147 / 238 |
| ... another core, plus a CPU hog on the interrupt core | 131 | 241 |
| Sender TSO segments limited to 16 KB | 109 | 185 |

- *H1, the receiving core's speed sets the wait: supported.* Halving its
  clock halves the drain rate and triples the RTT; GRO off, which multiplies
  per-packet work, raises it 3-4x. Timing every receive softirq with
  bpftrace (the kernel's per-core counters are tick-sampled on this kernel)
  puts the busiest core's receive load at 13% at 2 Gb/s, 41% at 6, 71% at
  10 and 97% at one flow's maximum, at a constant 700-850 ns per packet
  (1.4-1.6 µs at 1.5 GHz). Eight flows at 8 Gb/s load their busiest core to
  16-19%.
- *H2, bursts that arrive faster than one core drains them: supported.*
  Removing the trains removes the growth: a slower sender cannot issue
  back-to-back segments and gives the lowest RTT of any setting, and eight
  flows give one-segment trains per core. Smaller TSO segments do not help,
  since they still leave the NIC back to back.
- *H3, competition from user space: rejected.* A CPU hog on the interrupt
  core changes nothing; receive processing runs as a softirq and preempts it.
- *H4, work moved between cores: supported.* Running the application on
  another core lowers the drain rate to 11-12 Gb/s; the emulators' extra
  receive work lowers it to 14-16 Gb/s.

**Explanation.** RSS sends all of a flow's packets to one core, which drains
the flow at about 17 Gb/s on these hosts. Data arrives in 25 Gb/s trains, so
a backlog builds in the receive ring during each train and the wait grows
with burst length. In these runs burst length is proportional to rate; for
a window-limited flow it grows with the window, which is why delay tracked
data in flight in Section 7. Spreading the same total over eight flows
spreads the bursts over eight cores. This is the endpoint delay that Swift's
NIC timestamps and endpoint/fabric split exclude: on Linux it is in every
sample, it grows with the sender's own bursts, and the controller reads it
as congestion. Pacing below the receiver's drain rate or spreading a flow
over several cores would address it. Host settings that act on the sender's
queues do not (E10, session 3: byte queue limits, TCP small queues and busy
polling left one 3 Gb/s flow at 85-90 µs).

### 6.3 Steady state against the target

Eight bulk flows share the 10 Gb/s bottleneck; Swift's base target is swept
from 50 to 300 µs, interleaved with Cubic and DCTCP, five repeats.

| | Utilization | Queue p99 | RPC p99 |
|---|---|---|---|
| Cubic | 95.7% (95.7-95.7) | 391 µs | 519 µs |
| DCTCP | 96.9% (95.6-102) | 160 | 453 |
| Swift, 50-100 µs target | 16.5-17.5% | 1 | 128-181 |
| Swift, 150 µs | 91.8% (29.6-93.5) | 148 | 343 |
| Swift, 200 µs | 95.5% (95.3-95.6) | 174 | 455 |
| Swift, 300 µs | 95.6% (95.6-95.6) | 277 | 421 |
| Swift, flow min-RTT + 100 µs | 94.4% (92.8-95.3) | 142 | 513 |

**At 200 µs and above, Swift matches DCTCP's utilization** with a bounded
queue and no loss, and keeps the queue far below Cubic's full buffer.

**Below 150 µs the limit is the emulator, not Swift** (E11, three repeats):

| Target | No bottleneck | IFB bottleneck | veth bottleneck |
|---|---|---|---|
| 50 µs | 22.5 Gb/s | 1.7 | 3.2 |
| 75 µs | 23.5 | 1.7 | 4.7 |
| 100 µs | 23.5 | 1.8 | 7.7 |
| 150 µs | 23.5 | 9.3 | 9.6 |
| 200-300 µs | 23.5 | 9.6 | 9.6 |

When the sender's own NIC is the bottleneck, eight Swift flows run at line
rate at every target down to 50 µs. Both software bottlenecks impose a floor,
the veth design a lower one; Section 5.2 measures the delay they add. A
delay-controlled sender on Linux can hold RTT near 50 µs at line rate, but a
timer-driven software shaper cannot emulate a switch at that scale.

**Near the floor, Swift is bistable, and per-flow target diversity removes
it.** At 150 µs one repeat in five collapsed to about 30% in each of three
independent blocks. With a per-flow random offset (each flow's target is
base + U[0, J), drawn at connection start) and the same mean target, every
repeat held 91-96% (base 130 with J = 40; base 110 with J = 80). At a mean of
100 µs the offset raised utilization from 17-28% to a median of 80%
(38-93%). The floor-relative target behaves the same way, since flows'
minimum RTTs differ (per-flow targets 132-158 µs at +100 µs). A control
rules out the simpler explanation that the flows with the highest targets
carry the load: with every flow at 120 µs, the highest target any flow drew
with base 80 and J = 40, utilization was 19-28%, against 66-91% with the
jittered targets (five interleaved repeats each). We attribute the effect to
de-synchronization: flows with identical targets cross the target together
and cut together.

### 6.4 RPC workloads

Short RPCs (under 10 KB) are where Swift is meant to help. We report
slowdown where runs are stable, then where collapse (Section 5.3) happens,
then its cause.

**Stable runs.** 99th-percentile slowdown of short RPCs at 50% load
(session 3, two or three repeats; `figs/e8_slowdown_*` plot slowdown against
message size, as Homa's Figure 3 does):

| Bottleneck | Workload | Cubic | DCTCP | Swift, 200 µs |
|---|---|---|---|---|
| IFB | web-search | 15.7 | 15.2 | 13.1 |
| IFB | short-RPC mix | 16.2 | 15.7 | collapsed in 2 of 3 repeats |
| veth | web-search | 16.9 | 14.5 | 14.2 |
| veth | short-RPC mix | 17.9 | 18.3 | 16.1 |

When it does not collapse, Swift matches or slightly beats Cubic and DCTCP.
At a 100 µs target it collapsed in every run, as Section 6.3 predicts.

**Where collapse happens.** The table below classifies every session-4 run
(collapsed out of total; sustained fraction of the offered load in
parentheses). Load is relative to 10 Gb/s everywhere, so the no-bottleneck
runs offer the same traffic to a 25 Gb/s link.

| Setup | Algorithm | 30% | 50% | 60% | 70% | 80% | 90% |
|---|---|---|---|---|---|---|---|
| No bottleneck | Swift | 0/4 | 0/4 | 0/4 | 0/4 | 0/4 | 0/4 |
| No bottleneck | DCTCP, Cubic | 0/8 | 0/8 | 0/8 | 0/8 | 0/8 | 0/8 |
| veth | Swift | 0/4 | 0/4 | 1/4 (0.83) | 4/4 (0.57-0.59) | 4/4 (0.49-0.52) | 4/4 (0.43-0.46) |
| veth | DCTCP | 0/4 | 0/4 | 0/4 | 0/4 | 0/4 | 2/4 (0.95) |
| veth | Cubic | 0/4 | 0/4 | 0/4 | 0/4 | 0/4 | 0/4 |
| IFB | Swift / DCTCP / Cubic | | | | | 4/4 (0.24) / 4/4 (0.18) / 2/4 (0.8) | |

- **Without a bottleneck nothing collapses**; Swift's RTT p90 stays at
  130-180 µs, below its target, because 128 connections spread the load
  over many flows and cores (Section 6.2).
- **With veth, Swift alone collapses, from 60-70% load,** and sustains
  about half the offered load. DCTCP falls just short only at 90% on the
  short-RPC mix.
- **IFB fails at 80% for every algorithm** (DCTCP sustains 18%), but
  that is IFB's 32-buffer transmit queue (Section 6.5): with it at 1,000,
  Cubic and DCTCP sustain the full load at 60% and 80% and only Swift
  collapses (0.35 and 0.26), as on veth.
- **The hosts have a ceiling of their own.** Offering 15-22 Gb/s with no
  bottleneck collapses every algorithm alike, at about 10.5 Gb/s of the
  short-RPC mix and 16 Gb/s of web-search. Collapse by our definition can
  thus come from the host or the transport; only the comparison across
  algorithms tells them apart.

**What inflates Swift's RTT in the veth collapse?** Session 3 called the
queue "nearly empty" based on a monitor that samples every 10 ms and cannot
see sub-millisecond bursts. E14 times every packet's stay in the bottleneck
qdisc with bpftrace (80% load, two repeats).

| veth, 80% load | Collapsed | Sojourn p50 / p99 | Swift RTT p50 / p90 | Swift samples over target |
|---|---|---|---|---|
| Swift, short-RPC mix | yes (0.46) | 3 / 6 µs | 83 / 506 µs | 26% |
| Swift, web-search | yes (0.48) | 3 / 6 µs | 86 / 520 µs | 27% |
| DCTCP, short-RPC mix | no | 3 / 192 µs | | |
| DCTCP, web-search | no | 3 / 384 µs | | |
| Swift, no bottleneck, short-RPC mix | no | | 44 / 130 µs | 1.5% |

In collapse the queue really is empty, yet a quarter of Swift's samples
exceed its target, so it keeps cutting while the load backs up at the
client. DCTCP holds a real queue of up to 0.4 ms and stays stable. Three
further measurements locate the cause:

- *Without the shaper, nothing collapses*: through the same veth path with
  no rate limit, Swift is stable in 32 of 32 runs from 50% to 90% load.
- *It is not lock contention*: transmit calls into the shaped veth
  (bpftrace on `__dev_queue_xmit`) take at most 8-16 µs at p99.
- *Collapsed Swift sends single packets*: it hands the veth device 330,000
  buffers per second at 3.9 Gb/s, 1.5 KB each, against DCTCP's 110,000 GRO
  aggregates of about 9 KB at 8 Gb/s and 12 KB for Swift without the
  shaper (`tables/e14b.csv`). Collapsed Swift keeps 5.4-5.6 receiver cores
  busy in receive softirq, DCTCP 2-3.

**Mechanism.** Healthy Swift has windows of many packets, whose bursts GRO
merges. The shaper adds delay and burstiness of its own (Table 6.2a), and
with 128 connections at 60-90% load some samples cross the target. Swift
cuts, windows fall toward one packet, and pacing spreads each flow's
packets so they arrive one at a time and GRO cannot merge them. Per-packet
receive work rises, which by the mechanism of Section 6.2 raises the
receive-path delay, which keeps the samples above target and the windows
small. The state is metastable, which is why one 60% run entered it while
its repeats did not, and DCTCP, which ignores delay, is immune. So the
onset is an artifact of the emulated shaper, but the loop that sustains it
is inherent: Swift reads endpoint delay as congestion on a host where
small, paced flights cost more to receive than large ones. Swift's
endpoint/fabric split exists to break exactly this loop.

**Does a larger window floor break the loop?** If single paced packets
sustain the collapse, keeping at least four packets in flight should let
GRO merge them again. E14 repeated the veth runs with Swift's window floor
raised from its default to four packets (`--min-snd-cwnd 4`, the largest the
module allows; two repeats, median fraction of the offered load sustained):

| veth | 60% load | 80% | 90% |
|---|---|---|---|
| Swift, short-RPC mix, default floor / floor 4 | 0.59 / 0.88 | 0.46 / 0.71 | 0.41 / 0.61 |
| Swift, web-search, default floor / floor 4 | 0.64 / 0.93 | 0.47 / 0.72 | 0.43 / 0.67 |
| DCTCP, short-RPC mix / web-search | 1.0 / 1.0 | 1.0 / 1.0 | 0.94 / 1.0 |

The floor recovers about half of the lost throughput at every load, but
every run still collapses: 26-33% of Swift's RTT samples remain above
target with the floor, as without it, and the qdisc queue stays empty
(sojourn p99 6 µs). A floor limits how far the windows fall; it does not
stop Swift from reading host delay as congestion.

**Correction to session 3.** Its generator counted RPCs completed during the
30 s drain after each run, so it reported the offered rate even in
collapse; collapsed Swift in fact sustains about half.

### 6.5 Incast

N connections on one sender each return 64 KB to the receiver at the same
moment, into a 100-packet buffer; 100 rounds per run, three repeats.
The table gives the 99th-percentile round completion time (session 3;
session 4 reproduced the IFB rows within 10-20% on other nodes).

| Configuration | N = 32 | 64 | 128 | 256 |
|---|---|---|---|---|
| Cubic | 209 ms | 215 | 633 | 3115 |
| DCTCP | 206 | 218 | 631 | 3115 |
| Swift, fractional window | 209 | 213 | 370 | 887 |
| Swift, one-packet floor | 10 | 23 | 222 | 617 |
| Swift, all fixes (two in flight, `rto_min` 5 ms, min-RTT pacing) | 13 | 25 | 53 | 124 |
| Cubic, `rto_min` 5 ms | 8 | 21 | 51 | 121 |
| DCTCP, `rto_min` 5 ms | 8 | 21 | 46 | 102 |
| Swift, one-packet floor, `rto_min` 5 ms | 10 | 23 | 47 | 102 |
| **No bottleneck, every algorithm** (session 4) | 1.6-1.9 | 3.2-3.5 | 6.1-7.0 | 12.9-13.5 |

**Loss recovery, not the control law, decides completion time.** With
Linux's 200 ms minimum RTO, every configuration that loses a packet in most
rounds finishes near a multiple of 200 ms. With a 5 ms minimum RTO all
algorithms come within 20% of each other.

**Fractional windows need both lone-packet fixes.** As published, the
sub-packet window is the slowest Swift variant because each dropped lone
packet waits for the tail-loss probe (Section 4.3). Two packets in flight
alone help at N = 32 (27 ms) but hurt at N = 256 (1507 ms); a lower minimum
RTO alone cuts N = 64 to 49 ms. Together with min-RTT pacing they bring
N = 256 to 124 ms, level with Cubic and DCTCP at a 5 ms RTO.

**Swift avoids loss.** At N = 64 Swift with a one-packet floor retransmits
0.13% of segments against 16.3% for Cubic and 19.4% for DCTCP (2.1%
against 21.7% and 26.6% at N = 256). Once recovery is cheap this no longer
shortens rounds, but it saves bandwidth and CPU.

**Without the emulated bottleneck, no packet is lost and no algorithm
matters** (last row; session 4, three repeats). Across 120 runs there was
not one retransmission; all five configurations, with either minimum RTO,
finish within 10% of each other and 10x faster than the best result
through the bottleneck. All N connections share one sender, so the fan-in
first meets that host's qdisc and NIC transmit ring, which apply
backpressure instead of dropping: their counters show only requeues and the
receiver's NIC no discards. What remains is host throughput, about
10.5 Gb/s for every algorithm, limited by our single-threaded aggregator,
which was busy 85-100% of each run. The incast differences above therefore
belong to the emulated buffer, which turns synchronized bursts into losses,
as a real switch port would; on two hosts only the emulator drops. Fan-in
from several hosts through a real switch port needs more nodes.

**The emulated buffer's size decides the ranking.** Deepening the IFB
buffer separates the shaper from the drops (two repeats, p99 round time at
N = 64 / 256):

| Buffer | Cubic | DCTCP | Swift, fractional | Swift, one-packet floor | Swift, all fixes |
|---|---|---|---|---|---|
| 100 packets | 215 / 2496 ms | 222 / 1481 | 214 / 853 | 23 / 615 | 25 / 122 |
| 1,000 packets | 108 / 214 | 23 / 92 | 46 / 238 | 23 / 94 | 25 / 95 |
| 10,000 packets (a whole round) | 9 / 35 | 23 / 93 | 50 / 227 | 23 / 94 | 25 / 94 |
| 100 packets, IFB queue 1,000 | 217 / 212 | 216 / 122 | | | 22 / 72 |
| 10,000 packets, IFB queue 1,000 | 4 / 15 | 4 / 26 | | | 24 / 78 |

**Why DCTCP and Swift stay slow with a deep buffer.** At 10,000 packets
nothing is lost, yet DCTCP and Swift need 3x Cubic's time. Timing every
packet in the IFB qdisc shows the queue is real: at N = 256 each packet
waits about 6 ms (the 10 ms monitor had averaged this to 0.6 ms). IFB
forwarded about 115,000 buffers per second whatever the algorithm. Cubic's
GRO aggregates of about 7.6 KB carry 7.4 Gb/s at that rate; DCTCP and
Swift at their minimum windows send single 1.4 KB packets and get
1.2 Gb/s. CPU is not the limit: the busiest core spends at most 6% in
IFB's tasklet and in receive softirq. The cap is IFB's own transmit queue,
which holds 32 buffers by default; each time it fills, the qdisc stops
until IFB drains it. With that queue at 1,000 (last two rows, three repeats
at 10,000 packets) DCTCP's queue disappears (sojourn p50 3 µs) and its
median round falls from 109 to 21 ms at N = 256, near Cubic's 13.5 ms at
line rate. At 100 packets most of the loss goes too: Swift with all fixes
retransmits almost nothing (18% before) and Cubic 6% (21%), though Cubic
and DCTCP still lose a packet in some rounds and wait out a 200 ms timeout.

Swift remains slower (75 ms at N = 256) with an empty bottleneck queue:
its RTT samples are about 3 ms against a 100 µs target, so its window
stays at the minimum and pacing (at most one packet per flow per
millisecond) limits it to about 1.8 Gb/s. That delay lies outside the
emulated queue, on the hosts carrying 256 connections; we did not locate
it in the time left.

**Consequence for the other IFB results.** Every IFB experiment in this
paper ran with the 32-buffer queue, which caps IFB near 115,000 buffers
per second. Bulk flows sending large aggregates should stay below that cap, so
the delay and throughput results of Sections 6.1-6.3 should not be affected, but
any workload of small or single packets through IFB (incast at small
windows, RPC at high load) met an emulator limit as well as the configured
one. RPC load through IFB is the clearest case: at 80% every algorithm
collapsed with the 32-buffer queue and only Swift with a 1,000-buffer one
(Section 6.4).

### 6.6 Multipath spraying and MSwift

Each data packet takes, with probability q, a slow path adding 300 or
1000 µs; the measured share matched q within 0.02 in every run. Loss
recovery is reordering-tolerant (Section 4.4). Base target 100 µs, two
repeats, which agree within 0.02 Gb/s. Throughput through the 1 Gb/s
bottleneck:

| Flows | Slow path | Variant | q = 0.1 | 0.25 | 0.35 | 0.5 |
|---|---|---|---|---|---|---|
| 1 | +300 µs | Swift | 0.68 Gb/s | 0.24 | 0.13 | 0.03 |
| 1 | +300 µs | MSwift (median) | 0.95 | 0.58 | 0.16 | 0.03 |
| 1 | +300 µs | MSwift, k = 4 | 0.95 | 0.95 | 0.54 | 0.18 |
| 1 | +1000 µs | Swift | 0.45 | 0.13 | 0.05 | 0.01 |
| 1 | +1000 µs | MSwift | 0.95 | 0.21 | 0.06 | 0.01 |
| 1 | +1000 µs | MSwift, k = 4 | 0.95 | 0.62 | 0.19 | 0.05 |
| 2 | +300 µs | Swift | 0.95 | 0.47 | 0.24 | 0.06 |
| 2 | +300 µs | MSwift | 0.95 | 0.91 | 0.33 | 0.06 |
| 2 | +300 µs | MSwift, k = 4 | 0.95 | 0.95 | 0.95 | 0.35 |
| 8 | +300 µs | Swift | 0.95 | 0.95 | 0.84 | 0.23 |
| 8 | +300 µs | MSwift | 0.95 | 0.95 | 0.95 | 0.25 |
| 8 | +300 µs | MSwift, k = 4 | 0.95 | 0.95 | 0.95 | 0.95 |
| 8 | +1000 µs | Swift | 0.95 | 0.95 | 0.40 | 0.08 |
| 8 | +1000 µs | MSwift, k = 4 | 0.95 | 0.95 | 0.95 | 0.42 |

With q = 0 every variant delivers 0.95 Gb/s. At +100 µs no variant lost
throughput at any q. Cubic holds 0.95 Gb/s at every q, at the cost of
700-1,050 fast recoveries per run.

**Swift collapses faster than the model predicts.** Once the decline starts,
it is much steeper than `1/sqrt(q)`: for one flow at +300 µs throughput falls
5x from q = 0.1 to 0.35 (a log-log slope of about -1.3), for two flows 2x
from 0.25 to 0.35 (about -2). With 8 flows each window is about one packet
and the decline starts only at q = 0.35.

**The median helps only as far as its window reaches.** At 1 Gb/s one
flow's window is about nine packets, so the median spans four samples and
holds full throughput to q = 0.1 but not 0.25; with two flows it holds to
0.25. With eight flows the median degenerates to the latest sample and
MSwift behaves like Swift.

**Reordering tolerance carries most of the benefit.** Decreasing only after
four consecutive over-target samples holds full throughput to q = 0.25 (one
flow), 0.35 (two flows) and 0.5 (eight flows, +300 µs). It needs no window
of samples, so it works where the median cannot.

**With Linux's default loss recovery**, sprayed reordering triggers tens of
thousands of fast recoveries per run for every algorithm (8 flows, +300 µs);
at 1 Gb/s these cost all variants only 0.02-0.06 Gb/s up to q = 0.25.

### 6.7 Queue occupancy

Across the bulk runs, the bottleneck's p99 occupancy is set by the
algorithm's operating point rather than its throughput: Cubic fills the
300-packet buffer (391 µs), DCTCP holds it near its 50 µs marking threshold
(p50 0, p99 160 µs), and Swift holds it at its target minus the host's share
of the RTT (p99 148, 174 and 277 µs at targets of 150, 200 and 300 µs). In
incast all algorithms overflow the 100-packet buffer from N = 64; Swift's
smaller windows make that overflow rarer, which is the retransmission gap in
Section 6.5.

## 7 Software overheads

Homa/Linux found that software overheads, not network congestion, limit a
kernel transport. For a delay-based controller the same overheads matter
twice: they cost CPU, and they appear in the delay signal.

**Where a Linux RTT sample's time goes** (E7, session 3). Splitting RTT
samples with software captures on both hosts (one flow, no bottleneck, Swift's
target out of reach) gave the picture that Section 6.2 refines with NIC
timestamps: the receiver's TCP answers in 4-6 µs at every load, the sender's
stack and qdisc add 3 µs at 1 Gb/s and 21 µs with an unlimited window, and
everything else, and all the growth with load (62 µs at 1 Gb/s, 138 µs at
6 Gb/s, 346 µs unlimited), sits below TCP in the NIC, driver and interrupt
paths. With an unlimited window the delay tracks the data in flight; a window
bounded by a target also bounds it (Section 6.3).

**CPU cost** (E9, eight flows through the 10 Gb/s bottleneck, all at 95.6%
utilization).

| | Sender cores | Receiver cores | BPF time per `cong_control` call |
|---|---|---|---|
| Cubic | 0.33 | 3.5 | (built-in) |
| DCTCP | 0.83 | 5.3 | (built-in) |
| Swift, telemetry off | 0.79 | 4.2 | 131 ns |
| Swift, one record per 16 ACKs | 0.88 | 4.2 | 853 ns |
| Swift, one record per ACK | 1.05 | 4.1 | 2,345 ns |
| MSwift (median of 16) | 0.69 | 4.2 | 844 ns |

The control law is cheap: 131 ns per ACK, under 0.02 cores at the roughly
125,000 calls per second of these runs. Telemetry through the ring buffer
costs up to 18x that, so evaluation runs sample one ACK in 4 or 16. MSwift's
median is quadratic in its window and costs 6x Swift's update, still small.
Swift and DCTCP each use about 2.5x Cubic's sender CPU at the same bulk
throughput. Under the RPC workloads of Section 6.4 the gap grows: at 80% load
collapsed Swift used 2.5-4 sender cores and 8-10 receiver cores against
DCTCP's 1.5 and 3-4. Counting transmit calls explains the receiver side:
collapsed Swift delivers single 1.5 KB packets that GRO cannot merge,
DCTCP aggregates of about 9 KB (Section 6.4).

## 8 Related work

**Delay-based datacenter congestion control with hardware support.**
TIMELY [Mittal et al., SIGCOMM 2015] reacts to the RTT gradient measured
with NIC timestamps for RDMA traffic. Swift [Kumar et al., SIGCOMM 2020]
switched to an absolute target delay, split fabric from endpoint delay, and
added sub-packet windows; Falcon [Singhvi et al., SIGCOMM 2025] moves a
two-window Swift into NIC hardware. All three take precise timestamps and
fine-grained pacing as given. We remove those assumptions and measure what
happens to the same control law when the delay signal is the kernel's
software RTT and pacing is Linux's internal pacer. Our finding that most of
the signal is host time, below TCP, is the reason those systems rely on
hardware.

**Multipath spraying.** MSwift [Gerstein et al., 2025] models Swift under
packet spraying and proposes the median filter; its evaluation is analytical
and simulated. We test the filter on a real stack with the spray choice made
per wire packet, and find that its benefit depends on window size and on
making Linux's own loss recovery tolerate reordering.

**Datacenter transports re-implemented in Linux.** Homa/Linux [Ousterhout,
ATC 2021] re-implemented a transport first evaluated in simulation and a
kernel-bypass system, to measure which benefits survive the kernel; it found
that software overheads, not network congestion, limit latency. Our study
has the same method and a related conclusion with a different consequence:
for a delay-based controller, software overheads do not only add latency,
they enter the control loop as false congestion. Unlike Homa, Swift needs no
new transport, so GSwifT keeps TCP and its API and replaces only the
congestion control.

**Congestion control in BPF.** Linux has accepted TCP congestion controls as
BPF `struct_ops` programs since kernel 5.6; the kernel's own self-tests port
DCTCP and Cubic this way. GSwifT uses the same interface for an algorithm
whose state and pacing needs go beyond those ports (sub-packet windows,
per-ACK median filtering, a per-ACK square root), and documents where the
interface constrains it (Sections 4.2 and 4.5).

**Baselines.** Cubic [Ha et al., 2008] is Linux's default loss-based
algorithm. DCTCP [Alizadeh et al., SIGCOMM 2010] reacts to the fraction of
ECN-marked packets and is the standard datacenter baseline that, like
Swift, targets low queues; unlike Swift it needs switch marking, which our
bottleneck provides.

## 9 Limitations and future work

- **No hardware bottleneck.** Every congested result uses a software shaper
  on the receiver, which adds 13-80 µs of its own delay. Section 6 now
  separates its effects (no-bottleneck controls for delay, incast and RPC
  load), but a real switch bottleneck, several senders through one switch
  port, is still needed to measure incast loss and RPC collapse onset with
  real buffers; it needs more than two nodes.
- **No endpoint/fabric split.** The receiver would have to report its own
  queuing time (for example in a TCP option) for GSwifT to separate host
  delay from network delay as Swift does; Section 7 shows that most of that
  delay is in the NIC and driver paths, which even the receiver's TCP stack
  does not see.
- **RPC collapse is explained but not fixed.** The shaper triggers it and
  per-packet receive cost sustains it (Section 6.4). A four-packet window
  floor recovers about half the lost throughput but does not prevent it; a
  principled fix is the endpoint/fabric split, or pacing that preserves
  receive batching.
- **Train structure in E13.** Our fixed-rate flows get their trains from
  iperf3's rate limiter (about 1 ms of data per release). The mechanism,
  bursts faster than one core drains them, holds for any burst source, but
  the exact delay at a given rate depends on how an application or
  congestion control releases data.
- **IFB's 32-buffer queue.** Found only at the end (Section 6.5), it
  limits every IFB run carrying small packets; incast and RPC results
  through IFB should be read with it in mind, and the veth bottleneck does
  not have it.
- **Two nodes.** Incast comes from many connections on one sender, not many
  hosts, so sender-side contention may differ from a real fan-in.
- **One kernel family.** Pacing accuracy changed between two builds of the
  same kernel version; results on other kernels need the pacing check of
  Section 4.2.

## 10 Conclusion

Swift's control law fits comfortably in a Linux BPF congestion control and,
with a target of about 200 µs, holds a 10 Gb/s link at DCTCP's utilization
with a bounded queue and no loss. What does not carry over is the delay
signal. On Linux most of each RTT sample is host time: a flow's packets
arrive in line-rate trains at one receive core that drains them more
slowly, so the wait grows with burst length and core load, and an emulated
bottleneck adds a smaller delay on top. A congestion control cannot
separate this from the network, and it sets a floor under the target, near
which Swift is unstable unless flows' targets differ. Sub-packet windows
work only with Linux-specific help and then match, rather than beat,
loss-based algorithms with a short minimum RTO; without the emulated
buffer, incast on our hosts loses nothing. MSwift's reordering tolerance
carries over; its median filter needs multi-packet windows. Under heavy RPC
load Swift can collapse, sustaining less than the offered load: the
emulated shaper starts it, but what keeps it there is inherent, since
Swift's small paced flights defeat receive batching and raise the host
delay it reads as congestion. Finally, emulating a datacenter bottleneck in
software is harder than it looks, and the shaper's own delay limits how low
a target can be tested.
