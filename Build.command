#!/bin/bash
# Builds dist/VARCO.pkg and opens it in Installer.
# VARCO_NO_OPEN=1 builds the package without opening Installer.
# VARCO_SKIP_CHECKS=1 builds without running the verification gate (Tests/check.sh) first.
# VARCO_SIGN_IDENTITY names a code-signing identity for the app, vpn-launch and the
# service (default: ad hoc). The packaged engines are always signed ad hoc and the
# package itself is not signed: see README.md.
set -euo pipefail
cd "$(dirname "$0")"
if [[ $(uname -s) != Darwin ]]; then echo "Building VARCO requires macOS."; exit 1; fi
# The one place the version is written is Info.plist: the app shows it, the package
# carries it and the service is compiled with it.
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Info.plist)
[[ "$version" =~ ^[0-9]+(\.[0-9]+)*$ ]] || { echo "Info.plist has no usable CFBundleShortVersionString."; exit 1; }
[[ "$build" =~ ^[0-9]+(\.[0-9]+)*$ ]] || { echo "Info.plist has no usable CFBundleVersion."; exit 1; }
# Nothing is packaged that did not pass the gate.
if [[ -z "${VARCO_SKIP_CHECKS:-}" ]]; then
    bash Tests/check.sh
fi
. ./SourceLists.sh
sdk=$(xcrun --sdk macosx --show-sdk-path)
arch=$(uname -m)
signing_identity=${VARCO_SIGN_IDENTITY:--}
stage=$(mktemp -d "${TMPDIR:-/tmp}/varcovpn.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/VARCO.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" dist
xcrun swiftc -swift-version 5 -parse-as-library -O -target "$arch-apple-macos13.0" -sdk "$sdk" \
    "${app_sources[@]}" -o "$app/Contents/MacOS/VARCO"
xcrun swiftc -swift-version 5 -O -target "$arch-apple-macos13.0" -sdk "$sdk" \
    "${client_sources[@]}" -o "$app/Contents/MacOS/vpn-launch"
/usr/bin/codesign --force --options runtime --sign "$signing_identity" "$app/Contents/MacOS/vpn-launch"
# Only the workers that run as the user belong in the app. tunnel.sh and dns-guard.sh
# run as root and are installed in the root-owned runtime below.
cp Resources/session.sh Resources/relay.sh "$app/Contents/Resources/"
cp Resources/VARCO.icns "$app/Contents/Resources/"
/usr/bin/plutil -lint Service/local.varcovpn.tunnelservice.plist
hash=$(/usr/bin/codesign -dvvv "$app/Contents/MacOS/vpn-launch" 2>&1 | /usr/bin/sed -n 's/^CDHash=//p')
[[ "$hash" =~ ^[[:xdigit:]]{40}$ ]] || { echo "Could not identify the signed XPC client."; exit 1; }
requirement=$(printf 'cdhash H"%s"' "$hash")
/usr/bin/codesign --verify --strict -R="$requirement" "$app/Contents/MacOS/vpn-launch"
printf 'let clientRequirement = #"%s"#\n' "$requirement" > "$stage/ClientRequirement.swift"
# The same text as AppVersion.number in the app: the app compares the two on Connect.
printf 'let serviceVersion = "%s (%s)"\n' "$version" "$build" > "$stage/ServiceVersion.swift"
xcrun swiftc -swift-version 5 -O -target "$arch-apple-macos13.0" -sdk "$sdk" \
    "${service_sources[@]}" "$stage/ClientRequirement.swift" "$stage/ServiceVersion.swift" -o "$stage/varco-service"
/usr/bin/codesign --force --options runtime --sign "$signing_identity" "$stage/varco-service"
cp Info.plist "$app/Contents/"
/usr/bin/plutil -lint "$app/Contents/Info.plist"
/usr/bin/codesign --force --options runtime --sign "$signing_identity" "$app"
/usr/bin/codesign --verify --strict "$app"
payload="$stage/payload"
runtime="$payload/Library/PrivilegedHelperTools/local.varcovpn.runtime"
mkdir -p "$payload/Applications" "$runtime" "$payload/Library/LaunchDaemons"
install -m 0755 "$stage/varco-service" "$runtime/varco-service"
# The supervisor and the DNS guard run as root from the runtime. They are staged before
# package-runtime.py so that its final check covers them too.
install -m 0755 Resources/tunnel.sh Resources/dns-guard.sh "$runtime/"
install -m 0644 Service/local.varcovpn.tunnelservice.plist "$payload/Library/LaunchDaemons/"

/usr/bin/ditto "$app" "$payload/Applications/VARCO.app"
brew=$(command -v brew || true)
if [[ -z "$brew" ]]; then
    for candidate in /opt/homebrew/bin/brew /usr/local/bin/brew; do
        if [[ -x "$candidate" ]]; then brew="$candidate"; break; fi
    done
fi
[[ -x "$brew" ]] || { echo "Homebrew is required to package the VPN clients."; exit 1; }
/usr/bin/python3 Service/package-runtime.py "$runtime" "$brew"
# The staged binaries were rewritten and signed again: prove they still start.
if [[ -x "$runtime/bin/openvpn" ]]; then
    OPENSSL_CONF=/dev/null "$runtime/bin/openvpn" --version > "$stage/openvpn-version" || [[ $? == 1 ]]
    /usr/bin/grep -q '^OpenVPN ' "$stage/openvpn-version"
    if [[ -f "$runtime/libexec/dns-updown" ]]; then /bin/bash -n "$runtime/libexec/dns-updown"; fi
fi
if [[ -x "$runtime/bin/wg" ]]; then
    "$runtime/bin/wg" --version
    "$runtime/bin/bash" -n "$runtime/bin/wg-quick"
fi
# Keep the installation fixed even if an older build exists elsewhere.
cat > "$stage/components.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><array><dict>
<key>RootRelativeBundlePath</key><string>Applications/VARCO.app</string>
<key>BundleIsRelocatable</key><false/>
<key>BundleHasStrictIdentifier</key><true/>
<key>BundleIsVersionChecked</key><false/>
<key>BundleOverwriteAction</key><string>upgrade</string>
</dict></array></plist>
PLIST
# What the package holds, next to it: the release workflow reads it for the notes and
# for the source code of the engines (.github/scripts).
install -m 0644 "$runtime/manifest.json" dist/manifest.json
/usr/bin/pkgbuild --root "$payload" --ownership recommended --install-location / \
    --scripts Service/Installer --component-plist "$stage/components.plist" --identifier local.varcovpn.package \
    --version "$version" "$stage/VARCO.pkg"
mv "$stage/VARCO.pkg" dist/VARCO.pkg
echo "Install dist/VARCO.pkg, then open /Applications/VARCO.app."
if [[ -z "${VARCO_NO_OPEN:-}" ]]; then open dist/VARCO.pkg; fi
