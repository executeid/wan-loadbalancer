# Multi-WAN Captive Portal Router — Implementation Plan

**Status:** Proposed  
**Target platform:** VMware ESXi + Debian router VM  
**WAN count:** 3–4  
**Downstream firewall:** Cisco Firepower 1010  
**Portal:** HTTP(S) web login, username/password, one IP-bound session per WAN  
**Existing authentication:** `scripts/captive_v2.2.sh` from `executeid/wan-loadbalancer`

## 1. Objective

Replace the fragile custom traffic-proxy pipeline with a maintainable Linux routing design while retaining the existing Bash captive-portal authentication logic.

The router must:

- Obtain a separate DHCP lease on each WAN interface.
- Authenticate each WAN independently to the upstream captive portal.
- Verify portal authorization and real internet connectivity separately.
- Balance new client connections across eligible WANs.
- Withdraw a WAN from new-flow selection when authentication or connectivity fails.
- Restore a WAN only after DHCP, authentication, and connectivity checks pass.
- Keep the Cisco Firepower 1010 as the downstream client firewall.
- Recover predictably after WAN DHCP changes, service restarts, and VM reboots.

**Scope clarification:** this design provides per-flow/per-connection load balancing. It does not combine the bandwidth of multiple WANs into one TCP connection.

## 2. Recommended architecture

Use a dedicated **Debian 13 router VM** on ESXi. This is preferred over VyOS for this deployment because the current portal automation is already Bash/systemd-oriented and may rely on standard Linux userspace utilities.

Responsibilities:

- **Debian router VM:** DHCP WAN interfaces, captive-portal authentication, health checks, policy routing, connection tracking, nftables, and source NAT.
- **Cisco Firepower 1010:** client-facing security policies and inspection.
- **ESXi:** vNIC separation, port groups, and isolation between upstream WAN and Firepower transit networks.

Avoid `redsocks` and the Go TCP dispatcher unless a documented application-specific proxy requirement remains. Ordinary routed TCP and UDP traffic should use the kernel routing dataplane directly.

## 3. Proposed network topology

Example addresses are placeholders and must be reconciled with the actual upstream and Firepower configuration.

```text
                 Upstream network / captive portal
                    |      |      |      |
                   WAN1   WAN2   WAN3   WAN4
                    \      |      |      /
                     ESXi WAN port group(s)
                              |
                    +----------------------+
                    | Debian router VM     |
                    |                      |
                    | eth1: WAN1 DHCP      |
                    | eth2: WAN2 DHCP      |
                    | eth3: WAN3 DHCP      |
                    | eth4: WAN4 DHCP      |
                    | eth0: transit LAN    |
                    +----------------------+
                              |
                    Firepower outside/transit
                    Cisco Firepower 1010
                              |
                    Client VLANs / LAN devices
```

### Interface mapping

| Router interface | ESXi connection | Purpose |
|---|---|---|
| `eth0` | Dedicated transit port group | Connects to Firepower outside/transit interface |
| `eth1` | Upstream WAN port group | WAN1 DHCP and portal session |
| `eth2` | Upstream WAN port group | WAN2 DHCP and portal session |
| `eth3` | Upstream WAN port group | WAN3 DHCP and portal session |
| `eth4` | Upstream WAN port group | Optional WAN4 DHCP and portal session |

Use VMXNET3 vNICs if supported by the Debian guest and ESXi version. Give each WAN vNIC a unique MAC address. If all WANs share one upstream VLAN, the physical network and DHCP service must allow multiple leases/client MACs on that uplink. Confirm this before implementation; guest configuration cannot bypass upstream port security or lease limits.

Example transit subnet: `172.31.255.0/30`. Reserve one address for the Debian router and one for Firepower. Do not reuse this subnet if it conflicts with existing networks.

## 4. Captive-portal integration

Retain the existing login flow from:

`https://github.com/executeid/wan-loadbalancer/blob/main/scripts/captive_v2.2.sh`

Before deploying, review the exact current repository version and confirm whether the filename and internal version label differ. Do not assume the script's behavior has been validated merely from its filename.

