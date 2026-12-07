#!/usr/bin/env bash
# E14b: time in __dev_queue_xmit at the veth bottleneck device during RPC
# load, with and without the HTB shaper (SHAPE=1|0).
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib_runs.sh"
check_env
trap cleanup_all EXIT
DUR="${DUR:-20}"; LOADS="${LOADS:-0.8}"; WORKLOADS="${WORKLOADS:-rpcmix}"
VARIANTS="${VARIANTS:-swift-t200 dctcp}"; SHAPE="${SHAPE:-1}"
source "$(dirname "${BASH_SOURCE[0]}")/use_veth.sh" >/dev/null
if (( SHAPE )); then bn_up; tag=shaped; else bn_down; export BN_KIND=none; tag=noshape; fi
IDX="$(peer cat /sys/class/net/vh/ifindex)"
for REP in $(rep_list); do for w in $WORKLOADS; do for l in $LOADS; do for v in $VARIANTS; do
    d="$(run_dir e14b_xmit "$w-l$l-$v-$tag$(rep_suffix "$REP")")"
    peer "sleep 4; sudo timeout -s INT 10 bpftrace -q $REPO/scripts/xmitlat.bt $IDX" > "$d/xmitlat.txt" 2>&1 &
    bt=$!
    SWIFT_BASE_ARGS="--base-target 100 --trace-every 16" \
        run_rpc "$d" "$v" "$REPO/tools/incast/workloads/$w.cdf" "$l" "$DUR"
    wait "$bt" 2>/dev/null || true
    echo "shape=$SHAPE" >> "$d/meta.txt"
done; done; done; done
bn_down
log "E14b done"
