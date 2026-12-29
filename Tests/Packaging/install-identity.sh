#!/bin/bash
# Use temporary bundles only. Never install, publish, or look up signing identities.
set -euo pipefail
source "$(dirname "$0")/../../scripts/packaging/common.sh"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
fixtures="$scratch/fixtures with spaces"
mkdir -p "$fixtures"
prepare_support "$scratch"
pack="$scratch/pack"
checks=0

make_app() {
  local app="$1" identifier="$2" contents="$3"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  cp /bin/echo "$app/Contents/MacOS/Autospeak"
  chmod 755 "$app/Contents/MacOS/Autospeak"
  cat >"$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$identifier</string>
  <key>CFBundleExecutable</key><string>Autospeak</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
</dict></plist>
PLIST
  printf '%s\n' "$contents" >"$app/Contents/Resources/fixture.txt"
  /usr/bin/codesign --force --sign - --timestamp=none --identifier "$identifier" "$app" \
    >"$scratch/signing.log" 2>&1 || { cat "$scratch/signing.log" >&2; fail "Could not sign fixture: $app"; }
  /usr/bin/codesign --verify --strict --deep --all-architectures "$app"
}

expect_success() {
  local label="$1" status
  shift
  set +e
  "$@" >"$scratch/stdout" 2>"$scratch/stderr"
  status=$?
  set -e
  if [[ "$status" != 0 || -s "$scratch/stdout" || -s "$scratch/stderr" ]]; then
    cat "$scratch/stdout" "$scratch/stderr" >&2
    fail "Unexpected replacement-check result: $label (status $status)."
  fi
  checks=$((checks + 1))
}

expect_failure() {
  local label="$1" diagnostic="$2" status
  shift 2
  set +e
  "$@" >"$scratch/stdout" 2>"$scratch/stderr"
  status=$?
  set -e
  if [[ "$status" != 1 || -s "$scratch/stdout" ]] || ! grep -Fq -- "$diagnostic" "$scratch/stderr"; then
    cat "$scratch/stdout" "$scratch/stderr" >&2
    fail "Wrong rejection for $label (status $status); expected: $diagnostic"
  fi
  checks=$((checks + 1))
}

installed="$fixtures/installed/Autospeak.app"
staged="$fixtures/staged/Autospeak.app"
make_app "$installed" com.alvin.autospeak installed
make_app "$staged" com.alvin.autospeak staged
expect_success 'ad hoc copies' "$pack" check-replacement "$installed" "$staged"
expect_success 'ad hoc copies reversed' "$pack" check-replacement "$staged" "$installed"
expect_success 'same ad hoc copy' "$pack" check-replacement "$installed" "$installed"

for scenario in resource-tampered executable-tampered unsigned; do
  app="$fixtures/$scenario/Autospeak.app"
  mkdir -p "${app%/*}"
  cp -R "$staged" "$app"
  case "$scenario" in
    resource-tampered) printf 'changed\n' >>"$app/Contents/Resources/fixture.txt" ;;
    executable-tampered) printf 'changed\n' >>"$app/Contents/MacOS/Autospeak" ;;
    unsigned) /usr/bin/codesign --remove-signature "$app" ;;
  esac
done
make_app "$fixtures/wrong-id/Autospeak.app" com.example.other wrong-id
mkdir -p "$fixtures/wrong-name/Other.app" "$fixtures/file" "$fixtures/symlink" "$fixtures/dangling"
printf 'not a bundle\n' >"$fixtures/file/Autospeak.app"
ln -s "$staged" "$fixtures/symlink/Autospeak.app"
ln -s "$fixtures/missing/Autospeak.app" "$fixtures/dangling/Autospeak.app"

for scenario in resource-tampered executable-tampered unsigned wrong-id wrong-name file symlink dangling missing; do
  app="$fixtures/$scenario/Autospeak.app"
  case "$scenario" in
    resource-tampered|executable-tampered|unsigned|wrong-id)
      diagnostic="Could not validate the Autospeak signature at $app."
      ;;
    wrong-name)
      app="$fixtures/$scenario/Other.app"
      diagnostic='Expected an Autospeak app directory.'
      ;;
    missing)
      # Foundation supplies the missing-path error; do not depend on its wording.
      diagnostic='Autospeak.app'
      ;;
    *) diagnostic='Expected an Autospeak app directory.' ;;
  esac
  expect_failure "$scenario installed" "$diagnostic" "$pack" check-replacement "$app" "$staged"
  expect_failure "$scenario staged" "$diagnostic" "$pack" check-replacement "$installed" "$app"
