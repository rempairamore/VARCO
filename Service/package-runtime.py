"""Stage installed Homebrew engines and their linked libraries for a root-owned package.

Everything staged here is later run or read by root, so nothing in it may lead back
into the Homebrew tree, which the user can write to:

- Linked libraries are copied and their load commands are rewritten to the copies.
- Paths compiled into the binaries (OpenVPN's default dns-updown script and plugin
  directory, OpenSSL's configuration and module directories, gettext's locale
  directory, bash's loadable-builtin path, ncurses' terminfo directory) are overwritten
  in place with a same-length path that only root could create and that does not exist.
- The scripts root runs (wg-quick, OpenVPN's dns-updown) are copied as text and must
  not mention the Homebrew prefix at all.

The build fails if any staged file still mentions the prefix. manifest.json records
what was staged; it is data for people and for the app, never executed.
"""
from pathlib import Path
import hashlib
import json
import re
import shutil
import subprocess
import sys

root = Path(sys.argv[1])
brew = sys.argv[2]
for folder in ("bin", "lib"):
    (root / folder).mkdir(parents=True, exist_ok=True)

def output(*args):
    return subprocess.check_output(args, text=True).strip()

def run(*args):
    subprocess.run(args, check=True)

def formula(name, file):
    return Path(output(brew, "--prefix", name)) / file

prefix = output(brew, "--prefix")
cellar = Path(output(brew, "--cellar")).resolve()

def neutral_path(original):
    """A path as long as `original` under /var/empty, which is root-owned and empty."""
    base = "/var/empty"
    if len(original) < len(base):
        raise RuntimeError("The Homebrew prefix " + original + " is too short to neutralise. Inspect the runtime by hand.")
    return (base + "/" + "_" * len(original))[:len(original)] if len(original) > len(base) else base

neutral = neutral_path(prefix)
# The prefix as a path component: /usr/local must not match /usr/localized.
reference = re.compile(re.escape(prefix.encode()) + rb"(?![A-Za-z0-9_.-])")
printable_tail = re.compile(re.escape(prefix.encode()) + rb"(?![A-Za-z0-9_.-])[\x21-\x7e]*")

def neutralise(dest):
    """Overwrite compiled-in Homebrew paths. Returns the paths that were found."""
    data = dest.read_bytes()
    found = sorted({match.group().decode("ascii") for match in printable_tail.finditer(data)})
    if found:
        dest.write_bytes(reference.sub(neutral.encode(), data))
    return found

def origin(source):
    """Formula and version of a file inside the Cellar: Cellar/<formula>/<version>/..."""
    try:
        parts = source.resolve().relative_to(cellar).parts
    except ValueError:
        return None, None
    return (parts[0], parts[1]) if len(parts) > 2 else (None, None)

def minimum_os(path):
    listing = output("/usr/bin/otool", "-l", path)
    match = re.search(r"cmd LC_BUILD_VERSION\s+cmdsize \d+\s+platform \S+\s+minos (\S+)", listing) \
        or re.search(r"cmd LC_VERSION_MIN_MACOSX\s+cmdsize \d+\s+version (\S+)", listing)
    return match.group(1) if match else None

files = []
def record(relative, source, binary, neutralised=()):
    dest = root / relative
    name, version = origin(source)
    entry = {"path": str(relative), "formula": name, "version": version,
             "sha256": hashlib.sha256(dest.read_bytes()).hexdigest()}
    if binary:
        entry["arch"] = output("/usr/bin/lipo", "-archs", dest)
        entry["minos"] = minimum_os(dest)
        entry["neutralised"] = list(neutralised)
    files.append(entry)
    return entry

seen = {}
def stage(source, relative, main_directory=None):
    source = source.resolve(strict=True)
    if main_directory is None:
        main_directory = source.parent
    dest = root / relative
    if source in seen:
        return seen[source]
    if dest.exists():
        raise RuntimeError("Library name collision: " + str(dest))
    seen[source] = relative
    shutil.copyfile(source, dest)
    dest.chmod(0o755)
    listing = output("/usr/bin/otool", "-L", source).splitlines()[1:]
    rpaths = re.findall(r"cmd LC_RPATH\s+cmdsize \d+\s+path (.*?) \(offset", output("/usr/bin/otool", "-l", source))
    dylib = relative.parts[0] == "lib"
    edits = ["-id", "@rpath/" + relative.name] if dylib else []
    for line in listing[1 if dylib else 0:]:
        dep = line.strip().split(" (compatibility version")[0]
        if dep.startswith(("/usr/lib/", "/System/Library/")):
            continue
        resolved = dep.replace("@loader_path", str(source.parent)).replace("@executable_path", str(main_directory))
        if dep.startswith("@rpath/"):
            candidates = [Path(r.replace("@loader_path", str(source.parent)).replace("@executable_path", str(main_directory))) / dep[7:] for r in rpaths]
            resolved = next((p for p in candidates if p.is_absolute() and p.exists()), source.parent / dep[7:])
        path = Path(resolved)
        if not path.is_absolute():
            raise RuntimeError("Unresolved library " + dep)
        target = stage(path, Path("lib") / path.name, main_directory)
        # Short loader-relative names also fit older Mach-O load command headers.
        edits += ["-change", dep, "@loader_path/../lib/" + target.name]
    for rpath in set(rpaths):
        edits += ["-delete_rpath", rpath]
    if edits:
        run("/usr/bin/install_name_tool", *edits, dest)
    neutralised = neutralise(dest)
    run("/usr/bin/codesign", "--force", "--sign", "-", dest)
    record(relative, source, True, neutralised)
    return relative

