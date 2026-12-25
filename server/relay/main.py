"""The relay's HTTP front (standard library only): `python -m relay.main`.

Settings come from the environment:
  RELAY_DATA_DIR      /data         state.json (phones, tokens) and widget_key
  RELAY_PORT          8080
  RELAY_APNS_KEY_PATH, RELAY_APNS_KEY_ID, RELAY_APNS_TEAM_ID, RELAY_TOPIC (com.fettucciny.deskwidget)
  RELAY_BEHIND_CLOUDFLARE=1         take the visitor's address from CF-Connecting-IP (pairing limits)
  RELAY_VERSION                     shown by /health
"""
from __future__ import annotations

import json
import logging
import os
import re
import select
import socket
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from .apns import Apns, Sender
from .live import Relay

log = logging.getLogger("relay")
BODY_MAX = 256 * 1024
COMMAND_WAIT_MAX = 30    # seconds the widget's long poll for Pause / Continue may hold
TICK_S = 30


def build(data_dir: Path, apns: Apns, clock=time.time) -> tuple[Relay, Sender]:
    holder: dict = {}
    sender = Sender(apns, lambda push: holder["relay"].token_gone(push))
    relay = Relay(data_dir, sender.put, clock)
    holder["relay"] = relay
    return relay, sender


def handler_for(relay: Relay, version: str, behind_cloudflare: bool):
    class Handler(BaseHTTPRequestHandler):
        server_version = "DeskWidgetRelay"
        sys_version = ""
        timeout = 60   # a client that connects and says nothing doesn't keep a thread

        def log_message(self, fmt, *args) -> None:  # no access log: paths and addresses aren't needed
            pass

        # -- helpers
        def _send(self, status: int, body: dict | None = None) -> None:
            data = json.dumps(body if body is not None else {}).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            try:
                self.end_headers()
                self.wfile.write(data)
            except OSError:   # the client hung up
                self.close_connection = True

        def _hung_up(self) -> bool:
            """Whether the client closed the connection while it waited for an answer."""
            try:
                return bool(select.select([self.connection], [], [], 0)[0]) and \
                    self.connection.recv(1, socket.MSG_PEEK) == b""
            except OSError:
                return True

        def _body(self) -> dict | None:
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                return None
            if not 0 <= length <= BODY_MAX:
                return None
            try:
                body = json.loads(self.rfile.read(length) or b"{}")
            except ValueError:
                return None
            return body if isinstance(body, dict) else None

        def _bearer(self) -> str:
            auth = self.headers.get("Authorization") or ""
            return auth[7:].strip() if auth.lower().startswith("bearer ") else ""

        def _ip(self) -> str:
            if behind_cloudflare and self.headers.get("CF-Connecting-IP"):
                return self.headers["CF-Connecting-IP"].strip()
            return self.client_address[0]

        # -- routes
        def do_GET(self) -> None:
            path = self.path.split("?")[0]
            if path == "/health":
                return self._send(200, {"ok": True, "version": version})
            if path == "/v1/jobs":
                if relay.device_for(self._bearer()) is None:
                    return self._send(401, {"error": "not paired"})
                return self._send(200, relay.snapshot())
            if path == "/v1/widget/devices":
                if not relay.widget_ok(self._bearer()):
                    return self._send(401, {"error": "bad key"})
                return self._send(200, {"devices": relay.device_list()})
            if path == "/v1/widget/commands":   # long poll: Pause / Continue from the phones
                if not relay.widget_ok(self._bearer()):
                    return self._send(401, {"error": "bad key"})
                match = re.search(r"[?&]wait=(\d+)", self.path)
                wait = min(COMMAND_WAIT_MAX, int(match.group(1))) if match else 0
                commands = relay.take_commands(wait)
                if commands and self._hung_up():   # the widget restarted meanwhile: its next poll gets them
                    return relay.return_commands(commands)
                return self._send(200, {"commands": commands})
            self._send(404, {"error": "not found"})

        def do_POST(self) -> None:
            path = self.path.split("?")[0]
            body = self._body()
            if body is None:
                return self._send(400, {"error": "bad body"})
            if path == "/v1/pair":
                token = relay.redeem(str(body.get("code", "")), str(body.get("device_id", "")),
                                     str(body.get("name", "")), self._ip())
                return self._send(200, {"token": token}) if token else self._send(403, {"error": "bad code"})
            if path == "/v1/jobs/pause":
                if relay.device_for(self._bearer()) is None:
                    return self._send(401, {"error": "not paired"})
                answer = relay.ask_pause(str(body.get("id", ""))[:120], bool(body.get("pause")))
                if answer == "ok":
                    return self._send(202, {"ok": True})
                return self._send(404 if answer == "unknown" else 409, {"error": answer})
            if path.startswith("/v1/widget/"):
                if not relay.widget_ok(self._bearer()):
                    return self._send(401, {"error": "bad key"})
                if path == "/v1/widget/jobs":
                    jobs, events = body.get("jobs"), body.get("events") or []
                    if not isinstance(jobs, list) or not isinstance(events, list):
                        return self._send(400, {"error": "jobs must be a list"})
                    return self._send(200, {"devices": relay.post_jobs(jobs, events)})
                if path == "/v1/widget/pair":
                    return self._send(200, relay.new_pair_code())
            self._send(404, {"error": "not found"})

        def do_PUT(self) -> None:
            if self.path.split("?")[0] != "/v1/device":
                return self._send(404, {"error": "not found"})
            device = relay.device_for(self._bearer())
            if device is None:
                return self._send(401, {"error": "not paired"})
            body = self._body()
            if body is None:
                return self._send(400, {"error": "bad body"})
            relay.update_device(device, body)
            self._send(200, {"ok": True})

        def do_DELETE(self) -> None:
            path = self.path.split("?")[0]
            if path == "/v1/device":
                device = relay.device_for(self._bearer())
                if device is None:
                    return self._send(401, {"error": "not paired"})
                relay.unpair(device)
                return self._send(200, {"ok": True})
            match = re.fullmatch(r"/v1/widget/devices/([^/]{1,64})", path)
            if match:
                if not relay.widget_ok(self._bearer()):
                    return self._send(401, {"error": "bad key"})
                return self._send(200 if relay.unpair(match.group(1)) else 404, {})
            self._send(404, {"error": "not found"})

    return Handler


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    for noisy in ("httpx", "httpcore", "hpack"):  # httpx logs each request's URL, which holds the phone's token
        logging.getLogger(noisy).setLevel(logging.WARNING)
    env = os.environ.get
    apns = Apns(env("RELAY_APNS_KEY_PATH", ""), env("RELAY_APNS_KEY_ID", ""), env("RELAY_APNS_TEAM_ID", ""),
                env("RELAY_TOPIC", "com.fettucciny.deskwidget"))
    if not apns.enabled:
        log.warning("no APNs key: nothing will be pushed")
    relay, _sender = build(Path(env("RELAY_DATA_DIR", "/data")), apns)

    def ticker() -> None:
        while True:
            time.sleep(TICK_S)
            try:
                relay.tick()
            except Exception:
                log.exception("tick failed")

    threading.Thread(target=ticker, name="tick", daemon=True).start()
    port = int(env("RELAY_PORT", "8080"))
    server = ThreadingHTTPServer(("0.0.0.0", port), handler_for(relay, env("RELAY_VERSION", "dev"),
                                                                env("RELAY_BEHIND_CLOUDFLARE") == "1"))
    log.info("listening on %d with %d paired phone(s)", port, len(relay.devices))
    server.serve_forever()


if __name__ == "__main__":
    main()
