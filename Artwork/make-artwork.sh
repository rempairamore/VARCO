#!/bin/bash
# Draws the Tunnel artwork from code and writes Resources/VARCO.icns,
# docs/varco-icon.png and Preview.png. Run it after changing Artwork/MakeArtwork.swift,
# Sources/TunnelGlyph.swift or Sources/MenuBarArt.swift, and commit what it writes.
# The status item needs nothing from here: it draws its glyphs at run time.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $(uname -s) != Darwin ]]; then echo "Drawing the artwork requires macOS."; exit 1; fi
work=$(mktemp -d "${TMPDIR:-/tmp}/varco-art.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
sdk=$(xcrun --sdk macosx --show-sdk-path)
xcrun swiftc -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macos13.0" -sdk "$sdk" \
    Artwork/MakeArtwork.swift Sources/TunnelGlyph.swift Sources/MenuBarArt.swift -o "$work/make-artwork"
"$work/make-artwork" "$PWD" "$work/VARCO.iconset"
/usr/bin/iconutil --convert icns --output Resources/VARCO.icns "$work/VARCO.iconset"
echo "Wrote Resources/VARCO.icns, docs/varco-icon.png and Preview.png."
