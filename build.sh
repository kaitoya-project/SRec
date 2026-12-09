#!/bin/zsh
set -e
cd "$(dirname "$0")"

SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX14.5.sdk
APP=build/SRec.app
ARCHS=(x86_64 arm64)

rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/obj

for a in $ARCHS; do
  echo "コンパイル: $a"
  swiftc -O -parse-as-library -sdk "$SDK" -target "$a-apple-macos14.0" \
    -o "build/obj/SRec-$a" SRec.swift
done

lipo -create build/obj/SRec-x86_64 build/obj/SRec-arm64 \
  -output "$APP/Contents/MacOS/SRec"
chmod +x "$APP/Contents/MacOS/SRec"

if [ -f AppIcon.icns ]; then
  cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
fi

if [ -d vendor/ytdlp ]; then
  cp -R vendor/ytdlp "$APP/Contents/Resources/ytdlp"
  chmod +x "$APP/Contents/Resources/ytdlp/yt-dlp_macos"
  codesign --force -s - "$APP/Contents/Resources/ytdlp/yt-dlp_macos" 2>/dev/null || true
fi

if [ -f vendor/ffmpeg ]; then
  cp vendor/ffmpeg "$APP/Contents/Resources/ffmpeg"
  chmod +x "$APP/Contents/Resources/ffmpeg"
  codesign --force -s - "$APP/Contents/Resources/ffmpeg" 2>/dev/null || true
fi

for f in LICENSE-yt-dlp.txt LICENSE-ffmpeg.txt LICENSE-python.txt SOURCES.txt; do
  if [ -f "vendor/$f" ]; then
    cp "vendor/$f" "$APP/Contents/Resources/"
  fi
done

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>SRec</string>
  <key>CFBundleDisplayName</key><string>SRec</string>
  <key>CFBundleExecutable</key><string>SRec</string>
  <key>CFBundleIdentifier</key><string>com.local.srec</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleDevelopmentRegion</key><string>ja</string>
  <key>CFBundleLocalizations</key>
  <array>
    <string>ja</string>
    <string>en</string>
  </array>
  <key>CFBundleAllowMixedLocalizations</key><true/>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

xattr -cr "$APP"
codesign --force --deep -s - "$APP" 2>/dev/null || true

echo "本体: $(lipo -archs "$APP/Contents/MacOS/SRec")"
[ -f "$APP/Contents/Resources/ffmpeg" ] && echo "ffmpeg: $(lipo -archs "$APP/Contents/Resources/ffmpeg" 2>/dev/null || echo 解析不可)"
[ -f "$APP/Contents/Resources/ytdlp/yt-dlp_macos" ] && echo "yt-dlp: $(lipo -archs "$APP/Contents/Resources/ytdlp/yt-dlp_macos" 2>/dev/null || echo 解析不可)"
echo "ビルド完了: $APP"