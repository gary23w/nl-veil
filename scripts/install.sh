#!/bin/sh
# Agent Garrett installer for macOS and Linux.
#   curl -fsSL https://github.com/gary23w/agent-garrett/releases/latest/download/install.sh | sh
#
# Downloads the latest release for this computer, checks its SHA-256 against the release's checksum list,
# and installs it for the current user only (no sudo):
#   program   ~/.local/share/garrett                  (GARRETT_INSTALL_DIR overrides)
#   command   ~/.local/bin/garrett
#   launcher  Linux: an "Agent Garrett" entry in the applications menu
#             macOS: ~/Applications/Agent Garrett.app
#   remove    run this script with GARRETT_UNINSTALL=1
#
# Your data (chats, sign-in, settings) is the `data` folder inside the program folder. Installing over an
# existing install replaces the program files only. Uninstalling keeps `data` unless GARRETT_PURGE=1.
#
# Environment switches:
#   GARRETT_VERSION=v1.2.3     install that release instead of the latest
#   GARRETT_INSTALL_DIR=path   install somewhere else
#   GARRETT_NO_INTEGRATION=1   files only: no command, menu entry or app
#   GARRETT_UNINSTALL=1        remove the install     GARRETT_PURGE=1   also delete `data`
set -eu

REPO="gary23w/agent-garrett"
DIR="${GARRETT_INSTALL_DIR:-$HOME/.local/share/garrett}"
BIN="$HOME/.local/bin"
DESKTOP="${XDG_DATA_HOME:-$HOME/.local/share}/applications/garrett.desktop"
APP="$HOME/Applications/Agent Garrett.app"
INTEGRATE=1
[ "${GARRETT_NO_INTEGRATION:-}" = 1 ] && INTEGRATE=0

die() { echo "! $*" >&2; exit 1; }

case "$(uname -s)" in
  Linux) OS=linux ;;
  Darwin) OS=macos ;;
  *) die "This installer covers macOS and Linux. On Windows use install.ps1." ;;
esac

# The binary is `garrett`; it was `agent-garrett` through v1.1.50.
app_exe() {
  for name in garrett agent-garrett; do
    [ -f "$1/$name" ] && { echo "$1/$name"; return 0; }
  done
  return 1
}

