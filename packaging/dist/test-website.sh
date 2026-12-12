#!/usr/bin/env bash
set -euo pipefail
[[ ${RUNNER_ENVIRONMENT:-} == github-hosted ]] || exit 2
release=https://github.com/gary23w/agent-garrett/releases/download/v1.1.51
case "$1" in
  staged) candidate=source ;;
  live) candidate=https://agent.garrettstimpson.ca/install.sh ;;
  *) exit 2 ;;
esac
previous="$release/install-previous-v1.1.51.sh"
export HOME="$RUNNER_TEMP/Website Install"
export XDG_DATA_HOME="$HOME/.local/share"
dir="$XDG_DATA_HOME/garrett"
mkdir "$HOME"
case "$(uname -s)-$(uname -m)" in
  Darwin-*) upgrade=yes ;;
  Linux-x86_64) if [ "$(getconf GNU_LIBC_VERSION)" = 'glibc 2.39' ]; then upgrade=yes; else upgrade=no; fi ;;
  *) upgrade=no ;;
esac
if [ "$upgrade" = yes ]; then
  curl -fsSL --retry 3 "$previous" -o previous.sh
  echo '855633f8a8d0ab5c0bc31a4cb84e7754e83dd14adf39d6bd003f624a36d53e5c  previous.sh' | shasum -a 256 -c -
  sh previous.sh
  test -x "$dir/garrett"
fi
mkdir -p "$dir/data"
echo saved > "$dir/data/state"
if [ "$candidate" = source ]; then
  cp scripts/install.sh candidate.sh
else
  curl -fsSL --retry 3 "$candidate" -o candidate.sh
fi
cmp scripts/install.sh candidate.sh
unset GARRETT_VERSION
sh < candidate.sh
test "$("$HOME/.local/bin/garrett" --build-version)" = 1.1.51
if [[ "$RUNNER_OS" == macOS ]]; then
  launcher="$HOME/Applications/Agent Garrett.app/Contents/MacOS/garrett"
  python3 - "$launcher" <<'PY'
import subprocess, sys
version = subprocess.check_output([sys.argv[1], "--build-version"], text=True, timeout=20,
                                  stderr=subprocess.DEVNULL)
if version.strip() != "1.1.51":
    raise RuntimeError("The Mac application did not pass arguments to Garrett")
PY
else
  launcher="$XDG_DATA_HOME/applications/garrett.desktop"
  grep -Fx "Path=$dir" "$launcher"
fi
GARRETT_UNINSTALL=1 sh < candidate.sh
test ! -e "$launcher"
test ! -e "$HOME/.local/bin/garrett"
test ! -e "$dir/garrett"
grep -qx saved "$dir/data/state"
echo "PASS online installation, launcher, removal and profile retention (upgraded=$upgrade)"
