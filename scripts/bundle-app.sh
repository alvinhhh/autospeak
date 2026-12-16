#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Autospeak"
APP_BUNDLE="$ROOT_DIR/dist/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
INSTALL_TO_APPS=false

if [[ "${1:-}" == "--install" ]]; then
  INSTALL_TO_APPS=true
fi

cd "$ROOT_DIR"
swift build -c release --product AutospeakApp -Xswiftc -Osize -Xlinker -dead_strip
if [[ "$(uname -m)" == "arm64" ]]; then
  swift build --package-path LocalModel -c release --product AutospeakInference \
    -Xswiftc -Osize -Xlinker -dead_strip -Xlinker -rpath -Xlinker '@executable_path/../Frameworks'
fi

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$ROOT_DIR/.build/release/AutospeakApp" "$MACOS_DIR/AutospeakApp"
strip -S -x "$MACOS_DIR/AutospeakApp"
chmod 755 "$MACOS_DIR/AutospeakApp"
printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

# Generate native macOS AppIcon.icns matching assets/icon.svg
ICONSET_DIR="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"
swift - "$ICONSET_DIR" <<'SWIFT'
import AppKit
let outDir = CommandLine.arguments[1]
let specs: [(String, Int)] = [
  ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
  ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
  ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
  ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
  ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024)
]
for (name, px) in specs {
  let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  rep.size = NSSize(width: px, height: px)
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
  let s = CGFloat(px)
  let rect = NSRect(x: s * 0.06, y: s * 0.06, width: s * 0.88, height: s * 0.88)
  NSColor(srgbRed: 124/255, green: 58/255, blue: 237/255, alpha: 1).setFill()
  NSBezierPath(roundedRect: rect, xRadius: s * 0.22, yRadius: s * 0.22).fill()
  let font = NSFont.systemFont(ofSize: s * 0.50, weight: .semibold)
  let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
  let str = NSAttributedString(string: "A", attributes: attrs)
  let sz = str.size()
  str.draw(at: NSPoint(x: (s - sz.width) / 2, y: (s - sz.height) / 2))
  NSGraphicsContext.restoreGraphicsState()
  try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: outDir + "/" + name))
}
SWIFT
iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"
rm -rf "$(dirname "$ICONSET_DIR")"

cat > "$CONTENTS_DIR/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>AutospeakApp</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.alvin.autospeak</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Autospeak</string>
    <key>CFBundleDisplayName</key>
    <string>Autospeak</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.5.0</string>
    <key>CFBundleVersion</key>
    <string>11</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Autospeak samples the active chat window to position suggestions and read visible text when needed. Chat text goes to the selected model. More Details can also include an image if enabled.</string>
</dict>
</plist>
PLIST

# The designated requirement must stay stable across installs for macOS privacy grants.
identity="$(security find-identity -v -p codesigning | awk '/"Apple Development:/ && !found {print $2; found=1}')"
if [[ -z "$identity" ]]; then
  echo "Apple Development identity unavailable. Using an ad-hoc signature." >&2
  identity=-
fi
if [[ "$(uname -m)" == "arm64" ]]; then
  local_bin="$ROOT_DIR/LocalModel/.build/release"
  framework="$CONTENTS_DIR/Frameworks/llama.framework"
  helper="$MACOS_DIR/AutospeakInference"
  mkdir -p "$CONTENTS_DIR/Frameworks"
  ditto "$local_bin/llama.framework" "$framework"
  # ditto can preserve all slices of a signed universal framework.
  runtime="$framework/Versions/A/llama"
  if [[ "$(xcrun lipo -archs "$runtime")" != "arm64" ]]; then
    xcrun lipo -thin arm64 "$local_bin/llama.framework/llama" -output "$runtime"
  fi
  test "$(xcrun lipo -archs "$runtime")" = "arm64"
  # Strip local symbols before signing. Keep the exported framework API.
  codesign --remove-signature "$runtime"
  strip -S -x "$runtime"
  # The runtime needs the binary and resources only.
  rm -rf "$framework/Headers" "$framework/Modules" "$framework/Versions/A/Headers" "$framework/Versions/A/Modules"
  cp "$local_bin/AutospeakInference" "$helper"
  strip -S -x "$helper"
  ditto "$ROOT_DIR/LocalModel/Licenses" "$RESOURCES_DIR/Licenses"
  codesign --force --sign "$identity" "$framework"
  codesign --force --options runtime --sign "$identity" "$helper"
fi
codesign --force --sign "$identity" "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"
echo "Built and signed: $APP_BUNDLE"

if [[ "$INSTALL_TO_APPS" == "true" ]]; then
  TARGET="/Applications/${APP_NAME}.app"
  rm -rf "$TARGET"
  ditto "$APP_BUNDLE" "$TARGET"
  codesign --verify --deep --strict "$TARGET"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$TARGET"
  echo "Installed and registered: $TARGET"
fi
