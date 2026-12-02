"""Downloads the source code of every Homebrew formula a VARCO package holds.

The packages contain GPL software (OpenVPN, the WireGuard tools, bash, readline,
lzo), so a release that offers them offers their source too, of the very versions
it holds. Run on the Mac that built the package, right after Build.command:

    python3 .github/scripts/engine-sources.py dist/manifest.json OUTPUT

A formula at Homebrew's current version, revision included, is fetched as Homebrew
has it now. An older one (on Intel, Homebrew pours the last bottles it built there)
is fetched with the formula its keg kept (Cellar/<name>/<version>/.brew), from a
temporary tap: Homebrew itself offers the source of the current version only. The
current formula comes first because it is kept up to date: wireguard-go's moved from
a snapshot archive, whose checksum changed on the server, to a git tag.

OUTPUT/downloads gets the source archives, patches and resources (a git checkout as
<name>-<version>--git.tar.gz), OUTPUT/formulae the kept formulae, which say how each one was built, and
OUTPUT/SOURCES-<arch>.txt the list.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
from pathlib import Path

manifest_path, out = Path(sys.argv[1]), Path(sys.argv[2])
manifest = json.loads(manifest_path.read_text())
# Absolute: Homebrew fails on a relative HOMEBREW_CACHE ("different prefix"). A cache
# of its own, so that exactly what is fetched here goes out.
cache = (out / "cache").resolve()
env = dict(os.environ, HOMEBREW_CACHE=str(cache), HOMEBREW_NO_AUTO_UPDATE="1")
tap = "varco/engine-sources"


def brew(*args, output=True, required=True):
    # Homebrew's messages go to the log of the job, so that a failure says why.
    done = subprocess.run(["brew", *args], text=True, env=env, stdout=subprocess.PIPE if output else None)
    if done.returncode and required:
        sys.exit(f"brew {' '.join(args)} failed (exit {done.returncode}): Homebrew says why above.")
    return done.stdout


def info(formula):
    return json.loads(brew("info", "--json=v2", "--formula", formula))["formulae"][0]


def full_version(details):
    """The version as the Cellar writes it: 1.31.0, or 1.31.0_1 after a revision."""
    revision = details.get("revision") or 0
    return details["versions"]["stable"] + (f"_{revision}" if revision else "")


def open_tap():
    """The temporary tap for kept formulae, trusted, since Homebrew loads no other."""
    tap_dir = Path(brew("--repository").strip()) / "Library/Taps/varco/homebrew-engine-sources"
    if tap_dir.exists():
        close_tap()
    brew("tap-new", "--no-git", tap, output=False)
    brew("trust", "--tap", tap, output=False)
    return tap_dir


def close_tap():
    brew("untrust", "--tap", tap, output=False, required=False)
    brew("untap", "--force", tap, output=False, required=False)


packaged = sorted({(item["formula"], item["version"]) for item in manifest["files"]})
cellar = Path(brew("--cellar").strip())
(out / "formulae").mkdir(parents=True, exist_ok=True)
downloads = out / "downloads"
downloads.mkdir(exist_ok=True)
tap_dir = None
lines = []
try:
    for name, version in packaged:
        kept = cellar / name / version / ".brew" / f"{name}.rb"
        if not kept.is_file():
            sys.exit(f"{name} {version}: Homebrew kept no formula at {kept}.")
        shutil.copy(kept, out / "formulae" / f"{name}-{version}.rb")
        details, source = info(name), name
        if full_version(details) != version:
            tap_dir = tap_dir or open_tap()
            # no_autobump! (how Homebrew's maintainers update a formula) is allowed in
            # Homebrew's own taps only, and says nothing about the source.
            recipe = re.sub(r"(?m)^[ \t]*no_autobump!.*\n", "", kept.read_text())
            (tap_dir / "Formula" / kept.name).write_text(recipe)
            details, source = info(f"{tap}/{name}"), f"{tap}/{name}"
            if details["versions"]["stable"] != version.split("_")[0]:
                sys.exit(f"{name}: the package holds {version}, but its kept formula is for {details['versions']['stable']}.")
        print(f"Fetching the source of {name} {version} ({'as Homebrew has it now' if source == name else 'kept formula'})", flush=True)
        # The GNU mirrors that serve bash, readline and their patches are not always there.
        brew("fetch", "--formula", "--build-from-source", "--retry", source, output=False)
        # A source fetched with git is a checkout next to the downloads. It goes out as an
        # archive named with its version, of its files without their history, and with
        # its symbolic links as links: some point to files only a build creates
        # (wireguard-tools' src/wg-quick/wg).
        checkout = cache / f"{name}--git"
        if checkout.is_dir():
            with tarfile.open(downloads / f"{name}-{version}--git.tar.gz", "w:gz") as archive:
                archive.add(checkout, arcname=f"{name}-{version}",
                            filter=lambda member: None if ".git" in Path(member.name).parts else member)
            shutil.rmtree(checkout)
        licence = details.get("license")
        licence = licence if isinstance(licence, str) else json.dumps(licence)
        stable = details["urls"]["stable"]
        lines.append(f"{name} {version}\t{licence}\t{stable['url']}" + (f" (tag {stable['tag']})" if stable.get("tag") else ""))
finally:
    if tap_dir:
        close_tap()

for item in (cache / "downloads").iterdir():
    shutil.move(str(item), downloads / item.name)
shutil.rmtree(cache)
arch = manifest["engines"][0]["arch"]
(out / f"SOURCES-{arch}.txt").write_text(
    "The Homebrew formulae in the VARCO package for " + arch + ": name and version, licence,\n"
    "source. downloads/ holds their source archives, patches and resources (a git checkout\n"
    "as <name>-<version>--git.tar.gz), formulae/ the formulae that built them.\n\n"
    + "\n".join(lines) + "\n")
print("\n".join(lines))
