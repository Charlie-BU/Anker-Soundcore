#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

cd "$ROOT"
if command -v xcodegen >/dev/null 2>&1; then
  xcodegen generate --quiet
fi

echo "[1/2] 编译 macOS Release (SoundBeanMac)…"
xcodebuild \
  -project "$ROOT/SoundBean.xcodeproj" \
  -scheme SoundBeanMac \
  -configuration Release \
  -destination "platform=macOS" \
  -derivedDataPath "$ROOT/build/DerivedDataMac" \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=YES \
  build | awk '/SwiftCompile|SwiftDriver|CodeSign|error:|warning:|BUILD (SUCCEEDED|FAILED)/ {print}'

APP_SRC="$ROOT/build/DerivedDataMac/Build/Products/Release/SoundBean.app"
APP_DST="$HOME/Applications/SoundBean.app"
mkdir -p "$HOME/Applications"
rm -rf "$APP_DST"
cp -R "$APP_SRC" "$APP_DST"

echo "[2/2] 完成：$APP_DST"
