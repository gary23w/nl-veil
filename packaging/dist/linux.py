"""Build per-architecture packages from verified CI bundles. No root access needed."""
from pathlib import Path
import argparse
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import tarfile
import tempfile
import zipfile

HERE = Path(__file__).resolve().parent
CONFIG = json.loads((HERE / "linux.json").read_text())
VERSION = CONFIG["version"]
STAMP = 1797026772
RPM_RELEASE = 2
NAME = "agent-garrett"
DESC = "AI desktop assistant with local tools, scheduled tasks and chat"
URL = "https://github.com/gary23w/agent-garrett"
MAINTAINER = "Garrett Stimpson <info@garrettstimpson.ca>"
ICON = HERE.parent / "extension-store/images/store-icon-128.png"
DESKTOP = """[Desktop Entry]
Type=Application
Name=Agent Garrett
Comment=Chat with Agent Garrett and run tools locally
Exec=agent-garrett
Icon=agent-garrett
Terminal=false
Categories=Utility;
StartupNotify=true
"""


def run(*args, cwd=None, **kwargs):
    return subprocess.run(list(map(str, args)), cwd=cwd, check=True, **kwargs)


def put(path, data, mode=0o644):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data if isinstance(data, bytes) else data.encode())
    path.chmod(mode)


def check(path, expected):
    if hashlib.sha256(path.read_bytes()).hexdigest() != expected:
        raise ValueError(f"Unexpected SHA-256 for {path}")


def elf(path, arch):
    raw = path.read_bytes()[:24]
    if raw[:6] != b"\x7fELF\x02\x01" or struct.unpack_from("<H", raw, 18)[0] != CONFIG[arch]["machine"]:
        raise ValueError(f"Wrong CPU for {path}")
    versions = subprocess.check_output(["readelf", "-V", path], text=True)
    required = [tuple(map(int, v.split("."))) for v in re.findall(r"Name: GLIBC_([0-9.]+)", versions)]
    if not required or max(required) > (2, 35):
        raise ValueError(f"Incompatible libc for {path}")


def stage(root, archive, arch):
    check(archive, CONFIG[arch]["app"])
    lib = root / "usr/lib/agent-garrett"
    with zipfile.ZipFile(archive) as z:
        for item in ("garrett", "bin/neuron", "LICENSE"):
            data = z.read(f"agent-garrett-v{VERSION}-linux-{arch}/{item}")
            put(lib / item, data, 0o644 if item == "LICENSE" else 0o755)
            if item != "LICENSE":
                elf(lib / item, arch)
    put(root / "usr/bin/agent-garrett", (HERE / "launcher.sh").read_bytes(), 0o755)
    desktop = root / "usr/share/applications/agent-garrett.desktop"
    put(desktop, DESKTOP)
    run("desktop-file-validate", desktop)
    put(root / "usr/share/icons/hicolor/128x128/apps/agent-garrett.png", ICON.read_bytes())
    put(root / "usr/share/doc/agent-garrett/copyright", (lib / "LICENSE").read_bytes())


def portable(root, output, arch):
    run("tar", "--sort=name", "--owner=0", "--group=0", "--numeric-owner", f"--mtime=@{STAMP}",
        "--transform", "s,^usr,agent-garrett,", "-czf", output / f"agent-garrett-{VERSION}-linux-{arch}.tar.gz",
        "usr", cwd=root)


def deb(root, work, output, arch):
    cpu = CONFIG[arch]["deb"]
    pkg = work / "debian"
    shutil.copytree(root, pkg)
    size = sum(p.stat().st_size for p in pkg.rglob("*") if p.is_file())
    put(pkg / "DEBIAN/control", f"""Package: agent-garrett
Version: {VERSION}
Section: utils
Priority: optional
Architecture: {cpu}
Maintainer: {MAINTAINER}
Homepage: {URL}
Installed-Size: {(size + 1023) // 1024}
Depends: libc6 (>= 2.35), libgcc-s1, libx11-6, libgl1, libxcursor1, libxrandr2, libxi6, libxinerama1, xdg-utils
Recommends: python3
Description: {DESC}
 Sign in with an active Agent Garrett plan to use hosted AI.
 Your files and tools run on this computer.
""")
    run("dpkg-deb", "--root-owner-group", "-Zxz", "-z5", "--build", pkg,
        output / f"agent-garrett_{VERSION}_{cpu}.deb")


def rpm(root, work, output, cpu):
    spec = work / "garrett.spec"
    put(spec, f"""Name: agent-garrett
Version: {VERSION}
Release: {RPM_RELEASE}
Summary: {DESC}
License: MIT
URL: {URL}
AutoReqProv: no
Requires: glibc >= 2.35, xdg-utils
Requires: libgcc_s.so.1()(64bit), libX11.so.6()(64bit), libGL.so.1()(64bit)
Requires: libXcursor.so.1()(64bit), libXrandr.so.2()(64bit), libXi.so.6()(64bit), libXinerama.so.1()(64bit)
%global _build_id_links none
%global __os_install_post %{{nil}}
%description
Chat and schedule local tasks with an active Agent Garrett account.
%install
cp -a "{root}/usr" "%{{buildroot}}/"
%files
/usr/bin/agent-garrett
/usr/lib/agent-garrett
/usr/share/applications/agent-garrett.desktop
/usr/share/icons/hicolor/128x128/apps/agent-garrett.png
/usr/share/doc/agent-garrett
""")
    run("rpmbuild", "-bb", "--target", cpu, "--define", f"_topdir {work}/rpmbuild",
        "--define", "_buildhost packages.garrettstimpson.ca", "--define", "use_source_date_epoch_as_buildtime 1",
        "--define", "_binary_payload w4.xzdio", spec, stdout=subprocess.DEVNULL)
    built = work / f"rpmbuild/RPMS/{cpu}/agent-garrett-{VERSION}-{RPM_RELEASE}.{cpu}.rpm"
    run("rpm", "-qp", "--queryformat", "%{NAME} %{VERSION} %{ARCH}\n", built)
    shutil.copy2(built, output / built.name)


