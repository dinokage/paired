#!/bin/zsh
# Builds Paired.app into ./build. Usage: ./build.sh [--install]
set -e
cd "${0:h}"
VERSION="1.2.0"
APP="build/Paired.app"
rm -rf "$APP"
mkdir -p build/icon.iconset "$APP/Contents/MacOS" "$APP/Contents/Resources"
# Apple silicon, runs on macOS 12 Monterey and later. (Without an explicit target the compiler would mark
# the app for this Mac's own macOS version, and it wouldn't open on anything older.)
swiftc -O -swift-version 5 -target arm64-apple-macos12.0 main.swift companion.swift callui.swift dialer.swift onboarding.swift updater.swift phone.swift unlock.swift appicons.swift hotkeys.swift \
  -o "$APP/Contents/MacOS/Paired"
swift icon.swift
for s in 16 32 128 256 512; do
  sips -z $s $s build/icon.png --out build/icon.iconset/icon_${s}x${s}.png >/dev/null
  sips -z $((s*2)) $((s*2)) build/icon.png --out build/icon.iconset/icon_${s}x${s}@2x.png >/dev/null
done
iconutil -c icns build/icon.iconset -o "$APP/Contents/Resources/icon.icns"
cp relay/paired-relay.dex "$APP/Contents/Resources/"   # phone-side helpers, built by relay/build.sh
# Template for the per-app notifier apps (see appicons.swift, notifier.swift).
swiftc -O -swift-version 5 -target arm64-apple-macos12.0 notifier.swift -o "$APP/Contents/Resources/PairedNotifier"
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Paired</string>
<key>CFBundleDisplayName</key><string>Paired</string>
<key>CFBundleIdentifier</key><string>io.github.mr-robot6967.paired</string>
<key>CFBundleExecutable</key><string>Paired</string>
<key>CFBundleIconFile</key><string>icon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>LSMinimumSystemVersion</key><string>12.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>CFBundleURLTypes</key><array><dict>
  <key>CFBundleURLName</key><string>Phone calls and texts</string>
  <key>CFBundleURLSchemes</key><array><string>tel</string><string>telprompt</string><string>sms</string></array>
</dict></array>
<key>NSBluetoothAlwaysUsageDescription</key><string>To check your phone is nearby before connecting to it.</string>
<key>NSAppleEventsUsageDescription</key><string>To open the page you're viewing on your phone.</string>
</dict></plist>
P
# Sign with the stable "Paired Code Signing" identity when this Mac has it, so macOS keeps recognising Paired
# across builds and updates (Keychain "Always Allow" then sticks). Otherwise fall back to ad-hoc signing.
if security find-certificate -c "Paired Code Signing" >/dev/null 2>&1; then
  codesign --force --deep -s "Paired Code Signing" --identifier io.github.mr-robot6967.paired "$APP"
else
  codesign --force --deep -s - "$APP"
fi
echo "built $APP ($VERSION)"
if [[ "$1" == "--install" ]]; then
  rm -rf /Applications/Paired.app && cp -R "$APP" /Applications/ && echo "installed /Applications/Paired.app"
fi
