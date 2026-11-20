#!/usr/bin/env bash
# Runs the DEBUG-only in-app self test (Pi harness, MCP, OAuth, memory, skills, Reverb, Whisper)
# against the local mock servers, then prints the report.
set -euo pipefail
cd "$(dirname "$0")/.."
SIM_NAME=${1:-"iPhone 17"}
BUNDLE_ID=$(xcodebuild -project Jarvis.xcodeproj -scheme Jarvis -showBuildSettings 2>/dev/null | awk -F' = ' '/ PRODUCT_BUNDLE_IDENTIFIER /{print $2; exit}')
UDID=$(xcrun simctl list devices available | grep -m1 "$SIM_NAME (" | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
[[ -n "$UDID" ]] || { echo "No simulator named '$SIM_NAME'"; exit 1; }

node Tools/mock-server/mock.mjs > /tmp/jarvis-mock.log 2>&1 &
MOCK_PID=$!
trap 'kill $MOCK_PID 2>/dev/null || true' EXIT

xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b >/dev/null
xcodebuild -project Jarvis.xcodeproj -scheme Jarvis -destination "id=$UDID" -derivedDataPath build/selftest build -quiet
xcrun simctl install "$UDID" build/selftest/Build/Products/Debug-iphonesimulator/Jarvis.app
CONTAINER=$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data)
rm -f "$CONTAINER/Documents/selftest.json"
xcrun simctl launch "$UDID" "$BUNDLE_ID" -JarvisSelfTest \
  -JarvisSelfTestMock http://127.0.0.1:18455 -JarvisSelfTestMCP http://127.0.0.1:18456/mcp >/dev/null

echo "Running self test (first run downloads ~600 MB of on-device models)…"
until [[ -f "$CONTAINER/Documents/selftest.json" ]] && grep -q '"done" : true' "$CONTAINER/Documents/selftest.json"; do sleep 3; done
python3 - "$CONTAINER/Documents/selftest.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
for s in d["stages"]:
    print(("✅" if s["ok"] else "❌"), f'{s["name"]:<28}', s["detail"][:110])
ok = sum(s["ok"] for s in d["stages"]); print(f"\n{ok}/{len(d['stages'])} passed")
sys.exit(0 if ok == len(d["stages"]) else 1)
PY
