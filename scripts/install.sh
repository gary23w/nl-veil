#!/bin/sh
# Agent Garrett one-command installer (builds from source) — Linux / macOS
#   curl -fsSL https://raw.githubusercontent.com/gary23w/agent-garrett/main/scripts/install.sh | sh
#
# What it does (and nothing more): put the repo at $AGENT_GARRETT_HOME (default ~/agent-garrett),
# link the `agent-garrett` command into ~/.local/bin, and tell you the next command. Zig 0.16+ is
# the one thing it won't install for you; on first run the `agent-garrett` shim builds the binary
# with `zig build`. No Python required.
set -e

REPO="https://github.com/gary23w/agent-garrett"
DIR="${AGENT_GARRETT_HOME:-$HOME/agent-garrett}"

command -v zig >/dev/null 2>&1 || {
  echo "! Agent Garrett builds from source and needs Zig 0.16+ first: https://ziglang.org/download/"
  exit 1
}

if [ -d "$DIR/.git" ]; then
  echo "- updating the existing install at $DIR"
  git -C "$DIR" pull --ff-only
elif command -v git >/dev/null 2>&1; then
  echo "- cloning Agent Garrett into $DIR"
  git clone --depth 1 "$REPO" "$DIR"
else
  echo "- git not found; downloading a tarball into $DIR"
  mkdir -p "$DIR"
  curl -fsSL "$REPO/archive/refs/heads/main.tar.gz" | tar -xz -C "$DIR" --strip-components=1
fi

chmod +x "$DIR/scripts/agent-garrett" 2>/dev/null || true
BIN="$HOME/.local/bin"
mkdir -p "$BIN"
ln -sf "$DIR/scripts/agent-garrett" "$BIN/agent-garrett"

echo ""
echo "  installed -> $DIR"
case ":$PATH:" in
  *":$BIN:"*) ;;
  *) echo "  put it on your PATH:  export PATH=\"\$HOME/.local/bin:\$PATH\"   (add to your shell rc)" ;;
esac
echo ""
echo "  next:"
echo "    agent-garrett       # run the app (first run builds the binary)"
