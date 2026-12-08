#!/bin/sh
# ============================================================
# Captive Portal Auto-Login - v2.4
# Target : FreshTomato (BusyBox mips/arm)
# Runs   : 15s daemon loop (scheduler 1-minute watchdog)
# Notes  : BusyBox-safe; lock-guarded; connectivity = real 204
#          status line (NOT wget exit code, because captive
#          portals intercept generate_204 with HTTP 200);
#          rotates WAN MAC on portal-unreachable (never on
#          account limit/credential errors), with immediate
#          post-restart login and 30m cooldown after 5 failed
#          rotations.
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
UNREACHABLE_FILE="/tmp/captive.unreachable"
ROTATE_FAIL_FILE="/tmp/captive.rotate_fails"
COOLDOWN_FILE="/tmp/captive.cooldown_until"
CHECK_INTERVAL=15  # seconds between connectivity checks
MAX_UNREACHABLE=1  # consecutive portal-unreachable runs before WAN MAC rotation
MAX_ROTATE_FAILS=5 # failed rotations before 30m cooldown
COOLDOWN_SEC=1800  # 30 minutes
T_CONN=4           # connectivity check timeout
T_LOGIN=6          # login POST timeout
ROTATED_THIS_RUN=0
LAST_STATE=""

# ====================
# Single-instance lock (1-minute scheduler watchdog safe)
# ====================
if [ -e "$LOCK" ]; then
    OLD=$(cat "$LOCK" 2>/dev/null)
    if [ -n "$OLD" ] && kill -0 "$OLD" 2>/dev/null; then
        exit 0
    fi
    rm -f "$LOCK"
fi
trap 'kill $(jobs -p) 2>/dev/null; rm -f "$LOCK"; exit 0' EXIT INT TERM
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
# Generate random unicast locally-administered MAC (x2:xx:xx:xx:xx:xx)
# ====================
gen_mac() {
    awk -F- '{
        h = toupper($1 $2 $3)
        b1 = substr(h, 1, 1) "2"
        printf "%s:%s:%s:%s:%s:%s\n", b1, substr(h,3,2), substr(h,5,2), substr(h,7,2), substr(h,9,2), substr(h,11,2)
    }' /proc/sys/kernel/random/uuid
}

# ====================
# Rotate WAN MAC (RAM nvram only, no flash wear) and restart WAN
# ====================
rotate_wan_mac() {
    NEW_MAC="$(gen_mac)"
    if [ -n "$NEW_MAC" ]; then
        echo "$(date '+%F %T') Portal unreachable; rotating WAN MAC to $NEW_MAC"
        logger -t captive-service -p daemon.warn "Portal unreachable, rotating WAN MAC to $NEW_MAC and restarting WAN"
        nvram set wan_mac="$NEW_MAC"
        service wan restart
        sleep 3
        login
    fi
}

# ====================
# Connectivity : must see the REAL 204 from Google.
# ====================
check_connectivity() {
    wget -S -O /dev/null -T "$T_CONN" "$CHECK_URL" 2>&1 \
        | grep -q "HTTP/1.1 204"
}

# ====================
# Perform login POST (retries once after 2s if empty to confirm unreachable)
# ====================
perform_login() {
    USERNAME="$1"
    PASSWORD="$2"

    DATA="auth_user=$(urlenc "$USERNAME")&auth_pass=$(urlenc "$PASSWORD")&redirurl=&accept=Login"

    OUT=$(wget -q -O - -T "$T_LOGIN" \
        --no-check-certificate \
        --header="Content-Type: application/x-www-form-urlencoded" \
        --header="Origin: ${ORIGIN}" \
        --header="Referer: ${LOGIN_URL}" \
        -U "$UA" \
        --post-data="$DATA" \
        "$LOGIN_URL" 2>/dev/null)

    if [ -z "$OUT" ]; then
        sleep 2
        OUT=$(wget -q -O - -T "$T_LOGIN" \
            --no-check-certificate \
            --header="Content-Type: application/x-www-form-urlencoded" \
            --header="Origin: ${ORIGIN}" \
            --header="Referer: ${LOGIN_URL}" \
            -U "$UA" \
            --post-data="$DATA" \
            "$LOGIN_URL" 2>/dev/null)
    fi

    printf "%s" "$OUT"
}

