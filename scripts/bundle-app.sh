#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/packaging/common.sh"

install=false
architecture="$(uname -m)"
for option in "$@"; do
  case "$option" in
    --install) install=true ;;
    --universal) architecture=universal ;;
    *) fail "Usage: $0 [--install] [--universal]" ;;
  esac
done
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
  install_work="$(mktemp -d /Applications/.autospeak-install.XXXXXXXX)"
  ditto "$dist/Autospeak.app" "$install_work/Autospeak.app"
  "$work/pack" publish "$install_work/Autospeak.app" /Applications/Autospeak.app
  printf 'Installed and registered /Applications/Autospeak.app\n'
fi
