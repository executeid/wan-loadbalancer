#!/bin/sh
# ============================================================
# Captive Portal Auto-Login - v2.3
# Target : FreshTomato (BusyBox mips/arm)
# Runs   : scheduler every 1 minute
# Notes  : BusyBox-safe; lock-guarded; connectivity = real 204
#          status line (NOT wget exit code, because captive
#          portals intercept generate_204 with HTTP 200); short
#          timeouts so a full run stays under 60s even when the
#          portal / Internet is down.
# ============================================================

# --------------------
# Accounts : user:pass (one per line)
# --------------------
ACCOUNTS="
user1@example.edu:password1
user2@example.edu:password2
"

# ====================
# Constants
# ====================
CHECK_URL="http://www.gstatic.com/generate_204"
LOGIN_URL="https://captive.example.edu:8009/index.php?zone=misc"
ORIGIN="https://captive.example.edu"
UA="Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
LOCK="/tmp/captive.lock"
T_CONN=4          # connectivity check timeout
T_LOGIN=6         # login POST timeout

# ====================
# Single-instance lock (prevents 60s scheduler overlap)
# ====================
if [ -e "$LOCK" ]; then
    # stale lock safety: if the pid in the lock is gone, remove it
    OLD=$(cat "$LOCK" 2>/dev/null)
    if [ -n "$OLD" ] && kill -0 "$OLD" 2>/dev/null; then
        exit 0
    fi
    rm -f "$LOCK"
fi
trap 'rm -f "$LOCK"' EXIT INT TERM
echo $$ > "$LOCK"

# ====================
# Prepare account list
# ====================
ACCOUNT_LIST=$(printf "%s\n" "$ACCOUNTS" | sed '/^$/d')
MAX_ATTEMPTS=$(printf "%s\n" "$ACCOUNT_LIST" | wc -l)

# ====================
# Minimal URL-encode for POST values (space, &, +, =, %, #)
# ====================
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

# ====================
# Connectivity : must see the REAL 204 from Google.
#   Captive portals may intercept generate_204 and answer
#   HTTP/1.1 200, so wget's exit code is NOT a valid signal.
#   We require the exact "HTTP/1.1 204" status line instead.
# ====================
check_connectivity() {
    wget -S -O /dev/null -T "$T_CONN" "$CHECK_URL" 2>&1 \
        | grep -q "HTTP/1.1 204"
}

# ====================
# Perform login POST
# ====================
perform_login() {
    USERNAME="$1"
    PASSWORD="$2"

    DATA="auth_user=$(urlenc "$USERNAME")&auth_pass=$(urlenc "$PASSWORD")&redirurl=&accept=Login"

    wget -q -O - -T "$T_LOGIN" \
        --no-check-certificate \
        --header="Content-Type: application/x-www-form-urlencoded" \
        --header="Origin: ${ORIGIN}" \
        --header="Referer: ${LOGIN_URL}" \
        -U "$UA" \
        --post-data="$DATA" \
        "$LOGIN_URL" 2>/dev/null
}

# ====================
# Main login routine
# ====================
login() {
    if check_connectivity; then
        echo "Internet Available"
        logger -t captive-service -p daemon.info "Internet available"
        return 0
    fi

    echo "$(date '+%F %T') Internet blocked, trying to log in"
    logger -t captive-service -p daemon.warn "Internet unavailable, trying to log in captive portal"

    SUCCESS=0
    ATTEMPTS=0

    while [ "$ATTEMPTS" -lt "$MAX_ATTEMPTS" ]; do
        ACCOUNT=$(printf "%s\n" "$ACCOUNT_LIST" | sed -n "$((ATTEMPTS + 1))p")
        USERNAME="${ACCOUNT%%:*}"
        PASSWORD="${ACCOUNT#*:}"

        echo "Attempting login with account : $USERNAME (attempt: $((ATTEMPTS + 1))/$MAX_ATTEMPTS)"
        logger -t captive-service -p daemon.warn "Attempting login : $USERNAME ($((ATTEMPTS + 1))/$MAX_ATTEMPTS)"

        RESPONSE="$(perform_login "$USERNAME" "$PASSWORD")"

        case "$RESPONSE" in
            *"already logged in 3 times"*)
                echo "$USERNAME : Login limit reached. Trying next account"
                logger -t captive-service -p daemon.err "$USERNAME : Login limit reached"
                ;;
            *[Ii]nvalid[Cc]redential*)
                echo "$USERNAME : Login failed. Wrong credentials. Trying next account"
                logger -t captive-service -p daemon.err "$USERNAME : Wrong credentials"
                ;;
            "")
                # Empty response => portal host unreachable / timeout.
                echo "$USERNAME : Portal unreachable (no response). Stopping."
                logger -t captive-service -p daemon.err "$USERNAME : Portal unreachable, aborting"
                break
                ;;
            *)
                # Got some response; verify real connectivity.
                sleep 1
                if check_connectivity; then
                    echo "$USERNAME : Captive Portal Login success!"
                    logger -t captive-service -p daemon.notice "$USERNAME : Captive Portal Login success"
                    SUCCESS=1
                    break
                else
                    echo "$USERNAME : Logged in but Internet still unavailable. Trying next account"
                    logger -t captive-service -p daemon.err "$USERNAME : Logged in but still offline"
                fi
                ;;
        esac

        ATTEMPTS=$((ATTEMPTS + 1))
    done

    if [ "$SUCCESS" -eq 0 ]; then
        echo "All accounts failed. No Internet access."
        logger -t captive-service -p daemon.err "All accounts failed, no Internet access"
    fi

    return 0
}

# ====================
# Main
# ====================
login
exit 0
EOF