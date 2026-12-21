#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

app=build/TrackerDesk.app
if [[ ! -x "$app/Contents/MacOS/TrackerDesk" ]]; then
    echo "Run ./build.sh first." >&2
    exit 1
fi
codesign --verify --strict "$app"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
arch=$(lipo -archs "$app/Contents/MacOS/TrackerDesk" | tr ' ' '-')
archive="TrackerDesk-$version-macOS-$arch.zip"
mkdir -p dist
ditto -c -k --norsrc --noextattr --noqtn --keepParent "$app" "dist/$archive"
cd dist
shasum -a 256 "$archive" > "$archive.sha256"
shasum -a 256 -c "$archive.sha256"
