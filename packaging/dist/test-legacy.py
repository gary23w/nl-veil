"""Test a profile initialized by the last veil-branded archive. No real user data."""
import hashlib
import os
from pathlib import Path
import runpy
import shutil
import tempfile
import urllib.request
import zipfile

from stage import stage, VERSION

check = runpy.run_path(str(Path(__file__).with_name("smoke-managed.py")))["check"]
win = os.name == "nt"
platform = "windows-x86_64" if win else "linux-x86_64"
ext = ".exe" if win else ""
old = f"veil-v1.1.43-{platform}"
expected = ("be967333f5f8a1fd9e8d5f6ea77d4c7d64c5bca0f6314353cf385daa0b9bc612" if win else
            "390e85ec7ca171f5f9ef1c13bfd328bee73012d2d6f38e752cdf22e49d482720")

with tempfile.TemporaryDirectory(prefix="Garrett migration ") as temp:
    root = Path(temp)
    download = f"https://github.com/gary23w/agent-garrett/releases/download/v1.1.43/{old}.zip"
    bundle = root / "old.zip"
    with urllib.request.urlopen(download, timeout=90) as src, bundle.open("xb") as dest:
        shutil.copyfileobj(src, dest)
    if hashlib.sha256(bundle.read_bytes()).hexdigest() != expected:
        raise ValueError("Unexpected legacy release")
    with zipfile.ZipFile(bundle) as z:
        for name in ("veil" + ext, "bin/neuron" + ext):
            Path(z.extract(f"{old}/{name}", root)).chmod(0o755)
    check(root / old / ("veil" + ext), "1.1.43", root)
    stage(platform, root, root / "desktop")
    exe = root / "desktop" / ("garrett" + ext)
    check(exe, VERSION, root)
    check(exe, VERSION, root)
