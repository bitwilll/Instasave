#!/bin/bash
# Builds dist/Savebox.app: a release build, wrapped in an app bundle with its icon, and signed
# ad hoc so it runs on this Mac. Usage: Scripts/build-app.sh
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="1.0"
BUILD_NUMBER="$(date +%Y%m%d%H%M)"
APP="dist/Savebox.app"

echo "→ Building (release)…"
swift build -c release --product Savebox
BIN="$(swift build -c release --show-bin-path)/Savebox"

if [ ! -f build/AppIcon.icns ] || [ Scripts/make-icon.swift -nt build/AppIcon.icns ]; then
  echo "→ Drawing the icon…"
  mkdir -p build
  swift Scripts/make-icon.swift build/icon-1024.png > /dev/null
  ICONSET=build/AppIcon.iconset
  rm -rf "$ICONSET" && mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s build/icon-1024.png --out "$ICONSET/icon_${s}x${s}.png" > /dev/null
    sips -z $((s * 2)) $((s * 2)) build/icon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" > /dev/null
  done
  iconutil -c icns "$ICONSET" -o build/AppIcon.icns
fi

echo "→ Assembling $APP…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Savebox"
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Savebox</string>
  <key>CFBundleDisplayName</key><string>Savebox</string>
  <key>CFBundleIdentifier</key><string>local.savebox.app</string>
  <key>CFBundleExecutable</key><string>Savebox</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticTermination</key><false/>
  <key>NSHumanReadableCopyright</key><string>Backs up your own saved Instagram posts. Not affiliated with Instagram or Meta.</string>
</dict>
</plist>
PLIST

echo "→ Signing (ad hoc)…"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
echo "✓ $(pwd)/$APP"
