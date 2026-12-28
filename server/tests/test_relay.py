"""The relay's decisions, with a fake clock and APNs recording instead of sending."""
from __future__ import annotations

import json
import socket
import threading
import time
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer

import pytest

from relay.apns import Apns, Push, Sender, encode
from relay.live import KEEPALIVE_S, ROTATE_S
from relay.main import Server, build, handler_for


class Clock:
    def __init__(self) -> None:
        self.t = 1_800_000_000.0

    def __call__(self) -> float:
        return self.t


@pytest.fixture
def env(tmp_path):
    clock = Clock()
    apns = Apns(memory=True)
    relay, sender = build(tmp_path, apns, clock)

    def sent():
        sender.drain()
        out = list(apns.sent)
        apns.sent.clear()
        return out

    return relay, clock, sent


def job(key="a.json", state="running", fraction=0.1, **kw):
    return {"key": key, "title": "F1 study", "state": state, "fraction": fraction, "current": None, "total": None,
            "unit": "", "message": "", "started": 1_799_999_000.0, "updated": 1_800_000_000.0, "ended": None,
            "host": "", "eta": 600, "at": 1_800_000_000.0, "batch": False, **kw}


def paired(relay, start=True, push=True):
    code = relay.new_pair_code()["code"]
    token = relay.redeem(code, "dev1", "Test phone", "1.2.3.4")
    device = relay.device_for(token)
    relay.update_device(device, {"environment": "development", "push_token": "p" * 64 if push else "",
                                 "start_token": "s" * 64 if start else ""})
    return device, token


def test_pairing_code_works_once(env):
    relay, clock, _ = env
    code = relay.new_pair_code()["code"]
    assert relay.redeem("000000" if code != "000000" else "111111", "d", "n", "ip") is None
    token = relay.redeem(code, "d", "n", "ip")
    assert token and relay.device_for(token) == "d"
    assert relay.redeem(code, "d2", "n", "ip") is None  # used up
    assert relay.device_for("nonsense") is None


def test_pairing_code_dies_after_wrong_tries_and_expiry(env):
    relay, clock, _ = env
    code = relay.new_pair_code()["code"]
    wrong = "000000" if code != "000000" else "111111"
    for _ in range(5):
        assert relay.redeem(wrong, "d", "n", "ip") is None
    assert relay.redeem(code, "d", "n", "ip") is None
    code = relay.new_pair_code()["code"]
    clock.t += 601
    assert relay.redeem(code, "d", "n", "ip2") is None


def test_start_update_progress_end(env):
    relay, clock, sent = env
    device, _ = paired(relay)
    assert sent() == []

    relay.post_jobs([job()], [])
    [start] = sent()
    assert (start.kind, start.slot, start.environment) == ("liveactivity", "start_token", "development")
    aps = start.payload["aps"]
    assert aps["event"] == "start" and aps["attributes-type"] == "ComputationAttributes"
    assert aps["content-state"]["jobs"][0]["etaAt"] == 1_800_000_600
    assert aps["alert"]["title"] == "Computation started"

    relay.post_jobs([job(fraction=0.2)], [])
    assert sent() == []  # waiting for the phone to report the activity

    relay.update_device(device, {"activity": {"id": "A1", "token": "t" * 64}})
    [first] = sent()
    assert first.slot == "activity" and first.priority == 10 and first.payload["aps"]["event"] == "update"

    clock.t += 30
    relay.post_jobs([job(fraction=0.3)], [])
    assert sent() == []  # progress only, under a minute
    clock.t += 31
    relay.post_jobs([job(fraction=0.4)], [])
    [progress] = sent()
    assert progress.priority == 5

    clock.t += 5
    relay.post_jobs([job(fraction=0.4), job("b.json")], [])
    [state_change] = sent()
    assert state_change.priority == 10 and state_change.payload["aps"]["content-state"]["running"] == 2

    clock.t += KEEPALIVE_S
    relay.tick()
    [keepalive] = sent()
    assert keepalive.priority == 5

    done = [job(state="done", ended=clock.t), job("b.json", state="done", ended=clock.t)]
    relay.post_jobs(done, [{"kind": "done", "id": "a.json", "title": "Computation finished", "body": "F1 · took 1 h"}])
    pushes = sent()
    assert [(p.kind, p.slot) for p in pushes] == [("alert", "push_token"), ("liveactivity", "activity")]
    assert pushes[0].payload["aps"]["alert"]["body"] == "F1 · took 1 h"
    assert pushes[1].payload["aps"]["event"] == "end" and "dismissal-date" in pushes[1].payload["aps"]

    relay.post_jobs(done, [])
    assert sent() == []  # ended once

    relay.post_jobs([job("c.json")], [])
    [again] = sent()
    assert again.slot == "start_token"  # a new job: a new activity


