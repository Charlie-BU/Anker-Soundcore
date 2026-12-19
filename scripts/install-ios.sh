#!/usr/bin/env bash
# bash scripts/install-ios.sh: 使用本机 Apple Personal Team 自动签名并通过有线或同一局域网无线覆盖安装至真机 iPhone（保留本地录音容器）
# bash scripts/renew-iphone.sh: 使用本机上次成功安装的源码快照续签 7 天描述文件，不掺入未完成的本地改动
set -euo pipefail
umask 077

fail() { echo "停止：$*" >&2; exit 1; }
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
MODE="${1:-install}"
[[ $# -le 1 && ( "$MODE" == "install" || "$MODE" == "--renew" ) ]] || fail "用法：bash scripts/install-ios.sh 或 bash scripts/renew-iphone.sh"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
CONFIG="${SOUNDBEAN_PHONE_CONFIG:-$ROOT/.soundbean-iphone.local}"
[[ -r "$CONFIG" ]] || fail "请在 $CONFIG 写一行：TEAM_ID BUNDLE_ID DEVICE_UDID（空格分隔，已加入 .gitignore）"

TEAM=""; BUNDLE=""; PHONE=""; EXTRA=""
read -r TEAM BUNDLE PHONE EXTRA < "$CONFIG" || [[ -n "$TEAM" ]] || fail "手机配置为空"
[[ ! "${PHONE:-}" =~ ^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$ ]] || fail "检测到 CoreDevice UUID ($PHONE)，请填写硬件 UDID（例如 00008150-...，可用 xcrun devicectl list devices 查看）"
[[ "$TEAM" =~ ^[A-Z0-9]{10}$ && "$BUNDLE" =~ ^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+$ && "$PHONE" =~ ^[A-Fa-f0-9-]{20,40}$ && -z "${EXTRA:-}" ]] || fail "请检查 $CONFIG 格式：TEAM_ID BUNDLE_ID DEVICE_UDID"

STATE="$HOME/Library/Application Support/SoundBean-iOS/$TEAM-$BUNDLE-$PHONE"
mkdir -p "$STATE"

if [[ "$MODE" == "--renew" ]]; then
  [[ -s "$STATE/installed.tar" && -s "$STATE/expiry" ]] || fail "没有上次安装快照记录，请先执行 bash scripts/install-ios.sh"
  echo "续签模式：使用本机上次成功安装快照，不使用当前工作区未归档改动。"
fi

echo "[1/4] 检查 iPhone 局域网/有线可达性与状态 ($BUNDLE)…"
xcrun devicectl device info lockState --device "$PHONE" --timeout 20

WORK=""
mkdir "$STATE/running" || fail "已有安装任务正在运行；若上次异常中断，请确认后执行 rmdir '$STATE/running'"
cleanup() {
  if [[ -n "$WORK" && -d "$WORK" ]]; then
    rm -rf -- "$WORK"
  fi
  rmdir "$STATE/running" 2>/dev/null || true
}
trap cleanup EXIT
WORK="$(mktemp -d "$STATE/run.XXXXXXXX")"

mkdir "$WORK/src"
if [[ "$MODE" == "install" ]]; then
  if command -v xcodegen >/dev/null 2>&1; then
    (cd "$ROOT" && xcodegen generate --quiet)
  fi
  COPYFILE_DISABLE=1 tar -C "$ROOT" \
    --exclude='./.git' \
    --exclude='./.build' \
    --exclude='./DerivedData' \
    --exclude='./build' \
    --exclude='./server' \
    --exclude='./dist' \
    --exclude='xcuserdata' \
    --exclude='*.xcuserdata' \
    --exclude='*.local' \
    --exclude='*.local.json' \
    --exclude='*.local.xcconfig' \
    --exclude='.env' \
    --exclude='.env.*' \
    --exclude='cloud_session.json' \
    --exclude='*btsnoop*' \
    --exclude='*.cfa' \
    --exclude='*.pklg' \
    --exclude='*.log' \
    -cf "$WORK/source.tar" .
  SOURCE_TAR="$WORK/source.tar"
else
  SOURCE_TAR="$STATE/installed.tar"
fi
tar -xf "$SOURCE_TAR" -C "$WORK/src"

APP="$STATE/DerivedData/Build/Products/Release-iphoneos/SoundBean.app"
rm -rf -- "$APP"

echo "[2/4] Release 编译及 Personal Team 自动签名（完整日志：$STATE/build.log）…"
xcodebuild \
  -project "$WORK/src/SoundBean.xcodeproj" \
  -scheme SoundBean \
  -configuration Release \
  -destination "platform=iOS,id=$PHONE" \
  -derivedDataPath "$STATE/DerivedData" \
  -jobs 4 \
  -disableAutomaticPackageResolution \
  -allowProvisioningUpdates \
  CODE_SIGN_STYLE=Automatic \
  DEVELOPMENT_TEAM="$TEAM" \
  SOUNDBEAN_APP_ID="$BUNDLE" \
  build 2>&1 | tee "$STATE/build.log" | awk '/SwiftCompile|SwiftDriver|CodeSign |error:|BUILD (SUCCEEDED|FAILED)/ {print substr($0,1,150); fflush()}' || fail "编译或签名失败，请查看 $STATE/build.log"

echo "[3/4] 校验代码签名、包标识、设备授权与描述文件有效期…"
codesign --verify --deep --strict "$APP"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")" == "$BUNDLE" ]] || fail "应用 Bundle ID 不匹配"

