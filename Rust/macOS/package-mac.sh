#!/bin/bash
# Package the verified universal binary without changing the app bundle.
set -euo pipefail
cd "$(dirname "$0")"
dir="${1:-dist}"
app="$dir/Chernushka Rust.app"
codesign --verify --deep --strict --all-architectures "$app"
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")
base="$dir/Chernushka-Rust-$version-macOS"
stage=$(mktemp -d "$dir/dmg.XXXXXXXX")
cleanup_stage() {
    if [[ -d "$stage" && "$stage" == "$dir"/dmg.???????? ]]; then
        /bin/rm -rf -- "$stage"
    fi
}
trap cleanup_stage EXIT
ditto "$app" "$stage/Chernushka Rust.app"
ln -s /Applications "$stage/Applications"
hdiutil create -volname "Chernushka Rust $version" -srcfolder "$stage" -fs HFS+ -format UDZO "$base.dmg"
hdiutil verify "$base.dmg"
