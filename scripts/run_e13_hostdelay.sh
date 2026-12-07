#!/usr/bin/env bash
# E13: is the load-dependent RTT inherent to the hosts or added by the
# emulated bottleneck, and why does it grow with rate?
#
# Bulk flows at a fixed offered rate (iperf3 -b), Swift with an unreachable
# target so the window never limits the flow: the module's RTT samples then
# measure the path at that rate. Each run records per-CPU time, softnet and
# NIC counters on both hosts (host_snap).
#
#   CONFIGS="nobn:1:3G:none ifb:1:3G:none" ./scripts/run_e13_hostdelay.sh
#
# CONFIGS entries are <bn>:<flows>:<rate|max>:<knob>
#   bn    nobn | ifb | veth
#   knob  none        defaults
#         rxfreqMHZ   cap every receiver core at MHZ (e.g. rxfreq1500)
#         txfreqMHZ   cap every sender core at MHZ
#         pin         receiver NIC interrupts on core $IRQ_CPU, iperf3 server free
#         coloc       ... and the iperf3 server pinned to the same core
#         split       ... and the iperf3 server pinned to core $APP_CPU
#         gso16k      sender gso_max_size 16 KB (smaller TSO bursts)
#         rxhog       a CPU-bound process pinned to the receiver's IRQ core
#         rxgrooff    receiver GRO off (per-packet receive processing)
# CAP=1 adds header captures on both hosts (tx/rx.pcap, decomp.py), and
# HWTS=1 a second capture per host with NIC hardware timestamps
# (tx_hw/rx_hw.pcap, hwts.py); phc2sys keeps each NIC clock on system time.

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib_runs.sh"
check_env
DUR="${DUR:-6}"
REPS="${REPS:-1}"
CONFIGS="${CONFIGS:-nobn:1:3G:none}"
TARGET="${TARGET:-100000}"
TRACE_EVERY="${TRACE_EVERY:-4}"
TAG="${TAG:-}"
CAP="${CAP:-0}"
HWTS="${HWTS:-0}"
SOFTIRQ="${SOFTIRQ:-0}"   # 1: bpftrace NET_RX softirq time per CPU on both hosts
IRQ_CPU="${IRQ_CPU:-2}"
APP_CPU="${APP_CPU:-10}"
CAP_FILTER="tcp portrange $IPERF_PORT-$((IPERF_PORT + IPERF_PORT_SPAN - 1))"
RIF='$(ip -br addr | awk "\$3 ~ /^10\\.10\\.1\\./ {print \$1; exit}")'

# ---------- knobs ----------
set_freq() {  # set_freq local|peer MHZ|max
    local where="$1" f="$2" cmd
    cmd="for c in /sys/devices/system/cpu/cpu[0-9]*/cpufreq; do
           if [ $f = max ]; then cat \$c/cpuinfo_max_freq; else echo $((${f/max/0} * 1000)); fi |
             sudo tee \$c/scaling_max_freq >/dev/null; done"
    if [[ "$where" == local ]]; then bash -c "$cmd"; else peer "$cmd"; fi
}
irq_pin() {  # receiver: all experiment-NIC completion IRQs on IRQ_CPU
    peer "sudo systemctl stop irqbalance 2>/dev/null; IF=$RIF;
          for i in \$(grep -E \"mlx5_comp.*\$(ethtool -i \$IF | awk '/bus-info/ {print \$2}')\" /proc/interrupts | cut -d: -f1); do
              echo $IRQ_CPU | sudo tee /proc/irq/\$i/smp_affinity_list >/dev/null; done"
}
irq_unpin() { peer "sudo systemctl start irqbalance 2>/dev/null" || true; }
restart_iperf() {  # restart_iperf [cpu]  (servers pinned to cpu when given)
    local ts=""; [[ -n "${1:-}" ]] && ts="taskset -c $1"
    peer "sudo pkill -x iperf3 2>/dev/null; sleep 0.3;
          for p in \$(seq $IPERF_PORT $((IPERF_PORT + 15))); do $ts iperf3 -s -D -p \$p; done"
}
hog_start() { peer "nohup taskset -c $IRQ_CPU sh -c 'while :; do :; done' </dev/null >/dev/null 2>&1 & echo \$! > /tmp/gswift_hog.pid"; }
hog_stop()  { peer 'kill $(cat /tmp/gswift_hog.pid 2>/dev/null) 2>/dev/null; rm -f /tmp/gswift_hog.pid' || true; }

knob_up() {
    case "$1" in
        none) ;;
        rxfreq*) set_freq peer "${1#rxfreq}" ;;
        txfreq*) set_freq local "${1#txfreq}" ;;
        pin)   irq_pin; restart_iperf ;;
        coloc) irq_pin; restart_iperf "$IRQ_CPU" ;;
        split) irq_pin; restart_iperf "$APP_CPU" ;;
        gso16k) sudo ip link set dev "$IFACE" gso_max_size 16384 ;;
        rxhog) irq_pin; restart_iperf "$APP_CPU"; hog_start ;;
        rxgrooff) peer "IF=$RIF; sudo ethtool -K \$IF gro off" ;;
        *) die "unknown knob $1" ;;
    esac
}
knob_down() {
    case "$1" in
        rxfreq*) set_freq peer max ;;
        txfreq*) set_freq local max ;;
        pin|coloc|split) irq_unpin; restart_iperf ;;
        gso16k) sudo ip link set dev "$IFACE" gso_max_size 65536 ;;
        rxhog) hog_stop; irq_unpin; restart_iperf ;;
        rxgrooff) peer "IF=$RIF; sudo ethtool -K \$IF gro on" ;;
    esac
}