# The shell installer must never claim another channel's launcher or app bundle.
case "$DIR" in
  /*) ;;
  *) die "GARRETT_INSTALL_DIR must be an absolute path." ;;
esac
case "$DIR" in
  /|"$HOME"|*/..|*/../*|*/.|*/./*|*'"'*|*'$'*|*\\*|*'`'*|*'%'*|*'
'*) die "Choose a dedicated installation directory with a simple path." ;;
esac
if [ -L "$DIR" ] || [ -L "$DIR/bin" ] || [ -L "$DIR/data" ]; then
  die "Choose a dedicated installation directory without symlinks."
fi
owned=0
MARKER="$DIR/.agent-garrett-script"
if [ -f "$DIR/bin/neuron" ] && app_exe "$DIR" >/dev/null; then
  if [ -f "$MARKER" ] && [ ! -L "$MARKER" ] && [ "$(cat "$MARKER")" = agent-garrett-script-v1 ]; then
    owned=1
  elif [ -f "$DIR/veil-install.txt" ] && [ ! -L "$DIR/veil-install.txt" ] &&
       [ "$(tr -d '\r\n' < "$DIR/veil-install.txt")" = veil-bundle-v1 ]; then
    owned=1
  fi
fi
for item in garrett agent-garrett start start.cmd veil-install.txt .agent-garrett-script LICENSE README.txt bin/neuron; do
  if [ -L "$DIR/$item" ] || [ -d "$DIR/$item" ] || { [ -e "$DIR/$item" ] && [ "$owned" = 0 ]; }; then
    die "Another installation or file occupies $DIR/$item. Keep each channel in its own directory."
  fi
done
owns_launcher() {
  [ -f "$1" ] && [ ! -L "$1" ] && grep -Fq "exec \"$DIR/" "$1"
}
owns_desktop() {
  [ -f "$DESKTOP" ] && [ ! -L "$DESKTOP" ] && grep -Fxq "Path=$DIR" "$DESKTOP"
}
owns_mac() {
  [ ! -L "$APP" ] && [ ! -L "$APP/Contents" ] && [ ! -L "$APP/Contents/MacOS" ] &&
  [ ! -L "$APP/Contents/Info.plist" ] && [ ! -f "$APP/Contents/MacOS/AgentGarrett" ] &&
  owns_launcher "$APP/Contents/MacOS/garrett"
}
if [ -d "$DIR" ] && EXISTING="$(app_exe "$DIR")" && command -v pgrep >/dev/null 2>&1 && pgrep -f "^$EXISTING" >/dev/null 2>&1; then
  die "Agent Garrett is running from $DIR. Quit it, then run this again."
fi
if [ "${GARRETT_UNINSTALL:-}" = 1 ]; then
  if [ "$owned" = 1 ]; then
    rm -f "$MARKER" "$DIR/garrett" "$DIR/agent-garrett" "$DIR/start" "$DIR/start.cmd" "$DIR/veil-install.txt" "$DIR/LICENSE" "$DIR/README.txt" "$DIR/bin/neuron"
    rmdir "$DIR/bin" 2>/dev/null || true
    if [ "${GARRETT_PURGE:-}" = 1 ]; then rm -rf "$DIR/data"; fi
    rmdir "$DIR" 2>/dev/null || true
  fi
  if [ "$INTEGRATE" = 1 ]; then
    if owns_launcher "$BIN/garrett"; then rm -f "$BIN/garrett"; fi
    if [ "$OS" = linux ] && owns_desktop; then rm -f "$DESKTOP"; fi
    if [ "$OS" = macos ] && owns_mac; then
      rm -f "$APP/Contents/MacOS/garrett" "$APP/Contents/Info.plist"
      rmdir "$APP/Contents/MacOS" "$APP/Contents" "$APP" 2>/dev/null || true
    fi
  fi
  echo "Agent Garrett is removed."
  if [ -d "$DIR/data" ]; then echo "Your data is kept in $DIR/data."; fi
  exit 0
fi
if [ "$INTEGRATE" = 1 ]; then
  if { [ -e "$BIN/garrett" ] || [ -L "$BIN/garrett" ]; } && ! owns_launcher "$BIN/garrett"; then
    die "The garrett command is already in use. Set GARRETT_NO_INTEGRATION=1 to install the files only."
  fi
  if [ "$OS" = linux ] && { [ -e "$DESKTOP" ] || [ -L "$DESKTOP" ]; } && ! owns_desktop; then
    die "A different launcher is installed at $DESKTOP."
  fi
  if [ "$OS" = macos ] && { [ -e "$APP" ] || [ -L "$APP" ]; } && ! owns_mac; then
    die "An existing Mac app occupies $APP. Keep using that installer or set GARRETT_NO_INTEGRATION=1."
  fi
fi

case "$OS-$(uname -m)" in
  linux-x86_64|linux-amd64) PLATFORM=linux-x86_64 ;;
  linux-aarch64|linux-arm64) PLATFORM=linux-arm64 ;;
  macos-arm64) PLATFORM=macos-arm64 ;;
  macos-x86_64) PLATFORM=macos-x86_64 ;;
  *) die "No Agent Garrett build for $OS on $(uname -m)." ;;
esac

command -v curl >/dev/null 2>&1 || die "curl is needed to download Agent Garrett."
if command -v sha256sum >/dev/null 2>&1; then sha256() { sha256sum "$1" | cut -d' ' -f1; }
elif command -v shasum >/dev/null 2>&1; then sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }
else die "sha256sum or shasum is needed to check the download."; fi

TAG="${GARRETT_VERSION:-}"
if [ -z "$TAG" ]; then
  # The latest release's page address ends in its tag.
  TAG="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$REPO/releases/latest")"
  TAG="${TAG##*/}"
