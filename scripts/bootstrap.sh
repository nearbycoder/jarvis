#!/usr/bin/env bash
# Configures signing for your Apple Developer account and generates the Xcode project.
set -euo pipefail
cd "$(dirname "$0")/.."

LOCAL=Config/Signing.local.xcconfig
if [[ -f "$LOCAL" ]]; then
  echo "✓ $LOCAL already exists (edit it to change your team or bundle id)"
else
  echo "Jarvis setup — signing"
  read -r -p "Apple Developer Team ID (10 characters, leave empty to set later): " TEAM
  read -r -p "Bundle identifier [com.yourname.jarvis]: " BUNDLE
  BUNDLE=${BUNDLE:-com.yourname.jarvis}
  printf 'DEVELOPMENT_TEAM = %s\nJARVIS_BUNDLE_ID = %s\n' "$TEAM" "$BUNDLE" > "$LOCAL"
  echo "✓ Wrote $LOCAL"
fi

if ! command -v xcodegen >/dev/null; then
  echo "XcodeGen is required: brew install xcodegen"
  exit 1
fi
xcodegen generate
echo "✓ Generated Jarvis.xcodeproj — open it with: open Jarvis.xcodeproj"
