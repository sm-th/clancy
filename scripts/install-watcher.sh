#!/bin/bash
set -euo pipefail
umask 077

label=ai.andysmith.aw-watcher-clancy
uid=$(/usr/bin/id -u)
domain="gui/$uid"
base="$HOME/Library/Application Support/aw-watcher-clancy"
plist="$HOME/Library/LaunchAgents/$label.plist"
binary="$base/bin/aw-watcher-clancy"
source="$(dirname "$0")/aw-watcher-clancy"

stop_watcher() {
    if /bin/launchctl print "$domain/$label" >/dev/null 2>&1; then
        /bin/launchctl bootout "$domain/$label"
    fi
}

case "${1:-}" in
    --uninstall)
        [[ $# == 1 ]]
        stop_watcher
        /bin/rm -f "$plist" "$binary"
        printf 'Watcher removed. Synchronization state and existing ActivityWatch events were kept.\n'
        exit 0
        ;;
    -h|--help)
        printf 'Usage: bash install.sh [--port PORT] [--hostname NAME]\n       bash install.sh --uninstall\n'
        exit 0
        ;;
esac

args=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --port|--hostname)
            if [[ $# -lt 2 || -z "$2" || "$2" == --* ]]; then
                printf 'Missing value for %s\n' "$1" >&2
                exit 2
            fi
            args+=("$1" "$2")
            shift 2
            ;;
        *) printf 'Unknown argument: %s\n' "$1" >&2; exit 2 ;;
    esac
done

if [[ "$uid" == 0 || ! -x "$source" ]]; then
    printf 'Run this script without sudo from the extracted watcher release.\n' >&2
    exit 1
fi
/bin/launchctl print "$domain" >/dev/null
/usr/bin/install -d -m 700 "$base" "$base/bin"
/bin/mkdir -p "$(dirname "$plist")"
staging=$(/usr/bin/mktemp -d "$base/.install.XXXXXXXX")
trap '/bin/rm -rf "$staging"' EXIT

/usr/bin/install -m 755 "$source" "$staging/aw-watcher-clancy"
/usr/bin/codesign --verify --strict "$staging/aw-watcher-clancy"
config="$staging/$label.plist"
/usr/bin/plutil -create xml1 "$config"
/usr/bin/plutil -insert Label -string "$label" "$config"
/usr/bin/plutil -insert ProgramArguments -json '[]' "$config"
/usr/bin/plutil -insert ProgramArguments.0 -string "$binary" "$config"
index=1
for arg in ${args[@]+"${args[@]}"}; do
    /usr/bin/plutil -insert "ProgramArguments.$index" -string "$arg" "$config"
    index=$((index + 1))
done
/usr/bin/plutil -insert KeepAlive -bool YES "$config"
/usr/bin/plutil -insert StandardOutPath -string "$base/watcher.log" "$config"
/usr/bin/plutil -insert StandardErrorPath -string "$base/watcher.log" "$config"
/usr/bin/plutil -lint "$config"
stop_watcher
/bin/mv -f "$staging/aw-watcher-clancy" "$binary"
/bin/mv -f "$config" "$plist"
/bin/launchctl enable "$domain/$label"
/bin/launchctl bootstrap "$domain" "$plist"
printf 'Watcher enabled for this user. OCR is copied to local ActivityWatch. Log: %s\n' "$base/watcher.log"
