#!/bin/zsh
# Packages build/Paired.app into a drag-to-Applications disk image.
set -e
cd "${0:h}"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" build/Paired.app/Contents/Info.plist)
STAGE=$(mktemp -d)
cp -R build/Paired.app "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "build/Paired-$VERSION.dmg"
hdiutil create -volname "Paired" -srcfolder "$STAGE" -ov -format UDZO "build/Paired-$VERSION.dmg" >/dev/null
rm -rf "$STAGE"
shasum -a 256 "build/Paired-$VERSION.dmg"
