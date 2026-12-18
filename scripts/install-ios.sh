#!/usr/bin/env bash
# bash scripts/install-ios.sh: 使用本机 Personal Team 自动签名并覆盖安装到真机 iPhone（保留本地录音数据）
set -euo pipefail
umask 077

fail() { echo "停止：$*" >&2; exit 1; }
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
MODE="${1:-install}"
[[ $# -le 1 && ( "$MODE" == "install" || "$MODE" == "--renew" ) ]] || fail "用法：bash scripts/install-ios.sh 或 bash scripts/renew-iphone.sh"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
CONFIG="${SOUNDBEAN_PHONE_CONFIG:-$ROOT/.soundbean-iphone.local}"
[[ -r "$CONFIG" ]] || fail "请在 $CONFIG 写一行：TEAM_ID BUNDLE_ID DEVICE_UDID（空格分隔，已加入 .gitignore）"

read -r TEAM BUNDLE PHONE EXTRA < "$CONFIG" || fail "手机配置为空或缺少结尾换行"
[[ "$TEAM" =~ ^[A-Z0-9]{10}$ && "$BUNDLE" =~ ^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+$ && "$PHONE" =~ ^[A-Fa-f0-9-]{20,40}$ && -z "${EXTRA:-}" ]] || fail "请检查 $CONFIG 格式：TEAM_ID BUNDLE_ID DEVICE_UDID"

if command -v xcodegen >/dev/null 2>&1; then
  (cd "$ROOT" && xcodegen generate --quiet)
fi

STATE="$HOME/Library/Application Support/SoundBean-iOS/$TEAM-$BUNDLE-$PHONE"
mkdir -p "$STATE"

echo "[1/3] 检查 iPhone 连接与解锁状态 ($BUNDLE)…"
xcrun devicectl device info lockState --device "$PHONE" --timeout 20

echo "[2/3] 编译 iOS Release 并使用 Personal Team 自动签名…"
xcodebuild \
  -project "$ROOT/SoundBean.xcodeproj" \
  -scheme SoundBean \
  -configuration Release \
  -destination "platform=iOS,id=$PHONE" \
  -derivedDataPath "$STATE/DerivedData" \
  -allowProvisioningUpdates \
  CODE_SIGN_STYLE=Automatic \
  DEVELOPMENT_TEAM="$TEAM" \
  SOUNDBEAN_APP_ID="$BUNDLE" \
  build 2>&1 | tee "$STATE/build.log" | awk '/SwiftCompile|SwiftDriver|CodeSign |error:|BUILD (SUCCEEDED|FAILED)/ {print substr($0,1,150); fflush()}' || fail "编译失败，日志见 $STATE/build.log"

APP="$STATE/DerivedData/Build/Products/Release-iphoneos/SoundBean.app"
codesign --verify --deep --strict "$APP"

echo "[3/3] 覆盖安装并启动 SoundBean（不卸载旧容器）…"
xcrun devicectl device install app --device "$PHONE" --timeout 120 "$APP"
xcrun devicectl device process launch --terminate-existing --device "$PHONE" --timeout 30 "$BUNDLE" || echo "已安装完成，请解锁屏幕手动打开安克录音豆。"
echo "完成：安克录音豆已安装至 iPhone。"