# ---------- captures ----------
PHC_UP=0
phc_up() {
    (( HWTS )) || return 0
    sudo pkill -x phc2sys 2>/dev/null || true
    peer 'sudo pkill -x phc2sys 2>/dev/null' || true
    for where in local peer; do
        local c="sudo hwstamp_ctl -i \$IF -r 1 -t 1 >/dev/null 2>&1;
                 nohup sudo phc2sys -s CLOCK_REALTIME -c \$IF -O 0 -m -R 8 </dev/null >/tmp/gswift_phc2sys.log 2>&1 &"
        if [[ "$where" == local ]]; then IF="$IFACE" bash -c "$c"; else peer "IF=$RIF; $c"; fi
    done
    PHC_UP=1
    sleep 5
}
phc_down() {
    (( PHC_UP )) || return 0
    sudo pkill -x phc2sys 2>/dev/null || true
    peer 'sudo pkill -x phc2sys 2>/dev/null' || true
}
cap_start() {  # cap_start <dir>
    (( CAP || HWTS )) || return 0
    local hw="" ; peer "sudo rm -f /tmp/gswift_rx.pcap /tmp/gswift_rx_hw.pcap"
    sudo tcpdump -i "$IFACE" -s 96 -B 262144 -n --time-stamp-precision=nano \
        -w "$1/tx.pcap" "$CAP_FILTER" </dev/null >"$1/tcpdump_tx.log" 2>&1 &
    peer "IF=$RIF; nohup sudo tcpdump -i \$IF -s 96 -B 262144 -n --time-stamp-precision=nano \
          -w /tmp/gswift_rx.pcap '$CAP_FILTER' </dev/null >/tmp/gswift_tcpdump_rx.log 2>&1 &"
    if (( HWTS )); then
        sudo tcpdump -i "$IFACE" -s 96 -B 262144 -n -j adapter_unsynced --time-stamp-precision=nano \
            -w "$1/tx_hw.pcap" "$CAP_FILTER" </dev/null >"$1/tcpdump_tx_hw.log" 2>&1 &
        peer "IF=$RIF; nohup sudo tcpdump -i \$IF -s 96 -B 262144 -n -j adapter_unsynced \
              --time-stamp-precision=nano -w /tmp/gswift_rx_hw.pcap '$CAP_FILTER' \
              </dev/null >/tmp/gswift_tcpdump_rx_hw.log 2>&1 &"
    fi
    sleep 1.5
}
cap_stop() {  # cap_stop <dir>
    (( CAP || HWTS )) || return 0
    sudo pkill -INT -x tcpdump 2>/dev/null || true
    peer 'sudo pkill -INT -x tcpdump 2>/dev/null; sleep 1' || true
    sleep 1
    scp -q -o BatchMode=yes "$PEER:/tmp/gswift_rx.pcap" "$1/rx.pcap" || log "no rx capture"
    peer "cat /tmp/gswift_tcpdump_rx*.log" > "$1/tcpdump_rx.log" 2>&1 || true
    if (( HWTS )); then
        scp -q -o BatchMode=yes "$PEER:/tmp/gswift_rx_hw.pcap" "$1/rx_hw.pcap" || log "no rx hw capture"
        tail -5 /tmp/gswift_phc2sys.log > "$1/phc2sys_tx.log" 2>&1 || true
        peer "tail -5 /tmp/gswift_phc2sys.log" > "$1/phc2sys_rx.log" 2>&1 || true
    fi
}

