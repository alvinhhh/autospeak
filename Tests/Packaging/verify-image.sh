#!/bin/bash
# Exercise the EXIT trap on the Bash shipped with macOS. No disk is mounted.
set -euo pipefail
source "$(dirname "$0")/../../scripts/packaging/common.sh"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

for scenario in corrupt invalid busy stuck; do
  folder="$scratch/$scenario"
  work="$folder/outer build"
  check="$folder/test copy"
  mkdir -p "$work"
  touch "$work/original"

  # Calling verify_image inside an if or || would suppress errexit in Bash.
  set +e
  (
    set -e
    mktemp() { mkdir "$check"; printf '%s\n' "$check"; }
    hdiutil() {
      case "$1" in
        verify) if [[ "$scenario" == corrupt ]]; then return 23; fi ;;
        attach) touch "$check/attached" ;;
        detach)
          [[ "$#" == 3 && "$2" == -quiet && "$3" == "$check/mounted" ]] || exit 31
          echo detach >>"$folder/calls"
          if [[ "$scenario" == stuck ]]; then return 1; fi
          if [[ "$scenario" == busy && ! -e "$check/retry" ]]; then
            touch "$check/retry"
            return 1
          fi
          rm "$check/attached"
          ;;
        *) exit 32 ;;
      esac
    }
    verify_image_layout() { return 24; }
    verify_image fixture.dmg development universal ""
  ) >"$folder/log" 2>&1
  status=$?
  set -e

  [[ -e "$work/original" ]] || fail "Cleanup removed the caller's build."
  if grep -q 'unbound variable' "$folder/log"; then cat "$folder/log"; exit 1; fi
  if [[ "$scenario" == corrupt ]]; then
    [[ "$status" == 23 && ! -e "$check" && ! -e "$folder/calls" ]] || fail "Cleanup before attach failed."
  elif [[ "$scenario" == stuck ]]; then
    [[ "$status" != 0 && -e "$check/attached" ]] || fail "Removed a busy mount."
    grep -Fq "$check/mounted" "$folder/log" || fail "Missing recovery path."
  else
    [[ "$status" == 24 && ! -e "$check" ]] || fail "Failed to clean up after an invalid layout."
    expected=1
    if [[ "$scenario" == busy ]]; then expected=2; fi
    [[ "$(wc -l <"$folder/calls")" -eq "$expected" ]] || fail "Wrong number of detach attempts."
  fi
  printf 'Passed disk image cleanup: %s\n' "$scenario"
done
