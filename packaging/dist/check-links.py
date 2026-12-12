"""Check advertised filenames against live, hashed release assets and verify all internal anchors."""
from html.parser import HTMLParser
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
page.feed((root / "docs/index.html").read_text(encoding="utf-8"))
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
        if file not in assets or (file not in pinned and not file.startswith("SHA256SUMS-")):
            raise ValueError(f"Download not verified {link}")
print(f"PASS {len(pinned)} release checksums and {len(links)} link references")
