#!/usr/bin/env bash
# Shared by the local app builder and the disk image builder.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"
plist="$root/scripts/packaging/Info.plist"
version="$(plutil -extract CFBundleShortVersionString raw -o - "$plist")"
build_number="$(plutil -extract CFBundleVersion raw -o - "$plist")"
dist="$root/dist"

fail() { printf '%s\n' "$*" >&2; exit 1; }

select_identity() {
  local kind wanted matches count
  kind="Apple Development"
  if [[ "$1" == release ]]; then kind="Developer ID Application"; fi
  wanted="${AUTOSPEAK_SIGN_IDENTITY:-}"
  if [[ "$wanted" == - ]]; then
    [[ "$1" == development ]] || fail "Ad hoc signing is only available for development builds."
    identity=-
    stamp=--timestamp=none
    return
  fi
  matches="$(security find-identity -v -p codesigning | awk -v kind="$kind" -v wanted="$wanted" '
    index($0, "\"" kind ":") && (wanted == "" || $2 == wanted) {print $2}')"
  count="$(printf '%s\n' "$matches" | awk 'NF {count++} END {print count+0}')"
  if [[ "$count" == 0 && "$1" == development && -z "$wanted" ]]; then
    printf 'No Apple Development identity. Using an ad hoc signature for local testing.\n' >&2
    identity=-
  elif [[ "$count" == 0 ]]; then
    fail "No matching $kind signing identity. See DISTRIBUTION.md."
  elif [[ "$count" != 1 ]]; then
    fail "Select one $kind identity with AUTOSPEAK_SIGN_IDENTITY (certificate SHA-1)."
  else
    identity="$matches"
  fi
  stamp="--timestamp=none"
  if [[ "$1" == release ]]; then stamp=--timestamp; fi
}

prepare_support() {
  swiftc -swift-version 6 -parse-as-library Sources/AutospeakApp/UI/AutospeakIcon.swift \
    scripts/packaging/PackageSupport.swift -o "$1/pack"
}

