#!/bin/bash
# Sourced by distribute.sh with errexit and pipefail enabled. Keep transaction
# state outside function locals so the Bash 3.2 EXIT trap can still read it.
publication=idle

restore_image() {
  # Never change the image while a checksum is visible. Keep both backups
  # until both original names have been restored.
  rm -f "$target.sha256" || return 1
  rm -f "$target" || return 1
  if [[ -f "$backup/$name" ]]; then
    ln "$backup/$name" "$target" || return 1
    ln "$backup/$name.sha256" "$target.sha256" || return 1
  fi
}

finish_publication() {
  trap '' HUP INT TERM
  if [[ "$publication" == idle ]]; then return 0; fi
  if [[ "$publication" == replacing ]] && ! restore_image; then
    printf 'Publication rollback failed. Recover %s from %s before retrying.\n' "$target" "$backup" >&2
    return 1
  fi
  rm -f "$backup/$name" "$backup/$name.sha256"
  rmdir "$backup"
}

publish_image() {
  [[ -d "$dist" && ! -L "$dist" && -d "$work" && ! -L "$work" && "${work%/*}" == "$dist" ]] ||
    fail "Expected a build directory inside $dist."
  [[ "$name" == *.dmg && "$name" != */* && "$name" != -* ]] || fail "Invalid disk image name."
  target="$dist/$name"
  backup="$dist/.$name.publish"
  # Defer a signal during mkdir until we know whether we own the lock.
  interrupted=false
  trap 'interrupted=true' HUP INT TERM
  mkdir "$backup" || fail "Publication in progress or interrupted. Inspect $backup."
  publication=locked
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  [[ "$interrupted" == false ]] || exit 1

  local path
  for path in "$work/$name" "$work/$name.sha256" "$target" "$target.sha256"; do
    [[ ! -L "$path" && ( ! -e "$path" || -f "$path" ) ]] || fail "Unsafe publication path at $path."
  done
  [[ -f "$work/$name" && -f "$work/$name.sha256" ]] || fail "Missing staged image or checksum."
  if [[ -e "$target" || -e "$target.sha256" ]]; then
    [[ -f "$target" && -f "$target.sha256" ]] || fail "Incomplete existing image pair at $target."
    (cd "$dist" && shasum -a 256 "$name" | cmp - "$name.sha256") ||
      fail "Existing checksum does not match $target."
    # Hard links preserve the previous files without copying a large image.
    ln "$target" "$backup/$name" || exit "$?"
    ln "$target.sha256" "$backup/$name.sha256" || exit "$?"
  fi

  publication=replacing
  rm -f "$target.sha256" || exit "$?"
  mv -f "$work/$name" "$target" || exit "$?"
  (cd "$dist" && shasum -a 256 "$name" | cmp - "$work/$name.sha256") ||
    fail "Checksum does not match $target."
  mv -f "$work/$name.sha256" "$target.sha256" || exit "$?"
  publication=complete
}
