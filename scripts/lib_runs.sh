#!/usr/bin/env bash
# Single-run building blocks used by the run_e*.sh experiment scripts.
# Source after common.sh.

# Default Swift parameters for every Swift variant; experiments append to it.
SWIFT_BASE_ARGS="${SWIFT_BASE_ARGS:---base-target 100 --trace-every 4}"

# Maps a variant label to "<kernel cc>|<extra swiftctl args>".
variant() {
    case "$1" in
        swift)        echo "swift|" ;;
        swift-nofrac) echo "swift|--min-cwnd 1" ;;
        swift-fs)     echo "swift|--fs-range 200" ;;
        swift-pmin)   echo "swift|--pace-min-rtt" ;;
        swift-pcap)   echo "swift|--pace-min-rtt --max-pace-gap ${PACE_GAP_US:-1000}" ;;
        # Linux window floor (burst size per pacing gap): swift-t<base>m<k>.
        swift-t[0-9]*m[0-9]*) local b="${1#swift-t}"
            echo "swift|--base-target ${b%%m*} --min-snd-cwnd ${b#*m}" ;;
        # Flow-based target scaling: swift-t<base>fs<range>.
        swift-t[0-9]*fs[0-9]*) local b="${1#swift-t}"
            echo "swift|--base-target ${b%%fs*} --fs-range ${b#*fs}" ;;
        # Fixed target with per-flow jitter: swift-t<base>j<J> (mean base + J/2).
        swift-t[0-9]*j[0-9]*) local b="${1#swift-t}"
            echo "swift|--base-target ${b%%j*} --target-jitter ${b#*j}" ;;
        # Fixed target other than the default: swift-t<us>.
        swift-t[0-9]*) echo "swift|--base-target ${1#swift-t}" ;;
        # Target relative to the flow's min RTT: swift-floor<headroom us>.
        swift-floor*) echo "swift|--target-floor --base-target ${1#swift-floor}" ;;
        # Lone-packet recovery: two packets in flight below 2, module rto_min.
        swift-pair)   echo "swift|--min-snd-cwnd 2" ;;
        swift-rto)    echo "swift|--rto-min ${SW_RTO_MIN_US:-5000}" ;;
        swift-pairrto) echo "swift|--min-snd-cwnd 2 --rto-min ${SW_RTO_MIN_US:-5000}" ;;
        swift-fix)    echo "swift|--min-snd-cwnd 2 --rto-min ${SW_RTO_MIN_US:-5000} --pace-min-rtt --max-pace-gap ${PACE_GAP_US:-1000}" ;;
        mswift)       echo "swift|--median-cap 16" ;;
        mswift-k4)    echo "swift|--median-cap 16 --reorder-k 4" ;;
        cubic|dctcp|vegas|bbr|reno) echo "$1|" ;;
        *) die "unknown variant '$1'" ;;
    esac
}

# Loads Swift if the variant needs it. Sets KCC (kernel cc name).
begin_variant() {  # begin_variant <dir> <label> [extra swift args...]
    local dir="$1" label="$2"; shift 2
    local v; v="$(variant "$label")"
    KCC="${v%%|*}"
    local vargs="${v#*|}"
    set_ecn_for "$KCC"
    if [[ "$KCC" == swift ]]; then
        # shellcheck disable=SC2086
        start_swift "$dir" $SWIFT_BASE_ARGS $vargs "$@"
    fi
    write_meta "$dir" "variant=$label" "kcc=$KCC" \
        "swift_args=$SWIFT_BASE_ARGS $vargs $*"
}

# iperf3 3.9 runs all -P streams in one thread with blocking writes: one
# stream paced far below a packet per RTT stalls every other stream (found
# 2026-11-20). So each flow gets its own client process and server port.
# IPERF_SINGLE=1 restores the old single-process mode, for comparison.
iperf_clients() {  # iperf_clients <dir> <flows> <seconds>
    local dir="$1" flows="$2" dur="$3" i pids=()
    if [[ -n "${IPERF_SINGLE:-}" ]]; then
        iperf3 -c "$PEER_IP" -p "$IPERF_PORT" -C "$KCC" -P "$flows" -t "$dur" \
            -J ${IPERF_EXTRA:-} > "$dir/iperf.json" || log "iperf3 failed (see iperf.json)"
        return 0
    fi
    mkdir -p "$dir/iperf"
    for (( i = 0; i < flows; i++ )); do
        iperf3 -c "$PEER_IP" -p "$((IPERF_PORT + i))" -C "$KCC" -t "$dur" \
            -J ${IPERF_EXTRA:-} > "$dir/iperf/flow$i.json" &
        pids+=($!)
    done
    for i in "${pids[@]}"; do wait "$i" || log "an iperf3 client failed (see $dir/iperf)"; done
    python3 "$REPO/scripts/merge_iperf.py" "$dir/iperf.json" "$dir"/iperf/flow*.json ||
        log "could not merge iperf output"
}

