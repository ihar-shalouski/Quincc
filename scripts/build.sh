#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
swift build -c release --product Quinnc "$@"
binary_dir="$(swift build -c release --show-bin-path "$@")"
output="$PWD/dist"
bundle="$output/Quinnc.app"
mkdir -p "$output"
staging="$(mktemp -d "$output/.quinnc-build.XXXXXXXX")"
trap 'rm -rf -- "$staging"' EXIT
candidate="$staging/Quinnc.app"
previous="$staging/previous.app"

mkdir -p "$candidate/Contents/MacOS" "$candidate/Contents/Resources"
ditto "$binary_dir/Quinnc_QuinncCore.bundle" "$candidate/Contents/Resources/Quinnc_QuinncCore.bundle"
install -m 755 "$binary_dir/Quinnc" "$candidate/Contents/MacOS/Quinnc"
install -m 644 scripts/Info.plist "$candidate/Contents/Info.plist"
install -m 644 scripts/Quinnc.icns "$candidate/Contents/Resources/Quinnc.icns"
codesign --force --sign - "$candidate"

if [[ -e "$bundle" || -L "$bundle" ]]; then
    mv -- "$bundle" "$previous"
fi
if ! mv -- "$candidate" "$bundle"; then
    if [[ -e "$previous" || -L "$previous" ]]; then
        if ! mv -- "$previous" "$bundle"; then
            trap - EXIT
            printf 'Previous app remains at %s\n' "$previous" >&2
        fi
    fi
    exit 1
fi
printf '%s\n' "$bundle"
