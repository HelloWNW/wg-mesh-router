#!/usr/bin/env python3
"""Control server for the 3-slot manager.

  POST /rotate   -> queue a rotation of the CURRENT traffic slot to a new exit
  GET  /status   -> traffic pointer + all 3 slot states
  GET  /health   -> liveness
"""
import os
import json
import http.server
import socketserver

WG_ROOT = os.environ.get("WG_ROOT", "/wireguard")
REQ = os.environ.get("ROTATE_REQUEST_FILE", "/wireguard/rotate.request")
TRAFFIC = os.environ.get("TRAFFIC_STATE", "/wireguard/traffic_state.json")
PORT = int(os.environ.get("CONTROL_PORT", "9000"))


def _load(path):
    try:
        with open(path) as f:
            return json.load(f)
    except Exception:
        return {}


def status():
    out = {"traffic": _load(TRAFFIC), "slots": {}}
    for n in ("1", "2", "3"):
        out["slots"][n] = _load(os.path.join(WG_ROOT, f"active-{n}", "vpn_state.json"))
    return out


class Handler(http.server.BaseHTTPRequestHandler):
    def _send(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _rotate(self):
        os.makedirs(os.path.dirname(REQ), exist_ok=True)
        with open(REQ, "w") as f:
            f.write("1")
        self._send(202, {"accepted": True, "action": "rotate"})

    def do_POST(self):
        if self.path.rstrip("/") in ("/rotate", "/change"):
            self._rotate()
        else:
            self._send(404, {"error": "not found"})

    def do_GET(self):
        p = self.path.rstrip("/")
        if p in ("/rotate", "/change"):
            self._rotate()
        elif p == "/status":
            self._send(200, status())
        elif p in ("", "/health"):
            self._send(200, {"ok": True})
        else:
            self._send(404, {"error": "not found"})

    def log_message(self, *a):
        pass


socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(("0.0.0.0", PORT), Handler) as httpd:
    httpd.serve_forever()
