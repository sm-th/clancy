#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

configuration=release
swift build -c "$configuration" --arch arm64
binary_dir=$(swift build -c "$configuration" --arch arm64 --show-bin-path)
mkdir -p dist
staging=$(mktemp -d "${TMPDIR:-/tmp}/clancy.XXXXXXXX")
trap 'rm -rf "$staging"' EXIT
app="$staging/Clancy.app"
mkdir -p "$app/Contents/MacOS"
install -m 0755 "$binary_dir/Clancy" "$app/Contents/MacOS/Clancy"
install -m 0644 Resources/Info.plist "$app/Contents/Info.plist"
if test -f THIRD_PARTY_NOTICES; then
    mkdir -p "$app/Contents/Resources"
    install -m 0644 THIRD_PARTY_NOTICES "$app/Contents/Resources/THIRD_PARTY_NOTICES"
fi
plutil -lint "$app/Contents/Info.plist"
lipo -verify_arch arm64 "$app/Contents/MacOS/Clancy"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict "$app"
archive="$staging/Clancy-macOS-arm64.zip"
ditto -c -k --keepParent "$app" "$archive"
mv -f "$archive" dist/Clancy-macOS-arm64.zip
(cd dist && shasum -a 256 Clancy-macOS-arm64.zip > SHA256SUMS)
