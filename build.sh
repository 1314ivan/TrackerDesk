#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

case "${1:-}" in
    ""|--test) ;;
    *) echo "Usage: ./build.sh [--test]" >&2; exit 2 ;;
esac

mkdir -p build
staging=$(mktemp -d build/.staging.XXXXXXXX)
trap 'rm -rf -- "$staging"' EXIT
min_os=$(plutil -extract LSMinimumSystemVersion raw Info.plist)
options=(-target "$(uname -m)-apple-macos$min_os")
if [[ -n "${SWIFT_MODULE_CACHE_PATH:-}" ]]; then
    options+=(-module-cache-path "$SWIFT_MODULE_CACHE_PATH")
fi

swiftc "${options[@]}" Sources/{Tracker,Storage,Model,Groups,Panel,EventLog,Actions,CodexSession}.swift Tests/*.swift -o "$staging/tests"
"$staging/tests"
if [[ "${1:-}" == --test ]]; then exit 0; fi

app="$staging/TrackerDesk.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$staging/Desk.iconset"
cp Info.plist "$app/Contents/"
swiftc "${options[@]}" -O -file-prefix-map "$PWD"=. Sources/*.swift -o "$app/Contents/MacOS/TrackerDesk"
swiftc "${options[@]}" Icon.swift -o "$staging/icon"
"$staging/icon" "$staging/Desk.iconset"
iconutil -c icns "$staging/Desk.iconset" -o "$app/Contents/Resources/Desk.icns"
codesign --force --sign "${TRACKERDESK_SIGN_IDENTITY:--}" "$app"
codesign --verify --strict "$app"

# Replace only the previous local build after the new bundle has passed verification.
if [[ -e build/TrackerDesk.app ]]; then
    mv build/TrackerDesk.app "$staging/previous.app"
fi
mv "$app" build/TrackerDesk.app
echo "Built build/TrackerDesk.app"
