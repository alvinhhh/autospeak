#!/bin/bash
# SwiftPM's test runner has its own localization policy. Exercise the app plist
# with a small second bundle standing in for the System Settings extension.
set -euo pipefail
cd "$(dirname "$0")/../.."
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
app="$scratch/Autospeak.app/Contents"
resources="$scratch/Settings.bundle/Contents/Resources"
mkdir -p "$app/MacOS" "$resources/en.lproj" "$resources/fr.lproj"
cp scripts/packaging/Info.plist "$app/Info.plist"
plutil -replace CFBundleIdentifier -string test.autospeak.permissions "$app/Info.plist"
plutil -create xml1 "$resources/../Info.plist"
plutil -insert CFBundleDevelopmentRegion -string en "$resources/../Info.plist"
for language in en fr; do
  cat >"$resources/$language.lproj/Localizable.strings" <<STRINGS
"SCREEN_CAPTURE_HEADER" = "$language screen";
"SCREEN_CAPTURE" = "$language legacy screen";
"ACCESSIBILITY" = "$language control";
STRINGS
done

cat >"$scratch/main.swift" <<'SWIFT'
import Foundation

let language = CommandLine.arguments[1]
let settings = Bundle(path: CommandLine.arguments[2])!
let screen = PermissionPane.screenRecording(in: settings)
let control = PermissionPane.deviceControl(in: settings)
guard screen.name == language + " screen", control.name == language + " control",
      screen.titles.contains(language + " legacy screen"),
      !screen.titles.contains(control.name), !control.titles.contains(screen.name) else {
  FileHandle.standardError.write(Data("Incorrect permission titles for \(language).\n".utf8))
  exit(1)
}
SWIFT
swiftc -swift-version 6 Sources/AutospeakApp/UI/Setup/PermissionPane.swift "$scratch/main.swift" \
  -o "$app/MacOS/AutospeakApp"
for language in en fr; do
  "$app/MacOS/AutospeakApp" "$language" "$scratch/Settings.bundle" -AppleLanguages "($language)"
done
echo 'Passed localized permission title checks.'