### Required behavior per WAN

Each WAN must have its own configuration and service instance. For each interface, the process must:

1. Wait until DHCP has assigned an address and route.
2. Bind portal requests and connectivity probes to the intended WAN/source address.
3. Authenticate using that WAN's credentials/session.
4. Verify the portal login succeeded.
5. Verify external connectivity independently of the login response.
6. Publish a machine-readable state and exit/status information.
7. Retry transient failures with bounded exponential backoff and jitter.
8. Detect DHCP address changes and reauthenticate.
9. Avoid logging credentials, cookies, bearer tokens, or sensitive portal response data.

Suggested per-WAN configuration files:

```text
/etc/captive/wan1.conf
/etc/captive/wan2.conf
/etc/captive/wan3.conf
/etc/captive/wan4.conf
```

Protect files containing credentials with root-only permissions, for example `chmod 600`. Keep secrets out of command-line arguments and logs. If the portal supports a valid TLS certificate, do not disable certificate validation; install the required CA if it uses a private CA.

### Portal states

Use explicit states rather than a single generic “up” flag:

- `NO_ADDRESS`: no valid DHCP address.
- `AUTHENTICATING`: login attempt in progress.
- `AUTHENTICATED`: portal accepted the login.
- `ONLINE`: authentication is valid and external connectivity succeeds.
- `PORTAL_EXPIRED`: a captive redirect or portal-specific failure is detected.
- `OFFLINE`: address exists but external connectivity fails.
- `ERROR`: unexpected script or configuration failure.

Only `ONLINE` WANs are eligible for new client flows.

A successful HTTP status by itself is not proof of portal authorization. Prefer portal-specific success/failure indicators plus a connectivity test with expected results. Use more than one external probe where practical to avoid false negatives from one provider.

## 5. Routing and load balancing

Implement routing natively in Linux using policy routing, connection tracking, and nftables. Select and document one supported balancing implementation rather than combining overlapping routing managers.

Requirements:

- Each WAN has a separate routing table and default route associated with its DHCP gateway.
- Health probes and portal authentication use the intended WAN table/interface.
- Client traffic is distributed per connection/flow, not per packet.
- Connection tracking preserves the selected WAN for established flows.
- Source NAT uses the selected WAN's current DHCP address.
- Only WANs marked `ONLINE` receive new flows.
- A failed WAN is withdrawn from new-flow selection promptly.
- A recovered WAN is re-added only after address, authentication, and connectivity are verified.
- DHCP renewals update routes and NAT behavior without leaving stale gateway/address state.
- The design prevents traffic from leaking through an unauthenticated WAN.

Do not apply an unreviewed generic routing script directly to production. Validate route selection and NAT behavior with packet captures and source-address checks for every WAN.

### Existing-connection behavior

When a WAN fails, existing connections assigned to it may break. The router should avoid assigning new connections to that WAN, but it cannot transparently preserve every TCP session when the public source IP changes. New connections should use the remaining healthy WANs.

## 6. NAT and Firepower integration

Minimize changes to existing Firepower policies during the first migration.

### Initial migration option: double NAT

- Firepower performs its existing client-to-transit NAT.
- Debian performs source NAT from the transit address to the selected WAN's DHCP address.

This is usually straightforward for outbound access but can complicate inbound publishing, logging, and protocols that embed addresses.

### Alternative: NAT only on Debian

Configure Firepower as a routed firewall without source NAT for this traffic, if compatible with the existing security policy and operational requirements. Debian performs WAN source NAT.

Choose one approach deliberately. Do not configure both without documenting expected packet flow, NAT order, and logging implications.

### Firepower requirements

- Keep client-facing access policies and inspection in place.
- Ensure the Firepower has a route for external traffic via the Debian transit IP.
- Ensure Debian has a route back to the client networks through Firepower.
- Avoid asymmetric routing between Firepower and Debian.
- Test DNS, HTTPS, long-lived TCP, UDP-based applications, logging, and any required inbound services.
- Do not expose the Debian router's management services to the upstream WANs.

## 7. Service layout

Suggested logical services on Debian:

```text
captive@wan1.service
captive@wan2.service
captive@wan3.service
captive@wan4.service

wan-health.service
wan-state-controller.service
```

The service names are a proposed design, not existing services. Implement only after deciding how the state controller communicates with the routing layer.

### Responsibilities

- `captive@wanN`: authenticate and maintain one WAN's portal session.
- `wan-health`: check address, gateway, portal state, and external connectivity.
- `wan-state-controller`: reconcile the desired eligible-WAN set with routing configuration.
- `systemd`: restart failed services, order dependencies, and start services after networking is ready.

The controller should be idempotent: repeating the same state update must not create duplicate rules or corrupt routing state. Include a dry-run mode and clear audit logs.

## 8. Security and operational requirements

- Store credentials in root-readable configuration or a suitable secrets store.
- Do not print passwords, cookies, tokens, or complete authentication headers.
- Avoid `curl -k`; configure CA trust instead where possible.
- Restrict SSH and management access to an administration network.
- Apply a default-deny input firewall policy on the router, allowing only necessary management and diagnostic traffic.
- Do not expose the portal manager or local control socket to client networks.
- Validate all interface names and configuration values before applying routing changes.
- Rate-limit login retries to reduce account lockout risk.
- Document how to rotate credentials and recover if the portal account is locked.
- Pin package versions where operationally appropriate and test OS/security updates before event or production rollout.
- Back up routing, firewall, systemd, and portal configuration securely.

## 9. Implementation phases

### Phase 1 — Discovery and baseline

- [ ] Record ESXi version, physical uplinks, port groups, VLANs, and WAN vNIC mapping.
- [ ] Confirm the upstream permits 3–4 distinct DHCP clients/leases.
- [ ] Record current Firepower interface modes, routes, NAT, and access policies.
- [ ] Inspect the existing captive script and its dependencies.
- [ ] Test each WAN independently, documenting assigned IP, gateway, portal behavior, and connectivity.
- [ ] Establish a rollback plan and maintenance window.

**Exit criteria:** each WAN can independently obtain an address, authenticate, and reach the internet.

### Phase 2 — Build Debian router VM

- [ ] Create the VM with a dedicated transit vNIC and 3–4 WAN vNICs.
- [ ] Configure stable interface mapping and unique MAC addresses.
- [ ] Install only required networking and diagnostic packages.
- [ ] Configure management access and baseline firewall rules.
- [ ] Confirm WAN DHCP behavior without enabling client forwarding.

**Exit criteria:** all WAN interfaces are correctly identified and receive the expected leases.

### Phase 3 — Integrate captive authentication

- [ ] Parameterize the existing script for independent per-WAN configuration.
- [ ] Add explicit success/failure codes and machine-readable state.
- [ ] Add safe retry/backoff and timeout behavior.
- [ ] Handle DHCP address changes and service restarts.
- [ ] Add systemd instances and secure logging.
- [ ] Test session expiry, invalid credentials, portal unavailability, and reauthentication.

**Exit criteria:** each WAN independently reports correct state and recovers from expected portal failures.

### Phase 4 — Implement routing and health gating

- [ ] Configure separate routing tables and DHCP-aware routes.
- [ ] Implement per-flow load balancing and connection tracking.
- [ ] Configure source NAT for each WAN.
- [ ] Integrate portal/health state with eligible-WAN selection.
- [ ] Prevent new client traffic from using unauthenticated WANs.
- [ ] Verify each flow's egress interface and public source address.
- [ ] Test recovery and ensure routing updates are idempotent.

**Exit criteria:** only authenticated and healthy WANs carry new flows, and each flow remains consistently routed.

### Phase 5 — Integrate Firepower

- [ ] Configure the transit subnet and routing on both devices.
- [ ] Choose double NAT or NAT only on Debian.
- [ ] Preserve existing client security policies.
- [ ] Validate client DNS, HTTP(S), UDP, long-lived sessions, and logs.
- [ ] Confirm management access is isolated from WAN interfaces.

**Exit criteria:** client traffic passes through Firepower and uses the intended eligible WANs.

### Phase 6 — Resilience and cutover

