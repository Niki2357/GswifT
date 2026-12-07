#!/usr/bin/env bash
# Shared settings and helpers for experiment scripts. Source, do not run.
#
# Topology (2 nodes): node0 = sender (runs these scripts, Swift loaded here),
# node1 = receiver (bottleneck on its ingress). Override with env vars:
#   PEER=node1  PEER_IP=10.10.1.2  SELF_IP=10.10.1.1  OUT_ROOT=/mydata/gswift

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SWIFTCTL="$REPO/src/swiftctl"
WORKER="$REPO/tools/incast/incast_worker"
AGG="$REPO/tools/incast/incast_agg"

# Experiment interface: the one holding a 10.10.1.x address.
IFACE="${IFACE:-$(ip -br addr | awk '$3 ~ /^10\.10\.1\./ {print $1; exit}')}"
SELF_IP="${SELF_IP:-$(ip -br addr show "$IFACE" 2>/dev/null | awk '{split($3,a,"/"); print a[1]}')}"
PEER="${PEER:-node1}"
PEER_IP="${PEER_IP:-10.10.1.2}"
if [[ -z "${OUT_ROOT:-}" ]]; then
    if [[ -d /mydata && -w /mydata ]]; then OUT_ROOT=/mydata/gswift; else OUT_ROOT="$HOME/gswift_results"; fi
fi
DATE="${DATE:-$(date +%Y-%m-%d)}"   # override to separate runs within a day

# Bottleneck defaults (receiver ingress).
BN_RATE="${BN_RATE:-10gbit}"
BN_LIMIT="${BN_LIMIT:-300}"          # packets
BN_ECN_US="${BN_ECN_US:-50}"         # DCTCP marking threshold (sojourn time)

# Repetitions: each experiment repeats its whole sweep REPS times, outermost,
# so repeats of one configuration are spread over the session rather than
# back to back. Run names get an -r<k> suffix when REPS > 1.
REPS="${REPS:-1}"
REP=1
rep_list()   { seq 1 "$REPS"; }
rep_suffix() { if (( REPS > 1 )); then echo "-r$1"; fi; }

IPERF_PORT=5201
IPERF_PORT_SPAN=64   # bulk flows use ports IPERF_PORT .. IPERF_PORT+SPAN-1
PROBE_PORT=6001
INCAST_PORT=6000

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

peer() { ssh -o BatchMode=yes -o StrictHostKeyChecking=no "$PEER" "$@"; }

check_env() {
    allow_all_cc
    [[ -n "$IFACE" ]] || die "no interface with a 10.10.1.x address"
    [[ -x "$SWIFTCTL" ]] || die "swiftctl not built; run scripts/setup_node.sh"
    [[ -x "$WORKER" && -x "$AGG" ]] || die "incast tools not built"
    peer true 2>/dev/null || die "cannot ssh to $PEER without a password.
  Log in to node0 with agent forwarding (ssh -A ...) and retry."
    peer test -x "$AGG" || die "repo not built on $PEER at $REPO"
    # iperf3 servers stay "busy" after an aborted test; start fresh ones.
    peer 'sudo pkill -x iperf3' 2>/dev/null || true
    [[ "$(sysctl -n net.ipv4.tcp_slow_start_after_idle)" == 0 ]] ||
        log "WARNING: session settings missing; run scripts/tune_session.sh on both nodes"
}

# New run directory: $OUT_ROOT/$DATE/<exp>/<name>
run_dir() {
    local d="$OUT_ROOT/$DATE/$1/$2"
    mkdir -p "$d"
    echo "$d"
}

# Non-root programs (iperf3, incast) may only select algorithms listed in
# tcp_allowed_congestion_control, which defaults to "reno cubic". Allow every
# registered one; re-run after registering swift.
ALLOW_CC='sudo sysctl -qw net.ipv4.tcp_allowed_congestion_control="$(cat /proc/sys/net/ipv4/tcp_available_congestion_control)"'
allow_all_cc() { eval "$ALLOW_CC"; }

# ECN only for DCTCP. Applications set the congestion control after
# connect(), so DCTCP's own ECN request never reaches the SYN and a global
# tcp_ecn=1 made every algorithm (Cubic too) ECN-capable and react to the
# 50 us marks (found 2026-11-20). The receiver keeps tcp_ecn=1 so it requests
# ECN when it opens connections (incast, RPC); the sender refuses it unless
# the listener is DCTCP.
set_ecn_for() {  # set_ecn_for <kernel cc>
    sudo sysctl -qw net.ipv4.tcp_ecn="$([[ "$1" == dctcp ]] && echo 1 || echo 0)"
}

