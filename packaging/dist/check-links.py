"""Check advertised filenames against live, hashed release assets and verify all internal anchors."""
from html.parser import HTMLParser
import hashlib
import json
from pathlib import Path
import re
import sys
from urllib.parse import urlsplit

here = Path(__file__).resolve().parent
root = here.parents[1]
release = json.load(sys.stdin)
version = json.loads((here / "inputs.json").read_text())["version"]
if release["tag_name"] != f"v{version}" or release["draft"] or release["prerelease"]:
    raise ValueError("Expected the published version")
assets = {a["name"]: a["digest"] for a in release["assets"] if a["state"] == "uploaded"}
pinned = {}
for line in ((here / "checksums.txt").read_text() + (here / "script-checksums.txt").read_text()).splitlines():
    sha, name = line.split()
    if name in pinned or assets.get(name) != "sha256:" + sha:
        raise ValueError(f"Missing or mismatched checksum for {name}")
    pinned[name] = sha

verification = {
    "agent-garrett-linux.asc": "526d046a6a3aeaa0b941f50b76fa3112274544527edeb7a701f6b1054ad435c3",
    "SHA256SUMS-packages-v1.1.51-4.txt": "528f30484de693426f7134eb2c2b78b07914b974fd44d3fe3e23c09857e59b4e",
    "SHA256SUMS-packages-v1.1.51-4.txt.asc": "99c90613755cb033ecadd5e1f9c429b5e1c656c8674a768e2029e2675d228e82",
}
for name, digest in verification.items():
    if assets.get(name) != "sha256:" + digest:
        raise ValueError(f"Unexpected verification file {name}")
if hashlib.sha256((root / "docs/agent-garrett-linux.asc").read_bytes()).hexdigest() != verification["agent-garrett-linux.asc"]:
    raise ValueError("Linux release key mismatch")
for script in ("install.sh", "install.ps1"):
    if hashlib.sha256((root / "scripts" / script).read_bytes()).hexdigest() != pinned[script]:
        raise ValueError(f"Website installer differs from reviewed file: {script}")


class Page(HTMLParser):
    def __init__(self):
        super().__init__()
        self.ids = set()
        self.links = []

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if "id" in a:
            if a["id"] in self.ids:
                raise ValueError(f"Duplicate id {a['id']}")
            self.ids.add(a["id"])
        for field in ("href", "src"):
            if field in a:
                self.links.append(a[field])


page = Page()
html = (root / "docs/index.html").read_text(encoding="utf-8")
page.feed(html)
for cpu in ["x64", "ARM64"]:
    # The two sets must match even when the archive uses a distro-specific CPU alias.
    table = html.split('<table aria-label="Linux downloads by CPU">', 1)[1].split("</table>", 1)[0]
    downloads = set(re.findall(rf'aria-label="[^"]+ {cpu}" href="[^"]+/([^/"]+)"', table))
    commands = html.split(f'data-cpu="{cpu}">', 1)[1].split("</details>", 1)[0]
    files = set(re.findall(r"\./([Aa]gent-[Gg]arrett[-_][\w.-]+)", commands))
    if len(downloads) != 6 or downloads != files:
        raise ValueError(f"{cpu} download and command mismatch {downloads ^ files}")
notes = (here / "release.md").read_text(encoding="utf-8")
links = page.links + re.findall(r"\]\((https://[^)]+)\)", notes)
base = f"https://github.com/gary23w/agent-garrett/releases/download/v{version}/"
for link in links:
    target = urlsplit(link)
    if link.startswith("#"):
        if link[1:] not in page.ids:
            raise ValueError(f"Missing anchor {link}")
    elif not target.scheme:
        if not (root / "docs" / target.path).is_file():
            raise ValueError(f"Missing local file {link}")
    elif target.scheme != "https":
        raise ValueError(f"Insecure link {link}")
    elif "/releases/download/" in link:
        file = link.removeprefix(base)
        if file not in assets or (file not in pinned and file not in verification):
            raise ValueError(f"Download not verified {link}")
print(f"PASS {len(pinned)} release checksums, {len(verification)} verification files and {len(links)} links")
