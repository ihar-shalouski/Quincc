#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
swift build -c release --product Quinnc "$@"
binary_dir="$(swift build -c release --show-bin-path "$@")"
bundle="$PWD/dist/Quinnc.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
ditto "$binary_dir/Quinnc_XFilesCore.bundle" "$bundle/Contents/Resources/Quinnc_XFilesCore.bundle"
install -m 755 "$binary_dir/Quinnc" "$bundle/Contents/MacOS/Quinnc"
install -m 644 scripts/Info.plist "$bundle/Contents/Info.plist"
install -m 644 scripts/Quinnc.icns "$bundle/Contents/Resources/Quinnc.icns"
codesign --force --sign - "$bundle"
printf '%s\n' "$bundle"
