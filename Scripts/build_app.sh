#!/bin/bash
# 打包选片工具为 .app
set -euo pipefail
cd "$(dirname "$0")/.."

echo "==> 编译 release 版本..."
swift build -c release --product PhotoCull

APP="dist/选片工具.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp .build/arm64-apple-macosx/release/PhotoCull "$APP/Contents/MacOS/PhotoCull"
cp Info.plist "$APP/Contents/Info.plist"
if [ -f "Resources/AppIcon.icns" ]; then
    cp "Resources/AppIcon.icns" "$APP/Contents/Resources/"
fi

# 本地 ad-hoc 签名，保证 Apple Silicon 正常运行
codesign --force --sign - "$APP" 2>/dev/null || true

echo "==> 完成：$(pwd)/$APP"
