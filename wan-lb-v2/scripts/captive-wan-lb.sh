#!/bin/bash
# ============================================================
# Multi-Interface Captive Portal Auto-Login & Dynamic Pool Manager
# Immediate dead-WAN withdrawal & Conntrack state eviction
# Runs   : captive.service (daemon loop, Type=simple)
# Config : /etc/captive.conf (mode 0600)
# ============================================================

set -u

# --------------------
# Defaults (overridden by /etc/captive.conf)
# --------------------
INTERFACES="ens161 ens193 ens224 ens256"
WAN_TABLE_BASE=101

ACCOUNTS="
user1@example.net:password1
"

CHECK_URL="http://www.gstatic.com/generate_204"
LOGIN_URL="https://portal.example.net:8009/index.php?zone=misc"
ORIGIN="https://portal.example.net:8009"
UA="Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
DELAY=15
CONNECT_TIMEOUT=5
MAX_TIME=10
ACCOUNT_INDEX=0
LAST_ACTIVE_SIG=""

# --------------------
# Load external config
# --------------------
CONFIG_FILE="/etc/captive.conf"
if [ -f "$CONFIG_FILE" ]; then
    # shellcheck source=/dev/null
    . "$CONFIG_FILE"
fi

trap 'echo "captive-wan-lb: received stop signal, exiting"; exit 0' SIGTERM SIGINT

urlenc() {
    printf '%s' "$1" \
        | sed -e 's/%/%25/g' \
              -e 's/ /%20/g' \
              -e 's/&/%26/g' \
              -e 's/+/%2B/g' \
              -e 's/</%3C/g' \
              -e 's/>/%3E/g' \
              -e 's/=/%3D/g' \
              -e 's/#/%23/g'
}

check_connectivity() {
    local iface="$1"
    local code
    code=$(curl -s -o /dev/null -w "%{http_code}" \
        --connect-timeout "$CONNECT_TIMEOUT" \
        --max-time "$MAX_TIME" \
        --interface "$iface" \
        "$CHECK_URL" 2>/dev/null || echo "000")

    [ "$code" = "204" ]
}

perform_login() {
    local iface="$1"
    local user="$2"
    local pass="$3"
    local data="auth_user=$(urlenc "$user")&auth_pass=$(urlenc "$pass")&redirurl=&accept=Login"

    curl -k -s \
        --connect-timeout "$CONNECT_TIMEOUT" \
        --max-time "$MAX_TIME" \
        --interface "$iface" \
        -X POST "$LOGIN_URL" \
        -H "Content-Type: application/x-www-form-urlencoded" \
        -H "Origin: ${ORIGIN}" \
        -H "Referer: ${LOGIN_URL}" \
        -A "$UA" \
        --data "$data" 2>/dev/null
}

flush_dead_conntrack() {
    local mark="$1"
    if command -v conntrack >/dev/null 2>&1; then
        conntrack -D -m "$mark" >/dev/null 2>&1 || true
    elif [ -x /usr/sbin/conntrack ]; then
        /usr/sbin/conntrack -D -m "$mark" >/dev/null 2>&1 || true
    fi
}

login_iface() {
    local iface="$1"
    local account_list
    account_list=$(printf "%s\n" "$ACCOUNTS" | sed '/^[[:space:]]*$/d')
    local max_attempts
    max_attempts=$(printf "%s\n" "$account_list" | wc -l)

    echo "[$iface] Internet blocked, attempting login..."
    logger -t captive-service -p daemon.warn "[$iface] Internet blocked, attempting login"

    local attempts=0
    while [ "$attempts" -lt "$max_attempts" ]; do
        local account
        account=$(printf "%s\n" "$account_list" | sed -n "$(( (ACCOUNT_INDEX % max_attempts) + 1 ))p")
        local user="${account%%:*}"
        local pass="${account#*:}"

        ACCOUNT_INDEX=$((ACCOUNT_INDEX + 1))
        attempts=$((attempts + 1))

        [ -z "$user" ] && continue

        echo "[$iface] Trying account: $user"
        local resp
        resp="$(perform_login "$iface" "$user" "$pass")"

        if [ -z "$resp" ]; then
            echo "[$iface] $user: portal unreachable (no response)"
            logger -t captive-service -p daemon.err "[$iface] $user: portal unreachable"
            break
        fi

        if echo "$resp" | grep -q "already logged in 3 times"; then
            echo "[$iface] $user: login limit reached"
        elif echo "$resp" | grep -iq "invalid credential\|login failed"; then
            echo "[$iface] $user: wrong credentials"
        else
            sleep 1
            if check_connectivity "$iface"; then
                echo "[$iface] $user: login success, internet restored"
                logger -t captive-service -p daemon.notice "[$iface] $user: login success"
                return 0
            fi
        fi
    done

    echo "[$iface] All accounts failed. WAN remains inactive."
    logger -t captive-service -p daemon.err "[$iface] All accounts failed"
    return 1
}

