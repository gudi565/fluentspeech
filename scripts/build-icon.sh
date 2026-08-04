#!/usr/bin/env bash
#
# 生成 AppIcon.icns（程序化绘制 1024 母图 → iconset → iconutil）。ARCHITECTURE.md §11.
#
# 用法: scripts/build-icon.sh
# 产物: Distribution/AppIcon.icns（被 build-app.sh / notarize.sh 拷进 .app/Contents/Resources）
#
# 想换成设计师出的图标:把 1024×1024 PNG 放到 distribution/icon-master.png，然后改本脚本
# 直接用它（而非程序化绘制）。或直接拿现成 .icns 替换 Distribution/AppIcon.icns。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "==> 绘制 iconset"
swift scripts/gen-icon.swift "Distribution/AppIcon.iconset"

echo "==> iconutil → AppIcon.icns"
iconutil -c icns "Distribution/AppIcon.iconset" -o "Distribution/AppIcon.icns"

echo "✔ Distribution/AppIcon.icns"
file "Distribution/AppIcon.icns"