security cms -D -i "$APP/embedded.mobileprovision" > "$WORK/profile.plist"
python3 -I - "$WORK/profile.plist" "$TEAM" "$BUNDLE" "$PHONE" "$WORK/expiry" <<'PY'
import datetime, pathlib, plistlib, sys, time
profile, team, bundle, phone, target = sys.argv[1:]
p = plistlib.loads(pathlib.Path(profile).read_bytes())
devices = {str(d).lower() for d in p.get("ProvisionedDevices", [])}
app_id = p.get("Entitlements", {}).get("application-identifier")
if phone.lower() not in devices or app_id != f"{team}.{bundle}":
    sys.exit("描述文件与目标 iPhone UDID 或应用标识不匹配")
expiry = p["ExpirationDate"].replace(tzinfo=datetime.timezone.utc)
print("描述文件有效期至：", expiry.astimezone().isoformat())
if expiry.timestamp() <= time.time():
    sys.exit("描述文件已过期，请检查 Xcode -> Settings -> Accounts 中的 Apple 账号状态")
pathlib.Path(target).write_text(str(int(expiry.timestamp())) + "\n")
PY

if [[ "$MODE" == "--renew" ]]; then
  OLD_EXPIRY="$(cat "$STATE/expiry")"
  NEW_EXPIRY="$(cat "$WORK/expiry")"
  [[ "$OLD_EXPIRY" =~ ^[0-9]+$ ]] || fail "旧有效期记录损坏"
  (( NEW_EXPIRY > OLD_EXPIRY )) || fail "Xcode 尚未顺延免费描述文件有效期（未覆盖手机）；请在临近到期时重试。"
fi

echo "[4/4] 通过 CoreDevice 无线/有线覆盖安装并启动（不卸载旧 App 数据）…"
xcrun devicectl device install app --device "$PHONE" --timeout 120 "$APP"
if [[ "$MODE" == "install" ]]; then
  mv "$WORK/source.tar" "$STATE/installed.tar"
fi
mv "$WORK/expiry" "$STATE/expiry"

if xcrun devicectl device process launch --terminate-existing --device "$PHONE" --timeout 30 "$BUNDLE"; then
  echo "完成：安克录音豆（SoundBean）已安装并在 iPhone 上启动。"
else
  echo "完成：安克录音豆已安装至 iPhone（若当前手机锁屏，请解锁后点击桌面图标打开；首次安装个人证书如提示未受信任，请前往「设置 -> 通用 -> VPN 与设备管理」信任开发者证书）。"
fi
