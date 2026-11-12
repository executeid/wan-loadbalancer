# wan-lb-v2 — Multi-WAN Captive Portal Load Balancer

Kernel-native multi-WAN router for a Debian VM sitting between an upstream
captive-portal network and a downstream client network. Replaces the original
userspace pipeline (`redsocks` + `go-dispatch-proxy`, see `../scripts/`,
`../redsocks.conf`, `../nftables.conf`) with `nftables` flow marking, policy
routing, connection tracking and source NAT.

Design rationale and acceptance criteria: `../wan_lb_plan.md`.
Original single-interface login script kept untouched at `../scripts/captive.sh`.

## Scope

- Balances **per connection/flow**, not per packet.
- A single TCP stream stays on one WAN; it never aggregates bandwidth.
  Multi-stream workloads (browser, multi-connection speedtest, parallel
  downloads, many clients) sum across all healthy WANs.
- Per-WAN captive portal login, with account rotation and independent health
  gating. A WAN must be authenticated *and* prove real connectivity before it
  receives new flows.

## Topology (current testbed)

```text
       upstream network 198.51.100.0/24, gw 198.51.100.1
        |          |           |           |
     ens161     ens193      ens224      ens256        <- WAN vNICs (DHCP)
        \          |           |           /
         +---------------------------------+
         |  Debian 13 router VM            |
         |  captive.service                |
         |  nftables: wan_lb / wan_nat /   |
         |            wan_filter           |
         |  ip rule + tables 101..104      |
         +---------------------------------+
                        |
                     ens192  192.168.10.1/24           <- client side
                        |
                 clients 192.168.10.0/24, gw 192.168.10.1
```

No VLANs, no bridges, no `macvlan`. Interface roles are configuration, not code.

## Repository layout

```text
wan-lb-v2/
├── README.md                        this file
├── captive.conf.example             reference /etc/captive.conf
├── captive.service                  systemd unit running captive-wan-lb.sh
├── nftables.conf                    reference /etc/nftables.conf
├── ansible/
│   ├── ansible.cfg
│   ├── inventory.ini                target router(s)
│   ├── .gitignore                   excludes secrets.yml
│   ├── secrets.yml.example          copy to secrets.yml (kept out of git)
│   ├── playbook.yml                 full reproducible deployment
│   ├── group_vars/all.yml           NICs, marks, portal, tuning (no secrets)
│   └── templates/
│       ├── captive.conf.j2
│       ├── nftables.conf.j2
│       └── wan-routing.sh.j2
└── scripts/
    ├── captive-wan-lb.sh            login daemon + pool reconciler
    ├── wan-routing.sh               ip rules, routing tables, sysctls
    └── self-check.sh                offline test suite (no root, no network)
```

## Deploy

Requirements: Ansible control host, SSH + sudo on the router VM.

Credentials, portal endpoints and the resolver are deployment-specific. They are
**not** in this repo. Keep them in a file outside the working tree (or at
`ansible/secrets.yml`, which is gitignored):

```bash
# one-time, outside the repo
mkdir -p ~/.config/wan-lb && chmod 700 ~/.config/wan-lb
cp wan-lb-v2/ansible/secrets.yml.example ~/.config/wan-lb/secrets.yml
chmod 600 ~/.config/wan-lb/secrets.yml
$EDITOR ~/.config/wan-lb/secrets.yml     # accounts, dns_resolver, portal.{login_url,origin}

# network layout (no secrets) stays in the repo
$EDITOR wan-lb-v2/ansible/group_vars/all.yml

cd wan-lb-v2/ansible
ansible-playbook playbook.yml -e @$HOME/.config/wan-lb/secrets.yml
```

The playbook refuses to run without real values (`accounts`, `dns_resolver`,
`portal.login_url`) so a placeholder deploy cannot happen silently.

The playbook installs packages (`nftables`, `curl`, `iproute2`, `conntrack`),
sets sysctls, deploys `nftables.conf` + `wan-routing.sh` + `captive-wan-lb.sh`,
templates `/etc/captive.conf` (mode `0600`), installs and starts
`captive.service`, then initializes routing tables.

Speed up repeated runs once accounts exist:

```bash
ansible-playbook playbook.yml --check      # dry run
ansible-playbook playbook.yml --limit testbed
```

Client side: static IP in the client subnet, gateway = client interface address,
DNS optional (router DNATs port 53 to the working upstream resolver).

## Datapath

### Tables

| Table | Chain (hook) | Purpose |
|---|---|---|
| `ip wan_lb` | `prerouting` (mangle) | mark new client flows, pin DNS, keep established flows on their WAN |
| `ip wan_lb` | `flow_dispatch` | **generated at runtime** — maps a hash bucket to an active WAN mark |
| `ip wan_lb` | `dns_dispatch` | **generated at runtime** — pins client DNS to the first healthy WAN |
| `ip wan_lb` | `postrouting` (mangle) | TTL normalization both directions |
| `ip wan_nat` | `prerouting` (dstnat) | DNAT client DNS to the working resolver |
| `ip wan_nat` | `postrouting` (srcnat) | per-WAN masquerade |
| `ip wan_filter` | `forward` (filter) | MSS clamp, stateful accept, client→WAN allow |

