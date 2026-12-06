#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

configuration=release
swift build -c "$configuration" --arch arm64
binary_dir=$(swift build -c "$configuration" --arch arm64 --show-bin-path)
mkdir -p dist
staging=$(mktemp -d "${TMPDIR:-/tmp}/clancy.XXXXXXXX")
payload="$staging/payload"
mountpoint="$staging/mounted"
mounted=0
cleanup() {
    if [[ "$mounted" == 1 ]]; then
        hdiutil detach "$mountpoint" >/dev/null || return
    fi
    rm -rf "$staging"
}
trap cleanup EXIT

app="$payload/Clancy.app"
mkdir -p "$app/Contents/MacOS" "$mountpoint"
install -m 0755 "$binary_dir/Clancy" "$app/Contents/MacOS/Clancy"
install -m 0644 Resources/Info.plist "$app/Contents/Info.plist"
mkdir -p "$app/Contents/Resources"
install -m 0644 THIRD_PARTY_NOTICES "$app/Contents/Resources/THIRD_PARTY_NOTICES"
plutil -lint "$app/Contents/Info.plist"
lipo "$app/Contents/MacOS/Clancy" -verify_arch arm64
codesign --force --sign - --timestamp=none "$app"
ln -s /Applications "$payload/Applications"

image=Clancy-macOS-arm64.dmg
hdiutil create -volname Clancy -fs HFS+ -format UDZO -srcfolder "$payload" "$staging/$image"
hdiutil attach -readonly -nobrowse -mountpoint "$mountpoint" "$staging/$image"
mounted=1
test "$(readlink "$mountpoint/Applications")" = /Applications
codesign --verify --strict "$mountpoint/Clancy.app"
hdiutil detach "$mountpoint"
mounted=0

mv -f "$staging/$image" "dist/$image"

watcher=aw-watcher-clancy
watcher_archive="$watcher-macOS-arm64.zip"
mkdir -p "$staging/$watcher"
install -m 0755 "$binary_dir/$watcher" "$staging/$watcher/$watcher"
install -m 0755 scripts/install-watcher.sh "$staging/$watcher/install.sh"
lipo "$staging/$watcher/$watcher" -verify_arch arm64
codesign --force --sign - --timestamp=none "$staging/$watcher/$watcher"
codesign --verify --strict "$staging/$watcher/$watcher"
ditto -c -k --keepParent "$staging/$watcher" "$staging/$watcher_archive"
mv -f "$staging/$watcher_archive" "dist/$watcher_archive"
(cd dist && shasum -a 256 "$image" "$watcher_archive" > SHA256SUMS)
