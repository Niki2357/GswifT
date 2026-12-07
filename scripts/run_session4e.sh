#!/usr/bin/env bash
# Session 4e: the collapse remedy runs of 4c, rerun after its window-floor-8
# variant (out of range) aborted them.
set -uo pipefail
cd "$(dirname "$0")/.."
export DATE=2026-12-07
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
log "4e start"
BN=veth LOADS="0.6 0.8 0.9" VARIANTS="swift-t200 swift-t200m4 dctcp" REPS=2 \
    ./scripts/run_e14_rpcqueue.sh
log "4e done"
