#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/packaging/common.sh"

install=false
replace_signing_identity=false
architecture="$(uname -m)"
for option in "$@"; do
  case "$option" in
    --install) install=true ;;
    --replace-signing-identity) replace_signing_identity=true ;;
    --universal) architecture=universal ;;
    *) fail "Usage: $0 [--install [--replace-signing-identity]] [--universal]" ;;
  esac
done
if [[ "$replace_signing_identity" == true && "$install" != true ]]; then
  fail "--replace-signing-identity requires --install. macOS permissions may require reapproval."
fi
select_identity development
mkdir -p "$dist"
work="$(mktemp -d "$dist/.autospeak-build.XXXXXXXX")"
install_work=
cleanup() {
  # If an exchange failed, retain the staging directory for recovery.
  if [[ "$?" == 0 ]]; then
    if [[ -n "$install_work" ]]; then rm -rf "$install_work"; fi
    rm -rf "$work"
  else
    [[ -z "$install_work" ]] || printf 'Install staging folder retained at %s\n' "$install_work" >&2
    printf 'Build staging folder retained at %s\n' "$work" >&2
  fi
}
trap cleanup EXIT
prepare_support "$work"
build_app "$work" "$work/Autospeak.app" development "$architecture"
"$work/pack" publish "$work/Autospeak.app" "$dist/Autospeak.app"
printf 'Local test build at %s\n' "$dist/Autospeak.app"
if [[ "$install" == true ]]; then
  # Refuse an incompatible build before creating a staging folder in
  # Applications. The publisher rechecks the actual copy before exchanging it.
  if [[ "$replace_signing_identity" != true && ( -e /Applications/Autospeak.app || -L /Applications/Autospeak.app ) ]]; then
    if ! "$work/pack" check-replacement /Applications/Autospeak.app "$dist/Autospeak.app"; then
      trap - EXIT
      rm -rf "$work"
      exit 1
    fi
  fi
  install_work="$(mktemp -d /Applications/.autospeak-install.XXXXXXXX)"
  ditto "$dist/Autospeak.app" "$install_work/Autospeak.app"
  if [[ "$replace_signing_identity" == true ]]; then
    "$work/pack" publish "$install_work/Autospeak.app" /Applications/Autospeak.app --replace-signing-identity
  else
    "$work/pack" publish "$install_work/Autospeak.app" /Applications/Autospeak.app
  fi
  printf 'Installed and registered /Applications/Autospeak.app\n'
fi
