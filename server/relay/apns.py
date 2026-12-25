"""Pushes through Apple (APNs): token auth (one .p8 key signs a JWT Apple accepts for an hour), HTTP/2.

`Sender` sends from one thread in the order pushes were queued (an activity's end must reach Apple
before the push that starts its successor) and reports tokens Apple calls gone.
"""
from __future__ import annotations

import base64
import json
import logging
import queue
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable

log = logging.getLogger("relay.apns")

HOSTS = {"production": "https://api.push.apple.com", "development": "https://api.sandbox.push.apple.com"}
TOKEN_LIFETIME_S = 50 * 60  # Apple: refresh between 20 and 60 minutes
RETRY_S = (2, 10, 60)       # an outage of the network or of Apple: try an important push again after these
GONE_REASONS = {"BadDeviceToken", "Unregistered", "DeviceTokenNotForTopic", "ExpiredToken"}


@dataclass
class Push:
    device: str               # the relay's device id
    slot: str                 # which of its tokens: push_token | start_token | activity
    token: str
    environment: str          # production | development
    kind: str                 # alert | liveactivity | background
    payload: dict
    priority: int = 10
    collapse_id: str | None = None
    note: str = ""            # what it is, for the log (never a token or a job title)


def encode(payload) -> bytes:
    """JSON as sent. Real UTF-8: escaped (\\uXXXX), Chinese titles took twice the room and broke Apple's 4 KB limit."""
    return json.dumps(payload, separators=(",", ":"), ensure_ascii=False).encode()


def _b64(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


@dataclass
class Apns:
    key_path: str = ""
    key_id: str = ""
    team_id: str = ""
    topic: str = "com.fettucciny.deskwidget"
    memory: bool = False                      # tests: record instead of sending
    sent: list = field(default_factory=list)
    _jwt: tuple[float, str] | None = None
    _client: object | None = None

    @property
    def enabled(self) -> bool:
        return self.memory or bool(self.key_path and self.key_id and self.team_id and Path(self.key_path).is_file())

    def _token(self) -> str:
        if self._jwt and time.time() - self._jwt[0] < TOKEN_LIFETIME_S:
            return self._jwt[1]
        from cryptography.hazmat.primitives import hashes, serialization
        from cryptography.hazmat.primitives.asymmetric import ec
        from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature

        key = serialization.load_pem_private_key(Path(self.key_path).read_bytes(), password=None)
        now = time.time()
        signing_input = (_b64(json.dumps({"alg": "ES256", "kid": self.key_id}).encode()) + "." +
                         _b64(json.dumps({"iss": self.team_id, "iat": int(now)}).encode()))
        r, s = decode_dss_signature(key.sign(signing_input.encode(), ec.ECDSA(hashes.SHA256())))
        self._jwt = (now, f"{signing_input}.{_b64(r.to_bytes(32, 'big') + s.to_bytes(32, 'big'))}")
        return self._jwt[1]

    def send(self, push: Push) -> str:
        """'ok', 'gone' (the token no longer exists), 'retry' (Apple is busy) or 'error'."""
        if self.memory:
            self.sent.append(push)
            return "gone" if push.token.startswith("gone") else "ok"
        import httpx

        if self._client is None:
            self._client = httpx.Client(http2=True, timeout=15)
        topic = self.topic + (".push-type.liveactivity" if push.kind == "liveactivity" else "")
        headers = {"authorization": f"bearer {self._token()}", "apns-topic": topic,
                   "apns-push-type": push.kind, "apns-priority": str(push.priority)}
        if push.collapse_id:
            headers["apns-collapse-id"] = push.collapse_id
        host = HOSTS.get(push.environment, HOSTS["production"])
        resp = self._client.post(f"{host}/3/device/{push.token}", headers=headers,
                                 content=encode(push.payload))
        if resp.status_code == 200:
            log.info("push sent: %s", push.note or push.kind)
            return "ok"
        try:
            reason = (resp.json() if resp.content else {}).get("reason", "")
        except ValueError:
            reason = ""
        if resp.status_code == 410 or reason in GONE_REASONS:
            log.info("push: %s token gone (%s)", push.slot, reason or resp.status_code)
            return "gone"
        log.warning("push refused: %s %s (%s)", resp.status_code, reason, push.note or push.kind)
        return "retry" if resp.status_code == 429 or resp.status_code >= 500 else "error"


class Sender:
    """One thread that sends queued pushes in order."""

    def __init__(self, apns: Apns, on_gone: Callable[[Push], None]) -> None:
        self.apns = apns
        self.on_gone = on_gone
        self._queue: queue.Queue[Push | None] = queue.Queue()
        self._marks: list[threading.Event] = []
        self._thread = threading.Thread(target=self._loop, name="apns", daemon=True)
        self._thread.start()

    def put(self, pushes: list[Push]) -> None:
        if not self.apns.enabled:
            return
        for push in pushes:
            self._queue.put(push)

    def drain(self, timeout: float = 5) -> None:
        """Tests: wait until everything queued so far was sent."""
        done = threading.Event()
        self._marks.append(done)
        self._queue.put(None)
        done.wait(timeout)

    def _loop(self) -> None:
        while True:
            push = self._queue.get()
            if push is None:
                if self._marks:
                    self._marks.pop(0).set()
                continue
            # starts, ends, state changes and notifications are tried again; the next progress update replaces a lost one
            for wait in (*RETRY_S, None) if push.priority == 10 else (None,):
                try:
                    result = self.apns.send(push)
                    if result == "gone":
                        self.on_gone(push)
                except Exception as exc:  # one failed push must not stop the others
                    log.warning("push failed: %s (%s)", type(exc).__name__, push.note or push.kind)
                    result = "retry"
                if result != "retry" or wait is None:
                    break
                time.sleep(wait)
