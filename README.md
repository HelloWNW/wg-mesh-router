# wg-mesh-router

A resilient, multi-slot WireGuard network manager for containerized environments.  
Designed for workloads that require continuous outbound connectivity with minimal disruption on tunnel failure.

---

## Overview

`wg-mesh-router` manages **three independent WireGuard tunnel slots** simultaneously.  
All slots stay connected at all times on **distinct exit nodes**.  
A lightweight `tun2socks` router captures an entire container network namespace and forwards traffic through whichever slot is currently designated as active.  
When a slot fails, the router instantly re-points to a healthy slot — **without restarting any application container**.

```
Application container (network_mode)
  └─ traffic-router  (tun2socks + HTTP proxy)
       └─ → active slot's SOCKS5
            └─ WireGuard tunnel → exit node → Internet
```

---

## Key Features

- **Three-slot standby** — three tunnels always connected, each on a distinct exit node
- **Near-instant failover** — two-layer health checking detects failures quickly; traffic re-routes to a healthy slot without application restart
- **No application disruption** — the `traffic-router` container never restarts; only the internal `tun2socks` process is reloaded on slot switch (~1–2 s)
- **State machine per slot** — each slot tracks `HEALTHY / DEGRADED / RECONNECTING / EXHAUSTED`; reconnect workers cannot double-start
- **Parallel health checks** — all three slots checked concurrently; one slot reconnecting does not block checks on others
- **Two-layer health check**
  - Layer 1 (fast): local TCP port probe to detect singbox process failure
  - Layer 2 (thorough): external HTTP check through the tunnel to detect routing/tunnel failure
- **Atomic state writes** — slot state and traffic pointer written via `tmp + mv` to prevent partial reads
- **Reconnect timeout guard** — stuck reconnect workers are forcibly terminated after a configurable timeout
- **On-demand exit rotation** — POST `/rotate` to immediately switch the active slot to a new exit node; falls back gracefully if no distinct exit is available
- **Exit deduplication** — all three slots are always assigned distinct exit nodes; failover and rotation respect this constraint
- **conf pool prioritization** — primary pool (`main/`) is always tried before fallback pool (`sub/`)
- **Discord notifications** — per-slot status updates with color coding
- **HTTP proxy** — `tinyproxy` runs inside `traffic-router`; any container can use `http://<host>:8888` without joining the VPN network
- **Dual consumption modes** — full tunnel via `network_mode` or selective via HTTP proxy

---

## Architecture

```
┌─────────────────────────────────────────────────────┐
│  Docker host                                         │
│                                                      │
│  ┌─────────────┐   network_mode or HTTP proxy        │
│  │ application │──────────────────────┐              │
│  └─────────────┘                      │              │
│                                       ▼              │
│  ┌────────────────────────────────────────────────┐  │
│  │  traffic-router                                │  │
│  │  ├─ tun2socks  (routes all traffic via tun0)  │  │
│  │  └─ tinyproxy  (HTTP proxy :8888)              │  │
│  └───────────────────┬────────────────────────────┘  │
│                      │ SOCKS5 (active slot)           │
│         ┌────────────┼────────────┐                  │
│         ▼            ▼            ▼                  │
│     singbox-1    singbox-2    singbox-3               │
│     (slot 1)     (slot 2)     (slot 3)                │
│     WireGuard    WireGuard    WireGuard                │
│     exit A       exit B       exit C                  │
│         │            │            │                  │
│  ┌──────┴────────────┴────────────┴──────────────┐  │
│  │  wg-failover (watchdog + control server :9000) │  │
│  └────────────────────────────────────────────────┘  │
└─────────────────────────────────────────────────────┘
```

---

## Requirements

- Docker Engine 24+ with Compose V2
- Linux kernel with TUN device support (`/dev/net/tun`)
- WireGuard `.conf` files (standard format)
- `NET_ADMIN` capability for `singbox` and `traffic-router` containers

---

## Directory Layout

```
wg-mesh-router/
├── docker-compose.yml
├── Dockerfile.watchdog
├── Dockerfile.traffic-router
├── wireguard-failover.sh      # watchdog main script
├── order.py                   # conf ordering with exit deduplication
├── gen_singbox_config.py      # wg conf → sing-box JSON converter
├── control.py                 # HTTP control server
├── traffic-router/
│   └── entrypoint.sh          # tun2socks + tinyproxy launcher
├── .env.example
└── wireguard/                 # created at runtime (not committed)
    ├── main/   *.conf         # primary pool
    ├── sub/    *.conf         # fallback pool
    ├── active-1/              # slot 1 runtime state
    ├── active-2/              # slot 2 runtime state
    ├── active-3/              # slot 3 runtime state
    └── traffic_state.json     # active traffic pointer
```

---

## Quick Start

### 1. Clone and prepare

```bash
git clone https://github.com/yourname/wg-mesh-router.git
cd wg-mesh-router
mkdir -p wireguard/main wireguard/sub
```

### 2. Add WireGuard profiles

Copy your `.conf` files into `wireguard/main/` (primary) and optionally `wireguard/sub/` (fallback).  
Standard WireGuard format is supported as-is:

```ini
[Interface]
PrivateKey = <base64>
Address    = 10.x.x.x/32

[Peer]
PublicKey    = <base64>
Endpoint     = <ip>:<port>
AllowedIPs   = 0.0.0.0/0
```

### 3. Configure environment

```bash
cp .env.example .env
# edit .env — at minimum set DISCORD_WEBHOOK (or leave blank to disable)
```

### 4. Start

```bash
docker compose up -d --build
docker logs -f wg-failover
```

### 5. Verify

```bash
# current state of all three slots + traffic pointer
curl http://localhost:9000/status | python3 -m json.tool

# request an immediate exit change on the active slot
curl -X POST http://localhost:9000/rotate
```

---

## Consuming the VPN

### Full tunnel (recommended for application containers)

```yaml
services:
  my-app:
    image: my-image
    network_mode: "service:traffic-router"
    depends_on: [traffic-router]
```

All traffic from `my-app` is transparently routed through the active WireGuard slot.  
DNS is set to a tunnel-internal resolver — no leaks.

### HTTP proxy (for containers outside the compose project)

Any container or host process can use the proxy without joining the Docker network:

```
http://host.docker.internal:8888     # from any container on the Docker host
http://<host-ip>:8888                # from LAN
```

In Node.js / Playwright:

```js
const ctx = await browser.newContext({
  proxy: { server: 'http://host.docker.internal:8888' }
});
```

Request an exit change from inside a tunneled container:

```js
await fetch('http://host.docker.internal:9000/rotate', { method: 'POST' });
```

---

## Control API

| Method | Path | Description |
|--------|------|-------------|
| `POST` | `/rotate` | Switch active slot to a new exit node |
| `GET` | `/rotate` | Same as POST (convenience) |
| `GET` | `/status` | JSON: traffic pointer + all slot states |
| `GET` | `/health` | Liveness check |

---

## Configuration Reference

All settings are environment variables in `docker-compose.yml` (or `.env`).

| Variable | Default | Description |
|----------|---------|-------------|
| `MAIN_DIR` | `/wireguard/main` | Primary conf pool directory |
| `SUB_DIR` | `/wireguard/sub` | Fallback conf pool directory |
| `LOCAL_CHECK_INTERVAL` | `1` | Seconds between local port probes |
| `EXTERNAL_CHECK_INTERVAL` | `10` | Seconds between external tunnel checks |
| `LOCAL_FAILS_THRESHOLD` | `2` | Consecutive local failures before failover |
| `EXTERNAL_FAILS_THRESHOLD` | `2` | Consecutive external failures before failover |
| `RETRY_INTERVAL` | `40` | Seconds to wait after singbox restart before checking |
| `RECONNECT_TIMEOUT` | `120` | Max seconds a reconnect worker may run before forced abort |
| `COMMAND_POLL` | `2` | Seconds between control command polls |
| `CHECK_URL` | `https://ifconfig.me/ip` | URL used for external health check |
| `CHECK_TIMEOUT` | `8` | curl timeout for external checks |
| `DISCORD_WEBHOOK` | _(empty)_ | Discord webhook URL for notifications; leave blank to disable |
| `HTTP_PROXY_PORT` | `8888` | tinyproxy listen port inside traffic-router |

---

## Slot State Machine

Each slot independently transitions through the following states:

```
HEALTHY ──[local fails ≥ threshold]──► RECONNECTING ──[connect ok]──► HEALTHY
                                              │
                                     [all confs fail]
                                              │
                                         EXHAUSTED

HEALTHY ──[external fails ≥ threshold]──► RECONNECTING  (same as above)

RECONNECTING ──[timeout]──► EXHAUSTED
```

When a slot enters `RECONNECTING`:
1. If it is the active traffic slot → traffic is immediately re-pointed to a healthy slot
2. A background reconnect worker starts, trying confs in diversity-ordered sequence (exit node weighted highest)
3. Other slots continue to be checked in parallel — unaffected

---

## Discord Notifications

| Title | Meaning |
|-------|---------|
| `STARTED` | All slots connected, system ready |
| `SLOT N : CONNECTED` | Slot N successfully connected |
| `SLOT N : FAILOVER` | Consecutive failures detected on slot N |
| `TRAFFIC : slotX -> slotY` | Traffic re-pointed to a different slot |
| `SLOT N : ROTATED` | On-demand exit change succeeded |
| `SLOT N : ROTATE SKIPPED` | No distinct exit available; staying on current |
| `SLOT N : ROTATE FALLBACK` | Rotation failed; previous conf restored |
| `SLOT N : WARNING` | Slot failed with no healthy alternate available |
| `SLOT N : ERROR` | All confs exhausted for slot N |
| `ERROR` | No slot connected at startup |

---

## Security Notes

- **Do not commit** your `wireguard/` directory — it contains private keys
- The `.gitignore` excludes `wireguard/` and `.env` by default
- The watchdog container requires access to the Docker socket (`/var/run/docker.sock`) to restart singbox containers
- `NET_ADMIN` is required for WireGuard and TUN device management

---

## License

MIT