# ---------- bottleneck kinds ----------
veth_down() { peer "sudo $REPO/scripts/rxns.sh unshape" >/dev/null 2>&1 || true; }
bn_set() {
    export RX_NS="" PEER_IP=10.10.1.2 QMON_DEV=ifb0
    case "$1" in
        nobn) BN_KIND=ifb bn_down; veth_down; export BN_KIND=none ;;
        ifb)  veth_down; export BN_KIND=ifb; bn_up ;;
        veth) BN_KIND=ifb bn_down; peer "sudo $REPO/scripts/rxns.sh shape $BN_RATE $BN_LIMIT $BN_ECN_US" >/dev/null
              export RX_NS=rx PEER_IP=10.10.2.2 QMON_DEV=vh BN_KIND=veth ;;
        *) die "unknown bottleneck $1" ;;
    esac
}

CUR_KNOB=none
trap 'knob_down "$CUR_KNOB"; hog_stop; cap_stop /tmp >/dev/null 2>&1; phc_down; veth_down; cleanup_all' EXIT
if grep -q veth <<< "$CONFIGS"; then
    peer "sudo $REPO/scripts/rxns.sh up" >/dev/null
    sudo ip route replace 10.10.2.0/24 via 10.10.1.2 dev "$IFACE" quickack 1
fi
phc_up

for REP in $(rep_list); do
    for cfg in $CONFIGS; do
        IFS=: read -r bn flows rate knob <<< "$cfg"
        knob="${knob:-none}"
        bn_set "$bn"
        CUR_KNOB="$knob"; knob_up "$knob"
        if [[ "$rate" == max ]]; then extra=""; else
            extra="-b $(python3 -c "print(int(float('${rate%G}') * 1000 / $flows))")M"; fi
        d="$(run_dir e13_hostdelay "$bn-n$flows-$rate-$knob$TAG$(rep_suffix "$REP")")"
        cap_start "$d"
        # Snapshots every second for the whole run; the analysis keeps the
        # intervals where the NIC byte counters show the flow at full rate.
        mkdir -p "$d/snaps"
        ( for i in $(seq -w 0 $((DUR + 8))); do host_snap "$d/snaps" "$i"; sleep 0.9; done ) &
        snap_pid=$!
        bt_pids=""
        if (( SOFTIRQ )); then
            # Starts after setup (about 3 s into run_bulk) and stops before
            # the flow ends; per-packet cost does not depend on the window.
            ( sleep 3.5; sudo timeout -s INT $((DUR - 2)) bpftrace -q "$REPO/scripts/softirq.bt" \
                > "$d/softirq_tx.txt" 2>&1 ) &
            bt_pids="$!"
            peer "sleep 3.5; sudo timeout -s INT $((DUR - 2)) bpftrace -q $REPO/scripts/softirq.bt" \
                > "$d/softirq_rx.txt" 2>&1 &
            bt_pids+=" $!"
        fi
        IPERF_EXTRA="$extra" run_bulk "$d" swift "$flows" "$DUR" \
            --base-target "$TARGET" --trace-every "$TRACE_EVERY"
        kill "$snap_pid" 2>/dev/null || true
        # shellcheck disable=SC2086
        wait "$snap_pid" $bt_pids 2>/dev/null || true
        cap_stop "$d"
        printf 'bottleneck=%s\noffered=%s\nknob=%s\ncapture=%s\nhwts=%s\n' \
            "$bn" "$rate" "$knob" "$CAP" "$HWTS" >> "$d/meta.txt"
        knob_down "$knob"; CUR_KNOB=none
    done
done
bn_set nobn
log "E13 done"
