#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/packaging/common.sh"

usage() { fail "Usage: $0 --test | --release [--native]"; }
[[ "$#" == 1 || ( "$#" == 2 && "$2" == --native ) ]] || usage
case "$1" in
  --test) mode=development; volume="Autospeak Local Test"; suffix="-LOCAL-TEST" ;;
  --release) mode=release; volume=Autospeak; suffix= ;;
  *) usage ;;
esac
architecture=universal
if [[ "${2:-}" == --native ]]; then architecture="$(uname -m)"; fi
select_identity "$mode"
if [[ "$mode" == release ]]; then
  profile="${AUTOSPEAK_NOTARY_PROFILE:-}"
  [[ -n "$profile" ]] || fail "Set AUTOSPEAK_NOTARY_PROFILE to a notarytool Keychain profile."
  xcrun --find notarytool >/dev/null
  xcrun --find stapler >/dev/null
fi

[[ ! -L "$dist" ]] || fail "Refusing a symbolic link at $dist."
mkdir -p "$dist"
name="Autospeak-$version-$architecture$suffix.dmg"
work="$(mktemp -d "$dist/.autospeak-image.XXXXXXXX")"
image="$work/$name"
layout="$work/layout"
trap 'rm -rf "$work"' EXIT

# The release path is deliberately separate from a local test. No account
# credentials or signing secrets belong in app resources or this script.
notarize() {
  local file="$1" result="$work/notary.json" status request
  xcrun notarytool submit "$file" --keychain-profile "$profile" --wait --output-format json >"$result"
  status="$(plutil -extract status raw -o - "$result")"
  request="$(plutil -extract id raw -o - "$result")"
  printf 'Apple notarization %s · %s\n' "$request" "$status"
  [[ "$status" == Accepted ]] || fail "See the submission log for $request in notarytool."
}

prepare_support "$work"
mkdir -m 755 "$layout"
app="$layout/Autospeak.app"
build_app "$work" "$app" "$mode" "$architecture"
ln -s /Applications "$layout/Applications"
chmod -h 755 "$layout/Applications"
if [[ "$mode" == release ]]; then
  # Staple both the app and its container for installation without network access.
  ditto -c -k --keepParent "$app" "$work/Autospeak.zip"
  notarize "$work/Autospeak.zip"
  staple_app "$app"
  syspolicy_check distribution "$app"
else
  printf 'LOCAL TEST ONLY\nThis build is not notarized. Do not distribute it.\n\n' >"$layout/Read Me.txt"
fi
cat >>"$layout/Read Me.txt" <<'TXT'
Autospeak for macOS 14 or later

1. Quit Autospeak if it’s running. Drag Autospeak to Applications.
2. Eject the disk image and open Autospeak from Applications.
3. On first launch, follow Setup to grant permissions, choose a model
   and select apps. To resume setup later, use the menu bar icon.

On this Mac requires a separate 731 MB download. More Details uses
the selected command-line tool, even with local suggestions enabled.
Cloud tools can send chat text to a provider and use your plan allowance.

Tab          Insert suggestion
Option-Tab   Next suggestion
Escape       Dismiss
Option-R     New suggestion
Option-D     More Details
TXT
chmod 644 "$layout/Read Me.txt"
verify_image_layout "$layout"
# Compress the installer once. Finder copies a normal, uncompressed app.
hdiutil create -quiet -volname "$volume" -srcfolder "$layout" -format ULMO -fs HFS+ "$image"
if [[ "$mode" == release ]]; then
  codesign --force --timestamp --sign "$identity" "$image"
  notarize "$image"
  xcrun stapler staple "$image"
fi
verify_image "$image" "$mode" "$architecture" "$app"
(cd "$work" && shasum -a 256 "$name" > "$name.sha256")
source "$root/scripts/packaging/publish-image.sh"
trap 'finish_publication; rm -rf "$work"' EXIT
publish_image
if [[ "$mode" == development ]]; then
  printf 'Local test only. Do not distribute. The release command requires Developer ID and notarization.\n'
fi
printf '%s\n' "$dist/$name"