- [ ] Reboot Debian and confirm services recover in the correct order.
- [ ] Reboot ESXi in a maintenance test if practical.
- [ ] Disconnect each WAN independently.
- [ ] Force a portal session expiry.
- [ ] Change a WAN DHCP lease/address.
- [ ] Simulate an unreachable portal and unreachable internet.
- [ ] Confirm remaining healthy WANs continue carrying new traffic.
- [ ] Verify logs, alerts, and rollback procedure.
- [ ] Cut over during a maintenance window and monitor closely.

**Exit criteria:** all failure tests behave as documented and rollback is available.

## 10. Acceptance tests

| Test | Expected result |
|---|---|
| WAN gets DHCP but is not logged in | WAN excluded from client balancing |
| Portal login succeeds and connectivity works | WAN becomes eligible |
| One portal session expires | WAN withdrawn; other WANs remain available |
| One WAN loses physical connectivity | WAN withdrawn from new-flow selection |
| WAN receives a new DHCP IP | Old session treated as invalid; reauthentication occurs |
| Portal service is unreachable | Bounded retries; no routing through unauthenticated WAN |
| Router service restarts | State and routes reconcile without duplicate rules |
| One WAN recovers | It rejoins only after authentication and connectivity succeed |
| Multiple clients/downloads run concurrently | Connections distribute across eligible WANs |
| A single TCP transfer runs | It generally remains on one WAN; no single-flow aggregation is claimed |
| Firepower policies are enabled | Client traffic continues to be filtered and logged as intended |
| Router management is scanned from upstream WAN | Management services are not exposed |

## 11. Observability

Expose or log, per WAN:

- Interface name and link state.
- Current DHCP address and gateway.
- Portal state and last successful authentication time.
- Last connectivity-check result and failure reason.
- Retry count and next retry time.
- Eligibility in the load-balancing pool.
- Egress interface and NAT address for diagnostic test flows.

Never log authentication secrets or session tokens. Alert on prolonged `PORTAL_EXPIRED`, repeated login failures, DHCP failures, or a reduced count of eligible WANs.

## 12. Rollback plan

Before cutover:

1. Back up the current router configuration and the existing project's service files.
2. Preserve the current ESXi port groups and vNIC mapping until acceptance tests pass.
3. Document how to restore the previous network path and Firepower routing/NAT.
4. Keep out-of-band or console access to ESXi and the router VM.
5. Define a rollback trigger, such as loss of client connectivity, unexpected policy bypass, or repeated authentication failure.
6. If rollback is required, disable the new router path and restore the previous known-good path; do not leave two competing default-routing systems active.

## 13. Open decisions

These must be confirmed before generating production-ready configuration:

- Exact Debian version and ESXi version.
- Number of WANs (three or four).
- Whether each WAN gets a distinct IP/gateway and whether the upstream permits multiple MAC addresses/leases.
- Actual interface names and ESXi port-group mapping.
- Current Firepower routed/transparent mode and NAT policy.
- Transit subnet and client subnets.
- Existing script dependencies and portal success/failure detection.
- Whether portal sessions expire on a timer, inactivity, or server-side policy.
- Required traffic distribution policy (equal or weighted).
- Whether inbound services must remain reachable.
- Monitoring and alerting destination.

## 14. Reference

- Existing authentication script: https://github.com/executeid/wan-loadbalancer/blob/main/scripts/captive_v2.2.sh
- Existing project: https://github.com/executeid/wan-loadbalancer
- VyOS WAN load-balancing documentation (alternative router implementation): https://docs.vyos.io/en/rolling/configuration/loadbalancing/wan.html
- Cisco Firepower 1010 documentation: https://www.cisco.com/c/en/us/td/docs/security/firepower/quick_start/fp1010/fmc-local/cfp-1010-ftd-get-start-fmc-local/configure-a-basic-policy-intro/configure-nat.html

---

**Implementation principle:** keep portal authentication, WAN health, and routing eligibility as separate components with a clear state contract. Reuse the proven login logic, but never equate “login request returned success” with “this WAN is safe to use for client traffic.”