### Marks and routing

Each WAN gets a mark/table pair from `wan_table_base`:

| Interface | mark | table |
|---|---|---|
| ens161 | 101 (`0x65`) | 101 |
| ens193 | 102 (`0x66`) | 102 |
| ens224 | 103 (`0x67`) | 103 |
| ens256 | 104 (`0x68`) | 104 |

Rules installed by `wan-routing.sh`:

```text
10000  from all fwmark 0x65 lookup 101        # forwarded traffic
10001  from all oif ens161  lookup 101        # router-local sockets bound to the WAN
10002  from <wan ip>        lookup 101        # reply/source-based
```

Each table holds `default via <dhcp gw> dev <iface> onlink`. `onlink` is required
because all four WANs share one gateway address; without it the kernel drops the
route as "gateway not directly reachable".

### Flow dispatch

New flows from the client interface are hashed on the 5-tuple:

```nft
meta mark set jhash ip saddr . ip daddr . meta l4proto . th sport . th dport mod N \
    map { 0 : 101, 1 : 102, ... }
```

Consistent hashing, not `numgen random`. Consequence: if a UDP flow re-enters
`ct state new` after conntrack expiry, it re-hashes to the *same* WAN, so the
public source IP does not change mid-session. This is what keeps QUIC
(cloudflared, HTTP/3) tunnels alive.

The chosen mark is stored into conntrack on the same packet:

```nft
iifname "<client>" ct state new ct mark set meta mark
```

Established traffic is restored from conntrack, so flows never migrate:

```nft
ct state established,related meta mark set ct mark accept
```

### TTL normalization

```nft
oifname { <wans> } ip ttl set 64
oifname "<client>" ip ttl set 64
```

Rewrites TTL to 64 on both directions. Prevents upstream tethering/DPI detection
from counting nested hops, and prevents low-TTL packets from being starved when
several NAT layers stack up.

### DNS handling

Client port 53 is DNATed to `dns_resolver` (set per deployment); some upstreams
refuse public resolvers, and letting clients time out against them caused
multi-second stalls. The DNATed query then jumps to `dns_dispatch`, which sets the mark of the
first healthy WAN, so DNS never lands on a dead link and never jitters between
WANs.

### MSS clamping

```nft
tcp flags syn tcp option maxseg size set rt mtu
```

First rule in `forward`. Clamps SYN MSS to path MTU before the accept, otherwise
large TCP segments black-hole behind the upstream MTU.

### IPv6

Disabled (`net.ipv6.conf.*.disable_ipv6=1`). The upstream is IPv4-only; leaving
AAAA lookups and stale `fe80::` defaults in place made clients stall on
Happy-Eyeballs before falling back to IPv4.

### Performance tuning

`fq` qdisc + `bbr` congestion control, `tcp_fastopen=3`, `rp_filter=2` (loose,
required for multi-WAN ingress), `nf_conntrack_udp_timeout=300`,
`nf_conntrack_udp_timeout_stream=600` (defaults of 30/120s killed idle QUIC).

## Health model and pool reconciliation

`captive-wan-lb.sh` loops every `DELAY` seconds (default 15) over each WAN:

1. Probe `CHECK_URL` bound to the interface. Only HTTP 204 counts as healthy.
2. **`FAIL_THRESHOLD` (default 3) consecutive failures** before eviction. One lost
   probe never evicts.
3. On eviction: mark removed from `flow_dispatch`/`dns_dispatch` immediately, so
   no new flow is dispatched to a dead WAN.
4. Login is attempted only if the per-WAN backoff window has elapsed
   (`RETRY_MIN` 30s doubling to `RETRY_MAX` 120s, retried forever).
5. If login succeeds → mark re-added, backoff reset.
6. If login fails → `conntrack -D -m <mark>`, so stale flows on a confirmed-dead
   WAN are dropped instead of black-holing.

Existing flows are left untouched during eviction and during backoff waits. That
is deliberate: the old code flushed conntrack on the first probe failure, which
killed healthy long-lived TCP sessions roughly 47 times in 9 days.

WAN states are implicit in the pool: in `flow_dispatch` = eligible; absent =
withdrawn. Only the `ONLINE` condition (204 probe) qualifies.

### Drift reconciliation

`flow_dispatch` and `dns_dispatch` are generated at runtime, but
`/etc/nftables.conf` is applied at boot by `nftables.service` and contains a
placeholder `drop` in both chains. Any reload of that file — package upgrade,
`systemctl reload nftables`, manual `nft -f` — silently resets the pool and stops
all client traffic until some WAN changes state. To make that self-healing, every
loop iteration compares the live chain against the intended pool and re-applies it
on mismatch:

```text
captive-wan-lb: flow_dispatch drifted from intended pool, re-applying.
```

The playbook also notifies `Restart captive` when `nftables.conf` or the daemon
changes, so a deploy re-fills the pool immediately.

## Operations

