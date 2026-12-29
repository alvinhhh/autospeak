#!/bin/bash
# Only small text files in a temporary directory. Use a separate Bash process
# for the publisher so signals target its traps and errexit stays enabled.
set -euo pipefail
helper="$(cd "$(dirname "$0")/../../scripts/packaging" && pwd)/publish-image.sh"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
name=Autospeak-1.2.3-universal-LOCAL-TEST.dmg

make_pair() {
  printf '%s\n' "$2" >"$1/$name"
  (cd "$1" && shasum -a 256 "$name" >"$name.sha256")
}

check_pair() {
  [[ "$(cat "$1/$name")" == "$2" ]]
  (cd "$1" && shasum -a 256 "$name" | cmp - "$name.sha256")
}

for scenario in fresh rerun fresh-failure image-failure checksum-failure after-image after-checksum \
  rollback bad-stage bad-existing incomplete directory dangling busy; do
  dist="$scratch/$scenario output"
  work="$dist/build"
  target="$dist/$name"
  backup="$dist/.$name.publish"
  mkdir -p "$work"
  make_pair "$work" new
  expected=1
  case "$scenario" in
    fresh) expected=0 ;;
    fresh-failure) expected=23 ;;
    directory) mkdir "$target" ;;
    dangling) ln -s "$dist/missing" "$target.sha256" ;;
    *)
      make_pair "$dist" old
      case "$scenario" in
        rerun) expected=0 ;;
        image-failure|checksum-failure) expected=23 ;;
        after-image|after-checksum) expected=143 ;;
        bad-stage) echo corrupted >>"$work/$name" ;;
        bad-existing) echo invalid >"$target.sha256" ;;
        incomplete) rm "$target.sha256" ;;
        busy) mkdir "$backup"; make_pair "$backup" other ;;
      esac
      ;;
  esac

  set +e
  /bin/bash -c '
    set -euo pipefail
    source "$1"
    dist="$2" work="$3" name="$4" scenario="$5"
    fail() { echo "$*" >&2; exit 1; }
    trap finish_publication EXIT
    mv() {
      [[ ! -e "$target.sha256" ]] || exit 30
      case "$scenario:${3##*.}" in
        image-failure:dmg|fresh-failure:sha256|checksum-failure:sha256|rollback:sha256) return 23 ;;
      esac
      command mv "$@" || return "$?"
      case "$scenario:${3##*.}" in
        after-image:dmg|after-checksum:sha256) kill -TERM "$$" ;;
      esac
    }
    ln() {
      if [[ "$scenario" == rollback && "$1" == "$backup/$name" ]]; then return 24; fi
      command ln "$@"
    }
    publish_image
  ' publish "$helper" "$dist" "$work" "$name" "$scenario" >"$scratch/log" 2>&1
  status=$?
  set -e

  if [[ "$scenario" == rollback ]]; then
    [[ "$status" != 0 && ! -e "$target.sha256" ]]
    grep -Fq "$backup" "$scratch/log"
    check_pair "$backup" old
  else
    if [[ "$status" != "$expected" ]]; then cat "$scratch/log"; exit 1; fi
    [[ "$scenario" == busy || ! -e "$backup" ]]
    case "$scenario" in
      fresh|rerun) check_pair "$dist" new ;;
      fresh-failure) [[ ! -e "$target" && ! -e "$target.sha256" ]] ;;
      bad-existing) [[ "$(cat "$target")" == old && "$(cat "$target.sha256")" == invalid ]] ;;
      incomplete) [[ "$(cat "$target")" == old && ! -e "$target.sha256" ]] ;;
      directory) [[ -d "$target" && ! -e "$target/$name" && ! -e "$target.sha256" ]] ;;
      dangling) [[ -L "$target.sha256" && ! -e "$dist/missing" && ! -e "$target" ]] ;;
      busy) check_pair "$dist" old; check_pair "$backup" other ;;
      *) check_pair "$dist" old ;;
    esac
  fi
  printf 'Passed image publication: %s\n' "$scenario"
done
