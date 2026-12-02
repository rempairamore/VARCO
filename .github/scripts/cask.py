"""Writes the Homebrew cask of a VARCO release to standard output.

    python3 .github/scripts/cask.py OUT

OUT holds what the build jobs made: VARCO-<version>-<arch>.pkg and manifest-<arch>.json
for arm64 and x86_64. The template is .github/homebrew/varco.rb: its version, the
SHA-256 of each package, and the oldest macOS both packages run on (the highest
`minos` of their files, as in the release notes).
"""
import hashlib
import json
import re
import sys
from pathlib import Path

out = Path(sys.argv[1])
template = Path(__file__).resolve().parents[1] / "homebrew" / "varco.rb"
# Homebrew's names for the macOS versions a runner image can build for.
names = {11: "big_sur", 12: "monterey", 13: "ventura", 14: "sonoma", 15: "sequoia", 26: "tahoe"}

values = {}
oldest = 0
for arch in ("arm64", "x86_64"):
    package = next(out.glob(f"VARCO-*-{arch}.pkg"))
    values["VERSION"] = re.fullmatch(rf"VARCO-(.+)-{arch}\.pkg", package.name).group(1)
    values[f"SHA256_{arch.upper()}"] = hashlib.sha256(package.read_bytes()).hexdigest()
    manifest = json.loads((out / f"manifest-{arch}.json").read_text())
    oldest = max([oldest] + [int(item["minos"].split(".")[0]) for item in manifest["files"] if item.get("minos")])
if oldest not in names:
    sys.exit(f"The packages need macOS {oldest}, which has no Homebrew name in cask.py yet.")
values["MACOS"] = names[oldest]

cask = template.read_text()
for key, value in values.items():
    cask = cask.replace(f"@{key}@", value)
if re.search(r"@[A-Z0-9_]+@", cask):
    sys.exit("The template has a placeholder cask.py does not fill.")
sys.stdout.write(cask)
