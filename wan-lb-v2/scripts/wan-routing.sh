#!/bin/bash
# ============================================================
# WAN Policy Routing and Table Synchronizer
# Target VM: Client ens192 | WANs ens161, ens193, ens224, ens256
# Usage: wan-routing.sh [init | sync <iface> <table_id>]
# ============================================================

set -euo pipefail

SYSCTL_BIN="/sbin/sysctl"
[ -x "$SYSCTL_BIN" ] || SYSCTL_BIN="sysctl"

init_system() {
    $SYSCTL_BIN -q -w net.ipv4.ip_forward=1
    $SYSCTL_BIN -q -w net.ipv4.conf.all.rp_filter=2
    $SYSCTL_BIN -q -w net.ipv4.conf.default.rp_filter=2

    for dev in ens192 ens161 ens193 ens224 ens256; do
        if [ -d "/proc/sys/net/ipv4/conf/${dev}" ]; then
            $SYSCTL_BIN -q -w "net.ipv4.conf.${dev}.rp_filter=2"
        fi
    done
}

# ponytail: static table list 101-104. Upgrade to /etc/iproute2/rt_tables lookup when WANs dynamically scale.
sync_table() {
    local iface="$1"
    local table="$2"

    local ip gw
    ip=$(ip -4 -o addr show dev "$iface" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)
    gw=$(ip route show dev "$iface" 2>/dev/null | awk '/default/ {print $3}' | head -n1 || true)

    # 1. Base fwmark rule
    if ! ip rule show | grep -q "fwmark $(printf '0x%x' "$table") lookup $table"; then
        ip rule add fwmark "$table" table "$table" priority 10000 2>/dev/null || true
    fi

    # 2. Output interface rule for local socket binding (curl --interface)
    if ! ip rule show | grep -q "oif $iface lookup $table"; then
        ip rule add oif "$iface" table "$table" priority 10001 2>/dev/null || true
    fi

    # 3. Source IP rule
    if [ -n "$ip" ]; then
        if ! ip rule show | grep -q "from $ip lookup $table"; then
            ip rule add from "$ip" table "$table" priority 10002 2>/dev/null || true
        fi
    fi

    # 4. Table default route (onlink required when multiple WANs share same subnet/gateway)
    if [ -n "$gw" ]; then
        ip route replace default via "$gw" dev "$iface" table "$table" onlink
    else
        ip route flush table "$table" 2>/dev/null || true
    fi
}

cmd="${1:-init}"

case "$cmd" in
    init)
        init_system
        sync_table ens161 101
        sync_table ens193 102
        sync_table ens224 103
        sync_table ens256 104
        ;;
    sync)
        if [ $# -lt 3 ]; then
            echo "Usage: $0 sync <iface> <table_id>" >&2
            exit 1
        fi
        init_system
        sync_table "$2" "$3"
        ;;
    *)
        echo "Unknown command: $cmd" >&2
        exit 1
        ;;
esac
