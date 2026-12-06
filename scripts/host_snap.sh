#!/usr/bin/env bash
# Print host counters for one snapshot (used by host_snap in common.sh).
IF="$(ip -br addr | awk '$3 ~ /^10\.10\.1\./ {print $1; exit}')"
echo "== time $(date +%s.%N)"
echo "== stat";    grep '^cpu' /proc/stat
echo "== softnet"; cat /proc/net/softnet_stat
echo "== irq";     grep -E 'mlx5_comp|mlx5_async' /proc/interrupts
echo "== ethtool"; ethtool -S "$IF" 2>/dev/null |
    grep -E 'rx_out_of_buffer|rx_discards|tx_queue_dropped|_packets_phy|_bytes_phy|pause'
echo "== qdisc";   tc -s qdisc show dev "$IF"