# SwiftPM adds search paths for a sibling framework and the build toolchain.
# Change only the staged executables, leaving SwiftPM's own products runnable.
remove_build_rpaths() {
  local binary="$1" paths path
  local -a edits=()
  paths="$(xcrun otool -arch all -l "$binary" |
    sed -nE 's/^ +path (.*) \(offset [0-9]+\)$/\1/p' | sort -u)"
  while IFS= read -r path; do
    case "$path" in
      @loader_path|/*/usr/lib/swift*/macosx) edits+=(-delete_rpath "$path") ;;
    esac
  done <<< "$paths"
  # Rewrite the load commands in one pass, before stripping and signing.
  if (( ${#edits[@]} )); then xcrun install_name_tool "${edits[@]}" "$binary"; fi
}

verify_slice() {
  local binary="$1" arch="$2"
  xcrun otool -arch "$arch" -l "$binary" | awk -v file="${binary##*/}" '
    # Keep spaces in real paths. The final offset is tool output, not part of the path.
    function load_path(line) {
      sub(/^[[:space:]]*(name|path) /, "", line)
      sub(/ \(offset [0-9]+\)$/, "", line)
      return line
    }
    BEGIN { runtime = "@rpath/llama.framework/Versions/Current/llama" }
    $1 == "cmd" {
      cmd = $2
      if (cmd == "LC_BUILD_VERSION") builds++
    }
    cmd == "LC_BUILD_VERSION" && $1 == "platform" {
      platforms++
      mac = (NF == 2 && $2 ~ /^(1|MACOS)$/)
    }
    cmd == "LC_BUILD_VERSION" && $1 == "minos" {
      versions++
      if (NF != 2 || $2 !~ /^[1-9][0-9]*[.][0-9]+([.][0-9]+)?$/) next
      split($2, v, ".")
      supported = (v[1] < 14 || (v[1] == 14 && !v[2] && !v[3]))
    }
    cmd == "LC_RPATH" && $1 == "path" {
      path = load_path($0)
      if (path == "@executable_path/../Frameworks") bundled = 1
      else if (path != "/usr/lib/swift") { print "Unexpected search path:", $0; bad = 1 }
    }
    cmd ~ /_DYLIB$/ && $1 == "name" {
      path = load_path($0)
      if (path == runtime && file == "AutospeakInference" && cmd == "LC_LOAD_DYLIB") llama = 1
      else if (path == runtime && file == "llama" && cmd == "LC_ID_DYLIB") identity = 1
      else if (cmd == "LC_ID_DYLIB" || path !~ /^\/(System\/Library|usr\/lib)\// || path ~ /\/\.\.(\/|$)/) {
        print "Unexpected library:", $0
        bad = 1
      }
    }
    END {
      if (builds != 1 || platforms != 1 || versions != 1 || !mac || !supported) {
        print "Expected a macOS 14.0 compatible binary"
        bad = 1
      }
      if (file == "AutospeakInference" && !(llama && bundled)) { print "Missing bundled llama runtime link"; bad = 1 }
      if (file == "llama" && !identity) { print "Missing llama framework identifier"; bad = 1 }
      exit bad
    }' >&2 || fail "Invalid $arch load commands in $binary"
}

# Keep official upgrades on the public signing team for permission continuity.
verify_release_team() {
  codesign --verify --strict --all-architectures \
    '-R=anchor apple generic and certificate leaf[subject.OU] = "4CQS5J4848" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$1"
}

verify_launch_metadata() {
  local info="$1" overrides=LSMinimumSystemVersionByArchitecture kind arch minimum
  shift
  [[ "$(plutil -extract CFBundleIdentifier raw -expect string -o - "$info")" == com.alvin.autospeak ]] || fail "Unexpected app identifier."
  [[ "$(plutil -extract CFBundleExecutable raw -expect string -o - "$info")" == AutospeakApp ]] || fail "Unexpected app executable."
  [[ "$(plutil -extract CFBundlePackageType raw -expect string -o - "$info")" == APPL ]] || fail "Expected an application bundle."
  [[ "$(plutil -extract LSMinimumSystemVersion raw -expect string -o - "$info")" == 14.0 ]] || fail "Expected macOS 14.0 minimum."

  # Launch Services can exclude an architecture even if its binary supports macOS 14.
  if kind="$(plutil -type "$overrides" "$info" 2>/dev/null)"; then
    [[ "$kind" == dictionary ]] || fail "Expected a dictionary of macOS versions."
    for arch in "$@"; do
      plutil -type "$overrides.$arch" "$info" >/dev/null 2>&1 || continue
      minimum="$(plutil -extract "$overrides.$arch" raw -expect string -o - "$info")" || fail "Invalid macOS minimum for $arch."
      [[ "$minimum" =~ ^([1-9]|1[0-3])\.[0-9]+(\.[0-9]+)?$ || "$minimum" == 14.0 || "$minimum" == 14.0.0 ]] \
        || fail "Invalid macOS minimum for $arch."
    done
  fi
}

verify_build_version() {
  local info="$1/Contents/Info.plist" actual_version actual_build
  actual_version="$(plutil -extract CFBundleShortVersionString raw -expect string -o - "$info")"
  actual_build="$(plutil -extract CFBundleVersion raw -expect string -o - "$info")"
  if [[ "$actual_version" != "$version" || "$actual_build" != "$build_number" ]]; then
    printf 'Checking %s\n' "$1" >&2
    fail "Expected Autospeak $version ($build_number), found $actual_version ($actual_build)."
  fi
}

# The benchmark links the current core but runs an independently built helper.
# Check the bundle before launching it and record which helper produced the data.
verify_benchmark_app() {
  local app="$1" helper="$1/Contents/MacOS/AutospeakInference"
  [[ -f "$helper" && -x "$helper" && ! -L "$helper" ]] || fail "Missing inference helper. Build Autospeak or pass --app /path/to/Autospeak.app."
  verify_build_version "$app"
  codesign --verify --deep --strict --all-architectures '-R=identifier "com.alvin.autospeak"' "$app"
  verify_launch_metadata "$app/Contents/Info.plist" "$(uname -m)"
  printf 'Benchmarking Autospeak %s (%s) · %s\n' "$version" "$build_number" "$app" >&2
  shasum -a 256 "$helper" >&2
}

verify_app() {
  local app="$1" mode="$2" architecture="$3" binary unwanted arch signature
  local -a slices=("$architecture")
  if [[ "$architecture" == universal ]]; then slices=(arm64 x86_64); fi
  codesign --verify --deep --strict --all-architectures '-R=identifier "com.alvin.autospeak"' "$app"
  if [[ "$mode" == release ]]; then verify_release_team "$app"; fi
  unwanted="$(find "$app" \( -name .build -o -name .swiftpm -o -name '*.dSYM' -o -name '*.swiftmodule' \
    -o -name .env -o -name 'com.alvin.autospeak.plist' -o -iname '*.gguf' \) -print)"
  [[ -z "$unwanted" ]] || fail "Unexpected development or user files in app: $unwanted"
  for binary in "$app/Contents/MacOS/AutospeakApp" "$app/Contents/MacOS/AutospeakInference" \
                "$app/Contents/Frameworks/llama.framework/Versions/A/llama"; do
    if [[ "$architecture" == universal ]]; then
      xcrun lipo "$binary" -verify_arch arm64 x86_64
    else
      [[ "$(xcrun lipo -archs "$binary")" == "$architecture" ]] || fail "Wrong architecture for $binary"
    fi
    if [[ "$mode" == release ]]; then
      verify_release_team "$binary"
    fi
    for arch in "${slices[@]}"; do
      verify_slice "$binary" "$arch"
      if [[ "$mode" == release ]]; then
        signature="$(codesign -dvvv --arch "$arch" "$binary" 2>&1)"
        grep -q '^Authority=Developer ID Application:' <<< "$signature" || fail "Invalid distribution signature on $binary ($arch)"
        grep -Fxq 'TeamIdentifier=4CQS5J4848' <<< "$signature" || fail "Unexpected signing team on $binary ($arch)"
        grep -q '^Timestamp=' <<< "$signature" || fail "No secure timestamp on $binary ($arch)"
        grep -q '(runtime)' <<< "$signature" || fail "Missing hardened runtime on $binary ($arch)"
      fi
    done
  done
  verify_build_version "$app"
  verify_launch_metadata "$app/Contents/Info.plist" "${slices[@]}"
  for license in llama.cpp LiquidAI; do
    cmp "LocalModel/Licenses/$license.txt" "$app/Contents/Resources/Licenses/$license.txt"
  done
  [[ -s "$app/Contents/Resources/AppIcon.icns" ]] || fail "App icon is missing"
}

build_app() (
  local work="$1" app="$2" mode="$3" architecture="$4" arch runtime source_runtime binary
  local contents="$app/Contents" mac="$app/Contents/MacOS" resources="$app/Contents/Resources"
  local framework="$contents/Frameworks/llama.framework"
  local -a slices app_bins helper_bins
  slices=("$architecture")
  if [[ "$architecture" == universal ]]; then slices=(x86_64 arm64); fi
  app_bins=()
  helper_bins=()
  [[ ! -e "$app" && ! -L "$app" ]] || fail "Build directory already occupied."
  for arch in "${slices[@]}"; do
    swift build -c release --arch "$arch" --jobs 3 --product AutospeakApp -Xswiftc -Osize -Xlinker -dead_strip
    swift build --package-path LocalModel -c release --arch "$arch" --jobs 3 --product AutospeakInference \
      -Xswiftc -Osize -Xlinker -dead_strip -Xlinker -rpath -Xlinker '@executable_path/../Frameworks'
    app_bins+=("$root/.build/$arch-apple-macosx/release/AutospeakApp")
    helper_bins+=("$root/LocalModel/.build/$arch-apple-macosx/release/AutospeakInference")
  done
  # The app must work for accounts other than the one that built it.
  # Keep this mask local to the bundle, leaving private logs and receipts alone.
  umask 022
  mkdir -p "$mac" "$resources/Licenses" "$contents/Frameworks" "$work/AppIcon.iconset"
  cp "$plist" "$contents/Info.plist"
  printf 'APPL????' > "$contents/PkgInfo"
  cp LocalModel/Licenses/{llama.cpp,LiquidAI}.txt "$resources/Licenses/"
  "$work/pack" icon "$work/AppIcon.iconset"
  iconutil -c icns "$work/AppIcon.iconset" -o "$resources/AppIcon.icns"
  xcrun lipo -create "${app_bins[@]}" -output "$mac/AutospeakApp"
  xcrun lipo -create "${helper_bins[@]}" -output "$mac/AutospeakInference"
  # Only the runtime, its resources and the standard framework symlinks ship.
  source_runtime="$(dirname "${helper_bins[0]}")/llama.framework/Versions/A"
  runtime="$framework/Versions/A/llama"
  mkdir -p "$framework/Versions/A"
  ditto "$source_runtime/Resources" "$framework/Versions/A/Resources"
  ln -s A "$framework/Versions/Current"
  ln -s Versions/Current/llama "$framework/llama"
  ln -s Versions/Current/Resources "$framework/Resources"
  if [[ "$architecture" == universal ]]; then
    cp "$source_runtime/llama" "$runtime"
  else
    xcrun lipo -thin "$architecture" "$source_runtime/llama" -output "$runtime"
  fi
  # Removing the linker signature first can leave padding in __LINKEDIT on
  # macOS 15. Let the Mach-O tools edit the intact binaries, then replace
  # the signatures when signing the finished framework, helper and app.
  for binary in "$runtime" "$mac/AutospeakInference" "$mac/AutospeakApp"; do
    if [[ "$binary" != "$runtime" ]]; then remove_build_rpaths "$binary"; fi
    strip -S -x "$binary"
    chmod 755 "$binary"
  done
  # Copies can inherit restrictive modes from a private checkout or build cache.
  find "$app" -type d -exec chmod 755 {} +
  find "$app" -type f ! -perm -100 -exec chmod 644 {} +
  # macOS checks read permission on the link itself during code verification.
  find "$app" -type l -exec chmod -h 755 {} +
  for binary in "$framework" "$mac/AutospeakInference" "$app"; do
    if [[ "$mode" == development && "$identity" == - && "$binary" == "$mac/AutospeakInference" ]]; then
      # Ad hoc builds have no Team ID for the helper's framework dependency.
      # Use SwiftPM's local signing mode for this executable only.
      codesign --force --timestamp=none --sign - "$binary"
    else
      codesign --force --options runtime "$stamp" --sign "$identity" "$binary"
    fi
  done
  verify_app "$app" "$mode" "$architecture"
  verify_bundle_permissions "$app"
  printf 'Verified Autospeak %s (%s) · %s\n' "$version" "$build_number" "$architecture"
)

verify_bundle_permissions() {
  local app="$1" bad executable
  bad="$(find "$app" \( -type d ! -perm 755 \) -o \( -type f ! -perm 644 ! -perm 755 \) \
    -o \( -type l ! -perm -555 \))"
  [[ -z "$bad" ]] || fail "Unexpected bundle permissions: $bad"
  for executable in "$app/Contents/MacOS/AutospeakApp" "$app/Contents/MacOS/AutospeakInference" \
                    "$app/Contents/Frameworks/llama.framework/Versions/A/llama"; do
    [[ "$(stat -f %Lp "$executable")" == 755 ]] || fail "Cannot execute $executable from another account."
  done
}

staple_app() (
  local app="$1"
  # Stapler creates Contents/CodeResources after the original signature
  # check. Keep its ticket readable without changing the caller's file mask.
  umask 022
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  verify_bundle_permissions "$app"
)

verify_image_layout() {
  local layout="$1"
  [[ -d "$layout/Autospeak.app" && ! -L "$layout/Autospeak.app" &&
     -L "$layout/Applications" && "$(readlink "$layout/Applications")" = /Applications &&
     -f "$layout/Read Me.txt" && ! -L "$layout/Read Me.txt" && -s "$layout/Read Me.txt" ]] || fail "Invalid disk image layout."
  [[ -z "$(find "$layout/Applications" -type l ! -perm -555)" ]] || fail "The Applications link is private."
  [[ "$(stat -f %Lp "$layout/Read Me.txt")" = 644 ]] || fail "Installation instructions must be readable by all users."
  verify_bundle_permissions "$layout/Autospeak.app"
}

# The OS may still be closing files after ditto or the install-location check.
# Never force an eject or remove the mount directory while it is in use.
detach_test_image() {
  local delay
  for delay in 0.25 0.5 1; do
    if hdiutil detach -quiet "$1"; then return 0; fi
    sleep "$delay"
  done
  hdiutil detach -quiet "$1"
}

# Validate both a newly built image and one retrieved by a recipient. Keep the
# temporary mount independent of the build directory until it is detached.
verify_image() (
  local image="$1" mode="$2" architecture="$3" original="$4"
  local copied
  # macOS Bash 3.2 unwinds function locals before EXIT on an error. Keep the
  # trap's state in this subshell, distinct from the caller's build directory.
  verification_dir="$(mktemp -d)"
  verification_mount="$verification_dir/mounted"
  verification_attached=false
  detach_verification() {
    if ! detach_test_image "$verification_mount"; then
      printf 'Unmount the test image at %s before cleaning up %s.\n' "$verification_mount" "$verification_dir" >&2
      return 1
    fi
    verification_attached=false
  }
  cleanup() {
    if [[ "$verification_attached" == true ]]; then detach_verification || return 1; fi
    rm -rf "$verification_dir"
  }
  trap cleanup EXIT
  mkdir "$verification_mount"
  if [[ "$mode" == release ]]; then
    xcrun stapler validate "$image"
    verify_release_team "$image"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$image"
  fi
  hdiutil verify -quiet "$image"
  hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$verification_mount" "$image"
  verification_attached=true
  verify_image_layout "$verification_mount"
  if [[ "$mode" == release ]]; then
    verify_app "$verification_mount/Autospeak.app" "$mode" "$architecture"
  fi
  [[ "$("$verification_mount/Autospeak.app/Contents/MacOS/AutospeakApp" --check-install-location)" == move ]] \
    || fail "The mounted app would skip the installation guide."
  mkdir "$verification_dir/copied"
  copied="$verification_dir/copied/Autospeak.app"
  (umask 022; ditto "$verification_mount/Autospeak.app" "$copied")
  if ! detach_verification; then trap - EXIT; exit 1; fi
  if [[ -n "$original" ]]; then
    diff -qr --no-dereference "$original" "$copied" || fail "The installed files differ from the signed bundle."
  fi
  verify_app "$copied" "$mode" "$architecture"
  verify_bundle_permissions "$copied"
  [[ "$("$copied/Contents/MacOS/AutospeakApp" --check-install-location)" == ready ]] \
    || fail "The copied app would still ask to be installed."
  if [[ "$mode" == release ]]; then
    xcrun stapler validate "$copied"
    spctl --assess --type execute --verbose=2 "$copied"
    syspolicy_check distribution "$copied"
  fi
  # Check the isolated copy after detaching the disk image, with no development
  # library paths available. A successful run needs neither a model nor a login.
  env -i PATH=/usr/bin:/bin HOME="$verification_dir" TMPDIR="$verification_dir/" \
    "$copied/Contents/MacOS/AutospeakInference" --check-runtime </dev/null \
    || fail "Could not start the on-device runtime in the copied app."
  "$copied/Contents/MacOS/AutospeakApp" --simulate-render "$verification_dir/simulation" >"$verification_dir/render.json"
  [[ "$(find "$verification_dir/simulation" -name '*.png' -type f | wc -l | tr -d ' ')" == 9 ]] || fail "Incomplete visual simulation."
  printf 'Verified disk image, copied app, on-device runtime and offline simulation.\n'
)
