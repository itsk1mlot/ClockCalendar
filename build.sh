#!/bin/zsh
set -e
cd "${0:a:h}"
APP="시계 달력.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -target arm64-apple-macosx26.0 main.swift -o "$APP/Contents/MacOS/ClockCalendar"
cat > "$APP/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.clockcalendar</string>
<key>CFBundleName</key><string>시계 달력</string>
<key>CFBundleExecutable</key><string>ClockCalendar</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleDevelopmentRegion</key><string>ko</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>LSUIElement</key><true/>
<key>NSCalendarsFullAccessUsageDescription</key><string>일정이 있는 날짜에 캘린더 색깔 점을 표시하려고 일정을 읽습니다. 일정을 바꾸지는 않습니다.</string>
</dict></plist>
P
# 같은 인증서로 서명하면 다시 빌드해도 손쉬운 사용·캘린더 권한이 유지된다.
ID="ClockCalendar Local Signing"
if ! security find-certificate -c "$ID" >/dev/null 2>&1; then
  echo "서명 인증서가 없어 임시 서명을 씁니다. 권한을 다시 켜야 합니다."
  ID="-"
fi
codesign --force --sign "$ID" "$APP"
echo "완료: $APP"
