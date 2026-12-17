# DeskWidget Companion: notes for agents

- **Public repository.** Never commit keys, certificates, profiles, tokens, the relay's widget key,
  or anything from `%USERPROFILE%\.homehub\`. Signing material is in GitHub repository secrets.
- The contract between DeskWidget, the relay and the app is `docs/PROTOCOL.md`. Change it first,
  then all three sides (DeskWidget's side: `~/Documents/Tools/DeskWidget/deskwidget/services/phone.py`).
- **No Mac.** The app compiles only in GitHub Actions (`xcode-27` runner). Check runs with
  `gh run list --repo Fettucciny/DeskWidgetCompanion` and `gh run view <id> --log-failed`.
- Push only when the user says so, each time.
- Relay: `server/`, tests `server\.venv\Scripts\python.exe -m pytest -q tests` (from `server/`),
  deploy `bash server/deploy/deploy.sh` from Git Bash on the PC (container `deskwidget-relay`,
  port 8485, public at the Cloudflare hostname the user set up). Never print `/data/widget_key`.
- Signing chores use HomeHub's `tools/asc.py` (App Store Connect API key in `~/.homehub/asc.json`):
  `register-app`, `make-profile <bundle id> H87A2TJ8Q2 --name "DeskWidget App Store" --file …`.
- **The user's phone is an iPhone Duo (foldable).** Read `docs/DESIGN-IPHONE-DUO.md` before changing the app or
  the Live Activity: standard tabs and toolbar items only (the system moves them into the inner screen's bar),
  one view tree on every screen, the unfold effect, a Lock Screen strip that fits the width.
