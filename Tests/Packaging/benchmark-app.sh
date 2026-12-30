#!/bin/bash
# Stop before building the Swift benchmark or touching a model on the test Mac.
set -euo pipefail
source "$(dirname "$0")/../../scripts/packaging/common.sh"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
project="$scratch/test project"
app="$scratch/disk image copy/Autospeak.app"
mkdir -p "$project/scripts/packaging" "$project/dist" "$scratch/bin" "$app/Contents/MacOS"
cp scripts/benchmark.sh "$project/scripts/"
cp scripts/packaging/{Info.plist,common.sh} "$project/scripts/packaging/"
cp "$plist" "$app/Contents/Info.plist"
helper="$app/Contents/MacOS/AutospeakInference"
# macOS can kill re-signed copies of Apple system executables at launch.
# Use a native fixture that accepts only the runtime probe and records each call.
xcrun clang -Os -x c -o "$helper" - <<'C'
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv) {
  if (argc != 2 || strcmp(argv[1], "--check-runtime")) return 74;
  fputs("Checked fixture runtime\n", stderr);
  return 0;
}
C
cp "$helper" "$app/Contents/MacOS/AutospeakApp"
sign() {
  codesign --force --timestamp=none --sign - "$1" 2>"$scratch/sign.log" || {
    cat "$scratch/sign.log" >&2
    fail "Could not sign the test fixture."
  }
}
sign "$helper"
sign "$app"
helper_hash="$(shasum -a 256 "$helper" | cut -d' ' -f1)"
ditto "$app" "$project/dist/Autospeak.app"
plutil -replace CFBundleShortVersionString -string 0.0.1 "$project/dist/Autospeak.app/Contents/Info.plist"
sign "$project/dist/Autospeak.app"
printf '#!/bin/bash\nexit 73\n' >"$scratch/bin/swift"
chmod +x "$scratch/bin/swift"

check() {
  local expected="$1" status=0 probes=0
  shift
  (cd "$scratch"; PATH="$scratch/bin:$PATH" /bin/bash "$project/scripts/benchmark.sh" "$@") \
    >"$scratch/out" 2>"$scratch/log" || status=$?
  if [[ "$status" != "$expected" || -s "$scratch/out" ]]; then
    cat "$scratch/log" >&2
    fail "Unexpected benchmark preflight result for $* (status $status)."
  fi
  if [[ "$status" == 73 && "$1" == --app ]]; then
    grep -Fq "$helper_hash" "$scratch/log" || fail "Missing helper digest."
    if [[ "$3" == --full-offline ]]; then probes=1; fi
  fi
  [[ "$(grep -Fxc 'Checked fixture runtime' "$scratch/log" || true)" == "$probes" ]] ||
    fail "Unexpected runtime probe count for $*."
}

check 1 --local --check
grep -Fq "found 0.0.1 ($build_number)" "$scratch/log"
check 1 --full-offline
grep -Fq "found 0.0.1 ($build_number)" "$scratch/log"
check 73 --editor --check
check 2 --app
check 2 --app "$app" --editor --check
check 2 --app "$app" --codex
check 73 --app "disk image copy/Autospeak.app" --full-offline --soak
check 73 --app "$app" --panel --preview --check
check 73 --app "$app" --switching --local --check
plutil -replace CFBundleVersion -string 0 "$app/Contents/Info.plist"
check 1 --app "$app" --local --quality --check
grep -Fq "found $version (0)" "$scratch/log"
cp "$plist" "$app/Contents/Info.plist"
sign "$app"
check 73 --app "$app" --local --check
codesign --remove-signature "$helper"
check 1 --app "$app" --local --pressure
rm "$helper"
check 1 --app "$app" --full-offline
grep -Fq "Missing inference helper." "$scratch/log"
echo 'Passed benchmark app selection and build checks.'
