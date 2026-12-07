#!/usr/bin/env bash
# Session 4, part 2: exact NET_RX softirq time (bpftrace) and the incast
# receiver's CPU. Needs bpftrace on both nodes.
set -uo pipefail
cd "$(dirname "$0")/.."
export DATE="${DATE:-2026-12-06}"
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
log "6e rpc queue start"
BN=veth LOADS="0.5 0.7 0.8" REPS=2 ./scripts/run_e14_rpcqueue.sh
BN=ifb LOADS="0.8" REPS=2 ./scripts/run_e14_rpcqueue.sh
BN=nobn LOADS="0.8" REPS=2 ./scripts/run_e14_rpcqueue.sh
log "6e rpc queue done"
log "6a softirq start"
c=""; for r in 0.5G 1G 2G 3G 4G 6G 8G 10G 12G max; do c+="nobn:1:$r:none "; done
for r in 4G 8G 16G; do c+="nobn:8:$r:none "; done
for k in rxfreq1500 coloc split txfreq1500; do c+="nobn:1:3G:$k nobn:1:6G:$k "; done
CONFIGS="$c" REPS=2 SOFTIRQ=1 TAG=-bt ./scripts/run_e13_hostdelay.sh
log "6a softirq done"
log "6b incast cpu start"
NOBN=1 FANIN="64 256" VARIANTS="cubic swift-fix" REPS=1 DATE=2026-12-06b ./scripts/run_e3_incast.sh
log "6b incast cpu done"
# RPC load against a real hardware bottleneck: no emulator, load relative to
# the sender NIC's 25 Gb/s, so at high load the NIC's own queue is the
# bottleneck (no shaper, no IFB/veth).
log "6d rpc 25g start"
NOBN=1 BN_RATE=25gbit TAG=-25g LOADS="0.6 0.8 0.9" VARIANTS="swift-t200 dctcp cubic" REPS=2 \
    ./scripts/run_e8_workload.sh
log "6d rpc 25g done"
# Incast through the IFB bottleneck with deeper buffers: is the slowdown the
# shaper or the 100-packet buffer? (separate folders, run names lack the limit)
log "6c incast buffers start"
for lim in 1000 10000; do
    LIMIT=$lim FANIN="64 256" VARIANTS="cubic dctcp swift swift-nofrac swift-fix" REPS=2 \
        DATE=2026-12-06-buf$lim ./scripts/run_e3_incast.sh
done
log "6c incast buffers done"
log "session4b done"