# ponytail: consistent 5-tuple hash keeps each flow on the same WAN across conntrack expiry
# (QUIC/UDP tunnels break if the source IP changes mid-session). Upgrade to weighted hash when capacities differ.
update_nftables_pool() {
    local marks=("$@")
    local count="${#marks[@]}"

    local nft_rules="flush chain ip wan_lb flow_dispatch
flush chain ip wan_lb dns_dispatch
table ip wan_lb {
    chain flow_dispatch {
"
    if [ "$count" -eq 0 ]; then
        nft_rules+="        drop
    }
    chain dns_dispatch {
        drop
    }
}"
    elif [ "$count" -eq 1 ]; then
        nft_rules+="        meta mark set ${marks[0]}
    }
    chain dns_dispatch {
        meta mark set ${marks[0]} ct mark set ${marks[0]} accept
    }
}"
    else
        local map_body=""
        for i in "${!marks[@]}"; do
            [ -n "$map_body" ] && map_body+=", "
            map_body+="${i} : ${marks[$i]}"
        done
        nft_rules+="        meta mark set jhash ip saddr . ip daddr . meta l4proto . th sport . th dport mod ${count} map { ${map_body} }
    }
    chain dns_dispatch {
        meta mark set ${marks[0]} ct mark set ${marks[0]} accept
    }
}"
    fi

    echo "$nft_rules" | nft -f - 2>/dev/null || true
} # end update_nftables_pool

# Sync routing tables on start
if [ -x /usr/local/bin/wan-routing.sh ]; then
    /usr/local/bin/wan-routing.sh init || true
fi

echo "captive-wan-lb: service started (interfaces: $INTERFACES, interval: ${DELAY}s)"

current_active_marks=()

# Require N consecutive probe failures before eviction, so one lost probe cannot kill live sessions.
FAIL_THRESHOLD="${FAIL_THRESHOLD:-3}"
declare -A FAIL_COUNT=()

# Upstream may block a WAN for ~10 min after policy hits. Keep retrying forever, but back off
# login attempts so portal accounts are not locked out by a 15s retry loop.
RETRY_MIN="${RETRY_MIN:-30}"
RETRY_MAX="${RETRY_MAX:-120}"
declare -A NEXT_RETRY=()
declare -A RETRY_DELAY=()

sync_and_apply_pool() {
    local force="${1:-0}"
    local new_sig="${current_active_marks[*]:-}"
    if [ "$force" -eq 1 ] || [ "$new_sig" != "$LAST_ACTIVE_SIG" ]; then
        LAST_ACTIVE_SIG="$new_sig"
        update_nftables_pool "${current_active_marks[@]}"
        echo "captive-wan-lb: active WAN pool updated -> [${new_sig}] (count: ${#current_active_marks[@]})"
        logger -t captive-service -p daemon.notice "Active WAN pool updated: [${new_sig}]"
    fi
}

# A reload of /etc/nftables.conf (package upgrade, `nftables.service reload`, manual
# `nft -f`) resets flow_dispatch to the generated placeholder `drop`, which stops all
# client traffic until some WAN state changes. Detect that drift and re-apply.
# Returns 0 when the live chain does not match the intended pool.
pool_needs_apply() {
    local cur="${1:-}"
    [ -z "$cur" ] && cur=$(nft list chain ip wan_lb flow_dispatch 2>/dev/null || true)
    if [ "${#current_active_marks[@]}" -eq 0 ]; then
        printf '%s' "$cur" | grep -qE '^[[:space:]]*drop' && return 1
        return 0
    fi
    printf '%s' "$cur" | grep -q 'meta mark set' && return 1
    return 0
}

