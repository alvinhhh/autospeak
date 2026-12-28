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

mkdir -p "$dist"
name="Autospeak-$version-$architecture$suffix.dmg"
work="$(mktemp -d "$dist/.autospeak-image.XXXXXXXX")"
image="$work/$name"
layout="$work/layout"
mountpoint="$work/mounted"
mounted=false
cleanup() {
  if [[ "$mounted" == true ]] && ! hdiutil detach -quiet "$mountpoint"; then
    printf 'Unmount the test image at %s before cleaning up %s.\n' "$mountpoint" "$work" >&2
    return
  fi
  rm -rf "$work"
}
trap cleanup EXIT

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
mkdir "$layout" "$mountpoint"
app="$layout/Autospeak.app"
build_app "$work" "$app" "$mode" "$architecture"
ln -s /Applications "$layout/Applications"
if [[ "$mode" == release ]]; then
  # Staple both the app and its container for installation without network access.
  ditto -c -k --keepParent "$app" "$work/Autospeak.zip"
  notarize "$work/Autospeak.zip"
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  syspolicy_check distribution "$app"
else
  printf 'LOCAL TEST ONLY\nThis build is not notarized. Do not distribute it.\n\n' >"$layout/Read Me.txt"
fi
cat >>"$layout/Read Me.txt" <<'TXT'
Autospeak for macOS 14 or later

1. Quit any running copy and drag Autospeak to Applications.
2. Eject the disk image. Open Autospeak from Applications.
3. In Setup, try Tab on the example, then grant the two Mac permissions.
4. Choose a model and the apps to use. Select Enable Autospeak.

To finish later, open Autospeak again or click its menu bar icon.
If you're updating, your existing settings carry over.

Use a command-line tool installed and configured on this Mac or download
the optional on-device model in Setup. More Details uses the selected CLI.
A provider may send chat text to a cloud account and consume its allowance.

Focus a chat textbox. Tab inserts a suggestion, Option-Tab cycles replies,
Escape dismisses, Option-R refreshes and Option-D opens Details.
Autospeak never presses Send.
TXT
# Compress the installer once. Finder copies a normal, uncompressed app.
hdiutil create -quiet -volname "$volume" -srcfolder "$layout" -format ULMO -fs HFS+ "$image"
if [[ "$mode" == release ]]; then
  codesign --force --timestamp --sign "$identity" "$image"
  notarize "$image"
  xcrun stapler staple "$image"
  xcrun stapler validate "$image"
  codesign --verify --strict "$image"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$image"
fi
hdiutil verify -quiet "$image"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$mountpoint" "$image"
mounted=true
[[ "$(readlink "$mountpoint/Applications")" == /Applications && -s "$mountpoint/Read Me.txt" ]] || fail "Invalid disk image layout."
[[ "$("$mountpoint/Autospeak.app/Contents/MacOS/AutospeakApp" --check-install-location)" == move ]] \
  || fail "The mounted app would skip the installation guide."
mkdir "$work/copied"
copied="$work/copied/Autospeak.app"
ditto "$mountpoint/Autospeak.app" "$copied"
hdiutil detach -quiet "$mountpoint"
mounted=false
diff -qr --no-dereference "$app" "$copied" || fail "The installed files differ from the signed bundle."
verify_app "$copied" "$mode" "$architecture"
[[ "$("$copied/Contents/MacOS/AutospeakApp" --check-install-location)" == ready ]] \
  || fail "The copied app would still ask to be installed."
if [[ "$mode" == release ]]; then
  xcrun stapler validate "$copied"
  spctl --assess --type execute --verbose=2 "$copied"
  syspolicy_check distribution "$copied"
fi
# Check the isolated copy after detaching the disk image, with no development
# library paths available. A successful run needs neither a model nor a login.
env -i PATH=/usr/bin:/bin HOME="$work" TMPDIR="$work/" \
  "$copied/Contents/MacOS/AutospeakInference" --check-runtime </dev/null \
  || fail "Could not start the on-device runtime in the copied app."
"$copied/Contents/MacOS/AutospeakApp" --simulate-render "$work/simulation" >"$work/render.json"
[[ "$(find "$work/simulation" -name '*.png' -type f | wc -l | tr -d ' ')" == 9 ]] || fail "Incomplete visual simulation."
printf 'Verified disk image, copied app, on-device runtime and offline simulation.\n'
(cd "$work" && shasum -a 256 "$name" > "$name.sha256")
mv -f "$image" "$dist/$name"
mv -f "$work/$name.sha256" "$dist/$name.sha256"
(cd "$dist" && shasum -a 256 -c "$name.sha256")
if [[ "$mode" == development ]]; then
  printf 'Local test only. Do not distribute. The release command requires Developer ID and notarization.\n'
fi
printf '%s\n' "$dist/$name"
