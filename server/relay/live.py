"""The relay's state and decisions: paired phones, their tokens, and which pushes a job list calls for.

Everything here runs under one lock and does no I/O but writing `state.json`; pushes go to the
`Sender` queue. `docs/PROTOCOL.md` describes what is sent when.
"""
from __future__ import annotations

import hashlib
import hmac
import json
import logging
import os
import queue
import re
import secrets
import threading
import time
from pathlib import Path
from typing import Callable

from .apns import Push, encode

log = logging.getLogger("relay")

ACTIVE = ("running", "quiet", "paused")   # paused: waiting at the user's request; the activity stays
ENDED = ("done", "failed", "lost")
STATES = ACTIVE + ENDED + ("queued",)
SHOWN = 8                      # jobs in the Live Activity (the app shows what fits)
BATCHES_SHOWN = 2              # batches are pinned first, at most this many
COLOURS = 6                    # the app's palette: each current job gets its own
LEAD_TURN_S = 60               # the Dynamic Island moves to the next job this often (with an update)
_PROGRAMS = {"comsol", "matlab", "python", "python3", "blender", "ffmpeg", "job", "task", "run", "the", "a", "an"}
TITLE_MAX, MESSAGE_MAX = 48, 80
PROGRESS_EVERY_S = 60          # progress-only updates at most this often
KEEPALIVE_S = 240              # ... and at least this often while active
STALE_S = 600                  # the activity says "no news from the PC" this long after the PC's last report
DISMISS_S = 900                # an ended activity stays on the Lock Screen this long
ROTATE_S = 7.5 * 3600          # iOS ends an activity at 8 h: replace it before
START_RETRY_S = 120            # push-to-start again if the phone reported no activity by then
START_AFTER_S = 60             # start an activity only for a job that has run this long: a 4-s deploy woke the phone
CHECK_S = 900                  # while jobs run, wake the app this often to say whether its activity still shows
COMMAND_S = 120                # a Pause / Continue nobody fetched by then is dropped (the PC was off)
REVIEW_S = 86400               # a review page opened on a phone works this long
CLAUDE_S = 300                 # the Claude window's page works this long after its last request
STATE_MAX = 3500               # bytes of ContentState: a whole push may have 4096
PAIR_CODE_S = 600
PAIR_FAILS_MAX = 5
IP_TRIES_MAX, IP_WINDOW_S = 20, 600