fi
case "$TAG" in
  v[0-9]*.[0-9]*.[0-9]*) ;;
  *) die "Unexpected release name: $TAG" ;;
esac
case "$TAG" in *[!v0-9.]*) die "Unexpected release name: $TAG" ;; esac

# The 1.1.51 portable ZIP targets glibc 2.39. The distro builds support 2.35 and ARM64.
# Keep the original ZIP on compatible x64 systems so the existing updater remains available.
NATIVE_SHA=
if [ "$OS" = linux ]; then
  libc="$(getconf GNU_LIBC_VERSION 2>/dev/null || true)"
  minimum_glibc() {
    printf '%s\n' "$libc" | awk -v minor="$1" '$1 == "glibc" {split($2, v, "[.]"); ok=(v[1]>2 || (v[1]==2 && v[2]>=minor))} END {exit !ok}'
  }
  minimum_glibc 35 || die "Agent Garrett requires glibc 2.35 or later. For other Linux systems use Flatpak."
  if [ "$PLATFORM" = linux-arm64 ] || ! minimum_glibc 39; then
    case "$TAG-$PLATFORM" in
      v1.1.51-linux-x86_64) NATIVE_SHA=3a60c682739748c25435e7e97cf02319b9845e79647b2a740cfe5c416b213e4a ;;
      v1.1.51-linux-arm64) NATIVE_SHA=f63516dd726b9862d1991cb4a78686c289718a3834e801eeb026bb72bf63cf55 ;;
      *) die "This installer has no verified build for $TAG and $PLATFORM. See https://gary23w.github.io/agent-garrett/#linux" ;;
    esac
  fi
fi
if [ -n "$NATIVE_SHA" ]; then
  command -v tar >/dev/null 2>&1 || die "tar is needed to unpack the Linux release."
  ARCHIVE="agent-garrett-${TAG#v}-$PLATFORM.tar.gz"
else
  ARCHIVE="agent-garrett-$TAG-$PLATFORM.zip"
fi
BASE="https://github.com/$REPO/releases/download/$TAG"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/garrett-install.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT INT TERM

echo "Downloading Agent Garrett $TAG..."
curl -fsSL -o "$WORK/$ARCHIVE" "$BASE/$ARCHIVE"
WANT="$NATIVE_SHA"
if [ -z "$WANT" ]; then
  curl -fsSL -o "$WORK/sums.txt" "$BASE/SHA256SUMS-$PLATFORM.txt"
  WANT="$(awk -v f="$ARCHIVE" '{ n=$2; sub(/^\*/, "", n); if (n == f) print tolower($1) }' "$WORK/sums.txt" | head -n 1)"
  [ -n "$WANT" ] || die "The release's checksum list has no entry for $ARCHIVE."
fi
GOT="$(sha256 "$WORK/$ARCHIVE")"
[ "$GOT" = "$WANT" ] || die "Checksum mismatch for $ARCHIVE. Expected $WANT, got $GOT. Nothing was installed."

mkdir "$WORK/x"
if [ -n "$NATIVE_SHA" ]; then
  tar -xzf "$WORK/$ARCHIVE" -C "$WORK/x" agent-garrett/lib/agent-garrett
  BUNDLE="$WORK/x/agent-garrett/lib/agent-garrett"
  # The distro payload is managed by this installer, without the portable updater.
  printf '%s\n' 'agent-garrett-script-v1' > "$BUNDLE/.agent-garrett-script"
  cat > "$BUNDLE/start" <<'LAUNCH'