# ====================
# Main login routine
# ====================
login() {
    if check_connectivity; then
        rm -f "$UNREACHABLE_FILE" "$ROTATE_FAIL_FILE" "$COOLDOWN_FILE"
        if [ "$LAST_STATE" != "up" ]; then
            echo "$(date '+%F %T') Internet Available"
            logger -t captive-service -p daemon.info "Internet available"
            LAST_STATE="up"
        fi
        return 0
    fi

    LAST_STATE="down"
    echo "$(date '+%F %T') Internet blocked, trying to log in"
    logger -t captive-service -p daemon.warn "Internet unavailable, trying to log in captive portal"

    SUCCESS=0
    PORTAL_UNREACHABLE=0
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
                echo "$USERNAME : Portal unreachable (no response). Stopping."
                logger -t captive-service -p daemon.err "$USERNAME : Portal unreachable, aborting"
                PORTAL_UNREACHABLE=1
                break
                ;;
            *)
                sleep 1
                if check_connectivity; then
                    rm -f "$UNREACHABLE_FILE" "$ROTATE_FAIL_FILE" "$COOLDOWN_FILE"
                    LAST_STATE="up"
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

    if [ "$PORTAL_UNREACHABLE" -eq 1 ]; then
        if [ "$ROTATED_THIS_RUN" -eq 1 ]; then
            RFAILS=$(cat "$ROTATE_FAIL_FILE" 2>/dev/null)
            case "$RFAILS" in
                ""|*[!0-9]*) RFAILS=0 ;;
            esac
            RFAILS=$((RFAILS + 1))
            echo "$RFAILS" > "$ROTATE_FAIL_FILE"
            if [ "$RFAILS" -ge "$MAX_ROTATE_FAILS" ]; then
                NOW=$(date +%s)
                echo $((NOW + COOLDOWN_SEC)) > "$COOLDOWN_FILE"
                echo "$(date '+%F %T') Still unreachable after $RFAILS MAC rotations; cooling down 30m"
                logger -t captive-service -p daemon.err "Still unreachable after $RFAILS MAC rotations; entering 30m cooldown"
            else
                logger -t captive-service -p daemon.warn "Post-rotation login still unreachable ($RFAILS/$MAX_ROTATE_FAILS)"
            fi
        else
            NOW=$(date +%s)
            UNTIL=$(cat "$COOLDOWN_FILE" 2>/dev/null)
            case "$UNTIL" in
                ""|*[!0-9]*) UNTIL=0 ;;
            esac
            if [ "$UNTIL" -gt "$NOW" ]; then
                REM=$((UNTIL - NOW))
                echo "$(date '+%F %T') MAC rotation in cooldown (${REM}s left)"
                logger -t captive-service -p daemon.warn "MAC rotation in cooldown (${REM}s left)"
            else
                if [ "$UNTIL" -gt 0 ]; then
                    rm -f "$COOLDOWN_FILE" "$ROTATE_FAIL_FILE"
                fi
                COUNT=$(cat "$UNREACHABLE_FILE" 2>/dev/null)
                case "$COUNT" in
                    ""|*[!0-9]*) COUNT=0 ;;
                esac
                COUNT=$((COUNT + 1))
                if [ "$COUNT" -ge "$MAX_UNREACHABLE" ]; then
                    rm -f "$UNREACHABLE_FILE"
                    ROTATED_THIS_RUN=1
                    rotate_wan_mac
                    return 0
                else
                    echo "$COUNT" > "$UNREACHABLE_FILE"
                fi
            fi
        fi
    else
        rm -f "$UNREACHABLE_FILE"
    fi

    if [ "$SUCCESS" -eq 0 ]; then
        echo "All accounts failed. No Internet access."
        logger -t captive-service -p daemon.err "All accounts failed, no Internet access"
    fi

    return 0
}

# ====================
# Main 15s daemon loop (kept alive by 1m scheduler watchdog)
# ====================
logger -t captive-service -p daemon.info "captive v2.4 started (interval: ${CHECK_INTERVAL}s)"
while true; do
    ROTATED_THIS_RUN=0
    login
    sleep "$CHECK_INTERVAL" &
    wait $!
done
EOF