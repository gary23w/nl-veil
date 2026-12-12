#!/bin/bash
# Upstream targets /opt and /usr/local. Only run this on an empty, disposable CI container.
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted && -f /.dockerenv ]] || exit 2
root=/opt/agent-garrett
launcher=/usr/local/bin/agent-garrett
desktop=/usr/local/share/applications/agent-garrett-AM.desktop
for entry in "$root" "$launcher" "$desktop"; do
  test ! -e "$entry" && test ! -L "$entry" || exit 2
done
cpu=$(uname -m)
case "$cpu" in
  x86_64) recipe=bae8a11b38e69eae417ba279f1c30757f0585f3dddbfede4483fca8509caf0b6 ;;
  aarch64) recipe=522b9b34a82da82e208a599439fe20838b22373298420dbac9c3970d5e3b3f50 ;;
  *) exit 2 ;;
esac
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -qy --no-install-recommends ca-certificates curl wget python3 libgl1 libx11-6 libxcursor1 libxrandr2 libxi6 libxinerama1
export HOME="$RUNNER_TEMP/am-home"
mkdir -p "$HOME" /usr/local/share/applications
version=$(python3 -c 'import json; print(json.load(open("packaging/dist/linux.json"))["version"])')
image="Agent-Garrett-$version-$cpu.AppImage"
url="https://github.com/gary23w/agent-garrett/releases/download/v$version/$image"
digest=$(awk -v name="$image" '$2 == name {print $1}' packaging/dist/checksums.txt)
[[ "$digest" =~ ^[a-f0-9]{64}$ ]]
curl -fsSL --retry 3 "https://raw.githubusercontent.com/ivan-hc/AM/main/programs/$cpu/agent-garrett" -o "$HOME/recipe"
echo "$recipe  $HOME/recipe" | sha256sum -c -
# Check the upstream recipe's chosen URL and payload before the recipe runs that payload.
cat > "$HOME/wget" <<'SH'
#!/bin/sh
set -eu
test "$#" = 1 && test "$1" = "$EXPECTED_URL" || exit 1
/usr/bin/wget -q "$1"
echo "$EXPECTED_SHA  ${1##*/}" | sha256sum -c -
SH
chmod 755 "$HOME/wget"
EXPECTED_URL="$url" EXPECTED_SHA="$digest" PATH="$HOME:$PATH" sh "$HOME/recipe"
test "$(cat "$root/version")" = "$url"
test "$(readlink "$launcher")" = "$root/agent-garrett"
test -s "$root/icons/agent-garrett"
grep -Fx 'Exec=agent-garrett' "$desktop"
echo "$digest  $launcher" | sha256sum -c -
python3 packaging/dist/smoke-managed.py "$launcher" "$version"
mkdir -p "$HOME/.local/share/garrett/data"
echo kept > "$HOME/.local/share/garrett/data/test-marker"
EXPECTED_URL="$url" EXPECTED_SHA="$digest" PATH="$HOME:$PATH" "$root/AM-updater"
"$root/remove"
test ! -e "$root"
test ! -L "$launcher"
test ! -e "$desktop"
grep -qx kept "$HOME/.local/share/garrett/data/test-marker"
echo "PASS published AM recipe, launcher, update check, uninstall and profile retention"
