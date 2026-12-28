# DeskWidget Companion

An iPhone companion for DeskWidget, a Windows desktop widget. Long computations that report
their progress to DeskWidget show on the phone as a **Live Activity** (Lock Screen and Dynamic
Island), and a **notification** arrives when one finishes, fails or wants its QC sheets reviewed; the app shows
the sheets to accept or reject. Its Claude tab shows the Claude app's window on the PC, to see and control
(Face ID on the phone; off on the PC until turned on there).

| Part | Where | What it does |
|---|---|---|
| `server/` | A small container on the home server, public through a Cloudflare tunnel | Pairs phones, keeps their push tokens, sends every push through Apple (APNs) |
| `App/`, `Activity/`, `Shared/` | The iOS app (iOS 18+), built by GitHub Actions, installed through TestFlight | Pairs once, hands over its tokens, shows the Live Activity and a list of jobs |
| DeskWidget | The Windows PC | Posts its job list to the relay when it changes |

How they talk: [`docs/PROTOCOL.md`](docs/PROTOCOL.md).

Nothing secret lives in this repository. The APNs key, the widget's key and the phones' tokens
stay on the server (`/data`, `/secrets`); signing material for the app lives in GitHub secrets.

## The relay

```bash
# tests (Windows: server\.venv\Scripts\python.exe)
cd server && python -m venv .venv && .venv/bin/pip install -r requirements.txt -r requirements-dev.txt
.venv/bin/python -m pytest -q tests

# deploy to the home server (Git Bash on the desktop PC)
bash server/deploy/deploy.sh
```

First deploy:

1. Put an APNs key (`.p8`, Apple Developer → Keys, "Apple Push Notifications service") in
   `/mnt/user/appdata/deskwidget-relay/secrets/apns.p8` on the server
   (`chown 99:100`, `chmod 400`). A team-scoped key works for every app of the team.
2. Write `root@<server>` into `server/deploy/host` (gitignored), then run `deploy.sh`. The relay makes its widget key in `/mnt/user/appdata/deskwidget-relay/data/widget_key`.
3. In the Cloudflare dashboard, add a public hostname for the tunnel pointing at
   `http://<server>:8485`.
4. In DeskWidget's `config.json`, set `phone.url` to that hostname (see DeskWidget's README).

## The app

No Mac needed: GitHub Actions generates the Xcode project from `project.yml` (XcodeGen), builds,
signs and uploads to TestFlight on every push to `main` that changes the app
(`.github/workflows/testflight.yml`). Pull requests get an unsigned compile check (`build.yml`).

- Bundle IDs `com.fettucciny.deskwidget` (Push Notifications on) and
  `com.fettucciny.deskwidget.activity` (the Live Activity extension), team `743LM73KKN`.
- Signing: the team's Apple Distribution certificate and the profiles "DeskWidget App Store" and
  "DeskWidget Activity App Store", kept as repository secrets (list in `testflight.yml`). After a
  capability change, remake the profile and its secret.
- **Pairing:** in DeskWidget, right-click the Computation window → **Pair a phone…**, then enter
  the server and code in the app.
- The icon is drawn by `tools/make_icon.py`.
