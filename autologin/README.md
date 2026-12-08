# Captive Portal Auto-Login (Standalone / Non-LB)

Standalone captive portal auto-login scripts without any multi-WAN load balancer setup.

## Contents

- `linux/`
  - `captive.sh` — Single-interface auto-login daemon (`systemd`, clean `SIGTERM` handling, multi-account rotation).
  - `captive.service` — `systemd` unit file.
  - `captive.conf.example` — Example `/etc/captive.conf` (recommended mode `0600`).
- `freshtomato/`
  - `captive_v2.3.sh` — BusyBox script for FreshTomato 1-minute scheduler.
  - `captive_v2.4.sh` — BusyBox 15s daemon loop (with 1-minute scheduler watchdog), portal-unreachable WAN MAC rotation, immediate post-restart login, and 30m cooldown after 5 failed rotations.

## Linux (`systemd`)

```bash
sudo cp linux/captive.sh /usr/local/bin/captive.sh
sudo chmod +x /usr/local/bin/captive.sh
sudo cp linux/captive.service /etc/systemd/system/captive.service
sudo cp linux/captive.conf.example /etc/captive.conf
sudo chmod 600 /etc/captive.conf
sudo nano /etc/captive.conf   # set INTERFACE, ACCOUNTS, LOGIN_URL
sudo systemctl daemon-reload
sudo systemctl enable --now captive.service
```

*(You can also use the one-line installer `install.sh` from the repository root.)*

## FreshTomato (`BusyBox`)

1. Copy `freshtomato/captive_v2.4.sh` (or `captive_v2.3.sh`) to `/jffs/captive_v2.4.sh` on the router.
2. Edit `ACCOUNTS` and `LOGIN_URL`, then `chmod +x /jffs/captive_v2.4.sh`.
3. In FreshTomato **Administration → Scheduler**, add a 1-minute job running `/jffs/captive_v2.4.sh`.
   - `v2.4` runs a 15-second connectivity loop guarded by `/tmp/captive.lock` so the 1-minute scheduler acts as a watchdog.
   - WAN MAC rotation (`wan_mac` in RAM + `service wan restart`) only triggers when the portal host is confirmed unreachable—never on account limit or credential errors—and pauses for 30 minutes after 5 consecutive failed rotations.
