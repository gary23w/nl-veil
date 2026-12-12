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
if [ "${PUBLISHED:-false}" = true ]; then
    url=https://gary23w.github.io/agent-garrett-linux
    curl -fsSL --retry 3 "$url/agent-garrett.flatpakrepo" -o agent-garrett.flatpakrepo
    echo '148dce5c482253f10f442dcd04c1618144a3ab615260b6c0dbb74931763f6199  agent-garrett.flatpakrepo' | sha256sum -c -
    # Separate the software center and one-click installation tests.
    (
        export FLATPAK_USER_DIR="$RUNNER_TEMP/catalog-client"
        flatpak --user remote-add --from agent-garrett ./agent-garrett.flatpakrepo
        flatpak --user update --appstream agent-garrett
        flatpak --user search --columns=application,version,remotes Garrett | \
          awk -v id="$id" -v v="$version" '$1 == id && $2 == v && $3 == "agent-garrett" { found=1 } END { exit !found }'
        echo "PASS published software center catalog"
    )
    curl -fsSL --retry 3 "$url/agent-garrett.flatpakref" -o agent-garrett.flatpakref
    echo 'c61211e3e139ac8d236113d8b0e4a0ff4b2eb0dec192ca1b32164b095a40073e  agent-garrett.flatpakref' | sha256sum -c -
    # Users who installed the original standalone bundle retain their sandbox data.
    archive="$(basename "$bundle")"
    curl -fsSL --retry 3 "https://github.com/gary23w/agent-garrett/releases/download/v$version/$archive" -o "$archive"
    awk -v name="$archive" '$2 == name' packaging/dist/checksums.txt | sha256sum -c -
    flatpak --user install -y --noninteractive --no-related --bundle "./$archive"
    test "$(flatpak run "$id" --build-version)" = "$version"
    echo saved > "$profile/bundle-profile"
    flatpak --user uninstall --noninteractive -y "$id"
    grep -qx saved "$profile/bundle-profile"
fi
for cycle in 1 2; do
    if [ "${PUBLISHED:-false}" = true ]; then
        if [ "$cycle" = 1 ]; then
            flatpak --user install -y --noninteractive --no-related --from ./agent-garrett.flatpakref
        else
            flatpak --user install -y --noninteractive --no-related agent-garrett "$id"
        fi
        test "$(flatpak --user info --show-origin "$id")" = agent-garrett
        flatpak --user update -y --noninteractive --no-related "$id"
        grep -qx saved "$profile/bundle-profile"
        echo 'PASS standalone bundle to signed repository'
    else
        flatpak --user install -y --noninteractive --no-related --bundle "$bundle"
    fi
    test "$(flatpak run "$id" --build-version)" = "$version"
    dir="$(flatpak --user info --show-location "$id")/files"
    cmp "packaging/dist/$id.metainfo.xml" "$dir/share/metainfo/$id.metainfo.xml"
    test -s "$dir/share/app-info/icons/flatpak/64x64/$id.png"
    if [ "$cycle" -eq 1 ]; then
        echo kept > "$profile/reinstall-test"
        flatpak run --env=NL_PORT=18378 --env=NL_BIND=127.0.0.1 --env=NL_TUNNEL=0 "$id" --server-only >/dev/null 2>&1 &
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
