"""Writes the notes of a VARCO release, in Markdown, to standard output.

    python3 .github/scripts/release-notes.py OUT

OUT holds what the build jobs made: VARCO-<version>-<arch>.pkg and
manifest-<arch>.json for each processor, and VARCO-<version>-engine-sources.tar.gz.
The commit is GITHUB_SHA, as in the workflow.
"""
import hashlib
import json
import os
import sys
from datetime import datetime, timezone
from pathlib import Path

out = Path(sys.argv[1])
names = {"arm64": "Apple silicon", "x86_64": "Intel"}
titles = {"openvpn": "OpenVPN", "wireguard-tools": "WireGuard tools", "wireguard-go": "wireguard-go"}


def version_key(text):
    return tuple(int(part) for part in text.split("."))


rows = []
for manifest_path in sorted(out.glob("manifest-*.json")):
    arch = manifest_path.stem.removeprefix("manifest-")
    manifest = json.loads(manifest_path.read_text())
    package = next(out.glob(f"VARCO-*-{arch}.pkg")).name
    # The package runs where its newest file runs: the macOS the engines were built for.
    needs = max((item["minos"] for item in manifest["files"] if item.get("minos")), key=version_key)
    engines = sorted({f"{titles[item['formula']]} {item['version']}"
                      for item in manifest["engines"] if item["formula"] in titles})
    rows.append(f"| {names.get(arch, arch)} | `{package}` | macOS {needs} or later | {', '.join(engines)} |")

sources = next(out.glob("VARCO-*-engine-sources.tar.gz")).name
sums = "\n".join(f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}"
                 for path in sorted(out.glob("*.pkg")) + [out / sources])
commit = os.environ.get("GITHUB_SHA", "")[:7]
built = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M UTC")

print(f"""Built from {commit} on {built}.

| Mac | Package | Needs | Engines inside |
| --- | --- | --- | --- |
{chr(10).join(rows)}

### Install

1. Download the package for your Mac and open it.
2. The package is not signed with an Apple Developer ID, so macOS stops it the first time. Open **System Settings → Privacy & Security**, click **Open Anyway** next to the message about VARCO, and open the package again.
3. Follow the installer, which asks for an administrator password once, then open **VARCO** from Applications.

To open doors with port knocking, also install knock with [Homebrew](https://brew.sh): `brew install knock`. To update, install a newer package over this one: profiles, logins and settings are kept.

### Source code

VARCO is free software under the GPL-3.0; its source is the tag of this release. The packages also contain OpenVPN, the WireGuard tools and the libraries they use, built by Homebrew, each under its own licence: `{sources}` holds the source code of every one of them, with the Homebrew formula that built it.

### SHA-256

```
{sums}
```""")