# Swift loader lifecycle. Extra args go to swiftctl.
SWIFT_PID=""
start_swift() {
    local dir="$1"; shift
    # Clear any leftover instance so this run's parameters are the ones live.
    sudo pkill -INT -x swiftctl 2>/dev/null || true
    for _ in $(seq 30); do
        grep -qw swift /proc/sys/net/ipv4/tcp_available_congestion_control || break
        sleep 0.1
    done
    sudo "$SWIFTCTL" --trace "$dir/trace.csv" --stats "$dir/swift_stats.txt" "$@" \
        </dev/null >/dev/null 2>"$dir/swiftctl.log" &
    SWIFT_PID=$!
    for _ in $(seq 50); do
        grep -qw swift /proc/sys/net/ipv4/tcp_available_congestion_control && { allow_all_cc; return 0; }
        # The sudo wrapper is root-owned, so probe it with sudo.
        sudo kill -0 "$SWIFT_PID" 2>/dev/null || { cat "$dir/swiftctl.log" >&2; die "swiftctl exited"; }
        sleep 0.1
    done
    die "swift did not register; see $dir/swiftctl.log"
}

stop_swift() {
    [[ -n "$SWIFT_PID" ]] || return 0
    # Signal swiftctl itself: sudo ignores signals from its own process group.
    sudo pkill -INT -x swiftctl 2>/dev/null || true
    wait "$SWIFT_PID" 2>/dev/null || true
    SWIFT_PID=""
}

# Bottleneck on the receiver.
# BN_KIND=veth puts the bottleneck on the egress of the veth in front of the
# receiver netns (scripts/rxns.sh) instead of IFB; set RX_NS=rx, PEER_IP=10.10.2.2
# and QMON_DEV=vh with it (scripts/use_veth.sh does).
bn_up() {
    [[ "${BN_KIND:-ifb}" == none ]] && return 0   # BN_KIND=none: no bottleneck
    if [[ "${BN_KIND:-ifb}" == veth ]]; then
        peer sudo BN_BURST="${BN_BURST:-1m}" "$REPO/scripts/rxns.sh" shape "${1:-$BN_RATE}" "${2:-$BN_LIMIT}" "${3:-$BN_ECN_US}"
    else
        peer sudo BN_GRO="${BN_GRO:-on}" BN_BURST="${BN_BURST:-1m}" IFB_QLEN="${IFB_QLEN:-}" "$REPO/scripts/bottleneck.sh" up "${1:-$BN_RATE}" "${2:-$BN_LIMIT}" "${3:-$BN_ECN_US}"
    fi
}
bn_down() {
    if [[ "${BN_KIND:-ifb}" == veth ]]; then peer sudo "$REPO/scripts/rxns.sh" unshape || true
    else peer sudo "$REPO/scripts/bottleneck.sh" down || true; fi
}

# Queue monitor on the receiver, writing to a peer-local temp file.
QMON_REMOTE=/tmp/gswift_qmon.csv
# Any monitor left from an aborted run keeps appending to the same file
# (found 2026-11-20: 5 leaked monitors, 20 GB of qmon.csv), so start and stop
# kill every instance by name ("qmon.p[y]" cannot match its own command line).
# The kill runs in its own ssh call: a shell whose command line also contains
# the start command would match the pattern and kill itself.
qmon_start() { peer "sudo pkill -f 'qmon.p[y]'" 2>/dev/null || true; peer "sudo rm -f $QMON_REMOTE; nohup sudo python3 $REPO/scripts/qmon.py ${QMON_DEV:-ifb0} $QMON_REMOTE </dev/null >/dev/null 2>&1 & echo \$! > /tmp/gswift_qmon.pid"; }
qmon_stop()  {
    local dir="$1"
    peer "sudo pkill -INT -f 'qmon.p[y]' 2>/dev/null; sleep 0.3" || true
    scp -q -o BatchMode=yes "$PEER:$QMON_REMOTE" "$dir/qmon.csv" 2>/dev/null || log "no qmon data"
    peer sudo tc -s qdisc show dev "${QMON_DEV:-ifb0}" > "$dir/tc_final.txt" 2>&1 || true
}

# Latency probe: 64 B request/response, response crosses the bottleneck.
PROBE_WORKER_PID=""
probe_server_start() {
    "$WORKER" -p "$PROBE_PORT" -C cubic </dev/null >/dev/null 2>&1 &
    PROBE_WORKER_PID=$!
}
probe_server_stop() { [[ -n "$PROBE_WORKER_PID" ]] && kill "$PROBE_WORKER_PID" 2>/dev/null || true; PROBE_WORKER_PID=""; }
probe_run() {  # probe_run <dir> <seconds>   (runs in background on peer)
    local pre=""; [[ -n "${RX_NS:-}" ]] && pre="sudo ip netns exec $RX_NS"
    peer "sudo rm -f /tmp/gswift_probe.csv"
    peer "$pre $AGG -s $SELF_IP:$PROBE_PORT -n 1 -b 64 -t $2 -g 200 -w 50 -o /tmp/gswift_probe.csv" \
        2>"$1/probe.log" &
    PROBE_PID=$!
}
probe_collect() {
    wait "$PROBE_PID" 2>/dev/null || log "probe exited non-zero (see probe.log)"
    scp -q -o BatchMode=yes "$PEER:/tmp/gswift_probe.csv" "$1/probe.csv" 2>/dev/null || log "no probe data"
}

