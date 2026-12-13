#!/bin/bash
# Exercise both transports against a disposable loopback endpoint. No user credentials.
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
python3 tests/api-loopback.py "$temp/url" &
server=$!
trap 'kill "$server" 2>/dev/null || true; rm -rf "$temp"' EXIT
for i in {1..100}; do
  [[ -s "$temp/url" ]] && break
  sleep .1
done
export CHERNUSHKA_LOOPBACK="$(cat "$temp/url")"
[[ "$CHERNUSHKA_LOOPBACK" == http://127.0.0.1:*/v1 ]]
bash macOS/tests/run.sh
