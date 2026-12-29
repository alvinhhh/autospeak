#!/bin/bash
# Offline load-command checks. Fixtures are text, and Apple tools are doubles.
set -euo pipefail

plutil() {
  case "$2" in
    CFBundleShortVersionString) printf '1.2.3\n' ;;
    CFBundleVersion) printf '123\n' ;;
    *) return 40 ;;
  esac
}
source "$(dirname "$0")/../../scripts/packaging/common.sh"

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
checks=0
failures=0

xcrun() {
  printf '%s\n' "$*" >>"$scratch/calls"
  [[ "$#" == 5 && "$1" == otool && "$2" == -arch && "$4" == -l &&
     "$3" == "$expected_arch" && "$5" == "$expected_binary" ]] || return 41
  cat "$5.$3.otool"
}

build_version() {
  printf 'Load command 0\n      cmd LC_BUILD_VERSION\n  cmdsize 32\n'
  if [[ "$1" != missing ]]; then printf ' platform %s\n' "$1"; fi
  if [[ "$2" != missing ]]; then printf '    minos %s\n' "$2"; fi
  printf '      sdk 15.0\n   ntools 1\n'
}

library() {
  printf 'Load command 1\n      cmd %s\n  cmdsize 80\n' "${2:-LC_LOAD_DYLIB}"
  printf '     name %s (offset 24)\n' "$1"
}

rpath() {
  printf 'Load command 2\n      cmd LC_RPATH\n  cmdsize 56\n'
  printf '     path %s (offset 12)\n' "$1"
}

fixture() {
  local arch="$1" platform="$2" minimum="$3" component="$4" defect="$5"
  printf '%s (architecture %s):\n' "$component" "$arch"
  if [[ "$defect" != missing-build-version ]]; then build_version "$platform" "$minimum"; fi
  library /usr/lib/libSystem.B.dylib
  library /System/Library/Frameworks/AppKit.framework/Versions/C/AppKit
  rpath /usr/lib/swift
  if [[ "$component" == AutospeakInference ]]; then
    if [[ "$defect" != missing-link && "$defect" != missing-both ]]; then
      local runtime=@rpath/llama.framework/Versions/Current/llama
      case "$defect" in
        wrong-helper-link) library @rpath/llama.framework/Versions/A/llama ;;
        weak-helper-link) library "$runtime" LC_LOAD_WEAK_DYLIB ;;
        spaced-helper-link) library " $runtime" ;;
        id-only) library "$runtime" LC_ID_DYLIB ;;
        *) library "$runtime" ;;
      esac
    fi
    if [[ "$defect" == spaced-helper-rpath ]]; then
      rpath " @executable_path/../Frameworks"
    elif [[ "$defect" != missing-rpath && "$defect" != missing-both ]]; then
      rpath @executable_path/../Frameworks
    fi
  elif [[ "$component" == llama && "$defect" != missing-id ]]; then
    library @rpath/llama.framework/Versions/Current/llama LC_ID_DYLIB
  fi
  case "$defect" in
    duplicate-build-version) build_version MACOS 14.0 ;;
    split-build-version) build_version missing 14.0 ;;
    external-library) library /opt/example/lib/libexternal.dylib ;;
    non-system-library) library /usr/lib/../../opt/libother.dylib ;;
    local-library) library /usr/local/lib/libexternal.dylib ;;
    relative-library) library @loader_path/libexternal.dylib ;;
    other-framework) library @rpath/Other.framework/Versions/A/Other ;;
    weak-external-library) library /opt/example/lib/libexternal.dylib LC_LOAD_WEAK_DYLIB ;;
    reexport-external-library) library /opt/example/lib/libexternal.dylib LC_REEXPORT_DYLIB ;;
    external-rpath) rpath /opt/example/lib ;;
    spaced-rpath) rpath "/usr/lib/swift local" ;;
    loader-rpath) rpath @loader_path ;;
    other-bundle-rpath) rpath @executable_path/../Other ;;
    app-helper-link) library @rpath/llama.framework/Versions/Current/llama ;;
  esac
}

