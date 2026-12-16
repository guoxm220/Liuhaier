#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
stage=$(mktemp -d /tmp/liuhaier-build.XXXXXX)
app="$stage/刘海儿.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
swiftc -swift-version 5 -O -target "$(uname -m)-apple-macosx14.0" Sources/*.swift -o "$app/Contents/MacOS/Liuhaier"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Liuhaier</string>
<key>CFBundleIdentifier</key><string>local.simon.liuhaier</string>
<key>CFBundleName</key><string>刘海儿</string>
<key>CFBundleDisplayName</key><string>刘海儿</string>
<key>CFBundleIconFile</key><string>AppIcon.icns</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.6.4</string>
<key>CFBundleVersion</key><string>12</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSRemindersFullAccessUsageDescription</key><string>读取你选定的提醒事项清单，并同步你在刘海儿新增、勾选或删除的待办。</string>
<key>NSRemindersUsageDescription</key><string>同步你在刘海儿中选择的提醒事项清单。</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
"$app/Contents/MacOS/Liuhaier" --check-fixtures
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
ditto -c -k --keepParent --norsrc --noextattr "$app" "$PWD/build/刘海儿.zip"
unzip -tq "$PWD/build/刘海儿.zip"
printf '%s\n' "$app"
