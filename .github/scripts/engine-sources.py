"""Downloads the source code of every Homebrew formula a VARCO package holds.

The packages contain GPL software (OpenVPN, the WireGuard tools, bash, readline,
lzo), so a release that offers them offers their source too. Run on the Mac that
built the package, right after Build.command, while Homebrew still has the formulae
it installed:

    python3 .github/scripts/engine-sources.py dist/manifest.json OUTPUT

OUTPUT/downloads gets what `brew fetch --build-from-source` downloads for each
formula: its source archive, its patches and resources, and the formula itself
(<hash>--<name>.rb), which says how it was built. OUTPUT/SOURCES-<arch>.txt is the
list.
"""
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

manifest_path, out = Path(sys.argv[1]), Path(sys.argv[2])
manifest = json.loads(manifest_path.read_text())
# Absolute: Homebrew fails on a relative HOMEBREW_CACHE ("different prefix").
cache = (out / "cache").resolve()
# A cache of its own, so that exactly what is fetched here goes out; no update, so
# that the formulae are the ones that were packaged.
env = dict(os.environ, HOMEBREW_CACHE=str(cache), HOMEBREW_NO_AUTO_UPDATE="1")


def brew(*args, output=True):
    # Homebrew's messages go to the log of the job, so that a failure says why.
    try:
        done = subprocess.run(["brew", *args], check=True, text=True, env=env,
                              stdout=subprocess.PIPE if output else None)
    except subprocess.CalledProcessError as error:
        sys.exit(f"brew {' '.join(args)} failed (exit {error.returncode}): Homebrew says why above.")
    return done.stdout


packaged = sorted({(item["formula"], item["version"]) for item in manifest["files"]})
lines = []
for name, version in packaged:
    info = json.loads(brew("info", "--json=v2", "--formula", name))["formulae"][0]
    offered = info["versions"]["stable"]
    # The Cellar version may carry a revision (1.31.0_1): the source is the same.
    if version.split("_")[0] != offered:
        sys.exit(f"{name}: the package holds {version}, but Homebrew now offers {offered}.")
    print(f"Fetching the source of {name} {version}", flush=True)
    # The GNU mirrors that serve bash, readline and their patches are not always there.
    brew("fetch", "--formula", "--build-from-source", "--retry", name, output=False)
    # Without a local homebrew-core (GitHub's runners, most Macs) the fetch downloads the
    # formula too. With one, it reads it there, and `brew cat` prints it.
    if not any(item.name.endswith(f"--{name}.rb") for item in (cache / "downloads").iterdir()):
        (cache / "downloads" / f"local--{name}.rb").write_text(brew("cat", "--formula", name))
    licence = info.get("license")
    licence = licence if isinstance(licence, str) else json.dumps(licence)
    lines.append(f"{name} {version}\t{licence}\t{info['urls']['stable']['url']}")

downloads = out / "downloads"
downloads.mkdir(exist_ok=True)
for item in (cache / "downloads").iterdir():
    shutil.move(str(item), downloads / item.name)
shutil.rmtree(cache)
arch = manifest["engines"][0]["arch"]
(out / f"SOURCES-{arch}.txt").write_text(
    "The Homebrew formulae in the VARCO package for " + arch + ": name and version, licence,\n"
    "source. downloads/ holds their source archives, patches and resources, and the\n"
    "formulae (.rb) that built them.\n\n"
    + "\n".join(lines) + "\n")
print("\n".join(lines))