run_case() {
  local name="$1" expected="$2" platform="$3" minimum="$4" component="$5" defect="$6"
  local arch expected_arch expected_binary status call
  mkdir -p "$scratch/$name"
  expected_binary="$scratch/$name/$component"
  for arch in arm64 x86_64; do
    fixture "$arch" "$platform" "$minimum" "$component" "$defect" >"$expected_binary.$arch.otool"
  done
  for expected_arch in arm64 x86_64; do
    : >"$scratch/calls"
    # Capture failures outside conditionals so errexit remains active inside verify_slice.
    set +e
    (set -e; verify_slice "$expected_binary" "$expected_arch") >"$scratch/log" 2>&1
    status=$?
    set -e
    checks=$((checks + 1))
    call="$(cat "$scratch/calls")"
    if [[ "$call" != "otool -arch $expected_arch -l $expected_binary" ]]; then
      printf 'FAIL %s (%s): unexpected tool invocation: %s\n' "$name" "$expected_arch" "$call" >&2
      failures=$((failures + 1))
    elif [[ "$expected" == accept && "$status" != 0 ]]; then
      printf 'FAIL %s (%s): rejected a valid fixture (status %s)\n' "$name" "$expected_arch" "$status" >&2
      cat "$scratch/log" >&2
      failures=$((failures + 1))
    elif [[ "$expected" == reject && "$status" == 0 ]]; then
      printf 'FAIL %s (%s): accepted an invalid fixture\n' "$name" "$expected_arch" >&2
      failures=$((failures + 1))
    elif [[ "$expected" == reject && "$status" != 1 ]]; then
      printf 'FAIL %s (%s): unexpected rejection status %s\n' "$name" "$expected_arch" "$status" >&2
      cat "$scratch/log" >&2
      failures=$((failures + 1))
    fi
  done
}

run_case macos-14 accept 1 14.0 AutospeakApp none
run_case named-macos accept MACOS 14.0 AutospeakApp none
run_case zero-patch accept 1 14.0.0 AutospeakApp none
run_case older-minimum accept 1 13.5.2 AutospeakApp none
run_case bundled-helper accept 1 14.0 AutospeakInference none
run_case bundled-framework accept 1 14.0 llama none

run_case missing-build-version reject 1 14.0 AutospeakApp missing-build-version
run_case missing-platform reject missing 14.0 AutospeakApp none
run_case missing-minimum reject 1 missing AutospeakApp none
run_case mixed-build reject 2 14.0 AutospeakApp duplicate-build-version
run_case split-build reject 1 missing AutospeakApp split-build-version
run_case framework-no-id reject 1 13.3 llama missing-id
run_case empty-minimum reject 1 '' AutospeakApp none
run_case invalid-minimum reject 1 '14.0 extra' AutospeakApp none
run_case newer-major reject 1 15.0 AutospeakApp none
run_case newer-minor reject 1 14.1 AutospeakApp none
run_case newer-patch reject 1 14.0.1 AutospeakApp none
run_case malformed-minimum reject 1 nonsense AutospeakApp none
run_case malformed-older-minimum reject 1 13.bad AutospeakApp none
run_case malformed-patch reject 1 14.0.bad AutospeakApp none
run_case empty-minor reject 1 14..0 AutospeakApp none
run_case extra-version-component reject 1 14.0.0.1 AutospeakApp none
run_case numeric-ios reject 2 14.0 AutospeakApp none
run_case named-ios reject IOS 14.0 AutospeakApp none

for defect in external-library non-system-library local-library relative-library other-framework \
              weak-external-library reexport-external-library external-rpath \
              spaced-rpath loader-rpath other-bundle-rpath app-helper-link; do
  run_case "$defect" reject 1 14.0 AutospeakApp "$defect"
done
for defect in missing-link missing-rpath missing-both wrong-helper-link weak-helper-link id-only \
              spaced-helper-link spaced-helper-rpath; do
  run_case "helper-$defect" reject 1 14.0 AutospeakInference "$defect"
done

if [[ "$failures" != 0 ]]; then
  printf 'Failed %s of %s load-command checks.\n' "$failures" "$checks" >&2
  exit 1
fi
printf 'Passed %s offline load-command checks.\n' "$checks"
