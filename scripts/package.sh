#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# The release version comes from semantic-release; local and CI builds take the latest tag.
if [[ "$(git rev-parse --is-shallow-repository)" != false ]]; then
    echo "package.sh needs the full git history and tags to version the build" >&2
    exit 1
fi
version=${1:-$(git describe --tags --abbrev=0 --match 'v[0-9]*')}
version=${version#v}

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
plutil -insert CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
# CFBundleVersion must only grow; the commit count of the packaged revision does.
plutil -insert CFBundleVersion -string "$(git rev-list --count HEAD)" "$app/Contents/Info.plist"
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
(cd dist && shasum -a 256 "$image" > SHA256SUMS)
