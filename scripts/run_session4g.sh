#!/usr/bin/env bash
# Session 4g: follow-ups to 4f (IFB's internal queue at 1000 instead of 32):
# repeats of the deep-buffer incast, the 100-packet buffer, and the RPC load
# at which IFB failed for every algorithm. Restores 32 at the end.
set -uo pipefail
cd "$(dirname "$0")/.."
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
log "4g start"
export IFB_QLEN=1000
DATE=2026-12-07-ifbq1000b LIMIT=10000 QSOJ=1 QSOJ_BT=softirq_all.bt FANIN="64 256" \
    VARIANTS="cubic dctcp swift-fix" REPS=3 ./scripts/run_e3_incast.sh
DATE=2026-12-07-ifbq1000-buf100 FANIN="64 256" \
    VARIANTS="cubic dctcp swift-t200 swift-fix" REPS=2 ./scripts/run_e3_incast.sh
DATE=2026-12-07-ifbq1000 WORKLOADS=rpcmix LOADS="0.6 0.8" \
    VARIANTS="swift-t200 dctcp cubic" REPS=2 ./scripts/run_e8_workload.sh
ssh -o BatchMode=yes node1 "sudo ip link set ifb0 txqueuelen 32" || true
log "4g done"
