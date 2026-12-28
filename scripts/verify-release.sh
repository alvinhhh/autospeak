#!/usr/bin/env bash
set -euo pipefail
[[ $# == 2 ]] || { echo "Usage: $0 /path/to/image.dmg expected-sha256" >&2; exit 1; }
image="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
expected="$2"
source "$(dirname "$0")/packaging/common.sh"
name="Autospeak-$version-universal.dmg"
[[ "$image" == */"$name" && -f "$image" && ! -L "$image" ]] || fail "Expected $name."
[[ -f "$image.sha256" && ! -L "$image.sha256" ]] || fail "Missing checksum file."
[[ "$expected" =~ ^[0-9a-f]{64}$ ]] || fail "Supply a trusted SHA-256 digest."
[[ "$(shasum -a 256 "$image" | cut -d' ' -f1)" == "$expected" ]] || fail "Unexpected disk image digest."
printf '%s  %s\n' "$expected" "$name" | cmp - "$image.sha256" || fail "Checksum file does not match."
verify_image "$image" release universal ""