def test_swiped_away_stays_away_until_a_new_job(env):
    relay, clock, sent = env
    device, _ = paired(relay)
    relay.post_jobs([job()], [])
    relay.update_device(device, {"activity": {"id": "A1", "token": "t" * 64}})
    sent()
    relay.update_device(device, {"activity": None})
    clock.t += 600
    relay.post_jobs([job(fraction=0.9)], [])
    relay.tick()
    assert sent() == []
    relay.post_jobs([job(fraction=0.9), job("b.json")], [])
    [start] = sent()
    assert start.slot == "start_token"


def test_replaced_before_eight_hours(env):
    relay, clock, sent = env
    device, _ = paired(relay)
    relay.post_jobs([job()], [])
    relay.update_device(device, {"activity": {"id": "A1", "token": "t" * 64}})
    sent()
    clock.t += ROTATE_S + 1
    relay.post_jobs([job()], [])
    end, start = sent()
    assert end.payload["aps"]["event"] == "end" and start.slot == "start_token"


def test_push_to_start_retried_if_no_activity_reported(env):
    relay, clock, sent = env
    paired(relay)
    relay.post_jobs([job()], [])
    assert len(sent()) == 1
    clock.t += 60
    relay.tick()
    assert sent() == []
    clock.t += 61
    relay.tick()
    assert len(sent()) == 1


def test_gone_tokens_are_dropped(env):
    relay, clock, sent = env
    device, _ = paired(relay)
    relay.update_device(device, {"push_token": "gone" + "p" * 60})
    relay.post_jobs([job(state="failed", ended=clock.t)], [{"kind": "failed", "id": "a", "title": "x", "body": "y"}])
    sent()
    assert relay.devices[device]["push_token"] == ""


def test_state_size_and_order(env):
    relay, clock, _ = env
    jobs = [job(f"r{i}.json", started=1_799_000_000.0 + i, title="COMSOL " + "y" * 120, message="m" * 200) for i in range(9)]
    jobs += [job("q.json", state="queued"), job("d.json", state="done", ended=clock.t, title="x" * 200)]
    relay.post_jobs(jobs, [])
    state = relay.snapshot()["state"]
    assert [j["id"] for j in state["jobs"]] == [f"r{i}.json" for i in range(8)]
    assert state["running"] == 9 and state["queued"] == 1
    payload = {"aps": {"event": "update", "content-state": state, "timestamp": 1, "stale-date": 1}}
    assert len(json.dumps(payload)) < 4096


def test_batches_pinned_first_and_lead(env):
    relay, clock, _ = env
    jobs = [job("a.json", started=1.0), job("b.json", started=2.0, batch=True, total=8, current=5),
            job("c.json", started=3.0), job("d.json", started=4.0, batch=True, total=4, current=1)]
    relay.post_jobs(jobs, [])
    state = relay.snapshot()["state"]
    assert [j["id"] for j in state["jobs"]] == ["b.json", "d.json", "a.json", "c.json"]
    leads = set()
    for _ in range(4):
        leads.add(relay.snapshot()["state"]["lead"])
        clock.t += 60
    assert leads == {0, 1}  # batches only while one runs
    relay.post_jobs([job("a.json", started=1.0), job("c.json", started=3.0)], [])
    leads = set()
    for _ in range(4):
        leads.add(relay.snapshot()["state"]["lead"])
        clock.t += 60
    assert leads == {0, 1}  # then the single jobs