def _hash(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


def _text(value, limit: int) -> str:
    text = " ".join(str(value or "").split())
    return text if len(text) <= limit else text[: limit - 1].rstrip() + "…"


def _num(value) -> float | None:
    if isinstance(value, bool) or value is None:
        return None
    try:
        number = float(value)
    except (TypeError, ValueError):
        return None
    return number if number == number and abs(number) != float("inf") else None


def short_title(title: str, limit: int = 10) -> str:
    """A label for a small gauge: brackets and program names dropped, a code-like name kept whole.
    "COMSOL F1-TB-4Hz hSkMC tetanus at 4 Hz" -> "F1-TB-4Hz"; "F1 study (COMSOL batch)" -> "F1 study"."""
    text = re.sub(r"[\(\[\{][^\)\]\}]*[\)\]\}]?", " ", str(title or ""))
    words = [w.strip(":,;·-–—") for w in text.split()]
    words = [w for w in words if w and w.lower() not in _PROGRAMS] or [w for w in str(title or "").split() if w]
    if not words:
        return ""
    out = words[0]
    for word in words[1:]:
        if len(out) >= 6 or len(out) + 1 + len(word) > limit:
            break
        out += " " + word
    return out if len(out) <= limit else out[: limit - 1] + "…"


def job_view(job: dict, now: float, colour: int | None = None) -> dict:
    """One job as the app decodes it (PROTOCOL.md, `Job`)."""
    state = job.get("state") if job.get("state") in STATES else "running"
    eta, at = _num(job.get("eta")), _num(job.get("at")) or now
    fraction = _num(job.get("fraction"))
    return {
        "id": _text(job.get("key") or job.get("id"), 120),
        "title": _text(job.get("title"), TITLE_MAX),
        "host": _text(job.get("host"), 32),
        "state": state,
        "fraction": None if fraction is None else min(1.0, max(0.0, fraction)),
        "current": _num(job.get("current")),
        "total": _num(job.get("total")),
        "unit": _text(job.get("unit"), 16),
        "batch": bool(job.get("batch")),
        "etaAt": round(at + eta) if eta is not None and state in ACTIVE else None,
        "startedAt": _num(job.get("started")) or now,
        "endedAt": _num(job.get("ended")),
        "message": _text(job.get("message"), MESSAGE_MAX),
        "short": short_title(job.get("title")),
        "colour": colour,
        "pausable": bool(job.get("pausable")),
        "pauseAsked": bool(job.get("pause_asked") or job.get("pauseAsked")),
        "review": int(_num(job.get("review")) or 0) or None,
    }


def content_state(jobs: list[dict], now: float, colours: dict[str, int] | None = None) -> dict:
    """The Live Activity's ContentState: running batches pinned first (oldest first), then running
    jobs, then the newest finished. `lead` is the job the Dynamic Island shows: a batch while any
    runs, else a single job; it moves to the next one every LEAD_TURN_S."""
    colours = colours or {}
    views = [job_view(j, now, colours.get(str(j.get("key") or j.get("id")))) for j in jobs]
    by_start = lambda v: v["startedAt"]
    batches = sorted((v for v in views if v["state"] in ACTIVE and v["batch"]), key=by_start)
    singles = sorted((v for v in views if v["state"] in ACTIVE and not v["batch"]), key=by_start)
    ended = sorted((v for v in views if v["state"] in ENDED), key=lambda v: -(v["endedAt"] or 0))
    # no messages: the activity doesn't draw them (the app's list has its own jobs), and a push is small
    shown = [{**v, "message": ""} for v in (batches[:BATCHES_SHOWN] + singles + batches[BATCHES_SHOWN:] + ended)[:SHOWN]]
    while len(shown) > 1 and len(encode(shown)) > STATE_MAX:
        shown.pop()
    pool = [i for i, v in enumerate(shown) if v["state"] in ACTIVE and v["batch"] and v["state"] != "paused"] or \
           [i for i, v in enumerate(shown) if v["state"] in ACTIVE and v["state"] != "paused"] or \
           [i for i, v in enumerate(shown) if v["state"] in ACTIVE and v["batch"]] or \
           [i for i, v in enumerate(shown) if v["state"] in ACTIVE]
    lead = pool[int(now // LEAD_TURN_S) % len(pool)] if pool else (0 if shown else None)
    paused = sum(v["state"] == "paused" for v in batches + singles)
    return {"jobs": shown, "running": len(batches) + len(singles) - paused, "paused": paused, "lead": lead,
            "queued": sum(v["state"] == "queued" for v in views), "updatedAt": round(now)}


def assign_colours(jobs: list[dict], colours: dict[str, int]) -> dict[str, int]:
    """Each current job keeps its colour; a new one takes the first colour no current job has."""
    keys = [str(j.get("key") or j.get("id")) for j in jobs if j.get("state") != "queued"]
    kept = {k: c for k, c in colours.items() if k in keys}
    for key in keys:
        if key not in kept:
            used = set(kept.values())
            kept[key] = next((c for c in range(COLOURS) if c not in used), len(kept) % COLOURS)
    return kept


def _signature(state: dict) -> str:
    """What counts as a change worth a progress update (the update time and eta jitter don't)."""
    jobs = [{**j, "etaAt": None if j["etaAt"] is None else j["etaAt"] // 30,
             "fraction": None if j["fraction"] is None else round(j["fraction"], 3)} for j in state["jobs"]]
    return json.dumps([jobs, state["running"], state["queued"], state.get("lead")], sort_keys=True)


def _states(state: dict) -> str:
    """Which jobs are in which state: a change here is sent at once."""
    return json.dumps([[j["id"], j["state"], j.get("pauseAsked"), j.get("review")] for j in state["jobs"]] + [state["running"], state["queued"]])


class Fetch:
    """One request of a phone's review page on its way to the PC and back. The answer is streamed: the widget's
    upload stays open (`done`) while the phone's connection reads from it, so no sheet is held in memory."""

    def __init__(self) -> None:
        self.reply: queue.Queue = queue.Queue(1)   # (status, headers, length, file)
        self.done = threading.Event()


class Relay:
    def __init__(self, data_dir: Path, send: Callable[[list[Push]], None], clock: Callable[[], float] = time.time):
        self.dir = Path(data_dir)
        self.dir.mkdir(parents=True, exist_ok=True)
        self.path = self.dir / "state.json"
        self.send = send
        self.clock = clock
        self.lock = threading.RLock()
        self.jobs: list[dict] = []
        self.jobs_at = 0.0
        self.colours: dict[str, int] = {}
        self.commands: dict[str, tuple[dict, float]] = {}   # job key or fetch id -> (command, when asked), for the widget
        self.commands_ready = threading.Condition(self.lock)
        self.reviews: dict[str, dict] = {}   # secret in a review page's address -> whose and which question
        self.fetches: dict[str, Fetch] = {}
        self.pair: dict | None = None
        self.ip_tries: dict[str, list[float]] = {}
        self.devices: dict[str, dict] = {}
        if self.path.exists():  # unreadable: don't start, or the next save would wipe the paired phones
            self.devices = json.loads(self.path.read_text("utf-8")).get("devices", {})
        self.widget_key = self._widget_key()

    # ---------------------------------------------------------------- storage
    def _widget_key(self) -> str:
        path = self.dir / "widget_key"
        if not path.exists():
            path.write_text(secrets.token_urlsafe(32), "utf-8")
            os.chmod(path, 0o600)
            log.info("made a new widget key")
        return path.read_text("utf-8").strip()

    def _save(self) -> None:
        tmp = self.path.with_suffix(".tmp")
        tmp.write_text(json.dumps({"devices": self.devices}, indent=1), "utf-8")
        os.replace(tmp, self.path)

    # ---------------------------------------------------------------- authentication
    def widget_ok(self, token: str) -> bool:
        return bool(token) and hmac.compare_digest(token.encode(), self.widget_key.encode())

    def device_for(self, token: str) -> str | None:
        if not token:
            return None
        wanted = _hash(token)
        with self.lock:
            for device_id, dev in self.devices.items():
                if hmac.compare_digest(dev["token_hash"], wanted):
                    return device_id
        return None

    # ---------------------------------------------------------------- pause / continue
    def ask_pause(self, key: str, pause: bool) -> str:
        """A phone asks a job to wait or go on. 'ok', or why not ('unknown', 'not pausable')."""
        with self.lock:
            job = next((j for j in self.jobs if str(j.get("key") or j.get("id")) == key), None)
            if job is None or job.get("state") not in ACTIVE:
                return "unknown"
            if not job.get("pausable"):
                return "not pausable"
            self.commands[key] = ({"id": key, "pause": bool(pause)}, self.clock())   # a newer request for the same job replaces the older
            self.commands_ready.notify_all()
            log.info("a phone asked a job to %s", "pause" if pause else "go on")
            return "ok"

    def take_commands(self, wait: float) -> list[dict]:
        """The widget's long poll: the waiting requests, or [] after `wait` seconds."""
        with self.lock:
            if not self.commands and wait > 0:
                self.commands_ready.wait(wait)
            out = [command for command, asked in self.commands.values() if self.clock() - asked < COMMAND_S]
            self.commands.clear()
            return out

    def return_commands(self, commands: list[dict]) -> None:
        """The widget hung up before it got these (it restarted): keep them for its next poll."""
        with self.lock:
            for c in commands:
                self.commands.setdefault(c["id"], (c, self.clock()))
            self.commands_ready.notify_all()

    # ---------------------------------------------------------------- reviews, and the Claude window
    # The page and its sheets are on the PC. A web view can't send the phone's token with every picture, so the
    # page gets an address with a secret of its own; what it asks goes to the widget as a command.
    def open_review(self, device_id: str, key: str) -> str | None:
        """The secret for a job's review page, or None if it doesn't ask for a review (any more)."""
        with self.lock:
            now = self.clock()
            self._forget_pages(now)
            job = next((j for j in self.jobs if str(j.get("key")) == key and j.get("review")), None)
            if job is None:
                return None
            token = secrets.token_urlsafe(32)
            self.reviews[token] = {"device": device_id, "job": key, "asked": job.get("asked"),
                                   "until": now + REVIEW_S}
            return token

    def open_claude(self, device_id: str) -> str:
        """The secret for the page that shows the PC's Claude window. The widget refuses it unless its user allowed it."""
        with self.lock:
            now = self.clock()
            self._forget_pages(now)
            token = secrets.token_urlsafe(32)
            self.reviews[token] = {"device": device_id, "job": "", "asked": None, "window": "claude", "until": now + CLAUDE_S}
            log.info("a phone opened the Claude window")
            return token

    def _forget_pages(self, now: float) -> None:
        self.reviews = {t: r for t, r in self.reviews.items() if now < r["until"]}

    def ask_review(self, token: str, method: str, path: str, range_: str, body: str) -> tuple[str, Fetch] | None:
        """Pass a request of a review page to the widget; None if its address isn't valid (any more)."""
        with self.lock:
            review = self.reviews.get(token)
            if review is None or review["device"] not in self.devices or self.clock() >= review["until"]:
                return None
            if "window" in review:
                review["until"] = self.clock() + CLAUDE_S
            fetch_id, fetch = secrets.token_urlsafe(16), Fetch()
            self.fetches[fetch_id] = fetch
            self.commands[fetch_id] = ({"id": fetch_id, "fetch": {
                "session": token, "job": review["job"], "asked": review["asked"],
                "method": method, "path": path, "range": range_, "body": body,
                **({"window": review["window"]} if "window" in review else {})}}, self.clock())
            self.commands_ready.notify_all()
            return fetch_id, fetch

    def is_taken(self, fetch_id: str) -> bool:
        """Whether the widget has fetched this request (so the PC is on)."""
        with self.lock:
            return fetch_id not in self.commands

    def take_fetch(self, fetch_id: str) -> Fetch | None:
        """The widget has the answer, or the phone gave up waiting: either way it is no longer asked."""
        with self.lock:
            self.commands.pop(fetch_id, None)
            return self.fetches.pop(fetch_id, None)

    # ---------------------------------------------------------------- pairing
    def new_pair_code(self) -> dict:
        with self.lock:
            code = f"{secrets.randbelow(1_000_000):06d}"
            self.pair = {"code": code, "expires": self.clock() + PAIR_CODE_S, "fails": 0}
            log.info("pairing code made")
            return {"code": code, "expires": round(self.pair["expires"])}

    def redeem(self, code: str, device_id: str, name: str, ip: str) -> str | None:
        """A token for the phone, or None (bad, used up or expired code; too many tries)."""
        now = self.clock()
        with self.lock:
            self.ip_tries = {i: kept for i, all_ in self.ip_tries.items()
                             if (kept := [t for t in all_ if now - t < IP_WINDOW_S])}
            tries = self.ip_tries.setdefault(ip, [])
            tries.append(now)
            if len(tries) > IP_TRIES_MAX:
                log.warning("pairing: too many tries from one address")
                return None
            pair = self.pair
            if not pair or now > pair["expires"]:
                return None
            if not hmac.compare_digest(str(code).strip().encode(), pair["code"].encode()):
                pair["fails"] += 1
                if pair["fails"] >= PAIR_FAILS_MAX:
                    self.pair = None
                    log.warning("pairing: code ended after %d wrong tries", PAIR_FAILS_MAX)
                return None
            self.pair = None
            device_id = _text(device_id, 64) or secrets.token_hex(8)
            token = secrets.token_urlsafe(32)
            self.devices[device_id] = {"name": _text(name, 60) or "iPhone", "paired": round(now),
                                       "token_hash": _hash(token), "environment": "production",
                                       "push_token": "", "start_token": "", "activity": None,
                                       "starting": None, "dismissed": []}
            self._save()
            log.info("paired a phone (%d in all)", len(self.devices))
            return token

    def unpair(self, device_id: str) -> bool:
        with self.lock:
            if self.devices.pop(device_id, None) is None:
                return False
            self._save()
            log.info("unpaired a phone (%d left)", len(self.devices))
            return True

    def device_list(self) -> list[dict]:
        with self.lock:
            return [{"id": i, "name": d["name"], "paired": d["paired"], "push": bool(d["push_token"]),
                     "start": bool(d["start_token"]), "activity": bool((d["activity"] or {}).get("token"))}
                    for i, d in self.devices.items()]

    # ---------------------------------------------------------------- the phone's tokens
    def update_device(self, device_id: str, body: dict) -> None:
        with self.lock:
            dev = self.devices[device_id]
            if body.get("environment") in ("production", "development"):
                dev["environment"] = body["environment"]
            for slot in ("push_token", "start_token"):
                if isinstance(body.get(slot), str):
                    dev[slot] = _text(body[slot], 400)
            gone = body.get("activity_gone")
            if dev["activity"] and (gone is True or (isinstance(gone, str) and gone == dev["activity"].get("id"))):
                # iOS ended it (an app update, its own limits): true when the app found none showing, else the
                # ended one's id (not one this relay replaced). Not a swipe, so _plan starts a new one at once
                dev["activity"] = None
                dev["starting"] = None
            elif "activity" in body:
                act = body["activity"]
                if act is None:  # the user swiped it away: don't bring it back for the same jobs
                    old = dev["activity"]
                    dev["activity"] = None
                    dev["starting"] = None
                    if old and not old.get("ended"):
                        dev["dismissed"] = [j["key"] for j in self.jobs if j.get("state") in ACTIVE]
                elif isinstance(act, dict) and act.get("token"):
                    old = dev["activity"] or {}
                    same = old.get("id") == act.get("id")
                    dev["activity"] = {"id": _text(act.get("id"), 80), "token": _text(act["token"], 400),
                                       "started": old.get("started", self.clock()) if same else self.clock(),
                                       "sig": old.get("sig", "") if same else "",
                                       "states": old.get("states", "") if same else "",
                                       "sent": old.get("sent", 0) if same else 0, "ended": False}
                    dev["starting"] = None
                    dev["checked"] = self.clock()  # just heard from the app: the first check comes later
            self._save()
            self._plan()  # a new activity gets the current state at once

    def token_gone(self, push: Push) -> None:
        with self.lock:
            dev = self.devices.get(push.device)
            if dev is None:
                return
            if push.slot == "activity":
                if (dev["activity"] or {}).get("token") == push.token:
                    dev["activity"] = None
            elif dev.get(push.slot) == push.token:
                dev[push.slot] = ""
            self._save()

    # ---------------------------------------------------------------- jobs in, pushes out
    def post_jobs(self, jobs: list[dict], events: list[dict]) -> int:
        with self.lock:
            self.jobs = [j for j in jobs if isinstance(j, dict)][:200]
            self.colours = assign_colours(self.jobs, self.colours)
            self.jobs_at = self.clock()
            pushes = self._alerts(events)
            self.send(pushes)
            self._plan()
            return len(self.devices)

    def snapshot(self) -> dict:
        with self.lock:
            now = self.clock()
            return {"state": content_state(self.jobs, now, self.colours),
                    "jobs": [job_view(j, now, self.colours.get(str(j.get("key")))) for j in self.jobs],
                    "at": round(self.jobs_at)}

    def tick(self) -> None:
        """Every ~30 s: keep-alive updates and replacing activities near iOS's 8-hour end."""
        with self.lock:
            self._plan()

    def _alerts(self, events: list[dict]) -> list[Push]:
        pushes = []
        for event in events[:20]:
            if not isinstance(event, dict) or event.get("kind") not in (*ENDED, "review"):
                continue
            # sent twice (a retry after a lost answer), it shows once
            collapse = _hash(json.dumps([event.get("id"), event.get("title"), event.get("body")]))[:32]
            payload = {"aps": {"alert": {"title": _text(event.get("title"), 60),
                                         "body": _text(event.get("body"), 180)},
                               "sound": "default", "thread-id": "computation", "category": "COMPUTATION"},
                       "job": {"id": _text(event.get("id"), 120), "state": event["kind"]}}
            for device_id, dev in self.devices.items():
                if dev["push_token"]:
                    pushes.append(Push(device_id, "push_token", dev["push_token"], dev["environment"], "alert",
                                       payload, 10, collapse, note=f"job {event['kind']}"))
        return pushes

    def _plan(self) -> None:
        now = self.clock()
        if not self.jobs_at:
            return  # just started: the PC hasn't said yet what runs (an empty list would end the activity)
        active_keys = [j.get("key") for j in self.jobs if j.get("state") in ACTIVE]
        if active_keys and now - self.jobs_at >= STALE_S:
            return  # the PC went silent: its last list is old, so let the activity go stale and say so
        stale = int(self.jobs_at + STALE_S)
        state = content_state(self.jobs, now, self.colours)
        sig, states = _signature(state), _states(state)
        pushes: list[Push] = []
        changed = False
        for device_id, dev in self.devices.items():
            env = dev["environment"]
            act = dev["activity"]

            def activity_push(event: str, priority: int, note: str, extra: dict | None = None) -> Push:
                aps = {"timestamp": int(now), "event": event, "content-state": state, **(extra or {})}
                return Push(device_id, "activity", act["token"], env, "liveactivity", {"aps": aps}, priority,
                            note=note)

            if active_keys:
                if act and act.get("token") and not act["ended"] and now - act["started"] > ROTATE_S:
                    pushes.append(activity_push("end", 10, "activity replaced (8-hour limit)",
                                                {"dismissal-date": int(now)}))
                    dev["activity"] = act = None
                    dev["dismissed"] = []
                    changed = True
                if not act or act["ended"]:
                    if set(active_keys) <= set(dev.get("dismissed") or []):
                        continue  # swiped away: wait for a new job
                    if not any(j["state"] in ACTIVE and now - j["startedAt"] >= START_AFTER_S for j in state["jobs"]):
                        continue  # nothing has run a minute yet: short jobs never light up the phone
                    if dev["start_token"] and (not dev["starting"] or now - dev["starting"] > START_RETRY_S):
                        first = next(j for j in state["jobs"] if j["state"] in ACTIVE) if state["running"] else None
                        aps = {"timestamp": int(now), "event": "start", "content-state": state,
                               "attributes-type": "ComputationAttributes", "attributes": {"title": "Computation"},
                               "stale-date": stale,
                               "alert": {"title": "Computation started",
                                         "body": first["title"] if first else "A job is running"}}
                        pushes.append(Push(device_id, "start_token", dev["start_token"], env, "liveactivity",
                                           {"aps": aps}, 10, note="activity start"))
                        dev["starting"] = now
                        dev["dismissed"] = []
                        changed = True
                    continue
                if not act.get("token"):
                    continue
                if dev["push_token"] and now - dev.get("checked", 0) >= CHECK_S:
                    # APNs accepts updates for an activity iOS has ended: only the app can tell
                    pushes.append(Push(device_id, "push_token", dev["push_token"], env, "background",
                                       {"aps": {"content-available": 1}, "check": "activity"}, 5,
                                       note="activity check"))
                    dev["checked"] = now
                if states != act["states"]:
                    priority, note = 10, "activity update (state)"
                elif sig != act["sig"] and now - act["sent"] >= PROGRESS_EVERY_S:
                    priority, note = 5, "activity update (progress)"
                elif now - act["sent"] >= KEEPALIVE_S:
                    priority, note = 5, "activity update (keep-alive)"
                else:
                    continue
                pushes.append(activity_push("update", priority, note, {"stale-date": stale}))
                act.update(sig=sig, states=states, sent=now)
                changed = True
            else:
                dev["starting"] = None
                if dev.get("dismissed"):
                    dev["dismissed"] = []
                    changed = True
                if act and act.get("token") and not act["ended"]:
                    pushes.append(activity_push("end", 10, "activity end", {"dismissal-date": int(now + DISMISS_S)}))
                    act.update(ended=True, sig=sig, states=states, sent=now)
                    changed = True
        if changed:
            self._save()
        self.send(pushes)
