#!/bin/sh
set -eu

main() {
  case "$(uname -s)/$(uname -m)" in
    Linux/x86_64) target=linux-amd64 ;;
    Linux/aarch64) target=linux-arm64 ;;
    Darwin/arm64) target=darwin-arm64 ;;
    *) echo "fleet has no build for $(uname -s) $(uname -m)" >&2; exit 1 ;;
  esac

  dir=$(mktemp -d)
  trap 'rm -rf "$dir"' EXIT
  curl -fsSLo "$dir/fleet" "https://github.com/gustaferiksson/fleet/releases/latest/download/fleet-$target"
  chmod +x "$dir/fleet"

  if [ "$(id -u)" -eq 0 ]; then
    "$dir/fleet" install "$@"
  else
    sudo "$dir/fleet" install "$@"
  fi
}

main "$@"