def test_paused_job_keeps_the_activity(env):
    relay, clock, sent = env
    device, _ = paired(relay)
    relay.post_jobs([job(pausable=True)], [])
    assert [p.payload["aps"]["event"] for p in sent()] == ["start"]
    relay.update_device(device, {"activity": {"id": "A1", "token": "t" * 64}})
    sent()
    clock.t += 5
    relay.post_jobs([job(pausable=True, pause_asked=True)], [])   # "pausing…" goes out at once
    pushes = sent()
    assert len(pushes) == 1 and pushes[0].payload["aps"]["event"] == "update"
    assert pushes[0].payload["aps"]["content-state"]["jobs"][0]["pauseAsked"] is True
    clock.t += 5
    relay.post_jobs([job(state="paused", pausable=True, pause_asked=True, eta=None)], [])
    state = relay.snapshot()["state"]
    assert state["running"] == 0 and state["paused"] == 1 and state["lead"] == 0
    assert all(p.payload["aps"]["event"] == "update" for p in sent())   # not ended
    assert relay.ask_pause("a.json", False) == "ok"
    assert relay.take_commands(0) == [{"id": "a.json", "pause": False}]


def test_colours_stay_and_differ(env):
    relay, clock, _ = env
    relay.post_jobs([job("a.json"), job("b.json")], [])
    first = {j["id"]: j["colour"] for j in relay.snapshot()["jobs"]}
    assert len(set(first.values())) == 2
    relay.post_jobs([job("b.json"), job("c.json")], [])
    second = {j["id"]: j["colour"] for j in relay.snapshot()["jobs"]}
    assert second["b.json"] == first["b.json"] and second["c.json"] != second["b.json"]


def test_http_round_trip(tmp_path):
    apns = Apns(memory=True)
    relay, sender = build(tmp_path, apns)
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler_for(relay, "test", False))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_address[1]}"

    def call(method, path, body=None, token=""):
        req = urllib.request.Request(base + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                     headers={"Authorization": f"Bearer {token}"} if token else {})
        try:
            with urllib.request.urlopen(req) as resp:
                return resp.status, json.loads(resp.read())
        except urllib.error.HTTPError as exc:
            return exc.code, json.loads(exc.read() or b"{}")

    try:
        assert call("GET", "/health")[1]["ok"] is True
        assert call("POST", "/v1/widget/pair", {})[0] == 401
        assert call("GET", "/v1/jobs")[0] == 401
        status, pair = call("POST", "/v1/widget/pair", {}, relay.widget_key)
        assert status == 200 and len(pair["code"]) == 6
        assert call("POST", "/v1/pair", {"code": "x", "device_id": "d"})[0] == 403
        status, body = call("POST", "/v1/pair", {"code": pair["code"], "device_id": "d", "name": "Phone"})
        token = body["token"]
        assert call("PUT", "/v1/device", {"start_token": "s" * 64, "environment": "production"}, token)[0] == 200
        assert call("POST", "/v1/widget/jobs", {"jobs": [job(started=1.0)], "events": []}, relay.widget_key) == (200, {"devices": 1})
        status, snap = call("GET", "/v1/jobs", token=token)
        assert snap["state"]["running"] == 1
        sender.drain()
        assert [p.slot for p in apns.sent] == ["start_token"]
        assert call("GET", "/v1/widget/devices", token=relay.widget_key)[1]["devices"][0]["start"] is True
        # Pause / Continue: the phone asks, the widget's long poll gets it
        assert call("POST", "/v1/jobs/pause", {"id": "a.json", "pause": True}, token)[0] == 409   # not pausable
        call("POST", "/v1/widget/jobs", {"jobs": [job(pausable=True)], "events": []}, relay.widget_key)
        assert call("POST", "/v1/jobs/pause", {"id": "nope", "pause": True}, token)[0] == 404
        assert call("POST", "/v1/jobs/pause", {"id": "a.json", "pause": True})[0] == 401
        got = []
        poll = threading.Thread(target=lambda: got.append(
            call("GET", "/v1/widget/commands?wait=5", token=relay.widget_key)))
        poll.start()
        time.sleep(0.2)
        assert call("POST", "/v1/jobs/pause", {"id": "a.json", "pause": True}, token)[0] == 202
        poll.join(3)
        assert got == [(200, {"commands": [{"id": "a.json", "pause": True}]})]
        assert call("GET", "/v1/widget/commands", token=relay.widget_key) == (200, {"commands": []})
        assert call("GET", "/v1/widget/commands")[0] == 401
        assert call("DELETE", "/v1/device", token=token)[0] == 200
        assert call("GET", "/v1/jobs", token=token)[0] == 401
    finally:
        server.shutdown()


