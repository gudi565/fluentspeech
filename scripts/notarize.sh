#!/usr/bin/env bash
#
# 生产分发：release 构建 → 组装 .app → Developer ID 签名（Hardened Runtime）→ notarytool 公证 →
# stapler 装订 → spctl 校验。ARCHITECTURE.md §11.3。
#
# 这是把 .app 从「ad-hoc 本地能用」变成「别人下载双击就能跑（不被 Gatekeeper 拦）」的一步。
#
# ── 前置（一次性）────────────────────────────────────────────
#   1) Apple Developer 账号；「Developer ID Application」证书已导入钥匙串。
#   2) App Store Connect API key（Users and Access → Keys）：Key ID + Issuer ID + 下载 AuthKey_<KEYID>.p8。
#   3) 导出环境变量后再跑本脚本：
#        export SIGN_ID="Developer ID Application: 你的名字 (TEAMXXXX)"
#        export AC_API_KEY_ID="ABCDE12345"
#        export AC_API_ISSUER="00000000-0000-0000-0000-000000000000"
#        export AC_API_KEY_FILE="/绝对路径/AuthKey_ABCDE12345.p8"
#      （没有 ASC API key？也可用 Apple ID：
#        export AC_PROFILE="your@icloud.com"   # 或用 --apple-id/--password 组合，见下注释。）
#
# ── 用法 ────────────────────────────────────────────────────
#   scripts/notarize.sh                 # 全流程
#   scripts/notarize.sh skip-notarize   # 只签名不公证（快速本地验证签名链）
#
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
MODE="${1:-full}"

: "${SIGN_ID:?需要 SIGN_ID（'Developer ID Application: ...'）}"
ENT="$ROOT/entitlements/FluentSpeech.entitlements"
APP="$ROOT/build/FluentSpeech.app"
VERSION="${APP_VERSION:-0.2.0}"

echo "==> release 构建"
swift build -c release
BIN="$(swift build -c release --show-bin-path)/FluentSpeechApp"

echo "==> 组装 .app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/FluentSpeechApp"
[[ -f "$ROOT/Distribution/AppIcon.icns" ]] && cp "$ROOT/Distribution/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>流畅对话</string>
    <key>CFBundleDisplayName</key><string>流畅对话</string>
    <key>CFBundleIdentifier</key><string>com.fluentspeech.app</string>
    <key>CFBundleExecutable</key><string>FluentSpeechApp</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>LSUIElement</key><false/>
    <key>NSMicrophoneUsageDescription</key>
    <string>流畅对话需要麦克风来实时转写你的语音并分析表达。音频仅在本地处理。</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>流畅对话使用设备端语音识别转写你的表达（可选引擎，仅本地）。</string>
    <key>SUEnableAutomaticChecks</key><true/>
    <key>SUScheduledCheckInterval</key><integer>86400</integer>
    <key>SUFeedURL</key><string>https://YOUR_DOMAIN/fluentspeech/appcast.xml</string>
    <key>SUPublicEDKey</key><string>REPLACE_WITH_EDDSA_PUBKEY</string>
</dict>
</plist>
PLIST

echo "==> 签名: $SIGN_ID (Hardened Runtime + entitlements)"
# 不用 --deep：whisper.cpp 是静态链接进二进制的 XCFramework，无子框架需单独签。leaf-first。
codesign --force --options runtime --entitlements "$ENT" --sign "$SIGN_ID" "$APP"
codesign --verify --verbose=2 "$APP" 2>&1 | tail -3

if [[ "$MODE" == "skip-notarize" ]]; then
    echo; echo "✔ 签名完成（跳过公证）: $APP"; exit 0
fi

: "${AC_API_KEY_ID:?需要 AC_API_KEY_ID}"
: "${AC_API_ISSUER:?需要 AC_API_ISSUER}"
: "${AC_API_KEY_FILE:?需要 AC_API_KEY_FILE（AuthKey_<KEYID>.p8 路径）}"

echo "==> ditto 打包 zip（保 xattr/签名）"
cd "$ROOT/build"
rm -f FluentSpeech.zip
ditto -c -k --keepParent "$APP" FluentSpeech.zip

echo "==> 公证提交 + 等待（notarytool，可能数分钟）"
xcrun notarytool submit FluentSpeech.zip \
    --key "$AC_API_KEY_FILE" --key-id "$AC_API_KEY_ID" --issuer "$AC_API_ISSUER" \
    --wait

echo "==> Staple 公证票"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"

echo "==> Gatekeeper 校验（期望: source=Notarized Developer ID）"
spctl --assess --verbose=4 "$APP" || true

echo; echo "✔ 完成: $APP"
echo "分发: 把 build/FluentSpeech.app 打成 dmg/zip 上传 GitHub Release 即可。"