while true; do
    idx=0
    for iface in $INTERFACES; do
        mark=$(( WAN_TABLE_BASE + idx ))
        idx=$(( idx + 1 ))

        if check_connectivity "$iface"; then
            FAIL_COUNT["$mark"]=0

            # Interface healthy: ensure mark in active list
            found=0
            if [ "${#current_active_marks[@]}" -gt 0 ]; then
                for m in "${current_active_marks[@]}"; do
                    if [ "$m" -eq "$mark" ]; then
                        found=1
                        break
                    fi
                done
            fi
            if [ "$found" -eq 0 ]; then
                current_active_marks+=("$mark")
                sync_and_apply_pool
            fi

            # Sync table route
            if [ -x /usr/local/bin/wan-routing.sh ]; then
                /usr/local/bin/wan-routing.sh sync "$iface" "$mark" >/dev/null 2>&1 || true
            fi
        else
            FAIL_COUNT["$mark"]=$(( ${FAIL_COUNT["$mark"]:-0} + 1 ))
            if [ "${FAIL_COUNT["$mark"]}" -lt "$FAIL_THRESHOLD" ]; then
                echo "[$iface] Probe failed (${FAIL_COUNT["$mark"]}/$FAIL_THRESHOLD). Holding pool, no eviction yet."
                logger -t captive-service -p daemon.info "[$iface] Probe failed ${FAIL_COUNT["$mark"]}/$FAIL_THRESHOLD, holding"
                continue
            fi

            # Interface failed connectivity check: IMMEDIATELY isolate it
            echo "[$iface] Internet check failed (mark $mark). Evicting from active pool."
            logger -t captive-service -p daemon.warn "[$iface] Internet check failed. Evicting mark $mark."

            # 1. Remove mark from active pool immediately
            filtered_marks=()
            if [ "${#current_active_marks[@]}" -gt 0 ]; then
                for m in "${current_active_marks[@]}"; do
                    [ "$m" -ne "$mark" ] && filtered_marks+=("$m")
                done
            fi
            current_active_marks=("${filtered_marks[@]:-}")
            sync_and_apply_pool

            # 2. Back off login attempts while upstream still blocks this WAN, but never stop retrying
            NOW=$(date +%s)
            if [ "${NEXT_RETRY["$mark"]:-0}" -gt "$NOW" ]; then
                echo "[$iface] Waiting $(( NEXT_RETRY["$mark"] - NOW ))s before next login attempt (backoff)."
                continue
            fi

            # 3. Attempt login / account rotation while existing flows stay untouched
            if login_iface "$iface"; then
                FAIL_COUNT["$mark"]=0
                RETRY_DELAY["$mark"]=0
                unset 'NEXT_RETRY[$mark]'
                current_active_marks+=("$mark")
                sync_and_apply_pool
                if [ -x /usr/local/bin/wan-routing.sh ]; then
                    /usr/local/bin/wan-routing.sh sync "$iface" "$mark" >/dev/null 2>&1 || true
                fi
            else
                # 4. Only purge conntrack once the WAN is confirmed dead after login attempts
                flush_dead_conntrack "$mark"

                NEXT_DELAY=$(( ${RETRY_DELAY["$mark"]:-0} * 2 ))
                [ "$NEXT_DELAY" -lt "$RETRY_MIN" ] && NEXT_DELAY="$RETRY_MIN"
                [ "$NEXT_DELAY" -gt "$RETRY_MAX" ] && NEXT_DELAY="$RETRY_MAX"
                RETRY_DELAY["$mark"]="$NEXT_DELAY"
                NEXT_RETRY["$mark"]=$(( NOW + NEXT_DELAY ))
                echo "[$iface] Still blocked. Retrying login in ${NEXT_DELAY}s."
            fi
        fi
    done

    # Re-apply if something outside this script reset the dispatch chain
    if pool_needs_apply; then
        echo "captive-wan-lb: flow_dispatch drifted from intended pool, re-applying."
        logger -t captive-service -p daemon.warn "flow_dispatch drift detected, re-applying pool"
        sync_and_apply_pool 1
    fi

    sleep "$DELAY"
done
