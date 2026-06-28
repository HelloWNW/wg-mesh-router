#!/usr/bin/env python3
"""
Convert a Mullvad WireGuard .conf into a sing-box (>=1.11, endpoint model) config
that exposes a SOCKS5 inbound and routes it through the WireGuard tunnel.

Usage:  gen_singbox_config.py <wg_conf> <socks_port> [--out config.json]
        (prints to stdout if --out not given)

Notes:
- WireGuard is an `endpoint` (type "wireguard") in sing-box 1.11+; the old
  `outbound` form was removed in 1.13. The SOCKS inbound is routed to the
  endpoint tag via route.final.
- IPv4-only by design: we keep only the IPv4 interface address and
  allowed_ips 0.0.0.0/0. This avoids the container udp6-bind regression and
  any IPv6 leak; Mullvad works fine over IPv4-only WireGuard.
"""
import sys
import json


def parse_wg(path):
    iface = {}
    peer = {}
    section = None
    with open(path) as f:
        for line in f:
            s = line.strip()
            if not s or s.startswith("#"):
                continue
            if s.startswith("["):
                section = s.lower()
                continue
            if "=" not in s:
                continue
            k, v = s.split("=", 1)
            k = k.strip().lower()
            v = v.strip()
            tgt = iface if section == "[interface]" else peer
            tgt[k] = v
    return iface, peer


def ipv4_addresses(addr_field):
    out = []
    for a in addr_field.split(","):
        a = a.strip()
        if a and ":" not in a:        # skip IPv6
            out.append(a)
    return out or ["10.64.0.2/32"]


def main():
    if len(sys.argv) < 3:
        sys.exit("usage: gen_singbox_config.py <wg_conf> <socks_port> [--out file]")
    wg_conf = sys.argv[1]
    socks_port = int(sys.argv[2])
    out = None
    if "--out" in sys.argv:
        out = sys.argv[sys.argv.index("--out") + 1]

    iface, peer = parse_wg(wg_conf)

    endpoint_hostport = peer.get("endpoint", "")
    if endpoint_hostport.startswith("["):              # IPv6 endpoint -> not supported here
        sys.exit("IPv6 endpoint not supported in IPv4-only mode: " + endpoint_hostport)
    host, _, port = endpoint_hostport.rpartition(":")

    config = {
        "log": {"level": "warn", "timestamp": True},
        "dns": {
            "servers": [
                {
                    "type": "udp",
                    "tag": "wg-dns",
                    "server": "10.64.0.1",
                    "detour": "wg-out",
                }
            ],
            "final": "wg-dns",
            "strategy": "ipv4_only",
        },
        "inbounds": [
            {
                "type": "socks",
                "tag": "socks-in",
                "listen": "0.0.0.0",
                "listen_port": socks_port,
                "udp_timeout": "5m",
            }
        ],
        "endpoints": [
            {
                "type": "wireguard",
                "tag": "wg-out",
                "system": False,
                "mtu": 1380,
                "address": ipv4_addresses(iface.get("address", "")),
                "private_key": iface.get("privatekey", ""),
                "peers": [
                    {
                        "address": host,
                        "port": int(port) if port else 51820,
                        "public_key": peer.get("publickey", ""),
                        "allowed_ips": ["0.0.0.0/0"],
                        "persistent_keepalive_interval": 25,
                    }
                ],
            }
        ],
        "outbounds": [{"type": "direct", "tag": "direct"}],
        "route": {"rules": [], "final": "wg-out"},
    }
    if peer.get("presharedkey"):
        config["endpoints"][0]["peers"][0]["pre_shared_key"] = peer["presharedkey"]

    text = json.dumps(config, indent=2)
    if out:
        with open(out, "w") as f:
            f.write(text + "\n")
    else:
        print(text)


if __name__ == "__main__":
    main()