def test_activity_ended_by_ios_comes_back(env):
    """iOS ends an activity by itself (an app update): the relay learns it from the app, woken by a background
    push, and starts a new one at once, unlike a swipe."""
    from relay.live import CHECK_S
    relay, clock, sent = env
    device, _ = paired(relay)
    relay.post_jobs([job()], [])
    relay.update_device(device, {"activity": {"id": "A1", "token": "t" * 64}})
    sent()
    clock.t += CHECK_S + 1
    relay.post_jobs([job()], [])
    pushes = sent()
    checks = [p for p in pushes if p.kind == "background"]
    assert len(checks) == 1 and checks[0].slot == "push_token" and checks[0].priority == 5
    assert checks[0].payload["aps"] == {"content-available": 1}
    clock.t += 30
    relay.tick()
    assert not [p for p in sent() if p.kind == "background"]  # once per CHECK_S
    relay.update_device(device, {"activity_gone": "OLD"})  # an activity it no longer updates: ignored
    assert sent() == []
    relay.update_device(device, {"activity_gone": "A1"})
    [start] = sent()
    assert start.slot == "start_token" and start.payload["aps"]["event"] == "start"
    relay.update_device(device, {"activity_gone": True})  # nothing to forget while it starts
    assert sent() == []


def test_short_jobs_start_no_activity(env):
    relay, clock, sent = env
    paired(relay)
    new = dict(started=clock.t - 3)
    relay.post_jobs([job(**new)], [])
    assert sent() == []  # a 3-second-old job: no panel yet
    relay.post_jobs([job(state="done", ended=clock.t, **new)], [])
    assert [p for p in sent() if p.kind == "liveactivity"] == []  # ended before a minute: never shown
    clock.t += 100
    relay.post_jobs([job(key="b.json", started=clock.t - 30)], [])
    assert sent() == []
    clock.t += 31
    relay.post_jobs([job(key="b.json", started=clock.t - 61)], [])
    [start] = sent()
    assert start.payload["aps"]["event"] == "start"


def test_pc_gone_silent_lets_the_activity_go_stale(env):
    from relay.live import STALE_S
    relay, clock, sent = env
    device, _ = paired(relay)
    relay.post_jobs([job()], [])
    heard = clock.t
    relay.update_device(device, {"activity": {"id": "A1", "token": "t" * 64}})
    for _ in range(100):
        clock.t += 30
        relay.tick()
    updates = [p.payload["aps"] for p in sent() if p.slot == "activity"]
    assert {a["stale-date"] for a in updates} == {int(heard + STALE_S)}   # never pushed further out
    assert max(a["timestamp"] for a in updates) < heard + STALE_S
    relay.post_jobs([job(fraction=0.9)], [])                              # it is back
    assert [p.payload["aps"]["event"] for p in sent() if p.slot == "activity"] == ["update"]


def test_restart_does_not_end_the_activity(env, tmp_path):
    relay, clock, sent = env
    device, _ = paired(relay)
    relay.post_jobs([job()], [])
    relay.update_device(device, {"activity": {"id": "A1", "token": "t" * 64}})
    apns = Apns(memory=True)
    again, sender = build(tmp_path, apns, clock)
    again.tick()
    again.post_jobs([job()], [])
    sender.drain()
    assert all(p.payload["aps"]["event"] == "update" for p in apns.sent)


