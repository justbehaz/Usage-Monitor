#!/bin/bash
# Builds "Usage Monitor.app" and Usage-Monitor.dmg in the build folder.
# Needs Xcode or its command line tools.
set -euo pipefail
cd "$(dirname "$0")"
app="build/Usage Monitor.app"
rm -rf build
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" build/dmg
cp Info.plist "$app/Contents/"
cp Resources/AppIcon.icns "$app/Contents/Resources/"

# One app for both Apple silicon and Intel Macs.
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -module-name UsageMonitor -file-prefix-map "$PWD=." \
    -target "$arch-apple-macos14.0" Sources/*.swift -o "build/$arch" &
done
wait
lipo -create build/arm64 build/x86_64 -output "$app/Contents/MacOS/Usage Monitor"
strip -S -x "$app/Contents/MacOS/Usage Monitor"
xattr -cr "$app"
codesign --force --sign - "$app"

cp -R "$app" build/dmg/
ln -s /Applications build/dmg/Applications
hdiutil create -quiet -volname "Usage Monitor" -srcfolder build/dmg -format UDZO build/Usage-Monitor.dmg
rm -rf build/dmg build/arm64 build/x86_64
echo "Built $app and build/Usage-Monitor.dmg"