done

# The read-only command has no override that can skip signature validation.
usage='Expected icon DIRECTORY, publish STAGED_APP DESTINATION_APP [--replace-signing-identity], or check-replacement INSTALLED_APP STAGED_APP.'
expect_failure 'override on check-replacement' "$usage" \
  "$pack" check-replacement "$installed" "$staged" --replace-signing-identity
expect_failure 'missing staged argument' "$usage" "$pack" check-replacement "$installed"

expect_bundle_rejection() {
  local label="$1" diagnostic="$2"
  shift 2
  # Source the real entry point with its normal $0 and arguments. Stop before
  # any certificate access, build, staging, copying, or installation on regression.
  expect_failure "$label" "$diagnostic" /bin/bash -c '
    unexpected() { printf "Unexpected packaging command: %s\n" "$1" >&2; exit 99; }
    security() { unexpected security; }
    mkdir() { unexpected mkdir; }
    mktemp() { unexpected mktemp; }
    swift() { unexpected swift; }
    swiftc() { unexpected swiftc; }
    xcrun() { unexpected xcrun; }
    codesign() { unexpected codesign; }
    ditto() { unexpected ditto; }
    source "$0"
  ' "$root/scripts/bundle-app.sh" "$@"
}

override_error='--replace-signing-identity requires --install. macOS permissions may require reapproval.'
expect_bundle_rejection 'override without install' "$override_error" --replace-signing-identity
expect_bundle_rejection 'universal override without install' "$override_error" --universal --replace-signing-identity
expect_bundle_rejection 'override before universal without install' "$override_error" --replace-signing-identity --universal
expect_bundle_rejection 'unknown override spelling' \
  'Usage:' --replace-signing-identity=true

# A real certificate-signed input is optional and must be supplied explicitly.
# Work on copies, and never discover an installed app or query the Keychain.
if [[ -n "${AUTOSPEAK_SIGNED_FIXTURE:-}" ]]; then
  [[ -d "$AUTOSPEAK_SIGNED_FIXTURE" && ! -L "$AUTOSPEAK_SIGNED_FIXTURE" &&
     "${AUTOSPEAK_SIGNED_FIXTURE##*/}" == Autospeak.app ]] \
    || fail 'AUTOSPEAK_SIGNED_FIXTURE must name a signed Autospeak.app directory.'
  signed="$fixtures/signed/Autospeak.app"
  signed_copy="$fixtures/signed-copy/Autospeak.app"
  mkdir -p "${signed%/*}" "${signed_copy%/*}"
  /usr/bin/ditto "$AUTOSPEAK_SIGNED_FIXTURE" "$signed"
  /usr/bin/ditto "$signed" "$signed_copy"
  /usr/bin/codesign --display --verbose=4 "$signed" >"$scratch/signature" 2>&1
  if ! grep -Eq '^Authority=.' "$scratch/signature" || grep -Fq 'Signature=adhoc' "$scratch/signature"; then
    fail 'AUTOSPEAK_SIGNED_FIXTURE must have a certificate signature, not an ad hoc signature.'
  fi
  expect_success 'same certificate identity' "$pack" check-replacement "$signed" "$signed_copy"
  expect_success 'ad hoc to signed' "$pack" check-replacement "$installed" "$signed"
  expect_failure 'signed to ad hoc' \
    "The installed app's signing identity is incompatible with this build. To replace it deliberately, rerun with --install --replace-signing-identity. macOS permissions may require reapproval." \
    "$pack" check-replacement "$signed" "$staged"
  expect_failure 'no read-only identity bypass' "$usage" \
    "$pack" check-replacement "$signed" "$staged" --replace-signing-identity
else
  printf 'Skipped certificate identity checks; set AUTOSPEAK_SIGNED_FIXTURE explicitly to enable them.\n'
fi

printf 'Passed %s install identity checks.\n' "$checks"
