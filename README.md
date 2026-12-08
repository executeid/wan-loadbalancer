# WAN Load Balancer

This project provides a set of scripts and service files to set up a WAN load balancer on a Linux machine. It uses `macvlan` to create virtual interfaces, `redsocks` for transparent proxying, `nftables` for firewall rules, and a Go-based dispatch proxy for load balancing.

## Disclaimer

If you want to replicate this, we recommend to understand how it works and modify it for your use case. The most difficult are loadbalancer because this project using `macvlan` as virtual WAN to same network. As the results we can create many WAN as we want, but we recommend between 3-5 more WAN will give unstability and stalling the network.

This project meant for local network or LAN, if you want to use it only for your machine, please modify the nftables.conf as you will see br0 and br1 that is for bridge interface to local network.

## Use Case

Best Use case for this is if you want more bandwidth than limited by institutional networks. This Project give you ability to run machine 24/7 and not worrying being sign-out in the middle of night (read captive auto-login script).

## How it Works

At its core, this system creates a sophisticated load balancing setup by cleverly manipulating network traffic. It begins by using `macvlan` to spawn multiple virtual network interfaces, each with a unique MAC address, from a single physical network card. This allows the machine to acquire several IP addresses from the local network's DHCP server, effectively simulating multiple WAN connections.

The heart of the load balancing is the `go-dispatch-proxy`, a custom SOCKS5 proxy that listens for incoming connections. It intelligently distributes these connections across the pool of virtual `macvlan` interfaces, spreading the network load.

To ensure all traffic benefits from this load balancing, the system uses a combination of `nftables` and `redsocks`. `nftables` sets up firewall rules that transparently intercept all outgoing TCP traffic from the local network and redirect it to `redsocks`. `redsocks` then forwards this captured traffic to the `go-dispatch-proxy`, which takes care of the rest.

For networks that require authentication, the `captive_v2.2.sh` script automates the login process. It periodically checks each virtual interface for internet access and, if it detects a captive portal, uses the provided credentials to log in, ensuring uninterrupted connectivity.

Finally, the entire process is managed by the `loadbalance.service`, a `systemd` service that orchestrates the startup and shutdown of all components in the correct sequence, making the whole system easy to manage.

In essence, the traffic flows as follows: a client on the local network sends traffic to a bridge interface, which is then intercepted by `nftables`, redirected to `redsocks`, forwarded to `go-dispatch-proxy` for load balancing, and finally sent out to the internet through one of the virtual `macvlan` interfaces.

## Features

-   Distributes internet traffic across multiple WAN connections.
-   Automatic failover to a working connection.
-   Transparent proxying of TCP traffic.
-   Automatic login to captive portals (standalone or multi-WAN).
-   One-line automated installation for any Linux computer.
-   Credentials kept securely in `/etc/captive.conf` (mode 0600).
-   FreshTomato (BusyBox) router support with 15s checks and portal-unreachable WAN MAC rotation.

## Repository Layout

- `autologin/` — **Auto-login only (no load balancer):** standalone Linux (`autologin/linux/`) and FreshTomato (`autologin/freshtomato/captive_v2.3.sh`, `captive_v2.4.sh`). See `autologin/README.md`.
- `scripts/captive.sh` — Kept in place for `install.sh` one-line installer compatibility.
- `wan-lb-v2/` — Kernel-native multi-WAN captive portal load balancer (see `wan-lb-v2/README.md`).
- Root `*.service`, `nftables.conf`, `redsocks.conf`, `scripts/go-dispatch.sh` — Legacy v1 `macvlan` + `redsocks` + `go-dispatch-proxy` setup.

## Quick Install (Standalone Captive Portal Auto-Login)

If you only want automatic captive portal login for your machine (laptop, PC, server) without the full load balancer:

```bash
curl -fsSL https://raw.githubusercontent.com/executeid/wan-loadbalancer/main/install.sh | sudo bash
```

Or for unattended / non-interactive installation:

```bash
sudo CAPTIVE_ACCOUNTS="username1@example.edu:password1
username2@example.edu:password2" \
     CAPTIVE_IFACE="ens224" \
     bash -c "$(curl -fsSL https://raw.githubusercontent.com/executeid/wan-loadbalancer/main/install.sh)"
```

The installer will:
- Auto-detect your active network interface.
- Securely prompt for your captive portal username and password.
- Save credentials to `/etc/captive.conf` with restricted `0600` permissions.
- Install and enable `captive.service` via `systemd`.

Useful commands:
```bash
sudo systemctl status captive.service    # Check service status
sudo journalctl -u captive.service -f   # View live logs
sudo nano /etc/captive.conf              # Edit credentials/interface
sudo systemctl restart captive.service  # Apply changes
```

---

## FreshTomato Router (`autologin/freshtomato/captive_v2.4.sh`)

For FreshTomato (BusyBox) routers where `systemd` is not available:

1. Copy `autologin/freshtomato/captive_v2.4.sh` (or `captive_v2.3.sh`) to `/jffs/captive_v2.4.sh` on the router, edit `ACCOUNTS` and `LOGIN_URL`, and `chmod +x /jffs/captive_v2.4.sh`.
2. In FreshTomato **Administration → Scheduler**, set a custom job every 1 minute running `/jffs/captive_v2.4.sh`.
   - The script runs a **15-second** connectivity loop (`CHECK_INTERVAL=15`) and uses `/tmp/captive.lock` so the 1-minute scheduler acts as a watchdog.
   - If the portal host is confirmed unreachable (empty response + 2s retry, **not** account-limit or wrong-credential errors), it rotates `wan_mac` in RAM (no flash wear), runs `service wan restart`, and retries login immediately.
   - After 5 consecutive failed MAC rotations, it enters a 30-minute rotation cooldown.

---

## Hardening Notes (Network & DNS)

- **Linux (`NetworkManager` + `captive.service`):**
  - Pin the captive portal IP in `/etc/hosts` if upstream DNS resolvers are flaky.
  - Disable unused IPv6 on the WAN profile and raise DHCP timeout (`nmcli con modify WAN ipv6.method disabled ipv4.dhcp-timeout 120`).
- **FreshTomato (`dnsmasq_custom`):**
  - If upstream DNS is slow/intermittent and DoT/DoH are blocked, enable `use-stale-cache=3600`, `min-cache-ttl=300`, `all-servers`, and (on IPv4-only WANs) `filter-AAAA`.

---

## Full WAN Load Balancer Installation

-   A Linux machine with at least two network interfaces or for this project use single gigabit interface with vlan (read netplan config).
-   `systemd` for managing services.
-   `nftables` for firewall rules.
-   `redsocks` for transparent proxying.
-   `curl` for testing connectivity and logging into captive portals.
-   `dhclient` for obtaining IP addresses for the `macvlan` interfaces.
-   A Go compiler to build the `go-dispatch-proxy`.

## Installation

1.  **Clone the repository:**

    ```bash
    git clone https://github.com/executeid/wan-loadbalancer.git
    cd wan-loadbalancer
    ```

2.  **Build the `go-dispatch-proxy`:**

    Please read go-dispatch-proxy repository and download the release file.

    Place the compiled binary in `/home/user/`.

3.  **Install the service files:**

    Copy the service files to `/etc/systemd/system/`:

    ```bash
    sudo cp captive.service /etc/systemd/system/
    sudo cp go-dispatch-proxy.service /etc/systemd/system/
    sudo cp loadbalance.service /etc/systemd/system/
    sudo cp macvlan.service /etc/systemd/system/
    sudo cp redsocks.service /etc/systemd/system/
    ```

4.  **Install the scripts:**

    Copy the scripts to `/usr/local/bin/`:

    ```bash
    sudo cp scripts/captive.sh /usr/local/bin/
    sudo cp scripts/go-dispatch.sh /usr/local/bin/
    sudo ln -sf /usr/local/bin/captive.sh /usr/local/bin/captive_v2.2.sh
    ```

    Make the scripts executable:

    ```bash
    sudo chmod +x /usr/local/bin/captive.sh
    sudo chmod +x /usr/local/bin/go-dispatch.sh
    ```

5.  **Configure `nftables`:**

    Copy the `nftables.conf` file to `/etc/`:

    ```bash
    sudo cp nftables.conf /etc/nftables.conf
    ```

    Enable and start the `nftables` service:

    ```bash
    sudo systemctl enable nftables.service
    sudo systemctl start nftables.service
    ```

6.  **Configure `redsocks`:**

    Copy the `redsocks.conf` file to `/etc/`:

    ```bash
    sudo cp redsocks.conf /etc/redsocks.conf
    ```

7.  **Configure the captive portal credentials:**

    Configure credentials in `/etc/captive.conf` (recommended, mode 0600):

    ```bash
    sudo tee /etc/captive.conf << 'EOF'
    ACCOUNTS="
    username1@example.edu:password1
    username2@example.edu:password2
    "
    # Explicit network interface (check with: ip -br link)
    INTERFACE="wan1"
    DELAY=30
    EOF
    sudo chmod 600 /etc/captive.conf
    ```

    *(See `captive.conf.example` for the full list of options. You can also
    edit `/usr/local/bin/captive.sh` directly for defaults.)*

8.  **Reload the `systemd` daemon:**

    ```bash
    sudo systemctl daemon-reload
    ```

## Usage

To start the load balancer, start the `loadbalance.service`:

```bash
sudo systemctl start loadbalance.service
```

To stop the load balancer, stop the `loadbalance.service`:

```bash
sudo systemctl stop loadbalance.service
```

To check the status of the services, you can use `systemctl status`:

```bash
systemctl status loadbalance.service
systemctl status macvlan.service
systemctl status captive.service
systemctl status go-dispatch-proxy.service
systemctl status redsocks.service
```

## Configuration

-   **`macvlan.service`**: This service creates the `macvlan` interfaces. You may need to change the name of the parent interface (`enp0s31f6`) to match your system.
-   **`go-dispatch.sh`**: This script waits for the `macvlan` interfaces to get IP addresses and then starts the `go-dispatch-proxy`.
-   **`captive_v2.2.sh`**: This script logs into the captive portal. You need to configure your credentials in this file.
-   **`nftables.conf`**: This file contains the firewall rules. You may need to adjust the rules to match your network configuration.
-   **`redsocks.conf`**: This file configures `redsocks`. The default configuration should work for most users.