#!/usr/bin/env bash
# Builds Fleet for the iOS Simulator with zero warnings; `./build.sh test` also runs the unit tests, `./build.sh device` builds and installs on the paired iPhone.
# Device builds need FLEET_DEVICE (UDID), ASC_KEY_ID and ASC_ISSUER_ID (environment or ../.env); the App Store Connect key is read from 1Password.
set -euo pipefail
cd "$(dirname "$0")"
[[ -f ../.env ]] && { set -a; source ../.env; set +a; }
MODE="${1:-build}"
SIMULATOR="${IOS_DESTINATION:-platform=iOS Simulator,OS=latest,name=iPhone 18 Pro}"

echo "▸ Generating Xcode project…"
xcodegen generate --quiet

run() {
  local log
  log=$(mktemp)
  if ! xcodebuild -project Fleet.xcodeproj -scheme Fleet -configuration Debug -derivedDataPath build "$@" >"$log" 2>&1; then
    grep -E 'error:|warning:|failed|Fail' "$log" | sort -u || tail -40 "$log"
    exit 1
  fi
  if grep -E '(^|: )warning:' "$log" | grep -v 'appintentsmetadataprocessor' | sort -u | grep .; then
    echo "✗ Build produced warnings"
    exit 1
  fi
}

if [[ "$MODE" == device ]]; then
  : "${FLEET_DEVICE:?set FLEET_DEVICE to the iPhone UDID}" "${ASC_KEY_ID:?set ASC_KEY_ID}" "${ASC_ISSUER_ID:?set ASC_ISSUER_ID}"
  ASC_KEY=$(mktemp)
  trap 'rm -f "$ASC_KEY"' EXIT
  op read --out-file "$ASC_KEY" --force "${ASC_KEY_OP:-op://Private/Apple ID/AuthKey_${ASC_KEY_ID}.p8}" >/dev/null
  echo "▸ Building for device ${FLEET_DEVICE}…"
  run -destination "generic/platform=iOS" -allowProvisioningUpdates \
    -authenticationKeyPath "$ASC_KEY" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID" build
  xcrun devicectl device install app --device "$FLEET_DEVICE" build/Build/Products/Debug-iphoneos/Fleet.app
  exit 0
fi

echo "▸ Building iOS Simulator…"
run -destination "$SIMULATOR" CODE_SIGNING_ALLOWED=NO build
echo "✅ Built build/Build/Products/Debug-iphonesimulator/Fleet.app"

if [[ "$MODE" == test ]]; then
  echo "▸ Running unit tests…"
  run -destination "$SIMULATOR" CODE_SIGNING_ALLOWED=NO test
  echo "✅ Tests passed"
fi
