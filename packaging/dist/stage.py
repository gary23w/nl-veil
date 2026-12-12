"""Only stage files from pinned release archives. Never ship a user's data or an updater marker."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import urllib.request
import zipfile

config = json.loads(Path(__file__).with_name("inputs.json").read_text())
VERSION = config["version"]
RELEASE = f"https://github.com/gary23w/agent-garrett/releases/download/v{VERSION}"


def stage(target, cache, destination):
    expected = config["sha256"][target]
    root = f"agent-garrett-v{VERSION}-{target}"
    archive = cache / f"{root}.zip"
    if not archive.exists():
        cache.mkdir(parents=True, exist_ok=True)
        with urllib.request.urlopen(f"{RELEASE}/{archive.name}", timeout=120) as remote:
            with archive.open("xb") as file:
                shutil.copyfileobj(remote, file)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != expected:
        raise ValueError(f"Digest mismatch for {archive.name}")
    ext = ".exe" if target.startswith("windows-") else ""
    with zipfile.ZipFile(archive) as bundle:
        for entry in ["garrett" + ext, "bin/neuron" + ext, "LICENSE"]:
            member = f"{root}/{entry}"
            if bundle.namelist().count(member) != 1:
                raise ValueError(f"Invalid bundle member {member}")
            path = destination / entry
            path.parent.mkdir(exist_ok=True, parents=True)
            with bundle.open(member) as src, path.open("xb") as dst:
                shutil.copyfileobj(src, dst)
            if entry != "LICENSE":
                path.chmod(0o755)
    print(f"Verified {archive.name}")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("target", choices=list(config["sha256"]))
    cli.add_argument("destination", type=Path)
    cli.add_argument("--cache", type=Path, default=Path("downloads"))
    args = cli.parse_args()
    stage(args.target, args.cache, args.destination)
