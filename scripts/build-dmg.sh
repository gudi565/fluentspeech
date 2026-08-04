#!/usr/bin/env bash
#
# 出可分发的 DMG（带 /Applications 软链，拖拽安装）。ARCHITECTURE.md §11.3。
#
# 用法:
#   scripts/build-dmg.sh                 # release 构建 + ad-hoc 签名 .app → DMG（本地/内测）
#   scripts/build-dmg.sh --signed        # 用已签名/公证的 build/FluentSpeech.app 直接打 DMG（不重建）；
#                                        # 若 SIGN_ID 等环境变量就绪，会对 DMG 签名+公证+staple
#
# 典型发布流: 先 scripts/notarize.sh（出公证版 .app），再 scripts/build-dmg.sh --signed。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
SIGNED=0
[[ "${1:-}" == "--signed" ]] && SIGNED=1

APP="$ROOT/build/FluentSpeech.app"

if [[ $SIGNED -eq 0 ]]; then
  echo "==> release 构建 + ad-hoc 签名 .app"
  bash "$ROOT/scripts/build-app.sh" release
elif [[ ! -d "$APP" ]]; then
  echo "✗ --signed 需要先有 build/FluentSpeech.app（先跑 scripts/notarize.sh）" >&2
  exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null || echo 0.1)"
DMG="$ROOT/build/FluentSpeech-${VERSION}.dmg"
STAGING="$(mktemp -d -t fsdmg)"
trap 'rm -rf "$STAGING"' EXIT

echo "==> 准备 DMG 内容（带 /Applications 软链）"
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"

echo "==> hdiutil 生成 DMG"
rm -f "$DMG"
hdiutil create -volname "流畅对话" -srcfolder "$STAGING" -ov -fs HFS+ "$DMG" >/dev/null

# 可选：对 DMG 本体签名 + 公证（要求 .app 已公证且凭证就绪）
if [[ $SIGNED -eq 1 && -n "${SIGN_ID:-}" && -n "${AC_API_KEY_ID:-}" && -n "${AC_API_ISSUER:-}" && -n "${AC_API_KEY_FILE:-}" ]]; then
  echo "==> 签名 + 公证 DMG 本体"
  codesign --force --sign "$SIGN_ID" "$DMG"
  xcrun notarytool submit "$DMG" --key "$AC_API_KEY_FILE" --key-id "$AC_API_KEY_ID" --issuer "$AC_API_ISSUER --wait" 2>/dev/null \
    || xcrun notarytool submit "$DMG" --key "$AC_API_KEY_FILE" --key-id "$AC_API_KEY_ID" --issuer "$AC_API_ISSUER" --wait
  xcrun stapler staple "$DMG"
fi

echo; echo "✔ DMG: $DMG"
echo "  打开查看: open \"$ROOT/build\""