# Unloaded host RTT (no bottleneck): 64 B request/response, N samples.
# Tracks the host-delay state between runs. Leaves the bottleneck down.
host_baseline() {  # host_baseline <dir> [samples]
    local dir="$1" n="${2:-5000}"
    bn_down >/dev/null
    probe_server_start
    sleep 0.3
    peer "$AGG -s $SELF_IP:$PROBE_PORT -n 1 -b 64 -r $n -w 100 -o /tmp/gswift_rr.csv" \
        2>"$dir/rr.log" || log "baseline probe failed"
    scp -q -o BatchMode=yes "$PEER:/tmp/gswift_rr.csv" "$dir/rr_64B.csv" || log "no baseline data"
    probe_server_stop
    python3 - "$dir/rr_64B.csv" <<'EOF' | tee "$dir/baseline.txt" >&2
import sys, numpy as np, pandas as pd
x = pd.read_csv(sys.argv[1])["fct_us"].to_numpy()
p = np.percentile(x, [1, 50, 99, 99.9])
print(f"tcp_rr_64B_us n={len(x)} p1={p[0]:.1f} p50={p[1]:.1f} p99={p[2]:.1f} p99.9={p[3]:.1f}")
EOF
}

nstat_reset() { nstat -n >/dev/null 2>&1 || true; }
nstat_save()  { nstat -z > "$1/nstat.txt" 2>&1 || true; }  # deltas since nstat_reset

write_meta() {  # write_meta <dir> key=value ...
    local dir="$1"; shift
    {
        echo "date=$(date -Is)"
        echo "host=$(hostname)"
        echo "iface=$IFACE"
        echo "bn_rate=$BN_RATE"
        echo "bn_limit=$BN_LIMIT"
        echo "bn_ecn_us=$BN_ECN_US"
        echo "bn_gro=${BN_GRO:-on}"
        echo "bn_burst=${BN_BURST:-1m}"
        echo "ifb_qlen=${IFB_QLEN:-32}"
        echo "bn_kind=${BN_KIND:-ifb}"
        echo "tcp_ecn_sender=$(sysctl -n net.ipv4.tcp_ecn)"
        echo "rep=$REP"
        echo "nstat_mode=delta"
        printf '%s\n' "$@"
    } > "$dir/meta.txt"
}

# iperf3's server applies the client's -C algorithm to its own sockets and
# fails if it is not registered there, so the receiver also loads Swift. A
# pure receiver sends no data, so this does not affect results.
peer_swift_up() {
    peer "grep -qw swift /proc/sys/net/ipv4/tcp_available_congestion_control || \
          { nohup sudo $SWIFTCTL </dev/null >/tmp/gswift_peer_swiftctl.log 2>&1 & \
            echo \$! > /tmp/gswift_peer_swiftctl.pid; sleep 1; }"
    peer grep -qw swift /proc/sys/net/ipv4/tcp_available_congestion_control ||
        die "could not register swift on $PEER (see /tmp/gswift_peer_swiftctl.log there)"
    peer "$ALLOW_CC"
}
peer_swift_down() {
    peer 'sudo pkill -INT -x swiftctl 2>/dev/null; rm -f /tmp/gswift_peer_swiftctl.pid' || true
}

# One iperf3 server per port: ensure_iperf_server [n_ports]. iperf3 3.9 is
# single-threaded, so bulk runs use one client process per flow (see run_bulk).
ensure_iperf_server() {
    local n="${1:-1}"
    (( n <= IPERF_PORT_SPAN )) || die "at most $IPERF_PORT_SPAN iperf3 ports"
    peer_swift_up
    # RX_NS: run the servers inside that netns on the receiver (scripts/rxns.sh).
    local pre=""; [[ -n "${RX_NS:-}" ]] && pre="sudo ip netns exec $RX_NS"
    peer "for p in \$(seq $IPERF_PORT $((IPERF_PORT + n - 1))); do
              $pre ss -Hltn \"sport = :\$p\" | grep -q . || $pre iperf3 -s -D -p \$p; done"
}

# Host counters before/after a run on both hosts (scripts/host_snap.sh):
# per-CPU time, softnet counters, NIC interrupts and drops, qdisc stats.
# host_snap <dir> <tag>; analysis/hostcpu.py turns pairs into rates.
host_snap() {
    local dir="$1" tag="$2"
    bash "$REPO/scripts/host_snap.sh" > "$dir/host_tx_$tag.txt" 2>&1 || true
    peer "bash $REPO/scripts/host_snap.sh" > "$dir/host_rx_$tag.txt" 2>&1 || true
}

cleanup_all() {
    stop_swift
    peer_swift_down
    probe_server_stop
    bn_down
}