# Bulk transfer through the bottleneck with a concurrent latency probe.
run_bulk() {  # run_bulk <dir> <label> <flows> <seconds> [extra swift args...]
    local dir="$1" label="$2" flows="$3" dur="$4"; shift 4
    log "bulk: $label flows=$flows ${dur}s -> $dir"
    begin_variant "$dir" "$label" "$@"
    echo "flows=$flows" >> "$dir/meta.txt"
    echo "duration_s=$dur" >> "$dir/meta.txt"
    echo "iperf_mode=$([[ -n "${IPERF_SINGLE:-}" ]] && echo single || echo per-flow)" >> "$dir/meta.txt"
    ensure_iperf_server "$flows"
    probe_server_start
    nstat_reset
    qmon_start
    probe_run "$dir" "$((dur + 1))"
    sleep 0.5
    iperf_clients "$dir" "$flows" "$dur"
    probe_collect "$dir"
    qmon_stop "$dir"
    nstat_save "$dir"
    probe_server_stop
    stop_swift
    sleep 1
}

# Synchronized incast rounds: N flows each send <bytes> to the receiver.
run_incast() {  # run_incast <dir> <label> <flows> <bytes> <rounds> [extra swift args...]
    local dir="$1" label="$2" flows="$3" bytes="$4" rounds="$5"; shift 5
    log "incast: $label N=$flows ${bytes}B x $rounds rounds -> $dir"
    begin_variant "$dir" "$label" "$@"
    printf 'flows=%s\nbytes=%s\nrounds=%s\n' "$flows" "$bytes" "$rounds" >> "$dir/meta.txt"
    "$WORKER" -p "$INCAST_PORT" -C "$KCC" </dev/null >/dev/null 2>"$dir/worker.log" &
    local wpid=$!
    sleep 0.5
    nstat_reset
    qmon_start
    local pre=""; [[ -n "${RX_NS:-}" ]] && pre="sudo ip netns exec $RX_NS"
    peer "sudo rm -f /tmp/gswift_incast.csv"
    # bash's time reports the aggregator's CPU (user + sys) against wall time:
    # near 100% means the single-threaded receiver application is the limit.
    peer "$pre bash -c 'time $AGG -s $SELF_IP:$INCAST_PORT -n $flows -b $bytes -r $rounds -g 2000 -w 5 \
          -o /tmp/gswift_incast.csv'" 2>"$dir/agg.log" || log "incast_agg failed (see agg.log)"
    scp -q -o BatchMode=yes "$PEER:/tmp/gswift_incast.csv" "$dir/incast.csv" || log "no incast data"
    qmon_stop "$dir"
    nstat_save "$dir"
    kill "$wpid" 2>/dev/null || true
    wait "$wpid" 2>/dev/null || true
    stop_swift
    sleep 1
}

# Open-loop RPC workload (tools/incast/rpc_load on the receiver, incast_worker
# here as the server, so responses cross the bottleneck).
RPC_LOAD="$REPO/tools/incast/rpc_load"
run_rpc() {  # run_rpc <dir> <label> <cdf> <load> <seconds> [extra swift args...]
    local dir="$1" label="$2" cdf="$3" load="$4" dur="$5"; shift 5
    log "rpc: $label $(basename "$cdf") load=$load ${dur}s -> $dir"
    begin_variant "$dir" "$label" "$@"
    printf 'workload=%s\nload=%s\nduration_s=%s\nconns=%s\n' \
        "$(basename "$cdf" .cdf)" "$load" "$dur" "${RPC_CONNS:-128}" >> "$dir/meta.txt"
    "$WORKER" -p "$INCAST_PORT" -C "$KCC" </dev/null >/dev/null 2>"$dir/worker.log" &
    local wpid=$!
    sleep 0.5
    nstat_reset
    qmon_start
    local c0 p0; c0="$(head -1 /proc/stat)"; p0="$(peer head -1 /proc/stat)"
    local rate_bps
    rate_bps="$(python3 -c "import re,sys; m=re.match(r'([0-9.]+)([gmk]?)bit','$BN_RATE'.lower()); print(float(m[1])*{'g':1e9,'m':1e6,'k':1e3,'':1}[m[2]])")"
    local pre=""; [[ -n "${RX_NS:-}" ]] && pre="sudo ip netns exec $RX_NS"
    # In the netns the client runs as root, and fs.protected_regular stops even
    # root from reopening another user's file in /tmp: remove it first.
    peer "sudo rm -f /tmp/gswift_rpc.csv"
    peer "$pre $RPC_LOAD -s $SELF_IP:$INCAST_PORT -c ${RPC_CONNS:-128} -l $load -R $rate_bps \
          -f $cdf -t $dur -w 1 -S ${REP:-1} -o /tmp/gswift_rpc.csv" 2>"$dir/rpc.log" ||
        log "rpc_load failed (see rpc.log)"
    printf '%s\n%s\n' "$c0" "$(head -1 /proc/stat)" > "$dir/cpu_sender.txt"
    printf '%s\n%s\n' "$p0" "$(peer head -1 /proc/stat)" > "$dir/cpu_receiver.txt"
    printf 'ncpu_sender=%s\nncpu_receiver=%s\n' "$(nproc)" "$(peer nproc)" >> "$dir/meta.txt"
    scp -q -o BatchMode=yes "$PEER:/tmp/gswift_rpc.csv" "$dir/rpc.csv" || log "no rpc data"
    qmon_stop "$dir"
    nstat_save "$dir"
    kill "$wpid" 2>/dev/null || true
    wait "$wpid" 2>/dev/null || true
    stop_swift
    sleep 1
}
