#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=13.0
app="${1:-dist}/Chernushka Rust.app"
mkdir -p "$app/Contents/"{MacOS,Resources}
cp Info.plist "$app/Contents/"
cp vendor/tinyasr/LICENSE "$app/Contents/Resources/TinyASR-LICENSE"
cp vendor/tinyasr/LICENSE-SILERO "$app/Contents/Resources/"
cp AppIcon.icns "$app/Contents/Resources/"
if [[ "${2:-}" != lite ]]; then python3 ../models.py; fi
flags=()
if [[ "${2:-}" == lite ]]; then flags+=(--no-default-features); fi
for arch in x86_64 aarch64; do
 cargo build ${flags[@]+"${flags[@]}"} --locked --release --target "$arch-apple-darwin"
done
lipo -create target/{aarch64,x86_64}-apple-darwin/release/chernushka -output "$app/Contents/MacOS/Chernushka"
codesign -fs - "$app"
codesign --verify --strict --all-architectures "$app"
lipo -archs "$app/Contents/MacOS/Chernushka"
