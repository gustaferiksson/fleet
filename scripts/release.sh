#!/usr/bin/env bash
# Builds release v<version> into $TMPDIR/fleet-release/v<version>, signs manifest.json, and prints the gh command that publishes it.
# Notarizing needs NOTARY_PROFILE, or NOTARY_KEY + NOTARY_KEY_ID + NOTARY_ISSUER (environment or .env); without them it is skipped.
set -euo pipefail

version=${1:-}
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "usage: scripts/release.sh <major.minor.patch>" >&2; exit 2; }

cd "$(dirname "$0")/.."
[[ -f .env ]] && { set -a; source ./.env; set +a; }

repo="gustaferiksson/fleet"
identity="Developer ID Application: Gustaf Eriksson (82K3YC8HVF)"
dist="${TMPDIR:-/tmp}"
dist="${dist%/}/fleet-release/v$version"

openssl version | grep -q '^OpenSSL 3' || { echo "openssl 3 is needed for ed25519 signing (brew install openssl@3)" >&2; exit 1; }

rm -rf "$dist"
mkdir -p "$dist"

for target in linux/amd64 linux/arm64 darwin/arm64; do
  os=${target%/*}
  arch=${target#*/}
  echo "building $os/$arch"
  cgo=0
  [[ $os == darwin ]] && cgo=1
  CGO_CFLAGS=-mmacosx-version-min=13.0 CGO_LDFLAGS=-mmacosx-version-min=13.0 CGO_ENABLED=$cgo GOOS=$os GOARCH=$arch mise exec -- go build -trimpath -ldflags "-s -w -X main.version=$version" -o "$dist/fleet-$os-$arch" ./cmd/fleet
done

mac="$dist/fleet-darwin-arm64"
codesign --force --options runtime --timestamp --identifier dev.gustaf.fleet.cli --sign "$identity" "$mac"
codesign --verify --strict "$mac"

app/build.sh ipa "$version"
cp app/build/adhoc-export/Fleet.ipa "$dist/Fleet.ipa"
cp app/build/adhoc-export/manifest.plist "$dist/Fleet.plist"

app/build.sh mac-release "$version"
app="app/build/mac-export/Fleet.app"

notary=""
if [[ -n "${NOTARY_KEY:-}" && -n "${NOTARY_KEY_ID:-}" && -n "${NOTARY_ISSUER:-}" ]]; then
  notary="key"
elif [[ -n "${NOTARY_PROFILE:-}" ]]; then
  notary="profile"
fi

if [[ -z $notary ]]; then
  echo "warning: no notarytool credentials, so the macOS binary and app are signed but not notarized" >&2
else
  zip="$dist/notarize.zip"
  mkdir "$dist/notarize"
  cp "$mac" "$dist/notarize"
  ditto "$app" "$dist/notarize/Fleet.app"
  ditto -c -k "$dist/notarize" "$zip"
  rm -r "$dist/notarize"
  if [[ $notary == key ]]; then
    result=$(xcrun notarytool submit "$zip" --key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER" --wait --output-format json)
  else
    result=$(xcrun notarytool submit "$zip" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json)
  fi
  rm "$zip"
  echo "$result"
  grep -q '"status":"Accepted"' <<<"$result" || { echo "notarization was not accepted" >&2; exit 1; }
  xcrun stapler staple "$app"
fi
ditto -c -k --keepParent "$app" "$dist/Fleet-$version.zip"

binaries=""
for path in "$dist"/fleet-*; do
  name=${path##*/}
  platform=${name#fleet-}
  sum=$(shasum -a 256 "$path" | cut -d' ' -f1)
  binaries+="${binaries:+,}
    {\"os\": \"${platform%-*}\", \"arch\": \"${platform#*-}\", \"sha256\": \"$sum\", \"url\": \"https://github.com/$repo/releases/download/v$version/$name\"}"
done
printf '{\n  "version": "%s",\n  "published": "%s",\n  "binaries": [%s\n  ]\n}\n' "$version" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$binaries" > "$dist/manifest.json"

key=$(mktemp)
trap 'rm -f "$key"' EXIT
op read "op://Private/fleet release signing key/fleet-release.pem" > "$key"
openssl pkeyutl -sign -rawin -inkey "$key" -in "$dist/manifest.json" -out "$dist/manifest.sig"
rm -f "$key"

mise exec -- go run ./cmd/fleet verify-manifest "$dist/manifest.json" "$dist/manifest.sig"

echo
echo "Publish with:"
echo "gh release create v$version --repo $repo --title v$version --generate-notes $(printf '%q ' "$dist"/fleet-* "$dist/Fleet-$version.zip" "$dist/Fleet.ipa" "$dist/Fleet.plist" "$dist/manifest.json" "$dist/manifest.sig")"
