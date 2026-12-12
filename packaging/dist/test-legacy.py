"""Test a profile initialized by the last veil-branded archive. No real user data."""
import hashlib
import os
from pathlib import Path
import platform
import runpy
import shutil
import sqlite3
import sys
import tempfile
import urllib.request
import zipfile

from stage import stage, VERSION

running = runpy.run_path(str(Path(__file__).with_name("smoke-managed.py")))["running"]
win = os.name == "nt"
target = ("windows-x86_64" if win else "macos-" + platform.machine() if sys.platform == "darwin"
          else "linux-x86_64")
ext = ".exe" if win else ""
old = f"veil-v1.1.43-{target}"
expected = {
    "windows-x86_64": "be967333f5f8a1fd9e8d5f6ea77d4c7d64c5bca0f6314353cf385daa0b9bc612",
    "linux-x86_64": "390e85ec7ca171f5f9ef1c13bfd328bee73012d2d6f38e752cdf22e49d482720",
    "macos-arm64": "5b2dabe4996bc09e23c85cfed0c9ecba618e4778901702e9c59a2bbfa5f8cc06",
    "macos-x86_64": "ee0deb49a702e302b531fe2c0ae6be28820950b267f5e13d86e0c33a92819c71",
}[target]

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
    # The old portable executable creates its actual default profile beside the binary.
    state = root / old / "data"
    with running(root / old / ("veil" + ext), "1.1.43", root):
        if not (state / "auth.sqlite").is_file():
            raise RuntimeError("Legacy app did not initialize its default database")
        (state / "migration-marker").write_text("legacy profile")
    # Model an explicit profile selection. Separate installers do not migrate history automatically.
    stage(target, root, root / "desktop")
    exe = root / "desktop" / ("garrett" + ext)
    for mode in ("custom path", "new default", "reopen"):
        if mode == "new default":
            # Relocate this disposable fixture atomically on the same volume. Both paths must
            # resolve inside this test's own directory, with no existing destination.
            dest = exe.parent / "data"
            if (state.resolve(strict=True) != root.resolve() / old / "data" or dest.exists()
                    or dest.is_symlink() or dest.resolve() != root.resolve() / "desktop/data"):
                raise RuntimeError("Unexpected test profile path")
            state = state.rename(dest)
        with running(exe, VERSION, root, state if mode == "custom path" else None):
            if (state / "migration-marker").read_text() != "legacy profile":
                raise RuntimeError("Profile changed during migration")
        db = sqlite3.connect((state / "auth.sqlite").as_uri() + "?mode=ro", uri=True)
        try:
            if db.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
                raise RuntimeError("Damaged database after migration")
        finally:
            db.close()
        print("PASS nl-veil profile and database integrity", target, mode)
