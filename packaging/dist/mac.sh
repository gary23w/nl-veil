#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
version=$(python3 -c 'import json; print(json.load(open("inputs.json"))["version"])')
app="Agent Garrett.app"
mac="$app/Contents/MacOS"
res="$app/Contents/Resources"
mkdir -p "$mac/bin" "$res" output
for cpu in arm64 x86_64; do
  python3 stage.py "macos-$cpu" "$cpu"
done
for program in garrett bin/neuron; do
  lipo -create "arm64/$program" "x86_64/$program" -output "$mac/$program"
  lipo "$mac/$program" -verify_arch x86_64 arm64
  chmod 755 "$mac/$program"
done
clang -arch arm64 -arch x86_64 -mmacosx-version-min=13.0 -Wall -Werror -o "$mac/AgentGarrett" mac-launcher.c
cp arm64/LICENSE "$res/LICENSE"
mkdir icon.iconset
for size in 16 32 128 256 512; do
  sips -s format png -z "$size" "$size" ../../packaging/extension-store/images/store-icon-128.png --out "icon.iconset/icon_${size}x${size}.png" >/dev/null
  double=$((size*2))
  sips -s format png -z "$double" "$double" ../../packaging/extension-store/images/store-icon-128.png --out "icon.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns icon.iconset -o "$res/AgentGarrett.icns"
cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>ca.garrettstimpson.agent.desktop</string>
<key>CFBundleName</key><string>Agent Garrett</string>
<key>CFBundleDisplayName</key><string>Agent Garrett</string>
<key>CFBundleExecutable</key><string>AgentGarrett</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>AgentGarrett</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$version</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
EOF
plutil -lint "$app/Contents/Info.plist"
# Ad-hoc signing supports local build verification only. Developer ID release requires notarization.
for target in "$mac/bin/neuron" "$mac/garrett" "$app"; do
  codesign --force --sign - "$target"
done
codesign --verify --deep --strict --verbose=2 "$app"
export HOME="$(mktemp -d)/Garrett Test"
mkdir "$HOME"
test "$("$mac/AgentGarrett" --build-version)" = "$version"
"$mac/AgentGarrett" --version
mkdir -p "$HOME/.local/share/garrett/data"
echo sample > "$HOME/.local/share/garrett/data/profile-test"
python3 smoke-managed.py "$mac/AgentGarrett" "$version"
test ! -e "$mac/data"
test "$(cat "$HOME/.local/share/garrett/data/profile-test")" = sample
ditto -c -k --sequesterRsrc --keepParent "$app" "output/Agent-Garrett-$version-universal-macos.zip"
