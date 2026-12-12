#!/bin/bash
# Validate a locally built Snap with snapd's standard development mount.
set -euo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] || exit 2
candidate=$1
test -f "$candidate"
root="$RUNNER_TEMP/snap-test"
unsquashfs -no-progress -d "$root" "$candidate"
test -x "$root/bin/agent-garrett"
grep -q '^name: agent-garrett$' "$root/meta/snap.yaml"
grep -q '^confinement: strict$' "$root/meta/snap.yaml"
sudo snap try "$root"
snap connections agent-garrett
profile="$HOME/snap/agent-garrett/common/garrett/data"
mkdir -p "$profile"
echo saved > "$profile/preserved"
export NL_PORT=18764 NL_TUNNEL=0
snap run agent-garrett --build-version > "$RUNNER_TEMP/build-version"
grep -qx 1.1.51 "$RUNNER_TEMP/build-version"
snap run agent-garrett --server-only &
app=$!
trap 'kill "$app" 2>/dev/null || true' EXIT
for _ in {1..45}; do
  if curl -fs http://127.0.0.1:18764/api/v1/health > /dev/null; then break; fi
  kill -0 "$app"
  sleep 1
done
curl -fsS http://127.0.0.1:18764/api/v1/health | python3 -c 'import json,sys; h=json.load(sys.stdin);assert h.get("ok") and h.get("version")=="1.1.51"'
test -s "$profile/auth.sqlite"
grep -qx saved "$profile/preserved"
kill "$app"
wait "$app" || true
trap - EXIT
sudo snap remove agent-garrett
echo "PASS confined Snap startup and removal"