def stage_script(source, relative, text, mode):
    """Scripts are never patched silently: a Homebrew path in one needs a human."""
    if reference.search(text.encode()):
        raise RuntimeError(source.name + " contains an embedded Homebrew path. Inspect it before installing.")
    dest = root / relative
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text(text)
    dest.chmod(mode)
    record(relative, source, False)

def stage_dns_helper():
    """OpenVPN 2.7 applies DNS through a script it ships in libexec. Its compiled-in path
    points into the Cellar, so root gets a copy instead, called through dns-guard.sh.
    Without the copy tunnel.sh disables the hook and pushed DNS is not applied."""
    source = formula("openvpn", "libexec/openvpn/dns-updown").resolve()
    if not source.is_file():
        print("NOTE: this OpenVPN has no dns-updown helper. DNS settings from the VPN will not be applied.")
        return None
    text = source.read_text()
    if not text.startswith("#!/bin/bash\n"):
        print("WARNING: OpenVPN's dns-updown is no longer a bash script; it was not packaged. "
              "DNS settings from the VPN will not be applied until VARCO is updated.")
        return None
    # Upstream keeps its lock in a world-writable directory that it creates itself.
    # dns-guard.sh prepares this root-only one instead. Unknown text is left alone.
    if "\nlockdir=/var/lock\n" not in text:
        sys.exit("ERROR: OpenVPN's dns-updown no longer sets lockdir=/var/lock. Its lock would be in a "
                 "directory other users can write; check the new script before packaging it.")
    text = text.replace("\nlockdir=/var/lock\n", "\nlockdir=/private/var/run/varco-dns-lock\n", 1)
    relative = Path("libexec/dns-updown")
    # Mode 0644: it is only ever run as "/bin/bash <file>" by dns-guard.sh.
    stage_script(source, relative, text, 0o644)
    return str(relative)

engines = []
def engine(kind, relative):
    entry = next(item for item in files if item["path"] == relative)
    engines.append({"engine": kind, "formula": entry["formula"], "version": entry["version"],
                    "arch": entry["arch"], "minos": entry["minos"], "path": relative})

dns_helper = None
packages = set(output(brew, "list", "--formula").splitlines())
if "openvpn" in packages:
    stage(formula("openvpn", "sbin/openvpn"), Path("bin/openvpn"))
    engine("openvpn", "bin/openvpn")
    dns_helper = stage_dns_helper()
if {"wireguard-tools", "wireguard-go"} <= packages:
    for pkg, name in [("wireguard-tools", "wg"), ("wireguard-go", "wireguard-go"), ("bash", "bash")]:
        stage(formula(pkg, "bin/" + name), Path("bin") / name)
        engine("wireguard", "bin/" + name)
    source = formula("wireguard-tools", "bin/wg-quick").resolve()
    text = source.read_text().splitlines()
    # The bootstrap above PATH must never point into the writable Homebrew tree.
    text[0] = "#!/usr/bin/env bash"
    script = "\n".join(text) + "\n"
    # All configurations are passed by absolute path. Disable fallback searches.
    script = re.sub(r"(?m)^CONFIG_SEARCH_PATHS=\([^\n]*\)$", "CONFIG_SEARCH_PATHS=( )", script)
    stage_script(source, Path("bin/wg-quick"), script, 0o755)
if not (root / "bin/openvpn").exists() and not (root / "bin/wg-quick").exists():
    raise RuntimeError("Install openvpn or wireguard-tools and wireguard-go with Homebrew first.")

# Nothing root runs or reads from the runtime may still name the Homebrew tree. This
# also covers the files Build.command put here (the service and its scripts).
leftovers = [str(path.relative_to(root)) for path in sorted(root.rglob("*"))
             if path.is_file() and not path.is_symlink() and reference.search(path.read_bytes())]
if leftovers:
    raise RuntimeError("These staged files still reference " + prefix + ": " + ", ".join(leftovers))

manifest = {"schema": 1, "homebrew_prefix": prefix, "neutral_prefix": neutral,
            "engines": engines, "openvpn_dns_helper": dns_helper,
            "files": sorted(files, key=lambda item: item["path"])}
(root / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
(root / "manifest.json").chmod(0o644)
for item in engines:
    print("Packaged", item["formula"], item["version"], item["arch"], "as", item["path"])
