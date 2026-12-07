#!/usr/bin/env bash
# Session 4f: does IFB's 32-buffer internal queue cap the deep-buffer incast
# drain at ~110k buffers/s? Same runs as 4d with the queue at 1000, then
# restore 32.
set -uo pipefail
cd "$(dirname "$0")/.."
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
log "4f start"
DATE=2026-12-07-ifbq1000 IFB_QLEN=1000 LIMIT=10000 QSOJ=1 QSOJ_BT=softirq_all.bt FANIN="256" \
    VARIANTS="cubic dctcp swift-fix" REPS=1 ./scripts/run_e3_incast.sh

ssh -o BatchMode=yes node1 "sudo ip link set ifb0 txqueuelen 32" || true
log "4f done"
