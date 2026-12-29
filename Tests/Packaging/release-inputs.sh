#!/bin/bash
# Exercise signing and verification inputs without a Keychain or mounted image.
set -euo pipefail
source "$(dirname "$0")/../../scripts/packaging/common.sh"
source "$root/scripts/verify-release.sh"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

security() {
  [[ "$*" == "find-identity -v -p codesigning" ]] || exit 40
  touch "$scratch/queried"
  case "$identities" in
    none) return 0 ;;
    multiple) echo '  1) DEV2 "Apple Development: Example"' ;;
  esac
  echo '  2) DEV1 "Apple Development: Example"'
  echo '  3) DIST "Developer ID Application: Example"'
}

check_identity() {
  local mode="$1" identities="$2" AUTOSPEAK_SIGN_IDENTITY="$3" expected="$4"
  rm -f "$scratch/queried"
  set +e
  (set -e; select_identity "$mode"; echo "$identity $stamp") >"$scratch/result" 2>"$scratch/log"
  local status=$?
  set -e
  if [[ "$expected" == reject ]]; then
    [[ "$status" != 0 && ! -s "$scratch/result" ]] || fail "Accepted an invalid $mode identity."
  else
    [[ "$status" == 0 && "$(cat "$scratch/result")" == "$expected" ]] || fail "Wrong $mode identity."
  fi
  if [[ "$3" == - ]]; then [[ ! -e "$scratch/queried" ]] || fail "Unexpected identity lookup."; fi
}

check_identity development one - "- --timestamp=none"
check_identity development none "" "- --timestamp=none"
check_identity development one "" "DEV1 --timestamp=none"
check_identity development multiple "" reject
check_identity development multiple DEV2 "DEV2 --timestamp=none"
check_identity development one DIST reject
check_identity release one - reject
check_identity release none "" reject
check_identity release one DEV1 reject
check_identity release one "" "DIST --timestamp"
echo "Passed signing identity checks"

verify_image() {
  [[ "$#" == 4 && "$2" == release && -z "$4" ]] || exit 41
  echo "$3" >"$scratch/verified"
}

check_image() {
  local file="$scratch/$1" expected="$2" change="${3:-}" hash
  printf 'test image\n' >"$file"
  hash="$(shasum -a 256 "$file" | cut -d' ' -f1)"
  printf '%s  %s\n' "$hash" "$1" >"$file.sha256"
  case "$change" in
    digest) echo changed >>"$file" ;;
    name) printf '%s  mismatched.dmg\n' "$hash" >"$file.sha256" ;;
    missing) rm "$file.sha256" ;;
    link) mv "$file" "$file.original"; ln -s "$file.original" "$file" ;;
  esac
  rm -f "$scratch/verified"
  set +e
  (set -e; verify_release "$file" "$hash") >"$scratch/log" 2>&1
  local status=$?
  set -e
  if [[ "$expected" == reject ]]; then
    [[ "$status" != 0 && ! -e "$scratch/verified" ]] || fail "Invalid image passed: $1 $change"
  else
    [[ "$status" == 0 && "$(cat "$scratch/verified")" == "$expected" ]] || fail "Wrong architecture for $1."
  fi
}

for arch in universal x86_64 arm64; do
  check_image "Autospeak-$version-$arch.dmg" "$arch"
  check_image "Autospeak-$version-$arch-LOCAL-TEST.dmg" reject
done
check_image "Autospeak-$version-other.dmg" reject
check_image "Autospeak-0.0.0-universal.dmg" reject
for change in digest name missing link; do
  check_image "Autospeak-$version-universal.dmg" reject "$change"
done
echo "Passed release image input checks"
