#!/usr/bin/env bash
# E3 (RQ3): fan-in sweep. N synchronized flows each send BYTES per round into
# a small buffer. Compares Swift with and without the fractional (< 1 packet)
# window against Cubic and DCTCP.
#
#   ./scripts/run_e3_incast.sh           (about 8 minutes)

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib_runs.sh"
check_env
FANIN="${FANIN:-16 32 64 128 256 512}"
VARIANTS="${VARIANTS:-swift swift-nofrac cubic dctcp}"
BYTES="${BYTES:-65536}"
ROUNDS="${ROUNDS:-100}"
LIMIT="${LIMIT:-100}"
# RTO_MIN=5ms lowers the sender's minimum RTO on the experiment route, for
# every algorithm alike. It also shortens Linux's tail loss probe when one
# packet is in flight (PTO adds rto_min then), which is what stalls
# sub-packet windows for ~200 ms. Restored on exit.
RTO_MIN="${RTO_MIN:-}"
ROUTE0=""
rto_up() {
    [[ -n "$RTO_MIN" ]] || return 0
    ROUTE0="$(ip route show dev "$IFACE" | grep -m1 '^10\.10\.1\.')"
    # shellcheck disable=SC2086
    sudo ip route replace $(sed 's/ rto_min [^ ]*//' <<< "$ROUTE0") dev "$IFACE" rto_min "$RTO_MIN"
    log "route: $(ip route show dev "$IFACE" | grep -m1 '^10\.10\.1\.')"
}
rto_down() {
    [[ -n "$ROUTE0" ]] || return 0
    # shellcheck disable=SC2086
    sudo ip route replace $ROUTE0 dev "$IFACE" || true
    ROUTE0=""
}
# NOBN=1: no emulated bottleneck; the fan-in then meets the sender's own
# 25 Gb/s NIC and qdisc (and the receiver's NIC) instead of the 10 Gb/s FIFO.
NOBN="${NOBN:-0}"
# QSOJ=1: bpftrace on the receiver records each packet's sojourn in the IFB
# qdisc for the whole run (the 10 ms queue monitor averages over bursts).
QSOJ="${QSOJ:-0}"
trap 'rto_down; cleanup_all' EXIT
tag="${RTO_MIN:+-rto$RTO_MIN}"
(( NOBN )) && { tag="-nobn$tag"; bn_down; export BN_KIND=none; }
rto_up

if (( NOBN )); then bn_down; else bn_up "$BN_RATE" "$LIMIT" "$BN_ECN_US"; fi
for REP in $(rep_list); do
    for n in $FANIN; do
        for v in $VARIANTS; do
            d="$(run_dir e3_incast "$v-n$n$tag$(rep_suffix "$REP")")"
            host_snap "$d" 0
            if (( QSOJ )); then
                idx="$(peer cat /sys/class/net/ifb0/ifindex)"
                peer "sudo timeout -s INT 300 bpftrace -q $REPO/scripts/${QSOJ_BT:-qsojourn.bt} $idx" \
                    > "$d/qsojourn.txt" 2>&1 &
                bt=$!
                sleep 3
            fi
            SWIFT_BASE_ARGS="--base-target 100 --trace-every 16" \
                run_incast "$d" "$v" "$n" "$BYTES" "$ROUNDS"
            if (( QSOJ )); then
                peer "sudo pkill -INT -x bpftrace" || true
                wait "$bt" 2>/dev/null || true
            fi
            host_snap "$d" 1
            printf 'bn_limit=%s\nrto_min=%s\nbottleneck=%s\n' "$LIMIT" "${RTO_MIN:-default}" \
                "$( (( NOBN )) && echo nobn || echo ifb)" >> "$d/meta.txt"
        done
    done
done
bn_down
rto_down
log "E3 done"
