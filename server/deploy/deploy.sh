#!/usr/bin/env bash
# Builds the relay image on the Unraid server and (re)starts the container.
# Run from the repo root on the desktop PC (Git Bash):  bash server/deploy/deploy.sh
#
# - The image is built on Unraid from the code streamed over SSH.
# - The APNs key (.p8) goes in $APPDATA/secrets/apns.p8 (owner 99, read-only mount); the relay
#   runs without it but sends nothing. Its Key ID and team are below (not secret).
# - Data (paired phones, push tokens, the widget's key) in $APPDATA/data. Host port $PORT.
# - Public through the Cloudflare tunnel: add a public hostname for http://<server>:$PORT.
set -euo pipefail

HOST=${RELAY_HOST:-$(cat "$(dirname "$0")/host" 2>/dev/null)}   # e.g. root@192.168.1.10; server/deploy/host is gitignored
[ -n "$HOST" ] || { echo "Set RELAY_HOST or write user@server into server/deploy/host"; exit 2; }
APPDATA=/mnt/user/appdata/deskwidget-relay
NAME=deskwidget-relay
PORT=${RELAY_PORT:-8485}
KEY_ID=${RELAY_APNS_KEY_ID:-HH77T4D254}
TEAM_ID=${RELAY_APNS_TEAM_ID:-743LM73KKN}

cd "$(dirname "$0")/.."     # server/
version=$(git rev-parse --short HEAD 2>/dev/null || echo dev)
if ! git diff --quiet -- . 2>/dev/null; then version="$version-dirty"; fi

ssh -o BatchMode=yes "$HOST" bash -s -- "$APPDATA" <<'REMOTE'
set -euo pipefail
APPDATA=$1
mkdir -p "$APPDATA/data" "$APPDATA/secrets"
chown 99:100 "$APPDATA/data"
if [ ! -f "$APPDATA/secrets/apns.p8" ]; then
  echo "No APNs key yet: the relay runs but sends nothing. Put the .p8 key in $APPDATA/secrets/apns.p8"
  echo "(chown 99:100, chmod 400), then run this again."
fi
REMOTE

echo "building $NAME:$version on the server…"
tar --exclude=.venv --exclude=data --exclude=__pycache__ --exclude=tests --exclude=.pytest_cache -czf - . \
  | ssh -o BatchMode=yes "$HOST" "docker build -q -t $NAME:$version -" >/dev/null

ssh -o BatchMode=yes "$HOST" bash -s -- "$APPDATA" "$NAME" "$PORT" "$version" "$KEY_ID" "$TEAM_ID" <<'REMOTE'
set -euo pipefail
APPDATA=$1 NAME=$2 PORT=$3 VERSION=$4 KEY_ID=$5 TEAM_ID=$6
start() {   # start the container from image $1
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker run -d --name "$NAME" \
    --restart unless-stopped \
    -p "$PORT:8080" \
    -v "$APPDATA/data:/data" \
    -v "$APPDATA/secrets:/secrets:ro" \
    -e RELAY_APNS_KEY_PATH=/secrets/apns.p8 -e RELAY_APNS_KEY_ID="$KEY_ID" -e RELAY_APNS_TEAM_ID="$TEAM_ID" \
    -e RELAY_BEHIND_CLOUDFLARE=1 -e RELAY_VERSION="$VERSION" \
    --read-only --tmpfs /tmp:size=8m \
    --cap-drop ALL --security-opt no-new-privileges \
    --memory 256m --pids-limit 1024 \
    --label net.unraid.docker.webui="http://[IP]:[PORT:$PORT]/health" \
    "$1" >/dev/null
}
healthy() {
  for i in $(seq 1 20); do
    curl -fs "http://127.0.0.1:$PORT/health" >/dev/null && return 0
    sleep 1
  done
  return 1
}
previous=$(docker inspect -f '{{.Config.Image}}' "$NAME" 2>/dev/null || true)
start "$NAME:$VERSION"
if healthy; then
  echo "$NAME $VERSION is up on port $PORT"
else
  echo "$NAME $VERSION did not become healthy:"; docker logs --tail 30 "$NAME" || true
  if [ -n "$previous" ] && [ "$previous" != "$NAME:$VERSION" ]; then
    echo "going back to $previous"; start "$previous"
  fi
  exit 1
fi
REMOTE
