#!/bin/bash
# ============================================================
# Self-Check Test Suite for wan-lb-v2
# ============================================================

set -euo pipefail

PASS=0
FAIL=0

assert_eq() {
    local expected="$1"
    local actual="$2"
    local msg="$3"
    if [ "$expected" = "$actual" ]; then
        PASS=$((PASS + 1))
    else
        echo "FAIL: $msg (expected: '$expected', got: '$actual')" >&2
        FAIL=$((FAIL + 1))
    fi
}

# 1. Syntax check all bash scripts
for script in wan-lb-v2/scripts/*.sh; do
    if bash -n "$script"; then
        PASS=$((PASS + 1))
    else
        echo "FAIL: Syntax error in $script" >&2
        FAIL=$((FAIL + 1))
    fi
done

# 2. Test URL encoding in captive-wan-lb.sh
eval "$(sed -n '/^urlenc() {/,/^}/p' wan-lb-v2/scripts/captive-wan-lb.sh)"

assert_eq "user%20name" "$(urlenc 'user name')" "urlenc space"
assert_eq "pass%26word%3D123" "$(urlenc 'pass&word=123')" "urlenc ampersand and equals"
assert_eq "tag%231" "$(urlenc 'tag#1')" "urlenc hash"

# 3. Test nftables pool generation in captive-wan-lb.sh
eval "$(sed -n '/^update_nftables_pool() {/,/^} # end update_nftables_pool/p' wan-lb-v2/scripts/captive-wan-lb.sh | sed 's/echo "$nft_rules" | nft -f - 2>\/dev\/null || true/echo "$nft_rules"/')"

assert_eq "flush chain ip wan_lb flow_dispatch
flush chain ip wan_lb dns_dispatch
table ip wan_lb {
    chain flow_dispatch {
        drop
    }
    chain dns_dispatch {
        drop
    }
}" "$(update_nftables_pool)" "Empty pool drops"

assert_eq "flush chain ip wan_lb flow_dispatch
flush chain ip wan_lb dns_dispatch
table ip wan_lb {
    chain flow_dispatch {
        meta mark set 101
    }
    chain dns_dispatch {
        meta mark set 101 ct mark set 101 accept
    }
}" "$(update_nftables_pool 101)" "Single WAN pool"

assert_eq "flush chain ip wan_lb flow_dispatch
flush chain ip wan_lb dns_dispatch
table ip wan_lb {
    chain flow_dispatch {
        meta mark set jhash ip saddr . ip daddr . meta l4proto . th sport . th dport mod 2 map { 0 : 101, 1 : 102 }
    }
    chain dns_dispatch {
        meta mark set 101 ct mark set 101 accept
    }
}" "$(update_nftables_pool 101 102)" "Dual WAN pool"

assert_eq "flush chain ip wan_lb flow_dispatch
flush chain ip wan_lb dns_dispatch
table ip wan_lb {
    chain flow_dispatch {
        meta mark set jhash ip saddr . ip daddr . meta l4proto . th sport . th dport mod 3 map { 0 : 101, 1 : 103, 2 : 104 }
    }
    chain dns_dispatch {
        meta mark set 101 ct mark set 101 accept
    }
}" "$(update_nftables_pool 101 103 104)" "Evicted WAN pool"

# 4. Retry backoff grows to RETRY_MIN then clamps at RETRY_MAX
eval "$(sed -n '/^RETRY_MIN=/,/^declare -A RETRY_DELAY/p' wan-lb-v2/scripts/captive-wan-lb.sh)"

next_delay() {
    local d=$1
    local n=$(( d * 2 ))
    [ "$n" -lt "$RETRY_MIN" ] && n="$RETRY_MIN"
    [ "$n" -gt "$RETRY_MAX" ] && n="$RETRY_MAX"
    echo "$n"
}

assert_eq "30" "$(next_delay 0)" "backoff first attempt uses RETRY_MIN"
assert_eq "60" "$(next_delay 30)" "backoff doubles"
assert_eq "120" "$(next_delay 60)" "backoff reaches cap"
assert_eq "120" "$(next_delay 120)" "backoff clamps at RETRY_MAX"

# 5. Drift detection: nftables reload must not leave the pool stuck on `drop`
eval "$(sed -n '/^pool_needs_apply() {/,/^}/p' wan-lb-v2/scripts/captive-wan-lb.sh)"

PLACEHOLDER='table ip wan_lb {
	chain flow_dispatch {
		drop
	}
}'
LIVE='table ip wan_lb {
	chain flow_dispatch {
		meta mark set jhash ip saddr . ip daddr . meta l4proto . th sport . th dport mod 2 map { 0 : 101, 1 : 102 }
	}
}'

current_active_marks=(101 102)
if pool_needs_apply "$PLACEHOLDER"; then PASS=$((PASS + 1)); else echo "FAIL: placeholder chain must trigger re-apply" >&2; FAIL=$((FAIL + 1)); fi
if pool_needs_apply "$LIVE"; then echo "FAIL: live chain must not trigger re-apply" >&2; FAIL=$((FAIL + 1)); else PASS=$((PASS + 1)); fi

current_active_marks=()
if pool_needs_apply "$PLACEHOLDER"; then echo "FAIL: empty pool already drop, no re-apply needed" >&2; FAIL=$((FAIL + 1)); else PASS=$((PASS + 1)); fi

echo "Self-check completed: $PASS passed, $FAIL failed."
[ "$FAIL" -eq 0 ]
