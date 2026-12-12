#!/bin/bash
# Run only on a disposable GitHub-hosted runner.
set -euo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] || exit 2
id=io.github.gary23w.AgentGarrett
version=$(python3 -c 'import json; print(json.load(open("packaging/dist/linux.json"))["version"])')
bundle="packaging/dist/output/Agent-Garrett-$version-$(flatpak --default-arch).flatpak"
profile="$HOME/.var/app/$id/data/garrett/data"
flatpak --user remote-add --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo
flatpak --user install -y --noninteractive --no-related flathub org.freedesktop.Platform//25.08
for cycle in 1 2; do
    flatpak --user install -y --noninteractive --no-related --bundle "$bundle"
    test "$(flatpak run "$id" --build-version)" = "$version"
    if [ "$cycle" -eq 1 ]; then
        echo kept > "$profile/reinstall-test"
        flatpak run --env=NL_PORT=18378 --env=NL_BIND=127.0.0.1 --env=NL_TUNNEL=0 "$id" --server-only &
        pid=$!
        trap 'flatpak kill "$id" || true' EXIT
        for _ in {1..60}; do
            if curl -sf http://127.0.0.1:18378/api/v1/health > /dev/null; then break; fi
            kill -0 "$pid"
            sleep 1
        done
        curl -fsS http://127.0.0.1:18378/api/v1/health > /dev/null
        test -s "$profile/auth.sqlite"
        flatpak kill "$id"
        wait "$pid" || true
        trap - EXIT
    fi
    flatpak --user uninstall --noninteractive -y "$id"
    grep -qx kept "$profile/reinstall-test"
done
echo 'PASS Flatpak install, server and private profile preservation'
