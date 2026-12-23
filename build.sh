#!/bin/bash
# 빌드해서 ~/Applications/SideDock.app 에 넣는다. APP 으로 다른 자리를 정할 수 있다.
set -euo pipefail
cd "$(dirname "$0")"
APP="${APP:-$HOME/Applications/SideDock.app}"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp AppIcon.icns "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.dongpark.sidedock</string>
<key>CFBundleName</key><string>SideDock</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleExecutable</key><string>SideDock</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1</string>
<key>LSUIElement</key><true/>
<key>LSMinimumSystemVersion</key><string>26.0</string>
</dict></plist>
P
plutil -replace CFBundleShortVersionString -string "$(plutil -extract version raw package.json)" "$APP/Contents/Info.plist"
swiftc -O -swift-version 5 -target arm64-apple-macosx26.0 main.swift -o "$APP/Contents/MacOS/SideDock"
# 고정된 인증서로 서명해야 다시 빌드해도 손쉬운 사용 권한이 유지된다. 인증서가 없으면 임시 서명을 쓴다.
SIGN="$HOME/.config/sidedock"
if [ -f "$SIGN/signing.keychain-db" ]; then
  security unlock-keychain -p "$(cat "$SIGN/keychain-password")" "$SIGN/signing.keychain-db"
  codesign --force --keychain "$SIGN/signing.keychain-db" --sign "SideDock Local Signing" "$APP"
else
  codesign --force --sign - "$APP"
fi
echo "$APP"
