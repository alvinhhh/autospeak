#!/bin/bash
# Stop before compiling anything or touching a model on the test Mac.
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
cp /bin/echo "$app/Contents/MacOS/AutospeakApp"
cp /usr/bin/true "$app/Contents/MacOS/AutospeakInference"
codesign --force --timestamp=none --sign - "$app/Contents/MacOS/AutospeakInference" 2>"$scratch/sign.log"
codesign --force --timestamp=none --sign - "$app" 2>>"$scratch/sign.log"
helper_hash="$(shasum -a 256 "$app/Contents/MacOS/AutospeakInference" | cut -d' ' -f1)"
ditto "$app" "$project/dist/Autospeak.app"
plutil -replace CFBundleShortVersionString -string 0.0.1 "$project/dist/Autospeak.app/Contents/Info.plist"
codesign --force --timestamp=none --sign - "$project/dist/Autospeak.app" 2>>"$scratch/sign.log"
printf '#!/bin/bash\nexit 73\n' >"$scratch/bin/swift"
chmod +x "$scratch/bin/swift"

check() {
  local expected="$1" status=0
  shift
  (cd "$scratch"; PATH="$scratch/bin:$PATH" /bin/bash "$project/scripts/benchmark.sh" "$@") \
    >"$scratch/out" 2>"$scratch/log" || status=$?
  if [[ "$status" != "$expected" || -s "$scratch/out" ]]; then
    cat "$scratch/log" >&2
    fail "Unexpected benchmark preflight result for $* (status $status)."
  fi
  if [[ "$status" == 73 && "$1" == --app ]]; then
    grep -Fq "$helper_hash" "$scratch/log" || fail "Missing helper digest."
  fi
}

check 1 --local --check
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
codesign --force --timestamp=none --sign - "$app" 2>>"$scratch/sign.log"
check 73 --app "$app" --local --check
codesign --remove-signature "$app/Contents/MacOS/AutospeakInference"
check 1 --app "$app" --local --pressure
echo 'Passed benchmark app selection and build checks.'
