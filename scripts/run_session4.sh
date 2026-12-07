#!/usr/bin/env bash
# Session 4 (2026-12-06): final-report follow-ups (instructor feedback).
#   1  E13a  path RTT vs offered rate, no bottleneck / IFB / veth, no captures
#   2  E13b  same with hardware-timestamp captures (split of each RTT sample)
#   3  E13c  host knobs at 3 and 6 Gb/s, no bottleneck
#   4  E3    incast without bottleneck, and with IFB in the same session
#   5  E8    RPC load sweep without bottleneck and with veth (+ IFB at 80%)
# Run from node0 with ssh -A held open. STEPS="1 2" runs a subset.
set -uo pipefail
cd "$(dirname "$0")/.."
export DATE="${DATE:-2026-12-06}"
STEPS="${STEPS:-0 1 2 3 4 5}"
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }

one_flow() { local bn=$1; shift; for r in "$@"; do printf '%s:1:%s:none ' "$bn" "$r"; done; }
eight()    { local bn=$1; shift; for r in "$@"; do printf '%s:8:%s:none ' "$bn" "$r"; done; }

for s in $STEPS; do
    log "step $s start"
    case $s in
    0) ./scripts/session_info.sh ;;
    1) CONFIGS="$(one_flow nobn 0.5G 1G 2G 3G 4G 6G 8G 10G 12G max) $(one_flow ifb 0.5G 1G 2G 3G 4G 6G 8G 9G) \
$(one_flow veth 0.5G 1G 2G 3G 4G 6G 8G 9G) $(eight nobn 1G 2G 4G 6G 8G 12G 16G max) $(eight ifb 1G 2G 4G 6G 8G 9G)" \
       REPS=3 ./scripts/run_e13_hostdelay.sh ;;
    2) CONFIGS="$(one_flow nobn 0.5G 1G 2G 3G 4G 6G 8G max) $(one_flow ifb 1G 3G 6G) $(one_flow veth 3G 6G) $(eight nobn 4G 8G)" \
       REPS=2 HWTS=1 TAG=-hw ./scripts/run_e13_hostdelay.sh ;;
    3) K="none rxfreq2400 rxfreq1500 txfreq1500 pin coloc split gso16k rxhog rxgrooff"
       c=""; for r in 3G 6G; do for k in $K; do c+="nobn:1:$r:$k "; done; done
       CONFIGS="$c" REPS=3 ./scripts/run_e13_hostdelay.sh
       c=""; for r in 3G 6G; do for k in none rxfreq1500 txfreq1500 coloc split rxhog; do c+="nobn:1:$r:$k "; done; done
       CONFIGS="$c" REPS=1 HWTS=1 TAG=-hw ./scripts/run_e13_hostdelay.sh ;;
    4) V="cubic dctcp swift swift-nofrac swift-fix"
       NOBN=1 FANIN="32 64 128 256" VARIANTS="$V" REPS=3 ./scripts/run_e3_incast.sh
       NOBN=1 RTO_MIN=5ms FANIN="32 64 128 256" VARIANTS="$V" REPS=3 ./scripts/run_e3_incast.sh
       FANIN="32 64 128 256" VARIANTS="$V" REPS=2 ./scripts/run_e3_incast.sh
       RTO_MIN=5ms FANIN="32 64 128 256" VARIANTS="cubic dctcp swift-fix" REPS=2 ./scripts/run_e3_incast.sh ;;
    5) L="0.3 0.5 0.6 0.7 0.8 0.9"; V="swift-t200 dctcp cubic"
       NOBN=1 LOADS="$L" VARIANTS="$V" REPS=2 ./scripts/run_e8_workload.sh
       ( source scripts/use_veth.sh; TAG=-veth LOADS="$L" VARIANTS="$V" REPS=2 ./scripts/run_e8_workload.sh )
       LOADS=0.8 VARIANTS="$V" REPS=2 ./scripts/run_e8_workload.sh ;;
    esac
    log "step $s done"
done
log "session4 done"
