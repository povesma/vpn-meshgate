# vpn-meshgate

Self-hosted Tailscale exit node that splits traffic across multiple VPN
tunnels — corporate networks via L2TP/IPsec, WireGuard, OpenVPN, or
Netbird; internet via Mullvad WireGuard — with split DNS, remote
control, and push notifications. Deploy on any Linux VPS with Docker
Compose.

Requires a self-hosted [Headscale](https://github.com/juanfont/headscale)
control server (open-source Tailscale coordination server).

Select vpn-meshgate as your exit node and traffic is automatically split:

- **Corporate traffic** routes through designated VPN instances
  (each with its own tunnel type, credentials, and CIDRs)
- **All other traffic** routes through Mullvad WireGuard
- **DNS** is split: corporate domains via corporate DNS, everything
  else via public DNS through Mullvad
- **Tailscale control plane** routes directly to your Headscale
  server, independent of Mullvad

## Prerequisites

- A running [Headscale](https://github.com/juanfont/headscale)
  instance — this is the coordination server that manages your
  Tailscale mesh network
- Linux VPS with Docker and Docker Compose
- L2TP kernel module (if using L2TP instances):
  ```bash
  sudo apt install linux-modules-extra-$(uname -r)
  sudo modprobe l2tp_ppp
  echo l2tp_ppp | sudo tee /etc/modules-load.d/l2tp.conf
  ```
- IP forwarding: `sysctl -w net.ipv4.ip_forward=1`
- Mullvad VPN account (WireGuard credentials)
- Python 3 + PyYAML on your local machine: `pip install pyyaml`

## Architecture

```mermaid
graph TB
    subgraph clients["Client Devices"]
        mac["Mac"]
        win["Windows"]
        linux["Linux"]
        phone["Mobile"]
    end

    subgraph vps["VPS Host"]
        subgraph ns["Shared Network Namespace"]
            gluetun["gluetun"]
            ts["tailscale<br/>(exit node)"]
            routeinit["route-init"]
            ntfy["ntfy :80"]
            health["healthcheck"]
            bot["vpn-bot"]
        end

        subgraph bridge["Docker Bridge - bridge_vpn - 172.29.0.0/24"]
            vpnA["vpn-company-a<br/>.0.101 (l2tp)"]
            vpnB["vpn-company-b<br/>.0.102 (netbird)"]
            dnsmasq["dnsmasq<br/>.0.30"]
        end
    end

    subgraph external["External Services"]
        mullvad["Mullvad WireGuard<br/>Internet"]
        corpA["Corporate A<br/>via L2TP/IPsec"]
        corpB["Corporate B<br/>via Netbird"]
        headscale["Headscale<br/>Control Server"]
    end

    mac & win & linux & phone -->|"Tailscale WireGuard<br/>UDP 41642"| ts
    ts -->|"tailscale0 - tun0<br/>internet traffic"| gluetun
    gluetun -->|tun0| mullvad
    ts -->|"tailscale0 - eth0<br/>company-a CIDRs"| vpnA
    ts -->|"tailscale0 - eth0<br/>company-b domains"| vpnB
    vpnA -->|ppp0| corpA
    vpnB -->|wt0| corpB
    ts -.->|"DNS DNAT<br/>port 53"| dnsmasq
    dnsmasq -.->|"corp-a domains"| vpnA
    dnsmasq -.->|"corp-b domains"| vpnB
    dnsmasq -.->|"public domains"| mullvad
    ts -->|"fwmark 0x80000<br/>direct, bypasses Mullvad"| headscale

    style clients fill:#e1f5fe,stroke:#0288d1
    style ns fill:#fff3e0,stroke:#ff9800
    style bridge fill:#f3e5f5,stroke:#9c27b0
    style external fill:#e8f5e9,stroke:#43a047
```

**Traffic paths:**

| Traffic | Path | Exit |
|---------|------|------|
| Internet | tailscale0 - tun0 | Mullvad IP |
| Corporate A | tailscale0 - eth0 - vpn-company-a - ppp0 | Corporate A |
| Corporate B | tailscale0 - eth0 - vpn-company-b - wt0 | Corporate B |
| DNS (corporate) | MagicDNS - DNAT - dnsmasq - instance DNS | via VPN |
| DNS (public) | MagicDNS - DNAT - dnsmasq - public DNS | via Mullvad |
| Tailscale WireGuard | fwmark 0x80000 - table 201 - host | VPS real IP |

## Setup

### 1. Clone and Configure

```bash
git clone https://github.com/povesma/vpn-meshgate.git && cd vpn-meshgate
cp .env.example .env
```

Edit `.env` with your Mullvad, Tailscale, and ntfy settings (see
[Configuration](#configuration)).

### 2. Define VPN Instances

```bash
cp secrets/vpn-instances.yaml.example secrets/vpn-instances.yaml
```

Each instance defines a VPN tunnel with its type, credentials, CIDRs,
optional DNS domains, and optional route domains. Supported types:
`l2tp`, `wireguard`, `openvpn`, `netbird`.

**Domain-based routing:** Use `route_domains` to route traffic to
specific domains through a VPN instance. Route-init periodically
resolves these domains and creates /32 routes for the resolved IPs.
Use `dns_domains` for split DNS resolution (which DNS server answers)
and `route_domains` for routing (which tunnel carries traffic).
Both can be set independently or together.

**Netbird note:** Netbird uses domain-based routing. Put only the
overlay network CIDR (e.g. `10.75.0.0/16`) in `cidrs`. Add company
domains to `dns_domains` — Netbird's DNS resolver handles the
domain-to-IP routing automatically via the gateway peer.

For netbird-type instances, route-init also auto-syncs the
destinations netbird has resolved into host-level routes
(`/shared/<name>-netbird-routes`), so traffic from Tailscale exit-
node clients reaches them through the netbird tunnel. To disable
this sync (rollback): set `NETBIRD_ROUTE_SYNC=0` in the route-init
service env and restart route-init.

### 3. Generate Docker Compose Override

```bash
python3 generate-vpn.py
```

This reads `secrets/vpn-instances.yaml` and produces:
- `docker-compose.override.yml` — per-instance container definitions
  (no secrets)
- `vpn-instances.json` — runtime config for route-init, bot,
  healthcheck, dnsmasq (no secrets)
- `.env.vpn-*` — per-instance credential files (0600 permissions)

### 4. Update `.env` with Derived Values

```bash
# All static CIDRs from vpn-instances.yaml, comma-separated
# (Netbird domain-routed IPs don't need to be listed here)
VPN_ADVERTISE_ROUTES=10.11.0.0/16,10.75.0.0/16
```

`VPN_ADVERTISE_ROUTES` is used by Tailscale to advertise subnet
routes to Headscale. Without this, private CIDRs are dropped by
the exit node.

### 5. Deploy

```bash
docker compose up -d --build
```

Or remotely:

```bash
./deploy-push.sh
./rdocker.sh compose up -d --force-recreate --build
```

**Important:** Always use `--force-recreate` when env files or config
changed. Docker Compose does not detect `.env` or `env_file` content
changes — without `--force-recreate` containers keep stale values.

### 6. Approve Routes in Headscale

```bash
headscale nodes list-routes
headscale nodes approve-routes \
  --identifier <NODE_ID> \
  --routes 0.0.0.0/0,::/0,10.11.0.0/16,10.75.0.0/16
```

Replace CIDRs with your `VPN_ADVERTISE_ROUTES` value. Include
`0.0.0.0/0,::/0` for exit node functionality.

**Routes must be re-approved whenever `VPN_ADVERTISE_ROUTES` changes.**

### 7. Connect Client Devices

```bash
tailscale up --login-server https://your-headscale.example.com
tailscale set --exit-node=<TS_HOSTNAME> --accept-dns
```

`--accept-dns` is required for MagicDNS-based split DNS to work.

## Headscale DNS Configuration

Edit your Headscale `config.yaml`:

```yaml
dns:
  magic_dns: true
  base_domain: your-tailnet.example.com

  nameservers:
    global:
      - 100.64.0.XX    # vpn-meshgate's Tailscale IP

  search_domains:
    - company.example.com
```

Set the global resolver to vpn-meshgate's Tailscale IP so all
DNS queries go through dnsmasq (via DNAT). This ensures:
- Split DNS works (company domains resolve via company DNS)
- `route_domains` work (Mac and route-init resolve via the
  same dnsmasq, getting consistent IPs for CDN domains)

Do NOT add fallback public resolvers (e.g., `1.1.1.1`) —
Tailscale MagicDNS may prefer them over the exit node, breaking
domain-based routing for CDN domains.

Restart Headscale after editing.

### Gluetun Control Server Auth

Route-init uses gluetun's HTTP control API to disable its
built-in DNS server (which has rebinding protection that breaks
CNAME chain domains). Create `gluetun/auth/config.toml`:

```bash
cp gluetun/auth/config.toml.example gluetun/auth/config.toml
```

The default config allows route-init to manage DNS without
authentication. The control server is bound to `127.0.0.1`
(localhost only, not accessible from outside the namespace).

## Verification

```bash
docker compose ps                       # all containers running
curl ifconfig.me                        # Mullvad IP
ping <corporate-host-ip>                # reachable via VPN
nslookup <host>.company.com             # resolved via corporate DNS
nslookup example.com                    # resolved via public DNS
```

## Configuration

### `.env` — Infrastructure Settings

| Variable | Description |
|---|---|
| `TS_AUTHKEY` | Headscale preauth key |
| `TS_HOSTNAME` | Tailscale hostname for this exit node |
| `HEADSCALE_URL` | Headscale control server URL |
| `WIREGUARD_PRIVATE_KEY` | Mullvad WireGuard private key |
| `WIREGUARD_ADDRESSES` | Mullvad WireGuard address |
| `MULLVAD_COUNTRY` | Mullvad server country |
| `VPS_PUBLIC_IP` | VPS public IP (for Mullvad health check) |
| `VPN_ADVERTISE_ROUTES` | All VPN CIDRs for Tailscale |
| `NTFY_TOPIC` | ntfy notification topic (default: `vpn-alerts`) |
| `NTFY_CMD_TOPIC` | ntfy command topic (default: `vpn-cmd`) |
| `GLUETUN_API_KEY` | Gluetun API key |
| `VPN_DNS_DOMAINS` | Hostnames (`*.domain` allowed) gluetun may resolve to private/tailnet IPs; include all `dns_domains` and any public name pointing at a tailnet IP |
| `DNSMASQ_LOG_QUERIES` | `1` logs every DNS query in `docker compose logs dnsmasq` (debugging only; default `0`) |

### `secrets/vpn-instances.yaml` — VPN Instance Config

See `secrets/vpn-instances.yaml.example` for the full format.

| Field | Required | Description |
|---|---|---|
| `name` | yes | Unique identifier (alphanumeric + hyphens) |
| `type` | yes | `l2tp`, `wireguard`, `openvpn`, or `netbird` |
| `cidrs` | yes | CIDRs to route through this tunnel |
| `dns_domains` | no | Domains for split DNS via this tunnel |
| `route_domains` | no | Domains whose resolved IPs route through this tunnel |
| `check_ip` | no | IP to ping for health monitoring |
| `server` | l2tp | VPN server hostname/IP |
| `config_file` | wg/ovpn | Path to WireGuard or OpenVPN config |
| `credentials` | varies | Type-specific auth (see example) |
| `management_url` | netbird | Netbird management server URL |

**Netbird specifics:** Netbird uses domain-based routing managed by
the Netbird management server. The `cidrs` field should contain only
the overlay network. Add company domains to `dns_domains` — dnsmasq
forwards them to Netbird's DNS resolver, which resolves the domain
and automatically routes the resulting IP through the gateway peer.

## Notifications

ntfy runs inside the Tailscale namespace, reachable via MagicDNS from
any device on your tailnet. Alerts include the instance name so you
know which tunnel is affected.

### Subscribe from Your Phone

1. Install the [ntfy app](https://ntfy.sh)
   ([Android](https://play.google.com/store/apps/details?id=io.heckel.ntfy) /
   [iOS](https://apps.apple.com/app/ntfy/id1625396347))
2. Add subscription with topic `vpn-alerts` (or your `NTFY_TOPIC`)
3. Set server URL to `http://<TS_HOSTNAME>` (MagicDNS hostname)

## Remote Control

Subscribe to `NTFY_CMD_TOPIC` (default: `vpn-cmd`) the same way.

| Command | Description |
|---|---|
| `ping` | Check bot is alive (returns uptime) |
| `status` | Show per-instance tunnel status |
| `ip` | Show current public exit IP |
| `restart <name>` | Restart a specific VPN instance |
| `restart company` | Restart all VPN instances |
| `restart mullvad` | Restart Mullvad tunnel (requires `confirm`) |
| `disable <name>` | Stop a specific VPN instance (SSH to re-enable) |
| `disable company` | Stop all VPN instances (SSH to re-enable) |
| `mullvad <cc>` | Switch Mullvad exit country |
| `dns test` | Test split DNS resolution |
| `help` | List commands |

## Adding or Changing VPN Instances

1. Edit `secrets/vpn-instances.yaml`
2. Run `python3 generate-vpn.py`
3. Update `VPN_ADVERTISE_ROUTES` in `.env` if CIDRs changed
4. Deploy:
   ```bash
   ./deploy-push.sh
   ./rdocker.sh compose up -d --force-recreate --build
   ```
5. If CIDRs changed, re-approve routes in Headscale:
   ```bash
   headscale nodes approve-routes \
     --identifier <NODE_ID> \
     --routes 0.0.0.0/0,::/0,<all-cidrs>
   ```

## Troubleshooting

```bash
# Container logs
docker compose logs gluetun
docker compose logs vpn-<instance-name>
docker compose logs tailscale
docker compose logs dnsmasq
docker compose logs route-init

# Routing inside gluetun namespace
docker exec gluetun ip route
docker exec gluetun ip rule show

# VPN instance tunnel
docker exec vpn-<name> ip addr show ppp0   # L2TP
docker exec vpn-<name> ip addr show wg0    # WireGuard
docker exec vpn-<name> ip addr show tun0   # OpenVPN
docker exec vpn-<name> ip addr show wt0    # Netbird
docker exec vpn-<name> netbird status      # Netbird peers/routes

# Tailscale status
docker exec tailscale tailscale status
```

**Exit node offline while Mullvad is up.** tailscale, ntfy, healthcheck,
route-init and vpn-bot share gluetun's network. After gluetun is
restarted or recreated they must be recreated too. The mullvad-switcher
watchdog does this within about a minute; by hand:

```bash
./rdocker.sh compose up -d --force-recreate tailscale route-init ntfy healthcheck vpn-bot
```

**"Mullvad VPN DOWN" alert.** Raised after three failed exit-IP lookups
in a row (`MULLVAD_FAIL_THRESHOLD`), or at once when the VPS's own IP is
seen. Single failed lookups are only logged by the healthcheck container.

## Tests

Shell unit tests, run from the repo root. Each prints one line per
check and exits non-zero on a failure.

```bash
sh dns/test-log-queries.sh                 # how dnsmasq is launched
sh switcher/test-watchdog.sh               # namespace watchdog heal rules
sh healthcheck/test-mullvad-threshold.sh   # Mullvad down decision
```

## TODO

- [ ] Web UI / Android app for tunnel management
- [ ] Traffic statistics dashboard
- [x] Auto-heal for namespace desync
- [ ] DNS-based routing for L2TP (auto-route IPs from company domains)

## Deep Dive

For detailed documentation on routing tables, iptables rules, DNS
architecture, MTU chain, and all the dead ends we hit along the way,
see [docs/networking-deep-dive.md](docs/networking-deep-dive.md).

## Contributing

```bash
git clone https://github.com/povesma/vpn-meshgate.git
```

[Open an issue](https://github.com/povesma/vpn-meshgate/issues) |
[Submit a PR](https://github.com/povesma/vpn-meshgate/pulls)
