#!/usr/bin/env bash
#
# 打包成正经 .app(带 Info.plist 用途说明 + ad-hoc 签名),这样 macOS 才会弹麦克风/语音授权。
# `swift run` 跑的是裸二进制、无 Info.plist → 系统静默拒麦克风、不弹窗(本脚本解决这个)。
#
# 用法:
#   scripts/build-app.sh            # debug 构建(快,调试用)
#   scripts/build-app.sh release    # release 构建
# 然后: open build/FluentSpeech.app
#
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
CONFIG="${1:-debug}"

# Intel 支持：whisper XCFramework 有 x86_64 切片时 → 构建 universal 二进制（一个 DMG 同时支持 Apple Silicon + Intel）。
# 产出 universal XCFramework 的方法（需 cmake）：
#   WHISPER_BUILD_INTEL=1 scripts/build-whisper-xcframework.sh
LIB="$ROOT/Vendor/whisper.xcframework/macos-arm64/libwhisper.a"
ARCH_FLAGS=()
if [[ -f "$LIB" ]] && lipo -info "$LIB" 2>/dev/null | grep -q "x86_64"; then
  ARCH_FLAGS=(--arch arm64 --arch x86_64)
  echo "==> swift build -c $CONFIG (universal: arm64 + x86_64)"
else
  ARCH_FLAGS=()
  echo "==> swift build -c $CONFIG (arm64 only — 跑 WHISPER_BUILD_INTEL=1 scripts/build-whisper-xcframework.sh 可加 Intel)"
fi
# bash 3.2 (macOS default) + `set -u` treats an EMPTY array expansion as unbound, so guard with
# the element count rather than expanding `"${ARCH_FLAGS[@]}"` unconditionally.
if ((${#ARCH_FLAGS[@]})); then
  swift build -c "$CONFIG" "${ARCH_FLAGS[@]}"
  BIN_PATH="$(swift build -c "$CONFIG" "${ARCH_FLAGS[@]}" --show-bin-path)/FluentSpeechApp"
else
  swift build -c "$CONFIG"
  BIN_PATH="$(swift build -c "$CONFIG" --show-bin-path)/FluentSpeechApp"
fi
APP="$ROOT/build/FluentSpeech.app"

echo "==> 组装 .app 包"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_PATH" "$APP/Contents/MacOS/FluentSpeechApp"
# App 图标（没有就跳过；先跑 scripts/build-icon.sh 生成）
[[ -f "$ROOT/Distribution/AppIcon.icns" ]] && cp "$ROOT/Distribution/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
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
    <key>CFBundleShortVersionString</key><string>0.2.0</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>LSUIElement</key><false/>
    <key>NSMicrophoneUsageDescription</key>
    <string>流畅对话需要麦克风来实时转写你的语音并分析表达。音频仅在本地处理。</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>流畅对话使用设备端语音识别转写你的表达（可选引擎，仅本地）。</string>
    <key>NSAppTransportSecurity</key>
    <dict><key>NSAllowsArbitraryLoads</key><true/></dict>
    <key>SUEnableAutomaticChecks</key><true/>
    <key>SUScheduledCheckInterval</key><integer>86400</integer>
    <key>SUFeedURL</key><string>https://YOUR_DOMAIN/fluentspeech/appcast.xml</string>
    <key>SUPublicEDKey</key><string>REPLACE_WITH_EDDSA_PUBKEY</string>
</dict>
</plist>
PLIST

echo "==> ad-hoc 签名(本地开发用,无 Developer ID)"
codesign --force --sign - "$APP"
codesign --verify --verbose=1 "$APP" 2>&1 | tail -2

echo
echo "✔ 完成: $APP"
echo
echo "启动:  open \"$APP\""
echo "首次若被 Gatekeeper 拦:在 Finder 里右键该 App → 打开;或 系统设置 → 隐私与安全性 → 仍要打开。"
echo "麦克风授权:首次点「开始」会弹系统授权窗,允许即可。"
