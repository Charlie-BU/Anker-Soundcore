#!/usr/bin/env bash
# Targeted fast verification suite (server unit tests + Swift 6 protocol/crypto/audio/sync/AI contracts + macOS & iOS builds)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

echo "==> [1/4] Server Bun unit tests"
(cd "$ROOT/server" && bun test)

echo "==> [2/4] Swift 6 strict-concurrency standalone contract suite"
OUT="$(mktemp -t soundbean_verify_XXXXXX)"
trap 'rm -f "$OUT"' EXIT
xcrun --sdk macosx swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -DSTANDALONE \
  "$ROOT"/SoundBean/Design/*.swift \
  "$ROOT"/SoundBean/Protocol/*.swift \
  "$ROOT"/SoundBean/Audio/*.swift \
  "$ROOT"/SoundBean/Transport/*.swift \
  "$ROOT"/SoundBean/Storage/*.swift \
  "$ROOT"/SoundBean/Cloud/*.swift \
  "$ROOT"/SoundBean/Intelligence/*.swift \
  "$ROOT"/Tests/ProtocolContracts.swift \
  -o "$OUT"
"$OUT"
rm -f "$OUT"

echo "==> [3/4] Generate Xcode project & build macOS app + run XCTest bundle"
(cd "$ROOT" && xcodegen generate --quiet)
xcodebuild \
  -project "$ROOT/SoundBean.xcodeproj" \
  -scheme SoundBeanMac \
  -configuration Debug \
  -destination "platform=macOS,arch=arm64" \
  -derivedDataPath "$ROOT/build/DerivedDataVerifyMac" \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=YES \
  test | awk '/Test Case|Executed |error:|BUILD (SUCCEEDED|FAILED)|TEST (SUCCEEDED|FAILED)/ {print}'

echo "==> [4/4] Build iOS app (generic/platform=iOS unsigned Release)"
xcodebuild \
  -project "$ROOT/SoundBean.xcodeproj" \
  -scheme SoundBean \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -derivedDataPath "$ROOT/build/DerivedDataVerifyIOS" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  build | awk '/error:|BUILD (SUCCEEDED|FAILED)/ {print}'

echo "==> ALL TARGETED VERIFICATIONS PASSED"
