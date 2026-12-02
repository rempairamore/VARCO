#!/bin/bash
# The verification gate, and the only one: shell syntax, a compile of the app, type
# checks of the XPC client and the service, every Swift check executable (Tests/*Check.swift
# except the manual KeychainCheck) and the Python tests. It installs nothing, needs no
# root, opens no UI and touches no Keychain. Build.command runs it before it packages.
# The sources of the app, the client and the service are listed once, in SourceLists.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
. ./SourceLists.sh
work=$(mktemp -d "${TMPDIR:-/tmp}/varco-check.XXXXXXXX")
trap 'rm -rf "$work"' EXIT

echo "== Shell syntax"
for script in Build.command Uninstall.command SourceLists.sh Resources/*.sh Service/Installer/preinstall \
    Service/Installer/postinstall Tests/check.sh Artwork/make-artwork.sh; do
    bash -n "$script"
done
# The workers, the installer scripts and the uninstaller run under the system bash 3.2.
if [[ -x /bin/bash ]]; then
    for script in Uninstall.command Resources/*.sh Service/Installer/preinstall Service/Installer/postinstall; do
        /bin/bash -n "$script"
    done
fi
for script in Build.command Uninstall.command Resources/tunnel.sh Resources/dns-guard.sh \
    Service/Installer/preinstall Service/Installer/postinstall; do
    [[ -x "$script" ]] || { echo "$script must be executable."; exit 1; }
done
python3 -B -c 'import ast, sys; [ast.parse(open(p).read(), p) for p in sys.argv[1:]]' \
    Service/package-runtime.py Tests/*.py .github/scripts/*.py

if [[ $(uname -s) == Darwin ]]; then
    sdk=$(xcrun --sdk macosx --show-sdk-path)
    flags=(-swift-version 5 -target "$(uname -m)-apple-macos13.0" -sdk "$sdk")

    echo "== Property lists"
    /usr/bin/plutil -lint Info.plist Service/local.varcovpn.tunnelservice.plist

    echo "== Type check: artwork"
    # The tool that draws the app icon and the README preview from the status item glyphs.
    xcrun swiftc "${flags[@]}" -parse-as-library -typecheck Artwork/MakeArtwork.swift \
        Sources/TunnelGlyph.swift Sources/MenuBarArt.swift
    # The tool that traces the WireGuard logo into Sources/WireGuardShape.swift.
    xcrun swiftc "${flags[@]}" -typecheck Artwork/TraceLogo.swift

    echo "== Compile: app"
    # Compiled, not only type-checked: some diagnostics (overlapping access, definite
    # initialisation) run only then. The binary stays in the work directory and is
    # never started.
    xcrun swiftc "${flags[@]}" -parse-as-library "${app_sources[@]}" -o "$work/VARCO"

    echo "== Session status checks"
    xcrun swiftc "${flags[@]}" -parse-as-library Sources/SessionStatus.swift Tests/SessionStatusCheck.swift \
        -o "$work/check-status"
    "$work/check-status"

    echo "== Lifecycle checks"
    xcrun swiftc "${flags[@]}" -parse-as-library Sources/Core.swift Sources/PortProbe.swift Sources/SessionLifecycle.swift \
        Sources/DoorMonitor.swift Sources/ProfileLook.swift Sources/WireGuardShape.swift Tests/LifecycleCheck.swift -o "$work/check-lifecycle"
    "$work/check-lifecycle"

    echo "== Profile and configuration checks"
    xcrun swiftc "${flags[@]}" -parse-as-library Sources/Core.swift Sources/Authentication.swift \
        Sources/ConfigurationCheck.swift Sources/ProfileStore.swift Sources/PlainTextEditor.swift \
        Service/Policy.swift Service/Companions.swift Service/Client/Launch.swift Tests/ProfileCheck.swift \
        -o "$work/check-profiles"
    "$work/check-profiles"

    echo "== Interface checks"
    xcrun swiftc "${flags[@]}" -parse-as-library Sources/Core.swift Sources/SessionStatus.swift Sources/LogBook.swift \
        Sources/ProfileForm.swift Sources/RuntimeManifest.swift Sources/UserNotice.swift Sources/ServiceRegistration.swift \
        Service/Protocol.swift Tests/InterfaceCheck.swift -o "$work/check-interface"
    "$work/check-interface"

    echo "== Type check: XPC client"
    xcrun swiftc "${flags[@]}" -typecheck "${client_sources[@]}"

    echo "== Type check: privileged service"
    # Build.command generates the real requirement from the signed client, and the
    # version from Info.plist.
    printf 'let clientRequirement = "cdhash H\\"%040d\\""\n' 0 > "$work/ClientRequirement.swift"
    printf 'let serviceVersion = "0.0.0 (0)"\n' > "$work/ServiceVersion.swift"
    xcrun swiftc "${flags[@]}" -typecheck "${service_sources[@]}" "$work/ClientRequirement.swift" "$work/ServiceVersion.swift"

    echo "== Service policy checks"
    xcrun swiftc "${flags[@]}" -parse-as-library Service/Policy.swift Tests/ServicePolicyCheck.swift \
        -o "$work/check-policy"
    "$work/check-policy"

    echo "== Service support checks"
    xcrun swiftc "${flags[@]}" -parse-as-library Service/Protocol.swift Service/Policy.swift Service/Credentials.swift \
        Service/ServiceLog.swift Service/StatusForwarder.swift Service/StaleState.swift Service/Session.swift \
        Tests/ServiceSupportCheck.swift -o "$work/check-support"
    "$work/check-support"

    echo "== Client checks"
    xcrun swiftc "${flags[@]}" -parse-as-library Service/Policy.swift Service/Companions.swift \
        Service/Client/Launch.swift Tests/ClientCheck.swift -o "$work/check-client"
    "$work/check-client"
else
    echo "== Swift checks skipped (macOS only)"
fi

echo "== Worker and project tests"
python3 -B -m unittest discover -s Tests -v
echo "All checks passed."
