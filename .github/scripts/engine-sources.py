"""Downloads the source code of every Homebrew formula a VARCO package holds.

The packages contain GPL software (OpenVPN, the WireGuard tools, bash, readline,
lzo), so a release that offers them offers their source too, of the very versions
it holds. Run on the Mac that built the package, right after Build.command:

    python3 .github/scripts/engine-sources.py dist/manifest.json OUTPUT

Homebrew offers the source of a formula's current version only, while a Mac may hold
an older one: on Intel, Homebrew pours the last bottles it built there. But every
installed keg keeps the formula it came from (Cellar/<name>/<version>/.brew). Those
formulae go into a temporary tap, and `brew fetch --build-from-source` fetches from
there. OUTPUT/downloads gets the source archives, patches and resources,
OUTPUT/formulae the formulae, which say how each one was built, and
OUTPUT/SOURCES-<arch>.txt the list.
"""
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

manifest_path, out = Path(sys.argv[1]), Path(sys.argv[2])
manifest = json.loads(manifest_path.read_text())
# Absolute: Homebrew fails on a relative HOMEBREW_CACHE ("different prefix"). A cache
# of its own, so that exactly what is fetched here goes out.
cache = (out / "cache").resolve()
env = dict(os.environ, HOMEBREW_CACHE=str(cache), HOMEBREW_NO_AUTO_UPDATE="1")


def brew(*args, output=True, required=True):
    # Homebrew's messages go to the log of the job, so that a failure says why.
    done = subprocess.run(["brew", *args], text=True, env=env, stdout=subprocess.PIPE if output else None)
    if done.returncode and required:
        sys.exit(f"brew {' '.join(args)} failed (exit {done.returncode}): Homebrew says why above.")
    return done.stdout


packaged = sorted({(item["formula"], item["version"]) for item in manifest["files"]})
cellar = Path(brew("--cellar").strip())
tap = "varco/engine-sources"
tap_dir = Path(brew("--repository").strip()) / "Library/Taps/varco/homebrew-engine-sources"
if tap_dir.exists():
    brew("untap", "--force", tap, output=False)
brew("tap-new", "--no-git", tap, output=False)
# Homebrew loads formulae from a tap of its own only once it is trusted.
brew("trust", "--tap", tap, output=False)
(out / "formulae").mkdir(parents=True, exist_ok=True)
lines = []
try:
    for name, version in packaged:
        kept = cellar / name / version / ".brew" / f"{name}.rb"
        if not kept.is_file():
            sys.exit(f"{name} {version}: Homebrew kept no formula at {kept}.")
        shutil.copy(kept, out / "formulae" / f"{name}-{version}.rb")
        # no_autobump! (how Homebrew's maintainers update a formula) is allowed in
        # Homebrew's own taps only, and says nothing about the source.
        recipe = re.sub(r"(?m)^[ \t]*no_autobump!.*\n", "", kept.read_text())
        (tap_dir / "Formula" / kept.name).write_text(recipe)
        info = json.loads(brew("info", "--json=v2", "--formula", f"{tap}/{name}"))["formulae"][0]
        # The Cellar version may carry a revision (1.31.0_1): the source is the same.
        if info["versions"]["stable"] != version.split("_")[0]:
            sys.exit(f"{name}: the package holds {version}, but its kept formula is for {info['versions']['stable']}.")
        print(f"Fetching the source of {name} {version}", flush=True)
        # The GNU mirrors that serve bash, readline and their patches are not always there.
        brew("fetch", "--formula", "--build-from-source", "--retry", f"{tap}/{name}", output=False)
        licence = info.get("license")
        licence = licence if isinstance(licence, str) else json.dumps(licence)
        lines.append(f"{name} {version}\t{licence}\t{info['urls']['stable']['url']}")
finally:
    brew("untrust", "--tap", tap, output=False, required=False)
    brew("untap", "--force", tap, output=False, required=False)

downloads = out / "downloads"
downloads.mkdir(exist_ok=True)
for item in (cache / "downloads").iterdir():
    shutil.move(str(item), downloads / item.name)
shutil.rmtree(cache)
arch = manifest["engines"][0]["arch"]
(out / f"SOURCES-{arch}.txt").write_text(
    "The Homebrew formulae in the VARCO package for " + arch + ": name and version, licence,\n"
    "source. downloads/ holds their source archives, patches and resources, formulae/ the\n"
    "formulae that built them.\n\n"
    + "\n".join(lines) + "\n")
print("\n".join(lines))
