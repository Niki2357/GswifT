#!/usr/bin/env bash
# Session 4d: where IFB spends its time in deep-buffer incast (all softirq
# vectors per CPU, including the tasklet that runs IFB). Waits for 4c.
set -uo pipefail
cd "$(dirname "$0")/.."
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
while pgrep -f 'run_session4[c]' >/dev/null; do sleep 20; done
log "4d start"
DATE=2026-12-07-softirq LIMIT=10000 QSOJ=1 QSOJ_BT=softirq_all.bt FANIN="256" \
    VARIANTS="cubic dctcp swift-fix" REPS=1 ./scripts/run_e3_incast.sh
log "4d done"