```bash
# service
systemctl status captive.service
journalctl -u captive.service -f

# which WANs are eligible right now
sudo nft list chain ip wan_lb flow_dispatch
sudo nft list chain ip wan_lb dns_dispatch

# routing
ip rule show
ip route show table 101
ip rule show | grep 0x65

# conntrack: per-WAN flow counts
sudo conntrack -L -p tcp | grep -c 'mark=101'

# verify each WAN independently
for i in ens161 ens193 ens224 ens256; do
  echo -n "$i "; curl -s -o /dev/null -w '%{http_code}\n' \
    --connect-timeout 3 --interface $i http://www.gstatic.com/generate_204
done

# public source address used by a WAN
curl -s --interface ens161 https://ifconfig.me/ip

# offline test suite (no root, no network)
./wan-lb-v2/scripts/self-check.sh
```

### Tuning knobs

`/etc/captive.conf` (rendered from `group_vars/all.yml` + `-e @secrets.yml`):

| Key | Default | Meaning |
|---|---|---|
| `INTERFACES` | 4 WANs | WAN list, order defines marks |
| `WAN_TABLE_BASE` | 101 | mark/table of first WAN |
| `ACCOUNTS` | — | one `user:password` per line, rotated |
| `CHECK_URL` | gstatic 204 | connectivity probe |
| `DELAY` | 15 | probe cycle seconds |
| `CONNECT_TIMEOUT` / `MAX_TIME` | 5 / 10 | curl timeouts |
| `FAIL_THRESHOLD` | 3 | probe failures before eviction |
| `RETRY_MIN` / `RETRY_MAX` | 30 / 120 | login backoff floor/ceiling |

## Troubleshooting history

Problems found in production and the fixes now in the repo:

| Symptom | Cause | Fix |
|---|---|---|
| `nft -f` failed: `No such file or directory; did you mean table 'wan_lb'` | `flush table` on a first-boot install with no table yet | `add table` before `flush table` |
| Portal sessions dropped at random; some WANs never lifted | single-probe eviction followed by `conntrack -D` killed live TCP (139 evictions / 9 days, 47 of them false positives) | `FAIL_THRESHOLD` hysteresis + deferred flush |
| Pages slow to start, first load laggy | public DNS (`1.1.1.1`, `8.8.8.8`) refused upstream; clients waited for timeout | DNAT client :53 to the working resolver |
| Name resolution jitter | DNS was hashed across WANs like any flow | `dns_dispatch` pins DNS to first healthy WAN |
| Large transfers stall after a few MB | MSS clamp was after `accept`, effectively dead code | clamp moved to first rule of `forward` |
| Intermittent 100% failure until reboot, portal flagged tethering | TTL decremented by stacked NAT | bidirectional `ip ttl set 64` |
| Browsers slow on first request | IPv6 AAAA lookups had no route | disable IPv6 |
| cloudflared `timeout: no recent network activity`, bad gateway | `numgen random` moved resumed UDP/QUIC flows to a different WAN, changing source IP; UDP conntrack expired at 30s | jhash 5-tuple dispatch + UDP timeouts 300/600 |
| `journalctl` flooded with deleted conntrack entries | `conntrack -D` writes deleted flows to stdout | redirect to `/dev/null` |
| `ens193` flaps every ~25s for hours | upstream (Firepower) blocks that WAN for ~10 min after policy hits | persistent retry with backoff; WAN simply stays out until upstream restores |
| Whole network dead after a deploy / `nft` reload, service still "active" | applying `/etc/nftables.conf` resets the generated chains to the `drop` placeholder and nothing rewrote them | drift detection re-applies the pool every cycle; playbook notifies a captive restart |

`snmpd.service` is enabled but failed on this host; it is unrelated to routing.
Disable it if unwanted: `systemctl disable --now snmpd`.

## Known limits

- No single-stream bonding. One TCP connection = one WAN. Aggregating one stream
  needs MPTCP/link aggregation at both ends.
- Failover of an established flow is impossible: changing the public source IP
  breaks the socket. Clients must reconnect; that is why the pool is withdrawn
  first and existing flows are only flushed once the WAN is confirmed dead.
- TTL normalization is done for IPv4 only (IPv6 is disabled).
- Client DNS is DNATed, so clients cannot choose an arbitrary resolver.
- The pool uses equal weight per WAN; unequal link capacities are not modeled.
- Portal credential rotation is linear, not weighted by remaining quota.

## Rollback

The legacy path is untouched in the repo root (`scripts/`, `redsocks.conf`,
`redsocks.service`, `go-dispatch-proxy.service`, `macvlan.service`,
`loadbalance.service`, `01-lan.yaml`). On the router:

```bash
sudo systemctl disable --now captive.service
sudo nft delete table ip wan_lb
sudo nft delete table ip wan_nat
sudo nft delete table ip wan_filter
ip rule show          # then delete priorities 10000-10002 if required
```

Do not leave both routing designs active at once.

## References

- Plan / acceptance criteria: `../wan_lb_plan.md`
- Original login implementation: `../scripts/captive.sh`
- VyOS WAN balancing (alternative approach):
  https://docs.vyos.io/en/rolling/configuration/loadbalancing/wan.html
