#!/bin/bash
# Bundle the tested tarball in an isolated Freedesktop runtime.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
id=io.github.gary23w.AgentGarrett
branch=25.08
version=$(python3 -c 'import sys,json;print(json.load(open(sys.argv[1]))["version"])' "$here/linux.json")
cpu=$(flatpak --default-arch)
case "$cpu" in
    aarch64) arch=arm64 ;;
    x86_64) arch=x86_64 ;;
    *) exit 2 ;;
esac
work=$(mktemp -d)
cd "$work"
src="agent-garrett-$version-linux-$arch.tar.gz"
curl --retry 3 -fsSL "https://github.com/gary23w/agent-garrett/releases/download/v$version/$src" -o "$src"
awk -v file="$src" '$2 == file' "$here/checksums.txt" | sha256sum -c -
mkdir -p build/files build/var
tar --no-same-owner -xf "$src" --strip-components=1 -C build/files
cd build/files
icons=share/icons/hicolor/128x128/apps
mv "$icons/agent-garrett.png" "$icons/$id.png"
mv share/applications/agent-garrett.desktop "share/applications/$id.desktop"
sed -i "s/^Icon=.*/Icon=$id/" "share/applications/$id.desktop"
# Flatpak builds its software center index from the composed per-app catalog.
install -Dm644 "$here/$id.metainfo.xml" "share/metainfo/$id.metainfo.xml"
appstreamcli validate --no-net "share/metainfo/$id.metainfo.xml"
appstreamcli compose --no-net --prefix=/ --origin="$id" --result-root="$PWD" \
  --data-dir="$PWD/share/app-info/xmls" --icons-dir="$PWD/share/app-info/icons/flatpak" \
  --components="$id" "$PWD"
gzip -dc "share/app-info/xmls/$id.xml.gz" | grep -F "<id>$id</id>"
test -s "share/app-info/icons/flatpak/64x64/$id.png"
# Use the private data location supplied by Flatpak across version updates.
cat >bin/agent-garrett <<'APP'
#!/bin/sh
set -eu
umask 077
export NEURON_LOOPS_DATA="$XDG_DATA_HOME/garrett/data"
mkdir -p "$NEURON_LOOPS_DATA"
cd "$NEURON_LOOPS_DATA/.."
exec /app/lib/agent-garrett/garrett "$@"
APP
chmod 755 bin/agent-garrett
cd "$work"
cat >build/metadata <<META
[Application]
name=$id
runtime=org.freedesktop.Platform/$cpu/$branch
sdk=org.freedesktop.Sdk/$cpu/$branch
META
flatpak build-finish --command=agent-garrett --share=network --share=ipc --socket=x11 --device=dri build
flatpak build-export repo build stable
mkdir -p "$here/output"
bundle="$here/output/Agent-Garrett-$version-$cpu.flatpak"
flatpak build-bundle --runtime-repo=https://flathub.org/repo/flathub.flatpakrepo repo "$bundle" "$id" stable
sha256sum "$bundle"
