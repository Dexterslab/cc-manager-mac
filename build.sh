#!/bin/zsh
# Builds CCManager.app next to this script. Usage: ./build.sh [output folder]
set -e
here=${0:A:h}
out=${1:-$here/build}
app=$out/CCManager.app
rm -rf $app
mkdir -p $app/Contents/MacOS $app/Contents/Resources
cp $here/icon/AppIcon.icns $app/Contents/Resources/AppIcon.icns
swiftc -O $here/main.swift -o $app/Contents/MacOS/CCManager
cat > $app/Contents/Info.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>CCManager</string>
  <key>CFBundleDisplayName</key><string>CC Manager</string>
  <key>CFBundleIdentifier</key><string>local.ccmanager</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleExecutable</key><string>CCManager</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
codesign --force --sign - $app
echo "built $app"
