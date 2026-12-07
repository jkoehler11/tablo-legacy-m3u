#!/usr/bin/env bash
# Smoke-test a built image. Two checks, both device-free:
#
#   1. import   - every *.py the image ships must import. A module that exists in
#                 the repo but was never copied in is exactly the dvbcc.py bug:
#                 the image builds, then crash-loops on startup.
#   2. boot     - the bridge must bind its port and answer HTTP, so a failure at
#                 runtime (bad entrypoint, missing binary) fails here too.
#
# Nothing here talks to a Tablo: TABLO_HOST points at a dead address and only the
# index route is requested, which is served from static text. The HTTP request is
# made from inside the container, so the check needs neither host port publishing
# nor curl.
#
# usage: scripts/smoke-test.sh <image-ref>        e.g. tablo-bridge:ci
set -euo pipefail

IMAGE=${1:?usage: smoke-test.sh <image-ref>}
PORT=8050
NAME="tablo-smoke-$$"

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

fail() {
    echo "FAIL: $*" >&2
    echo "--- container logs ---" >&2
    docker logs "$NAME" >&2 2>&1 || true
    exit 1
}

echo "== import check: every module in /app =="
docker run --rm --entrypoint python3 "$IMAGE" -c '
import importlib, pathlib, sys

mods = sorted(p.stem for p in pathlib.Path("/app").glob("*.py"))
if not mods:
    sys.exit("no python modules were copied into /app")
bad = []
for m in mods:
    try:
        importlib.import_module(m)
    except Exception as exc:
        bad.append("  %s: %s: %s" % (m, type(exc).__name__, exc))
print("modules: " + ", ".join(mods), flush=True)
if bad:
    sys.exit("these modules do not import:\n" + "\n".join(bad))
'

echo "== boot check: bind the port and serve / =="
# No --rm: when the container dies the logs are the diagnosis, and the trap
# removes it either way.
docker run -d --name "$NAME" \
    -e TABLO_HOST=127.0.0.1:1 \
    -e PUBLIC_HOST="127.0.0.1:${PORT}" \
    -e GUIDE_XML=/tmp/guide.xml \
    -e EPG_CONFIG=/tmp/channels.json \
    -e EPG_OUT=/tmp/guide.xml \
    "$IMAGE" >/dev/null

for _ in $(seq 1 30); do
    docker logs "$NAME" 2>&1 | grep -q "listening on" && break
    [ "$(docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null)" = "true" ] \
        || fail "container exited before it bound its port"
    sleep 1
done
docker logs "$NAME" 2>&1 | grep -q "listening on" || fail "never logged 'listening on'"

body=$(docker exec "$NAME" python3 -c "
import urllib.request
print(urllib.request.urlopen('http://127.0.0.1:${PORT}/', timeout=5).read().decode())
") || fail "GET / did not answer"
echo "$body" | grep -q "/playlist.m3u" || fail "GET / returned an unexpected body: $body"

echo "PASS: $IMAGE imports every module, boots, and serves HTTP"
