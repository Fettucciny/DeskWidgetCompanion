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
import queue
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
REVIEW_WAIT_S = 20       # how long a review page waits for the PC to take a request
ANSWER_WAIT_S = 70       # ... and then for its answer: a sheet can have 100 pictures, sent a few at a time (Cloudflare: 100 s in all)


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
            self._write(status, "application/json", json.dumps(body if body is not None else {}).encode())

        def _write(self, status: int, kind: str, data: bytes) -> None:
            self.send_response(status)
            self.send_header("Content-Type", kind)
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
            length = self._length()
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

        def _length(self) -> int:
            """The body's length, -1 if it isn't given properly."""
            text = self.headers.get("Content-Length") or "0"
            return int(text) if text.isdecimal() else -1

        # -- reviews: the phone's page <-> the PC
        def _copy(self, source, length: int, out) -> None:
            while length > 0 and (chunk := source.read(min(length, 1 << 16))):
                out.write(chunk)
                length -= len(chunk)

        def _text(self, status: int, text: str) -> None:
            self._write(status, "text/plain; charset=utf-8", text.encode())

        def _review(self) -> None:
            """/r/<secret>/<path>: the widget answers this one (services/phone.py there)."""
            token, _, path = self.path.split("?")[0][len("/r/"):].partition("/")
            length = self._length()
            if not 0 <= length <= BODY_MAX:
                return self._text(400, "This can't be read.")
            asked = relay.ask_review(token, self.command, path, self.headers.get("Range") or "",
                                     self.rfile.read(length).decode("utf-8", "replace"))
            if asked is None:
                return self._text(404, "This page is no longer valid. Open the review again.")
            fetch_id, fetch = asked
            try:
                try:
                    reply = fetch.reply.get(timeout=REVIEW_WAIT_S)
                except queue.Empty:
                    if not relay.is_taken(fetch_id):
                        raise
                    reply = fetch.reply.get(timeout=ANSWER_WAIT_S)
                status, headers, size, source = reply
                self.send_response(status)
                for name, value in headers.items():
                    self.send_header(name, value)
                self.send_header("Content-Length", str(size))
                self.send_header("Cache-Control", "no-store, no-transform")   # Cloudflare keeps and changes nothing
                self.end_headers()
                self._copy(source, size, self.wfile)
            except queue.Empty:
                self._text(503, "The PC doesn't answer. Is it on?")
            except OSError:   # one side hung up
                self.close_connection = True
            finally:
                relay.take_fetch(fetch_id)
                fetch.done.set()

        def _review_reply(self, fetch_id: str) -> None:
            """The widget's answer: held open while the phone's connection reads the body from it."""
            fetch, length, status = relay.take_fetch(fetch_id), self._length(), self.headers.get("X-Status") or ""
            if fetch is None or length < 0 or not re.fullmatch(r"[2-5]\d\d", status):
                self.close_connection = True
                return self._send(404, {"error": "nobody waits for this"})
            headers = {name: self.headers[name] for name in ("Content-Type", "Content-Range", "Accept-Ranges")
                       if self.headers.get(name)}
            fetch.reply.put((int(status), headers, length, self.rfile))
            fetch.done.wait()
            self._send(200, {"ok": True})

        # -- routes
        def do_GET(self) -> None:
            path = self.path.split("?")[0]
            if path.startswith("/r/"):
                return self._review()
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
            if path.startswith("/r/"):
                return self._review()
            if path.startswith("/v1/widget/fetched/"):   # not JSON, and any size
                if not relay.widget_ok(self._bearer()):
                    return self._send(401, {"error": "bad key"})
                return self._review_reply(path.rsplit("/", 1)[1])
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
            if path == "/v1/reviews":
                device = relay.device_for(self._bearer())
                if device is None:
                    return self._send(401, {"error": "not paired"})
                token = relay.open_review(device, str(body.get("id", ""))[:120])
                return self._send(200, {"path": f"r/{token}/"}) if token else self._send(404, {"error": "no review"})
            if path == "/v1/claude":
                device = relay.device_for(self._bearer())
                if device is None:
                    return self._send(401, {"error": "not paired"})
                return self._send(200, {"path": f"r/{relay.open_claude(device)}/"})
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


class Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 256   # a review sheet's pictures all connect at once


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
    server = Server(("0.0.0.0", port), handler_for(relay, env("RELAY_VERSION", "dev"), env("RELAY_BEHIND_CLOUDFLARE") == "1"))
    log.info("listening on %d with %d paired phone(s)", port, len(relay.devices))
    server.serve_forever()


if __name__ == "__main__":
    main()
