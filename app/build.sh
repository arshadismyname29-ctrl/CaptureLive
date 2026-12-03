#!/bin/zsh
# Builds CaptureLive.app next to this folder (../CaptureLive.app). Needs Xcode or the Command Line Tools.
set -e
cd "${0:A:h}"
APP="../CaptureLive.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>CaptureLive</string>
  <key>CFBundleDisplayName</key><string>CaptureLive</string>
  <key>CFBundleIdentifier</key><string>io.github.arshadismyname29-ctrl.capturelive</string>
  <key>CFBundleExecutable</key><string>CaptureLive</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.games</string>
  <key>LSSupportsGameMode</key><true/>
  <key>NSCameraReactionEffectGesturesEnabledDefault</key><false/>
  <key>NSCameraUsageDescription</key><string>CaptureLive shows the picture from your capture card.</string>
</dict></plist>
PLIST
swiftc -O -o "$APP/Contents/MacOS/CaptureLive" main.swift \
  -framework Cocoa -framework AVFoundation -framework CoreMedia -framework MetalFX -framework ImageIO 2>&1 | grep -v "^$" || true
[[ -x "$APP/Contents/MacOS/CaptureLive" ]] || { echo "BUILD FAILED"; exit 1; }
codesign --force --sign - "$APP"
echo "Built: ${APP:A}"
