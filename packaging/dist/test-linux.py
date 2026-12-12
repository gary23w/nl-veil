"""Start each native packaged build on one profile and compare the two binary payloads."""
import argparse
import hashlib
import json
from pathlib import Path
import platform
import runpy
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
check = runpy.run_path(str(HERE / "smoke-managed.py"))["check"]
cfg = json.loads((HERE / "linux.json").read_text())
ver = cfg["version"]


def compare_release(root, arch):
    for item, digest in cfg[arch]["payload"].items():
        if hashlib.sha256((root / "lib/agent-garrett" / item).read_bytes()).hexdigest() != digest:
            raise ValueError(f"{item} does not match the verified build")
    if (root / "lib/agent-garrett/veil-install.txt").exists():
        raise ValueError("Self-update marker in managed package")


def test(args):
    native = args.cpu == platform.machine()
    arch = "arm64" if args.cpu == "aarch64" else args.cpu
    dest = args.packages.resolve()
    deb = dest / f"agent-garrett_{ver}_{cfg[arch]['deb']}.deb"
    rpm = dest / f"agent-garrett-{ver}-2.{args.cpu}.rpm"
    pkg = dest / f"agent-garrett-bin-{ver}-1-{args.cpu}.pkg.tar.zst"
    tgz = dest / f"agent-garrett-{ver}-linux-{arch}.tar.gz"
    image = dest / f"Agent-Garrett-{ver}-{args.cpu}.AppImage"
    with tempfile.TemporaryDirectory(prefix="Garrett installs ") as temp:
        temp = Path(temp)
        if args.legacy and native:
            check(args.legacy, "1.1.43", temp)
        for file in [deb, rpm, pkg, tgz, image]:
            path = temp / file.name
            # Ubuntu 22.04's unsquashfs expects to create its own destination.
            if file != image:
                path.mkdir()
            if file == deb:
                subprocess.run(["dpkg-deb", "-x", file, path], check=True)
            elif file == image:
                offset = file.read_bytes().index(b"hsqs", 900000)
                subprocess.run(["unsquashfs", "-processors", "2", "-no-progress", "-o", str(offset),
                                "-d", path, file], check=True, stdout=subprocess.DEVNULL)
            else:
                subprocess.run(["bsdtar", "-xf", file, "-C", path], check=True)
            prefix = path / ("agent-garrett" if file == tgz else "usr")
            compare_release(prefix, arch)
            if native:
                check(file if file == image else prefix / "bin/agent-garrett", ver, temp)
            print("PASS", file.name, "native" if native else "payload only", flush=True)


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("cpu", choices=["x86_64", "aarch64"])
    p.add_argument("packages", type=Path)
    p.add_argument("--legacy", type=Path)
    test(p.parse_args())
