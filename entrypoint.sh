#!/usr/bin/env bash
set -uo pipefail
# ---------------------------------------------------------------------------
# tun2socks router + tinyproxy HTTP proxy
#
# tun2socks: captures all traffic in this namespace into tun0, forwards to
#   the active slot's SOCKS5. Playwright (network_mode) uses full tunnel.
#
# tinyproxy: HTTP proxy on HTTP_PROXY_PORT (default 8888), also in this
#   namespace → its outbound traffic goes through tun0 automatically.
#   Accessible as:
#     http://localhost:8888                         (from network_mode containers)
#     http://traffic-router:8888    (from vpn-net containers)
#
# tun2socks egresses via eth0 (-interface eth0) to avoid looping through tun.
# ---------------------------------------------------------------------------
TRAFFIC_STATE="${TRAFFIC_STATE:-/wireguard/traffic_state.json}"
TUN="${TUN:-tun0}"
TUN_ADDR="${TUN_ADDR:-198.18.0.1}"
TUN_MASK="${TUN_MASK:-15}"
EGRESS_IF="${EGRESS_IF:-eth0}"
TUNNEL_DNS="${TUNNEL_DNS:-1.1.1.1}"
POLL="${POLL:-2}"
LOGLEVEL="${LOGLEVEL:-warning}"
HTTP_PROXY_PORT="${HTTP_PROXY_PORT:-8888}"

jget() { python3 -c "import json,sys;print(json.load(open('$1')).get('$2',''))" 2>/dev/null || echo ""; }
log()  { echo "[$(date '+%H:%M:%S')] [router] $*"; }

# ---------------------------------------------------------------------------
# tinyproxy: write minimal config and start
# ---------------------------------------------------------------------------
start_tinyproxy() {
    cat > /tmp/tinyproxy.conf << CONF
Port ${HTTP_PROXY_PORT}
Listen 0.0.0.0
Timeout 600
Allow 0.0.0.0/0
MaxClients 100
LogLevel Critical
Syslog Off
LogFile "/dev/null"
PidFile "/tmp/tinyproxy.pid"
CONF
    tinyproxy -c /tmp/tinyproxy.conf
    log "tinyproxy HTTP proxy started on :${HTTP_PROXY_PORT}"
}

# ---------------------------------------------------------------------------
# wait for watchdog to publish a traffic target
# ---------------------------------------------------------------------------
log "waiting for $TRAFFIC_STATE ..."
while [[ ! -f "$TRAFFIC_STATE" ]] || [[ -z "$(jget "$TRAFFIC_STATE" target_ip)" ]]; do
    sleep 1
done

# ---------------------------------------------------------------------------
# tun setup (once, never torn down)
# ---------------------------------------------------------------------------
ip tuntap add mode tun dev "$TUN" 2>/dev/null || true
ip addr add "${TUN_ADDR}/${TUN_MASK}" dev "$TUN" 2>/dev/null || true
ip link set "$TUN" up
ip route replace default dev "$TUN"
echo "nameserver ${TUNNEL_DNS}" > /etc/resolv.conf
log "tun $TUN up, default route via tun, DNS=${TUNNEL_DNS}"

# ---------------------------------------------------------------------------
# start tinyproxy (stays up for the life of the container)
# ---------------------------------------------------------------------------
start_tinyproxy

# ---------------------------------------------------------------------------
# tun2socks: start + watch for pointer changes
# ---------------------------------------------------------------------------
T2S_PID=""
CUR_GEN=""

start_t2s() {
    local ip port
    ip=$(jget "$TRAFFIC_STATE" target_ip)
    port=$(jget "$TRAFFIC_STATE" target_port)
    [[ -z "$ip" || -z "$port" ]] && { log "no target yet"; return 1; }
    [[ -n "$T2S_PID" ]] && kill "$T2S_PID" 2>/dev/null && wait "$T2S_PID" 2>/dev/null || true
    log "tun2socks -> socks5://${ip}:${port} (egress ${EGRESS_IF})"
    tun2socks -device "$TUN" -proxy "socks5://${ip}:${port}" \
              -interface "$EGRESS_IF" -loglevel "$LOGLEVEL" &
    T2S_PID=$!
}

CUR_GEN=$(jget "$TRAFFIC_STATE" generation)
start_t2s

while true; do
    sleep "$POLL"
    GEN=$(jget "$TRAFFIC_STATE" generation)
    if [[ -n "$GEN" && "$GEN" != "$CUR_GEN" ]]; then
        log "pointer changed (gen ${CUR_GEN} -> ${GEN}), re-pointing"
        CUR_GEN="$GEN"
        start_t2s
    fi
    if [[ -n "$T2S_PID" ]] && ! kill -0 "$T2S_PID" 2>/dev/null; then
        log "tun2socks exited, restarting"
        start_t2s
    fi
done
