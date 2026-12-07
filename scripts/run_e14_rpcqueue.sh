#!/usr/bin/env bash
# E14: what inflates Swift's RTT when it collapses under RPC load?
# Repeats E8 at a few loads with bpftrace on the receiver measuring each
# packet's sojourn in the bottleneck qdisc and NET_RX softirq time per CPU.
#
#   BN=veth LOADS="0.5 0.8" ./scripts/run_e14_rpcqueue.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib_runs.sh"
check_env
trap cleanup_all EXIT
DUR="${DUR:-20}"
BN="${BN:-veth}"            # veth | ifb | nobn
LOADS="${LOADS:-0.5 0.8}"
WORKLOADS="${WORKLOADS:-rpcmix websearch}"
VARIANTS="${VARIANTS:-swift-t200 dctcp}"
case "$BN" in
    veth) source "$(dirname "${BASH_SOURCE[0]}")/use_veth.sh"; DEV=vh ;;
    ifb)  export BN_KIND=ifb; DEV=ifb0 ;;
    nobn) export BN_KIND=none; DEV="" ;;
esac
bn_up
if [[ -n "$DEV" ]]; then IDX="$(peer cat /sys/class/net/$DEV/ifindex)"; else IDX=0; fi
for REP in $(rep_list); do
    for w in $WORKLOADS; do for l in $LOADS; do for v in $VARIANTS; do
        d="$(run_dir e14_rpcqueue "$w-l$l-$v-$BN$(rep_suffix "$REP")")"
        # bpftrace starts 4 s into the run (after setup) and covers 12 s.
        peer "sleep 4; sudo timeout -s INT 12 bpftrace -q $REPO/scripts/qsojourn.bt $IDX" \
            > "$d/qsojourn.txt" 2>&1 &
        bt=$!
        SWIFT_BASE_ARGS="--base-target 100 --trace-every 16" \
            run_rpc "$d" "$v" "$REPO/tools/incast/workloads/$w.cdf" "$l" "$DUR"
        wait "$bt" 2>/dev/null || true
        echo "bottleneck=$BN" >> "$d/meta.txt"
    done; done; done
done
bn_down
log "E14 done"
