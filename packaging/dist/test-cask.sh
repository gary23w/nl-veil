#!/usr/bin/env bash
# The install and removal checks must run on an empty, disposable machine.
set -euo pipefail
[[ ${RUNNER_ENVIRONMENT:-} == github-hosted ]] || exit 2
cd "$(dirname "$0")"
version=$(python3 -c 'import json; print(json.load(open("inputs.json"))["version"])')
case "${1:-}" in
  true)
    tap=gary23w/tap
    brew tap "$tap"
    ;;
  false)
    tap=local/garrett-desktop
    git config --global user.name 'Package test'
    git config --global user.email 'test@example.invalid'
    brew tap-new "$tap"
    mkdir -p "$(brew --repository "$tap")/Casks"
    cp agent-garrett-desktop.rb "$(brew --repository "$tap")/Casks/"
    cp agent-garrett.rb "$(brew --repository "$tap")/Formula/"
    ;;
  *) exit 2 ;;
esac
cmp agent-garrett-desktop.rb "$(brew --repository "$tap")/Casks/agent-garrett-desktop.rb"
cmp agent-garrett.rb "$(brew --repository "$tap")/Formula/agent-garrett.rb"
cask="$tap/agent-garrett-desktop"
formula="$tap/agent-garrett"
if [[ "$RUNNER_OS" == macOS ]]; then
  app="/Applications/Agent Garrett.app"
  launcher="$app/Contents/MacOS/AgentGarrett"
else
  export APPIMAGE_EXTRACT_AND_RUN=1
  app="$HOME/Applications/Agent-Garrett.AppImage"
  launcher="$app"
fi
verify_cask() {
  test -x "$launcher"
  if [[ "$RUNNER_OS" == macOS ]]; then
    codesign --verify --deep --strict "$app"
    lipo "$launcher" -verify_arch arm64 x86_64
  else
    grep -Fl -- "$app" "$HOME"/.local/share/applications/*.desktop
  fi
  test "$("$launcher" --build-version)" = "$version"
}
test ! -e "$app"
brew install --formula "$formula"
brew install --cask "$cask"
verify_cask
python3 test-coexistence.py "$(command -v agent-garrett)" "$launcher" "$version"
profile="$HOME/.local/share/garrett/data"
mkdir -p "$profile"
marker="$profile/test-cask-marker"
test ! -e "$marker"
printf '%s' "$version" > "$marker"
brew reinstall --cask "$cask"
verify_cask
test "$(cat "$marker")" = "$version"
brew uninstall --cask "$cask"
test ! -e "$app"
if [[ "$RUNNER_OS" == Linux ]]; then
  if grep -Fl -- "$app" "$HOME"/.local/share/applications/*.desktop 2>/dev/null; then
    echo "Orphaned desktop entry" >&2
    exit 1
  fi
fi
test "$(agent-garrett --build-version)" = "$version"
brew uninstall --formula "$formula"
test "$(cat "$marker")" = "$version"
echo "PASS desktop cask, CLI coexistence, reinstall, removal and persistent profile"