def test_unreadable_state_is_not_wiped(tmp_path):
    (tmp_path / "state.json").write_text("{half")
    with pytest.raises(ValueError):
        build(tmp_path, Apns(memory=True))
    assert (tmp_path / "state.json").read_text() == "{half"


def test_long_chinese_titles_fit_a_push(env):
    relay, _, sent = env
    paired(relay)
    relay.post_jobs([job(f"视频处理任务与转换-{i}.json", title="视频转换与修复任务编号" * 5, message="正在处理" * 30)
                     for i in range(8)], [])
    [start] = sent()
    assert len(encode(start.payload)) < 4096 and len(start.payload["aps"]["content-state"]["jobs"]) > 3
    assert relay.snapshot()["jobs"][0]["message"]   # the app's list keeps them


def test_old_pause_requests_are_dropped(env):
    relay, clock, _ = env
    relay.post_jobs([job(pausable=True)], [])
    relay.ask_pause("a.json", True)
    clock.t += 3600
    assert relay.take_commands(0) == []


def test_pause_survives_a_widget_that_hung_up(tmp_path):
    relay, _ = build(tmp_path, Apns(memory=True))
    relay.post_jobs([job(pausable=True)], [])
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler_for(relay, "test", False))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        with socket.create_connection(server.server_address) as widget:
            widget.sendall(f"GET /v1/widget/commands?wait=5 HTTP/1.1\r\nAuthorization: Bearer {relay.widget_key}\r\n\r\n".encode())
            time.sleep(0.2)
        time.sleep(0.1)
        relay.ask_pause("a.json", True)          # goes to the poll nobody listens to any more
        time.sleep(0.3)
        assert relay.take_commands(1) == [{"id": "a.json", "pause": True}]
    finally:
        server.shutdown()


def test_important_pushes_are_tried_again(monkeypatch):
    monkeypatch.setattr("relay.apns.RETRY_S", (0, 0))
    tries = []

    class Flaky(Apns):
        def send(self, push):
            tries.append(push.note)
            if tries.count(push.note) == 1:
                raise OSError("network down")
            return "retry" if tries.count(push.note) == 2 else "ok"
    sender = Sender(Flaky(memory=True), lambda push: None)
    sender.put([Push("d", "activity", "t", "production", "liveactivity", {}, 5, note="progress"),
                Push("d", "push_token", "t", "production", "alert", {}, 10, note="done")])
    sender.drain()
    assert tries == ["progress", "done", "done", "done"]


