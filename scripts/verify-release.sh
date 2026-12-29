#!/usr/bin/env bash
set -euo pipefail

verify_release() {
  local image="$1" expected="$2" name="${1##*/}" architecture
  case "$name" in
    "Autospeak-$version-universal.dmg") architecture=universal ;;
    "Autospeak-$version-arm64.dmg") architecture=arm64 ;;
    "Autospeak-$version-x86_64.dmg") architecture=x86_64 ;;
    *) fail "Expected an Autospeak $version release disk image." ;;
  esac
  [[ -f "$image" && ! -L "$image" ]] || fail "Expected a regular disk image."
  [[ -f "$image.sha256" && ! -L "$image.sha256" ]] || fail "Missing checksum file."
  [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || fail "Supply a trusted SHA-256 digest."
  [[ "$(shasum -a 256 "$image" | cut -d' ' -f1)" == "$expected" ]] || fail "Unexpected disk image digest."
  printf '%s  %s\n' "$expected" "$name" | cmp - "$image.sha256" || fail "Checksum file does not match."
  verify_image "$image" release "$architecture" ""
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  [[ $# == 2 ]] || { echo "Usage: $0 /path/to/image.dmg expected-sha256" >&2; exit 1; }
  image="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
  source "$(dirname "$0")/packaging/common.sh"
  verify_release "$image" "$2"
fi
