#!/bin/bash
set -euo pipefail
macos="$(cd "$(dirname "$0")/.." && pwd)"
output="$(mktemp -d)"
trap 'rm -rf -- "$output"' EXIT

swiftc -module-cache-path "${CLANG_MODULE_CACHE_PATH:-$output/cache}" \
  -swift-version 5 -enable-bare-slash-regex -parse-as-library \
  "$macos/ConnectionStatus.swift" "$macos/Connections.swift" "$macos/Keychain.swift" "$macos/DeepSeekTools.swift" "$macos/AgentRunner.swift" "$macos/Providers.swift" "$macos/CodexConnection.swift" "$macos/RolloutHistory.swift" "$macos/TeamBridge.swift" \
  "$macos/ImageGeneration.swift" "$macos/HistoryStore.swift" "$macos/AgentResponseView.swift" "$macos/tests/RunnerChecks.swift" -o "$output/runner-checks"
"$output/runner-checks"