def rebuild_rpm(archive, output, arch):
    """Revise RPM metadata using only the verified, published portable payload."""
    filename = f"agent-garrett-{VERSION}-linux-{arch}.tar.gz"
    hashes = dict(line.split()[::-1] for line in (HERE / "checksums.txt").read_text().splitlines())
    check(archive, hashes[filename])
    os.environ["SOURCE_DATE_EPOCH"] = str(STAMP)
    with tempfile.TemporaryDirectory(prefix="garrett-rpm-") as temp:
        work = Path(temp)
        root = work / "root"
        with tarfile.open(archive, "r:gz") as bundle:
            for path in ("bin/agent-garrett", "lib/agent-garrett/garrett", "lib/agent-garrett/bin/neuron",
                         "lib/agent-garrett/LICENSE", "share/applications/agent-garrett.desktop",
                         "share/icons/hicolor/128x128/apps/agent-garrett.png", "share/doc/agent-garrett/copyright"):
                entry = bundle.getmember(f"agent-garrett/{path}")
                if not entry.isfile():
                    raise ValueError(f"Unexpected archive member {path}")
                put(root / "usr" / path, bundle.extractfile(entry).read(), entry.mode & 0o755)
        for path, digest in CONFIG[arch]["payload"].items():
            check(root / "usr/lib/agent-garrett" / path, digest)
        rpm(root, work, output, "aarch64" if arch == "arm64" else arch)


def archpkg(root, work, output, cpu):
    pkg = work / "arch"
    shutil.copytree(root, pkg)
    size = sum(p.stat().st_size for p in pkg.rglob("*") if p.is_file())
    put(pkg / ".PKGINFO", f"""pkgname = agent-garrett-bin
pkgbase = agent-garrett-bin
pkgver = {VERSION}-1
pkgdesc = {DESC}
url = {URL}
builddate = {STAMP}
packager = {MAINTAINER}
size = {size}
arch = {cpu}
license = MIT
provides = agent-garrett={VERSION}
conflict = agent-garrett
depend = glibc>=2.35
depend = gcc-libs
depend = libx11
depend = libgl
depend = libxcursor
depend = libxrandr
depend = libxi
depend = libxinerama
depend = xdg-utils
""")
    for p in pkg.rglob("*"):
        os.utime(p, (STAMP, STAMP))
    ownership = ["--uid", "0", "--gid", "0", "--uname", "root", "--gname", "root"]
    run("bsdtar", "--format=mtree", "--options", "!all,use-set,type,uid,gid,mode,time,size,md5,sha256,link",
        *ownership, "-czf", ".MTREE", ".PKGINFO", "usr", cwd=pkg)
    os.utime(pkg / ".MTREE", (STAMP, STAMP))
    run("bsdtar", "--zstd", *ownership, "-cf", output / f"agent-garrett-bin-{VERSION}-1-{cpu}.pkg.tar.zst",
        ".PKGINFO", ".MTREE", "usr", cwd=pkg)


def appimage(root, work, output, runtime, arch, cpu):
    check(runtime, CONFIG[arch]["runtime"])
    appdir = work / "AppDir"
    shutil.copytree(root, appdir)
    put(appdir / "AppRun", '#!/bin/sh\nset -eu\nexec "$(dirname "$0")/usr/bin/agent-garrett" "$@"\n', 0o755)
    put(appdir / "agent-garrett.desktop", DESKTOP)
    put(appdir / "agent-garrett.png", ICON.read_bytes())
    (appdir / ".DirIcon").symlink_to("agent-garrett.png")
    squash = work / "app.squashfs"
    run("mksquashfs", appdir, squash, "-noappend", "-all-root", "-no-progress", "-processors", "2",
        "-comp", "zstd", "-no-xattrs", stdout=subprocess.DEVNULL)
    target = output / f"Agent-Garrett-{VERSION}-{cpu}.AppImage"
    put(target, runtime.read_bytes() + squash.read_bytes(), 0o755)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arch", choices=("x86_64", "arm64"))
    parser.add_argument("archive", type=Path)
    parser.add_argument("runtime", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    cpu = "aarch64" if args.arch == "arm64" else args.arch
    os.environ["SOURCE_DATE_EPOCH"] = str(STAMP)
    with tempfile.TemporaryDirectory(prefix="garrett-dist-") as temp:
        work = Path(temp)
        root = work / "root"
        stage(root, args.archive, args.arch)
        portable(root, output, args.arch)
        deb(root, work, output, args.arch)
        rpm(root, work, output, cpu)
        archpkg(root, work, output, cpu)
        appimage(root, work, output, args.runtime, args.arch, cpu)


if __name__ == "__main__":
    main()
