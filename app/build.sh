#!/usr/bin/env bash
# Builds Fleet for the iOS Simulator and macOS with zero warnings; `./build.sh test` also runs the unit tests, `./build.sh mac-test` runs them on macOS,
# `./build.sh device` builds and installs on the paired iPhone, `./build.sh mac` builds and installs /Applications/Fleet.app,
# `./build.sh appstore <version>` uploads a build to App Store Connect, signed with the installed `Fleet App Store` and `Fleet Widgets App Store` profiles.
# `./build.sh mac-release <version>` exports build/mac-export/Fleet.app, signed with the installed `Fleet Developer ID` profile, for scripts/release.sh.
# `./build.sh ipa <version>` exports build/adhoc-export/Fleet.ipa and manifest.plist, signed with the installed `Fleet Release Ad Hoc` and `Fleet Widgets Release Ad Hoc` profiles, for scripts/release.sh.
# Device, mac, mac-release, ipa and appstore builds need ASC_KEY_ID and ASC_ISSUER_ID in the environment, ../.env or the login keychain (device also FLEET_DEVICE, the UDID), and the key in ~/.appstoreconnect/private_keys.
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
  ASC_KEY_ID="${ASC_KEY_ID:-$(security find-generic-password -s ASC_KEY_ID -w)}"
  ASC_ISSUER_ID="${ASC_ISSUER_ID:-$(security find-generic-password -s ASC_ISSUER_ID -w)}"
  run "$@" -allowProvisioningUpdates -authenticationKeyPath "$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8" \
    -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID"
}

if [[ "$MODE" == device ]]; then
  : "${FLEET_DEVICE:?set FLEET_DEVICE to the iPhone UDID}"
  echo "▸ Building for device ${FLEET_DEVICE}…"
  # Unoptimized, signing in to a Mac's screen takes half a minute. A Release build would register for production pushes.
  signed -destination "generic/platform=iOS" SWIFT_OPTIMIZATION_LEVEL=-O SWIFT_COMPILATION_MODE=wholemodule GCC_OPTIMIZATION_LEVEL=s build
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

if [[ "$MODE" == mac-release ]]; then
  VERSION="${2:?usage: ./build.sh mac-release <version>}"
  echo "▸ Archiving Fleet ${VERSION} for macOS…"
  rm -rf build/Fleet-mac.xcarchive build/mac-export
  CONFIGURATION=Release signed -destination "generic/platform=macOS" -archivePath build/Fleet-mac.xcarchive MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$(date +%Y%m%d%H%M)" archive
  xcodebuild -exportArchive -quiet -archivePath build/Fleet-mac.xcarchive -exportPath build/mac-export -exportOptionsPlist ExportOptions-mac.plist
  codesign -d --entitlements - --xml build/mac-export/Fleet.app 2>/dev/null | plutil -extract 'com\.apple\.developer\.aps-environment' raw - | grep -qx production \
    || { echo "✗ Fleet.app is not signed for production pushes"; exit 1; }
  echo "✅ Built build/mac-export/Fleet.app"
  exit 0
fi

if [[ "$MODE" == ipa ]]; then
  VERSION="${2:?usage: ./build.sh ipa <version>}"
  echo "▸ Archiving Fleet ${VERSION} for iOS…"
  rm -rf build/Fleet-adhoc.xcarchive build/adhoc-export
  CONFIGURATION=Release signed -destination "generic/platform=iOS" -archivePath build/Fleet-adhoc.xcarchive MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$(date +%Y%m%d%H%M)" \
    SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) AD_HOC' archive
  xcodebuild -exportArchive -quiet -archivePath build/Fleet-adhoc.xcarchive -exportPath build/adhoc-export -exportOptionsPlist ExportOptions-adhoc.plist
  unzip -q build/adhoc-export/Fleet.ipa -d build/adhoc-export
  codesign -d --entitlements - --xml build/adhoc-export/Payload/Fleet.app 2>/dev/null | plutil -extract aps-environment raw - | grep -qx production \
    || { echo "✗ The IPA is not signed for production pushes"; exit 1; }
  echo "✅ Exported build/adhoc-export/Fleet.ipa"
  exit 0
fi

if [[ "$MODE" == appstore ]]; then
  VERSION="${2:?usage: ./build.sh appstore <version>}"
  BUILD=$(date +%Y%m%d%H%M)
  echo "▸ Archiving Fleet ${VERSION} (${BUILD}) for iOS…"
  rm -rf build/Fleet.xcarchive build/export
  CONFIGURATION=Release signed -destination "generic/platform=iOS" -archivePath build/Fleet.xcarchive MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" archive
  xcodebuild -exportArchive -quiet -archivePath build/Fleet.xcarchive -exportPath build/export -exportOptionsPlist ExportOptions.plist
  unzip -q build/export/Fleet.ipa -d build/export
  codesign -d --entitlements - --xml build/export/Payload/Fleet.app 2>/dev/null | plutil -extract aps-environment raw - | grep -qx production \
    || { echo "✗ The IPA is not signed for production pushes"; exit 1; }
  xcrun altool --upload-app --type ios --file build/export/Fleet.ipa --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID"
  echo "✅ Uploaded build ${BUILD}"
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
