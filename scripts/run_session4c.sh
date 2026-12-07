#!/usr/bin/env bash
# Session 4c (2026-12-07): the two open items of the final report.
#   1  E3 deep-buffer incast with per-packet IFB sojourn: is Swift's ~4 ms
#      RTT a queue that the 10 ms monitor averages away?
#   2  RPC collapse remedy: Linux window floor of 4 packets (the maximum) (sent as a
#      burst per pacing gap) on veth, with sojourn and softirq (E14 runner),
#      and transmit-call sizes (E14b) at 80% load.
set -uo pipefail
cd "$(dirname "$0")/.."
export DATE="${DATE:-2026-12-07}"
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
log "1 incast sojourn start"
LIMIT=10000 QSOJ=1 FANIN="64 256" VARIANTS="cubic dctcp swift-fix" REPS=1 \
    ./scripts/run_e3_incast.sh
LIMIT=100 QSOJ=1 FANIN="256" VARIANTS="dctcp swift-fix" REPS=1 \
    DATE=2026-12-07-buf100 ./scripts/run_e3_incast.sh
log "1 incast sojourn done"
log "2 collapse remedy start"
BN=veth LOADS="0.6 0.8 0.9" VARIANTS="swift-t200 swift-t200m4 dctcp" REPS=2 \
    ./scripts/run_e14_rpcqueue.sh
log "2a done"
SHAPE=1 VARIANTS="swift-t200 swift-t200m4 dctcp" REPS=1 ./scripts/run_e14b_xmit.sh
log "2 collapse remedy done"
log "session4c done"
