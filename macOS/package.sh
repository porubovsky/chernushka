#!/bin/bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
version="${PORUBOT_RELEASE_VERSION:-}"
if [[ -z "$version" ]]; then
  version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$here/Info.plist")"
fi
output="${1:-Chernushka-$version-macOS-universal.dmg}"
mkdir -p "$(dirname "$output")"

build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT

PORUBOT_ARCH=arm64 PORUBOT_PRIVATE_ROUTING_TEXT=0 bash "$here/build.sh" "$build/arm64"
PORUBOT_ARCH=x86_64 PORUBOT_PRIVATE_ROUTING_TEXT=0 bash "$here/build.sh" "$build/x86_64"
mkdir "$build/package"
app="$build/package/Chernushka.app"
ditto "$build/arm64/Chernushka.app" "$app"
binary="$app/Contents/MacOS/Chernushka"
lipo -create "$build/arm64/Chernushka.app/Contents/MacOS/Chernushka" \
    "$build/x86_64/Chernushka.app/Contents/MacOS/Chernushka" -output "$binary"
lipo "$binary" -verify_arch arm64 x86_64
codesign --force --sign - "$app"
codesign --verify --strict "$app"
ln -s /Applications "$build/package/Applications"

hdiutil create -volname Chernushka -srcfolder "$build/package" -format UDZO "$output"
hdiutil verify "$output"
