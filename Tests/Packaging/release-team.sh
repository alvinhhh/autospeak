#!/bin/bash
# Offline signing and execution-order checks. Use real plists and simulated signatures and mounts.
set -euo pipefail

source "$(dirname "$0")/../../scripts/packaging/common.sh"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
calls="$scratch/calls"
export AUTOSPEAK_PACKAGING_TEST_CALLS="$calls"
expected_requirement='anchor apple generic and certificate leaf[subject.OU] = "4CQS5J4848" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'

make_fixture() {
  local app="$1"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks/llama.framework/Versions/A" \
    "$app/Contents/Resources/Licenses"
  touch "$app/Contents/MacOS/AutospeakApp" "$app/Contents/MacOS/AutospeakInference" \
    "$app/Contents/Frameworks/llama.framework/Versions/A/llama"
  local info="$app/Contents/Info.plist"
  cp "$plist" "$info"
  case "${fault:-none}" in
    app-version) plutil -replace CFBundleShortVersionString -string 9.9.9 "$info" ;;
    app-build) plutil -replace CFBundleVersion -string 999 "$info" ;;
    app-id) plutil -replace CFBundleIdentifier -string com.example.other "$info" ;;
    app-executable) plutil -replace CFBundleExecutable -string AutospeakInference "$info" ;;
    app-type) plutil -replace CFBundlePackageType -string BNDL "$info" ;;
    minimum-system) plutil -replace LSMinimumSystemVersion -string 14.1 "$info" ;;
    minimum-arm) plutil -insert LSMinimumSystemVersionByArchitecture -json '{"arm64":"14.0.1"}' "$info" ;;
    minimum-intel) plutil -insert LSMinimumSystemVersionByArchitecture -json '{"x86_64":"15.0"}' "$info" ;;
    bad-minimum) plutil -insert LSMinimumSystemVersionByArchitecture -json '{"arm64":14}' "$info" ;;
    bad-table) plutil -insert LSMinimumSystemVersionByArchitecture -string '14.0' "$info" ;;
    compatible) plutil -insert LSMinimumSystemVersionByArchitecture -json '{"arm64":"14.0.0","x86_64":"13.5"}' "$info" ;;
  esac
  printf 'icon\n' >"$app/Contents/Resources/AppIcon.icns"
  cp "$root/LocalModel/Licenses/llama.cpp.txt" "$root/LocalModel/Licenses/LiquidAI.txt" \
    "$app/Contents/Resources/Licenses/"
}

codesign() {
  local action="$1" args=" $* " target= requirement= arch= previous= arg component
  for arg in "$@"; do
    target="$arg"
    if [[ "$previous" == --arch ]]; then arch="$arg"; fi
    case "$arg" in -R=*) requirement="${arg#-R=}" ;; esac
    previous="$arg"
  done
  component="${target##*/}"
  case "$action" in
    --verify)
      [[ "$args" == *' --strict '* && "$args" == *' --all-architectures '* ]] || exit 41
      if [[ "$requirement" == 'identifier "com.alvin.autospeak"' ]]; then
        [[ "$args" == *' --deep '* ]] || exit 42
        printf 'identifier:%s\n' "$component" >>"$calls"
      else
        [[ "$requirement" == "$expected_requirement" ]] || exit 43
        printf 'team:%s\n' "$component" >>"$calls"
        if [[ "$fault" == "requirement:$component" ]]; then return 63; fi
      fi
      ;;
    -dvvv)
      [[ "$#" == 4 && "$2" == --arch && ( "$arch" == arm64 || "$arch" == x86_64 ) ]] || exit 44
      printf 'display:%s:%s\n' "$component" "$arch" >>"$calls"
      if [[ "$fault" == adhoc ]]; then echo 'Signature=adhoc'; return; fi
      if [[ "$fault" == "authority:$component:$arch" ]]; then
        echo 'Authority=Apple Development: Example'
      else
        echo 'Authority=Developer ID Application: Example'
      fi
      case "$fault" in
        "team:$component:$arch") echo 'TeamIdentifier=OTHERTEAM1' ;;
        "missing-team:$component:$arch") ;;
        *) echo 'TeamIdentifier=4CQS5J4848' ;;
      esac
      if [[ "$fault" != "timestamp:$component:$arch" ]]; then echo 'Timestamp=Dec 28, 2026'; fi
      if [[ "$fault" != "runtime:$component:$arch" ]]; then echo 'flags=0x10000(runtime)'; fi
      ;;
    *) exit 45 ;;
  esac
}

xcrun() {
  case "$1" in
    lipo)
      if [[ "$2" == -archs ]]; then
        printf '%s\n' "$architecture"
      else
        [[ "$#" == 5 && "$3" == -verify_arch && "$4" == arm64 && "$5" == x86_64 ]] || exit 46
      fi
      ;;
    stapler) [[ "$2" == validate ]] || exit 47 ;;
    *) exit 48 ;;
  esac
}
verify_slice() { printf 'slice:%s:%s\n' "${1##*/}" "$2" >>"$calls"; }

fixture="$scratch/Autospeak.app"
make_fixture "$fixture"
run_app() {
  local fault="$1" mode="$2" architecture="$3" expected="$4" status
  : >"$calls"
  # An if/|| around verify_app would disable errexit inside its functions.
  set +e
  (set -e; verify_app "$fixture" "$mode" "$architecture") >"$scratch/log" 2>&1
  status=$?
  set -e
  if [[ "$status" != "$expected" ]]; then
    cat "$scratch/log"
    fail "Unexpected app validation result: $fault $mode $architecture ($status)"
  fi
}

run_app none release universal 0
for component in Autospeak.app AutospeakApp AutospeakInference llama; do
  grep -Fxq "team:$component" "$calls" || fail "Skipped the signing requirement for $component."