#!/bin/sh
set -eu
cd "$(dirname "$0")"
exec ./garrett "$@"
LAUNCH
else
  if command -v unzip >/dev/null 2>&1; then unzip -q "$WORK/$ARCHIVE" -d "$WORK/x"
  elif command -v python3 >/dev/null 2>&1; then python3 -c 'import sys,zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "$WORK/$ARCHIVE" "$WORK/x"
  else die "unzip or python3 is needed to unpack the download."; fi
  BUNDLE="$WORK/x/agent-garrett-$TAG-$PLATFORM"
fi
[ -d "$BUNDLE" ] || die "The release archive is not laid out as expected."
if ! app_exe "$BUNDLE" >/dev/null || [ ! -f "$BUNDLE/bin/neuron" ]; then die "The release archive is missing the app."; fi

chmod +x "$BUNDLE/bin/neuron" "$(app_exe "$BUNDLE")"
reported="$("$(app_exe "$BUNDLE")" --build-version)" || die "The downloaded app cannot run on this computer. The existing installation is unchanged."
[ "$reported" = "${TAG#v}" ] || die "Unexpected version in $ARCHIVE. Nothing was installed."
mkdir -p "$DIR/bin"
# Use an explicit file list so reinstalling cannot overwrite a profile.
for item in garrett agent-garrett start start.cmd veil-install.txt .agent-garrett-script LICENSE README.txt bin/neuron; do
  if [ -f "$BUNDLE/$item" ]; then cp "$BUNDLE/$item" "$DIR/$item"; fi
done
if [ -n "$NATIVE_SHA" ]; then
  rm -f "$DIR/veil-install.txt"
else
  rm -f "$MARKER"
fi
EXE="$(app_exe "$DIR")"
[ "$(basename "$EXE")" = garrett ] && rm -f "$DIR/agent-garrett"
chmod +x "$EXE" "$DIR/bin/neuron" "$DIR/start" 2>/dev/null || true
VERSION="$("$EXE" --version 2>/dev/null | head -n 1 || true)"

if [ "$INTEGRATE" = 1 ]; then
  mkdir -p "$BIN"
  rm -f "$BIN/garrett"
  printf '#!/bin/sh\nexec "%s" "$@"\n' "$EXE" > "$BIN/garrett"
  chmod +x "$BIN/garrett"
  if [ "$OS" = linux ]; then
    mkdir -p "$(dirname "$DESKTOP")"
    printf '[Desktop Entry]\nType=Application\nName=Agent Garrett\nExec="%s"\nPath=%s\nTerminal=false\nCategories=Utility;Development;\n' "$EXE" "$DIR" > "$DESKTOP"
  else
    mkdir -p "$APP/Contents/MacOS"
    printf '#!/bin/sh\ncd "%s" && exec "%s" "$@"\n' "$DIR" "$EXE" > "$APP/Contents/MacOS/garrett"
    chmod +x "$APP/Contents/MacOS/garrett"
    cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Agent Garrett</string>
<key>CFBundleDisplayName</key><string>Agent Garrett</string>
<key>CFBundleIdentifier</key><string>ca.garrettstimpson.agent.desktop</string>
<key>CFBundleExecutable</key><string>garrett</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>${TAG#v}</string>
<key>CFBundleVersion</key><string>${TAG#v}</string>
</dict></plist>
PLIST
  fi
fi

echo ""
echo "Installed ${VERSION:-Agent Garrett $TAG} in $DIR"
if [ "$INTEGRATE" = 1 ]; then
  if [ "$OS" = linux ]; then echo "Open it from your applications menu (Agent Garrett), or run: garrett"
  else echo "Open it from ~/Applications (Agent Garrett), or run: garrett"; fi
  case ":$PATH:" in
    *":$BIN:"*) ;;
    *) echo "To use the garrett command, add ~/.local/bin to your PATH:  export PATH=\"\$HOME/.local/bin:\$PATH\"" ;;
  esac
else
  echo "Run it: $EXE"
fi
echo 'Then choose "Sign in with Agent Garrett" in Settings.'
