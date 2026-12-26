#!/usr/bin/env bash
# Builds Fleet for the iOS Simulator and macOS with zero warnings; `./build.sh test` also runs the unit tests, `./build.sh mac-test` runs them on macOS,
# `./build.sh device` builds and installs on the paired iPhone, `./build.sh mac` builds and installs /Applications/Fleet.app,
# `./build.sh ipa <version>` exports build/export/Fleet.ipa and manifest.plist for a release, signed with the installed `Fleet Ad Hoc` profile.
# Device, mac and ipa builds need ASC_KEY_ID and ASC_ISSUER_ID (device also FLEET_DEVICE, the UDID) in the environment or ../.env; the App Store Connect key is read from 1Password.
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
  if ! xcodebuild -project Fleet.xcodeproj -scheme Fleet -configuration "${CONFIGURATION:-Debug}" -derivedDataPath build "$@" >"$log" 2>&1; then
    grep -E 'error:|warning:|failed|Fail' "$log" | sort -u || tail -40 "$log"
    exit 1
  fi
  if grep -E '(^|: )warning:' "$log" | grep -v 'appintentsmetadataprocessor' | sort -u | grep .; then
    echo "✗ Build produced warnings"
    exit 1
  fi
}

signed() {
  : "${ASC_KEY_ID:?set ASC_KEY_ID}" "${ASC_ISSUER_ID:?set ASC_ISSUER_ID}"
  ASC_KEY=$(mktemp)
  trap 'rm -f "$ASC_KEY"' EXIT
  op read --out-file "$ASC_KEY" --force "${ASC_KEY_OP:-op://Private/Apple ID/AuthKey_${ASC_KEY_ID}.p8}" >/dev/null
  run "$@" -allowProvisioningUpdates \
    -authenticationKeyPath "$ASC_KEY" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID"
}

if [[ "$MODE" == device ]]; then
  : "${FLEET_DEVICE:?set FLEET_DEVICE to the iPhone UDID}"
  echo "▸ Building for device ${FLEET_DEVICE}…"
  signed -destination "generic/platform=iOS" build
  xcrun devicectl device install app --device "$FLEET_DEVICE" build/Build/Products/Debug-iphoneos/Fleet.app
  exit 0
fi

if [[ "$MODE" == mac ]]; then
  echo "▸ Building for macOS…"
  signed -destination "platform=macOS,arch=arm64" build
  rm -rf /Applications/Fleet.app
  ditto build/Build/Products/Debug/Fleet.app /Applications/Fleet.app
  echo "✅ Installed /Applications/Fleet.app"
  exit 0
fi

if [[ "$MODE" == ipa ]]; then
  VERSION="${2:?usage: ./build.sh ipa <version>}"
  echo "▸ Archiving Fleet ${VERSION} for iOS…"
  rm -rf build/Fleet.xcarchive build/export
  CONFIGURATION=Release signed -destination "generic/platform=iOS" -archivePath build/Fleet.xcarchive MARKETING_VERSION="$VERSION" archive
  xcodebuild -exportArchive -quiet -archivePath build/Fleet.xcarchive -exportPath build/export -exportOptionsPlist ExportOptions.plist
  unzip -q build/export/Fleet.ipa -d build/export
  codesign -d --entitlements - --xml build/export/Payload/Fleet.app 2>/dev/null | plutil -extract aps-environment raw - | grep -qx production \
    || { echo "✗ The IPA is not signed for production pushes"; exit 1; }
  echo "✅ Exported build/export/Fleet.ipa"
  exit 0
fi

if [[ "$MODE" == mac-test ]]; then
  echo "▸ Running unit tests on macOS…"
  run -destination "platform=macOS,arch=arm64" CODE_SIGNING_ALLOWED=NO test
  echo "✅ Tests passed, snapshots in build/snapshots/mac-*.png"
  exit 0
fi

echo "▸ Building iOS Simulator…"
run -destination "$SIMULATOR" CODE_SIGNING_ALLOWED=NO build
echo "✅ Built build/Build/Products/Debug-iphonesimulator/Fleet.app"
echo "▸ Building macOS…"
run -destination "platform=macOS,arch=arm64" CODE_SIGNING_ALLOWED=NO build
echo "✅ Built build/Build/Products/Debug/Fleet.app"

if [[ "$MODE" == test ]]; then
  echo "▸ Running unit tests…"
  run -destination "$SIMULATOR" CODE_SIGNING_ALLOWED=NO test
  echo "✅ Tests passed"
fi