done
for component in AutospeakApp AutospeakInference llama; do
  for arch in arm64 x86_64; do
    grep -Fxq "display:$component:$arch" "$calls" || fail "Skipped the $arch signature on $component."
    grep -Fxq "slice:$component:$arch" "$calls" || fail "Skipped the $arch load commands on $component."
  done
done
for arch in arm64 x86_64; do
  run_app none release "$arch" 0
  [[ "$(grep -c '^display:' "$calls")" == 3 ]] || fail "Unexpected single-architecture signature checks."
done
# Only the slices shipped in a native image affect its launch requirements.
plutil -insert LSMinimumSystemVersionByArchitecture -json '{"x86_64":"15.0"}' "$fixture/Contents/Info.plist"
run_app none release arm64 0
run_app none release x86_64 1
cp "$plist" "$fixture/Contents/Info.plist"
for component in Autospeak.app AutospeakApp AutospeakInference llama; do
  run_app "requirement:$component" release universal 63
done
for component in AutospeakApp AutospeakInference llama; do
  for arch in arm64 x86_64; do
    for defect in team missing-team authority timestamp runtime; do
      run_app "$defect:$component:$arch" release universal 1
    done
  done
done
run_app adhoc release universal 1
for fault in adhoc team:AutospeakApp:arm64; do
  run_app "$fault" development universal 0
  if grep -Eq '^(team|display):' "$calls"; then fail "Applied release signing checks to development."; fi
done
printf 'Passed release signing team and per-slice signature checks.\n'

# Stop at the first executable sentinel. No image is mounted or code copied.
verify_image_layout() { [[ -d "$1/Autospeak.app" ]] || exit 49; }
spctl() { :; }
hdiutil() {
  case "$1" in
    verify) printf 'image-verify\n' >>"$calls" ;;
    attach)
      printf 'attach\n' >>"$calls"
      make_fixture "$verification_mount/Autospeak.app"
      cat >"$verification_mount/Autospeak.app/Contents/MacOS/AutospeakApp" <<'SENTINEL'
#!/bin/bash
[[ "$#" == 1 && "$1" == --check-install-location ]] || exit 50
printf 'execute\n' >>"$AUTOSPEAK_PACKAGING_TEST_CALLS"
printf 'offline sentinel\n'
SENTINEL
      chmod 755 "$verification_mount/Autospeak.app/Contents/MacOS/AutospeakApp"
      ;;
    detach) printf 'detach\n' >>"$calls" ;;
    *) exit 51 ;;
  esac
}
ditto() { fail "Unexpected copy past the execution sentinel."; }

run_image() {
  local fault="$1" mode="$2" expected="$3" attached="$4" executed="$5" status
  : >"$calls"
  set +e
  (set -e; verify_image fixture.dmg "$mode" universal "") >"$scratch/log" 2>&1
  status=$?
  set -e
  if [[ "$status" != "$expected" ]]; then
    cat "$scratch/log"
    fail "Unexpected image validation result: $fault $mode ($status)"
  fi
  if [[ "$attached" == yes ]]; then
    grep -Fxq attach "$calls" && grep -Fxq detach "$calls" || fail "Missing simulated image cleanup."
  elif grep -Fxq attach "$calls"; then
    fail "Attached an image before checking its release team."
  fi
  if [[ "$executed" == yes ]]; then
    grep -Fxq execute "$calls" || fail "Did not reach the executable sentinel."
  elif grep -Fxq execute "$calls"; then
    fail "Executed an app before completing release validation."
  fi
}

run_image requirement:fixture.dmg release 63 no no
for component in Autospeak.app AutospeakApp AutospeakInference llama; do
  run_image "requirement:$component" release 63 yes no
done
for component in AutospeakApp AutospeakInference llama; do
  for arch in arm64 x86_64; do
    for defect in team missing-team authority timestamp runtime; do
      run_image "$defect:$component:$arch" release 1 yes no
    done
  done
done
for defect in app-version app-build app-id app-executable app-type minimum-system minimum-arm minimum-intel bad-minimum bad-table; do
  run_image "$defect" release 1 yes no
  case "$defect" in
    app-version) diagnostic="Expected Autospeak $version ($build_number), found 9.9.9 ($build_number)." ;;
    app-build) diagnostic="Expected Autospeak $version ($build_number), found $version (999)." ;;
    app-id) diagnostic='Unexpected app identifier.' ;;
    app-executable) diagnostic='Unexpected app executable.' ;;
    app-type) diagnostic='Expected an application bundle.' ;;
    minimum-system) diagnostic='Expected macOS 14.0 minimum.' ;;
    minimum-arm|bad-minimum) diagnostic='Invalid macOS minimum for arm64.' ;;
    minimum-intel) diagnostic='Invalid macOS minimum for x86_64.' ;;
    bad-table) diagnostic='Expected a dictionary of macOS versions.' ;;
  esac
  grep -Fxq "$diagnostic" "$scratch/log" || fail "Missing $defect rejection."
  [[ "$(grep -c '^team:' "$calls")" == 5 && "$(grep -c '^display:' "$calls")" == 6 ]] \
    || fail "Rejected $defect before completing release signature checks."
done
run_image compatible release 1 yes yes
run_image none release 1 yes yes
awk '
  /^team:/ { teams++ }
  /^display:/ { signatures++ }
  /^execute$/ { seen = 1; if (teams != 5 || signatures != 6) bad = 1 }
  END { exit (!seen || bad) }
' "$calls" || fail "Executed the mounted sentinel before completing release signature checks."
run_image adhoc development 1 yes yes
if grep -Eq '^(team|display):' "$calls"; then fail "Applied release image checks to development."; fi
printf 'Passed release image signing and metadata checks before execution.\n'
