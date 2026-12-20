#!/bin/bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
destination="${1:-"$here/build"}"
mkdir -p "$destination"
destination="$(cd "$destination" && pwd)"
app="$destination/Chernushka.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$here/Info.plist" "$app/Contents/Info.plist"
if [[ -n "${PORUBOT_RELEASE_VERSION:-}" ]]; then
  if [[ ! "$PORUBOT_RELEASE_VERSION" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
    echo "Expected a release version such as 3.5.3" >&2
    exit 1
  fi
  /usr/libexec/PlistBuddy -c "Set CFBundleShortVersionString $PORUBOT_RELEASE_VERSION" "$app/Contents/Info.plist"
fi
cp "$here/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
cp "$here"/../Artwork/Fonts/PTSerif-* "$app/Contents/Resources/"
cp "$here/../Shared/providers.json" "$here/../Shared/deepseek-tools.json" "$app/Contents/Resources/"
architecture="${PORUBOT_ARCH:-$(uname -m)}"
case "$architecture" in
  arm64|x86_64) ;;
  *) echo "Unsupported macOS architecture: $architecture" >&2; exit 1 ;;
esac
target="$architecture-apple-macos13.0"
swift_flags=(-swift-version 5)
if [[ "${PORUBOT_PRIVATE_ROUTING_TEXT:-0}" == "1" ]]; then swift_flags+=(-D PRIVATE_ROUTING_TEXT); fi
swiftc "${swift_flags[@]}" -enable-bare-slash-regex -target "$target" -parse-as-library \
  "$here/DeepSeekTools.swift" "$here/WorkspaceTools.swift" "$here/AgentDesk.swift" "$here/AgentRunner.swift" "$here/ChatStream.swift" "$here/AgentResponseView.swift" \
  "$here/Providers.swift" "$here/CodexConnection.swift" "$here/RolloutHistory.swift" "$here/TeamBridge.swift" "$here/TeamRoles.swift" "$here/CodexHistoryView.swift" \
  "$here/HistoryStore.swift" "$here/RunHistoryView.swift" \
  "$here/ConnectionStatus.swift" "$here/Connections.swift" "$here/Keychain.swift" "$here/ImageGeneration.swift" "$here/ReleaseUpdater.swift" \
  -o "$app/Contents/MacOS/Chernushka"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