def test_review_page_goes_through_to_the_pc(tmp_path, monkeypatch):
    monkeypatch.setattr("relay.main.REVIEW_WAIT_S", 1)
    clock = Clock()
    apns = Apns(memory=True)
    relay, sender = build(tmp_path, apns, clock)
    _, token = paired(relay)
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler_for(relay, "test", False))
    threading.Thread(target=server.serve_forever, daemon=True).start()

    def call(method, path, body=None, key="", **headers):
        req = urllib.request.Request(f"http://127.0.0.1:{server.server_address[1]}{path}", data=body, method=method,
                                     headers={"Authorization": f"Bearer {key}", **headers})
        try:
            with urllib.request.urlopen(req, timeout=10) as resp:
                return resp.status, resp.read(), resp.headers
        except urllib.error.HTTPError as exc:
            return exc.code, exc.read(), exc.headers

    try:
        relay.post_jobs([job(state="paused", review=3, asked=7.5), job("b.json")],
                        [{"kind": "review", "id": "a.json", "title": "Review needed", "body": "F1 study"}])
        sender.drain()
        assert "job review" in [p.note for p in apns.sent]
        assert [j["review"] for j in relay.snapshot()["jobs"]] == [3, None]
        wanted = json.dumps({"id": "a.json"}).encode()
        assert call("POST", "/v1/reviews", wanted)[0] == 401
        assert call("POST", "/v1/reviews", b'{"id": "b.json"}', token)[0] == 404   # asks for no review
        path = "/" + json.loads(call("POST", "/v1/reviews", wanted, token)[1])["path"]

        got = []
        phone = threading.Thread(target=lambda: got.append(call("GET", path + "f/0/a%20b.png", Range="bytes=0-9")))
        phone.start()
        [command] = relay.take_commands(5)
        ask = command["fetch"]
        assert (ask["job"], ask["asked"], ask["method"], ask["path"], ask["range"]) == \
            ("a.json", 7.5, "GET", "f/0/a%20b.png", "bytes=0-9")
        sheet, back = b"x" * 3_000_000, f"/v1/widget/fetched/{command['id']}"   # more than a JSON body may have
        answer = {"X-Status": "206", "Content-Type": "image/png", "Content-Range": "bytes 0-9/99"}
        assert call("POST", back, b"small", "wrong", **answer)[0] == 401
        assert call("POST", back, sheet, relay.widget_key, **answer)[0] == 200
        phone.join(5)
        status, body, headers = got[0]
        assert (status, body, headers["Content-Range"], headers["Content-Type"]) == (206, sheet, "bytes 0-9/99", "image/png")
        assert "no-store" in headers["Cache-Control"]
        assert call("POST", back, b"late", relay.widget_key, **answer)[0] == 404

        assert call("GET", path)[0] == 503 and not relay.fetches and not relay.commands   # the PC is off
        assert call("GET", "/r/guessed/")[0] == 404
        relay.unpair("dev1")
        assert call("GET", path)[0] == 404
    finally:
        server.shutdown()


def test_a_sheet_with_many_pictures(tmp_path, monkeypatch):
    """150 pictures at once, answered 8 at a time and later than the PC has to take them: all arrive."""
    monkeypatch.setattr("relay.main.REVIEW_WAIT_S", 0.3)
    relay, _ = build(tmp_path, Apns(memory=True), Clock())
    device, _ = paired(relay)
    server = Server(("127.0.0.1", 0), handler_for(relay, "test", False))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    url, page = f"http://127.0.0.1:{server.server_address[1]}", relay.open_claude(device)
    slots, got, stop = threading.Semaphore(8), [], threading.Event()

    def answer(command):
        with slots:
            time.sleep(0.05)
            data = command["fetch"]["path"].encode() * 5000
            req = urllib.request.Request(f"{url}/v1/widget/fetched/{command['id']}", data=data,
                                         headers={"Authorization": f"Bearer {relay.widget_key}", "X-Status": "200"})
            urllib.request.urlopen(req, timeout=20).close()

    def widget():
        while not stop.is_set():
            for command in relay.take_commands(0.2):
                threading.Thread(target=answer, args=(command,), daemon=True).start()

    def phone(i):
        try:
            with urllib.request.urlopen(f"{url}/r/{page}/p{i}.jpg", timeout=20) as resp:
                got.append(resp.read() == f"p{i}.jpg".encode() * 5000)
        except OSError as exc:
            got.append(repr(exc))

    threading.Thread(target=widget, daemon=True).start()
    phones = [threading.Thread(target=phone, args=(i,)) for i in range(150)]
    try:
        for t in phones:
            t.start()
        for t in phones:
            t.join(30)
        assert got == [True] * 150
    finally:
        stop.set()
        server.shutdown()


def test_claude_window_page(env):
    relay, clock = env[0], env[1]
    device, _ = paired(relay)
    page = relay.open_claude(device)
    for _ in range(3):   # it lasts while it is used
        clock.t += 200
        assert relay.ask_review(page, "POST", "frame", "", '{"seq": 0}')
        [command] = relay.take_commands(0)
        assert (command["fetch"]["window"], command["fetch"]["job"]) == ("claude", "")
    clock.t += 301
    assert relay.ask_review(page, "POST", "frame", "", "") is None
    page = relay.open_claude(device)
    relay.unpair(device)
    assert relay.ask_review(page, "POST", "input", "", "") is None
