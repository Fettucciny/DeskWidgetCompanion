# DeskWidget Companion: protocol

Three parties:

- **DeskWidget** (the Windows desktop widget) watches long computations and posts the job list
  to the relay whenever it changes.
- **The relay** (`server/`, a small container on the home server, public through a Cloudflare
  tunnel) keeps the paired phones and their push tokens and sends every push through APNs.
- **The iOS app** pairs once, hands the relay its tokens, and shows the jobs as a Live Activity,
  in notifications and in its own list.

Nothing secret is in this repository. The APNs key, the widget's key and phones' tokens live
only on the server (`/data`) and in the widget's Windows Credential Manager.

All bodies are JSON. Times are **Unix epoch seconds as numbers** (decode them as `Double` and
make `Date(timeIntervalSince1970:)`; Swift's default `Date` decoding counts from 2001).
Authentication is `Authorization: Bearer <token>`.

## Pairing

1. In DeskWidget: right-click the Computation window → **Pair a phone…**. It asks the relay
   (`POST /v1/widget/pair`) for a 6-digit code, valid 10 minutes, and shows it with the relay's
   address.
2. In the app: enter the address and the code. The app sends

   ```
   POST /v1/pair   {"code": "123456", "device_id": "<UUID, made once per install>", "name": "Jerry's iPhone"}
   → 200 {"token": "<device token for the relay, keep it in the Keychain>"}
   → 403 {"error": "bad code"}     (5 wrong tries end the code; 20 tries an IP per 10 minutes)
   ```

   Pairing again with the same `device_id` replaces that device's old token.

## The phone's calls (Bearer = the token from pairing)

```
PUT /v1/device        any subset of:
  {"environment": "production" | "development",     // TestFlight/App Store = production; Xcode builds = development
   "push_token": "<hex>",                           // UIApplication device token: alerts
   "start_token": "<hex>",                          // Activity<ComputationAttributes>.pushToStartTokenUpdates
   "activity": {"id": "<Activity.id>", "token": "<hex>"}}   // the running activity's pushTokenUpdates
  → 200 {"ok": true}
  Send each token whenever iOS hands out a new one (they change). Send "activity" for an
  activity the relay started (push-to-start) and for one the app started itself.
  {"activity": null} says the activity is gone (the user swiped it away).
  {"activity_gone": "<Activity.id>"} says iOS ended that activity by itself (an app update, its own limits):
  the relay forgets it if it is the one it updates and starts a new one while jobs run.
  {"activity_gone": true} (with the other tokens, from the app opening or answering a check) says no
  activity shows at all. APNs accepts updates for an ended activity, so only the app can tell.

GET /v1/jobs          → 200 {"state": <ContentState>, "jobs": [<all jobs, same shape>], "at": <epoch>}
DELETE /v1/device     → 200 (unpair this phone)
POST /v1/jobs/pause   {"id": "<job id>", "pause": true | false}
                      → 202 (passed to DeskWidget), 404 (no such running job), 409 (it can't pause)
POST /v1/reviews      {"id": "<job id>"} → 200 {"path": "r/<secret>/"}, 404 (it asks for no review)
                      the review page's address under the relay's, for a web view: see "Reviews"
POST /v1/claude       {} → 200 {"path": "r/<secret>/"}: the page with the PC's Claude window, see "The Claude window"
401 on any call = the token is no longer valid: show pairing again.
```

## The Live Activity

```swift
struct ComputationAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var jobs: [Job]          // at most 8 (fewer if they don't fit a push): running batches (at most 2, oldest first), running jobs
                                 // (oldest first), then the newest finished; the app shows what fits
        var running: Int         // jobs running now (more than `jobs` may show); paused ones not counted
        var paused: Int?         // jobs paused at the user's request
        var queued: Int          // jobs waiting their turn
        var updatedAt: Double    // epoch
        var lead: Int?           // index in `jobs` the Dynamic Island shows: a running batch while any
                                 // runs, else a running job; moves to the next every minute
    }
    var title: String            // "Computation"
}

struct Job: Codable, Hashable {
    var id: String
    var title: String            // at most 48 characters
    var host: String             // "" = the desktop PC, else e.g. "tower"
    var state: String            // running | quiet | paused | queued | done | failed | lost
    var fraction: Double?        // 0...1; nil = unknown (show an indeterminate bar)
    var current: Double?
    var total: Double?
    var unit: String             // "", "%", "steps", "runs", …
    var batch: Bool              // counts whole runs: draw `total` small segments, `current` filled
    var etaAt: Double?           // epoch when it should finish (ProgressView(timerInterval:) / Text(timerInterval:))
    var startedAt: Double
    var endedAt: Double?
    var message: String          // at most 80 characters; always "" in a push (not drawn there, and a push holds 4 KB)
    var short: String?           // label for small spaces, made by the relay ("F1-TB-4Hz", "F1 study")
    var colour: Int?             // 0...5, the job's colour; no two current jobs share one, a job keeps its own
    var pausable: Bool?          // the job can pause: the app offers Pause / Continue
    var pauseAsked: Bool?        // Pause was asked; until the job reports "paused" it shows "pausing…"
    var review: Int?             // so many QC sheets wait for the user's verdict; `state` is "paused" then
}
```

States: `quiet` = running but no news for a while (amber); `lost` = its process ended without
saying done (red, "stopped").

What the relay sends (topic `com.fettucciny.deskwidget.push-type.liveactivity`):

| When | Push |
|---|---|
| A job has run a minute (shorter jobs start none: a 4-s deploy woke the phone) and the phone shows no activity | **push-to-start** to `start_token`: `event: start`, `attributes-type: ComputationAttributes`, `attributes: {"title": "Computation"}`, an alert ("Computation started", the job's title, no sound) |
| A job starts, ends or changes state | **update**, priority 10, at once |
| Progress only | **update**, priority 5, at most once a minute; every 4 minutes even without change, until the PC stops reporting: `stale-date` is 10 min after its last report, and after that the relay sends nothing, so the activity says "no news from the PC" |
| No job runs any more | **end** with the final state, `dismissal-date` now + 15 min |
| Jobs run and an activity is up | every 15 minutes a **background push** (`apns-push-type: background`, priority 5, topic `com.fettucciny.deskwidget`, `{"aps": {"content-available": 1}, "check": "activity"}`) to `push_token`; the woken app answers with `PUT /v1/device` as on opening (the activity, or `activity_gone: true`) |
| An activity has run 7.5 hours | **end** it and push-to-start a new one (iOS ends activities at 8 hours) |

A job that ends also gets an ordinary **notification** to `push_token` (topic
`com.fettucciny.deskwidget`, `thread-id: computation`, `category: COMPUTATION`), only for jobs that
ran at least a minute, as DeskWidget's own toast:

```
{"aps": {"alert": {"title": "Computation finished", "body": "F1 study · took 3 h 12 min"}, "sound": "default",
         "thread-id": "computation"},
 "job": {"id": "…", "state": "done"}}
```

A job that asks for a review gets one too ("Review needed", `"state": "review"`), however short it ran.

A push that fails (no network, Apple busy) is tried again after 2, 10 and 60 s, except progress updates.
Tokens APNs calls gone (410, `BadDeviceToken`, `Unregistered`) are dropped by the relay; the app
sends new ones when it next runs.

## The widget's calls (Bearer = the widget key, `/data/widget_key` on the server)

```
POST /v1/widget/jobs   {"jobs": [<Job as DeskWidget's computation.Job: key, title, state, fraction, current,
                                  total, unit, message, started, updated, ended, host, eta, at, batch,
                                  pausable, pause_asked, review, asked>],
                        "events": [{"kind": "done" | "failed" | "lost" | "review", "id": "<key>", "title": "…", "body": "…"}]}
                       → 200 {"devices": <paired phones>}
POST /v1/widget/pair   → 200 {"code": "123456", "expires": <epoch>}
GET  /v1/widget/devices → 200 {"devices": [{"id", "name", "paired", "push": bool, "start": bool, "activity": bool}]}
DELETE /v1/widget/devices/<id>
GET  /v1/widget/commands?wait=25 → 200 {"commands": [{"id": "<job key>", "pause": bool}]}
                       (long poll: answers as soon as a phone asks, else [] after `wait` s, at most 30;
                       a request nobody fetched within 2 minutes is dropped)
                       or {"id": "<fetch id>", "fetch": {…}}: see "Reviews"
POST /v1/widget/fetched/<fetch id>   the answer to a fetch, as the raw body
GET  /health           → 200 {"ok": true, "version": "…"}   (no key)
```

**Pause / Continue** (2026-12-17): DeskWidget pauses a job that says `"pausable": true` by putting a
`.pause` file next to its report; the job waits at its next report and says `"state": "paused"`. A phone
asks through `POST /v1/jobs/pause`; the relay keeps the newest request per job and hands it to the widget's
long poll, which makes the same call as the Computation window's Pause button. The widget ignores requests
for jobs that didn't say they can pause. A paused job keeps the Live Activity open.

**Reviews** (2026-12-26): QC sheets a job wants accepted or rejected. The app shows the PC's own review page
(DeskWidget's `assets/review.html`) in a web view; the relay keeps none of it, it only passes requests on.
`POST /v1/reviews` makes a secret for this phone and this question (`asked`), valid for a day and until the
phone is unpaired. Whatever the page asks under `/r/<secret>/` goes to the widget's long poll as
`{"id", "fetch": {"session", "job", "asked", "method", "path", "range", "body"}}`; the widget gets it from its local
review server and posts it back with `X-Status`, `Content-Type`, `Content-Length`, `Content-Range` and
`Accept-Ranges`. That upload is streamed straight into the phone's answer. Not taken by the widget within 20 s: 503 (after that
it has 70 s more to answer: a sheet can have 100 pictures, and the widget sends 8 at a time). The widget
refuses a `fetch` whose `asked` isn't the current question. The page calls the web view's message handler `sent`
once the verdicts reached the script.

**The Claude window** (2026-12-28): the Claude app's window on the PC, to see and control. Its page and everything it
asks travel like a review's; the `fetch` says `"window": "claude"` (`job` is empty). The secret lasts 5 minutes after its
last use. The widget answers `GET` (the page), `POST frame {"seq"}` and `POST input {"do": "tap" | "wheel" | "text" |
"key" | "fit" | "unfit", …}`, or 409 with the reason as text. It refuses frames and input until its user allows it (the Computation window's
menu; off by default): a paired phone can then do whatever Claude can on that PC. A frame is a line of JSON (`seq`, `w`,
`h`, `x`, `y`, or `hidden`) and a JPEG of the part that changed since `seq`; it waits up to 8 s for a change.

The widget posts at once when a job's state changes, otherwise at most every 30 seconds while a
job runs. The relay keeps the last list in memory only.
