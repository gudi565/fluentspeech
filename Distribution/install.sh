#!/usr/bin/env bash
#
# 一行安装「流畅对话」(免费发布版 · ad-hoc 签名 · 免 Apple 公证)。
# 流程：从 GitHub Release 取最新 DMG → 挂载 → 拷到 /Applications → 剥离 Gatekeeper 隔离属性。
#
# 让别人跑:
#   curl -fsSL https://raw.githubusercontent.com/gudi565/fluentspeech/main/Distribution/install.sh | bash
# 或把本文件下载为 install.command 双击(自动在终端运行)。
#
set -euo pipefail

# ↓↓↓ 发布前改成你的 GitHub 仓库（用户名/仓库名）↓↓↓
OWNER_REPO="gudi565/fluentspeech"

# ── 0. 环境检查 ──────────────────────────────────────────
arch="$(uname -m)"
if [[ "$arch" != "arm64" ]]; then
  echo "⚠️  当前构建仅支持 Apple Silicon（arm64）。你的 Mac 是 $arch。" >&2
  echo "    可改用源码构建（见仓库 README），或等 Intel/universal 版本。" >&2
  exit 1
fi
command -v curl  >/dev/null || { echo "✗ 需要 curl";  exit 1; }
command -v hdiutil >/dev/null || { echo "✗ 需要 hdiutil（仅 macOS）"; exit 1; }

# ── 1. 取最新 Release 的 DMG 地址 ────────────────────────
echo "==> 查询 $OWNER_REPO 最新 Release"
api="https://api.github.com/repos/$OWNER_REPO/releases/latest"
dmg_url="$(curl -fsSL "$api" \
  | grep -oE '"browser_download_url":[[:space:]]*"[^"]+\.dmg"' \
  | head -1 \
  | sed -E 's/.*"([^"]+)"$/\1/')"
if [[ -z "$dmg_url" ]]; then
  echo "✗ 没找到 DMG。检查 $OWNER_REPO 是否已发布 Release（含 .dmg 资产）。" >&2
  exit 1
fi
echo "  → $dmg_url"

# ── 2. 下载（直连失败/慢 → 自动转国内镜像）──────────────
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
dmg="$tmp/FluentSpeech.dmg"

# GitHub 直连在国内常被限速。这几个公共代理可加速 GitHub 下载（Aug 2026 常用；任一可达即可）。
# 直连优先，失败再依次试镜像。无需用户配置。
GH_PROXIES=("https://mirror.ghproxy.com/" "https://ghproxy.net/" "https://gh-proxy.com/")

fetch() {   # fetch <full-github-url> <out-file>   返回 0 = 成功
  local url="$1" out="$2"
  for prefix in "" "${GH_PROXIES[@]}"; do
    local u="${prefix}${url}"
    if [[ -z "$prefix" ]]; then echo "  · 直连 GitHub"; else echo "  · 镜像 ${prefix}"; fi
    if curl -fSL --connect-timeout 12 --max-time 300 "$u" -o "$out" 2>/dev/null && [[ -s "$out" ]]; then
      return 0
    fi
  done
  return 1
}

echo "==> 下载 DMG"
if ! fetch "$dmg_url" "$dmg"; then
  echo "✗ 所有下载源失败（直连 + 3 个国内镜像）。可手动从 Release 页下载后拖进 /Applications。" >&2
  exit 1
fi
ls -lh "$dmg" | awk '{print "  下载完成:", $5}'

# ── 3. 挂载、定位 .app ───────────────────────────────────
mount="/tmp/fs_install_$$"
hdiutil attach "$dmg" -nobrowse -mountpoint "$mount" >/dev/null
app_src="$(find "$mount" -maxdepth 2 -name 'FluentSpeech.app' -print -quit 2>/dev/null || true)"
if [[ -z "$app_src" ]]; then
  hdiutil detach "$mount" >/dev/null 2>&1 || true
  echo "✗ DMG 内未找到 FluentSpeech.app" >&2; exit 1
fi

# ── 4. 拷到 /Applications（必要时 sudo）──────────────────
dest="/Applications/FluentSpeech.app"
echo "==> 安装到 $dest"
if [[ -d "$dest" ]]; then rm -rf "$dest"; fi
if ! cp -R "$app_src" "$dest" 2>/dev/null; then
  echo "  /Applications 需要管理员权限，请输入密码："
  sudo cp -R "$app_src" "$dest"
fi
hdiutil detach "$mount" >/dev/null 2>&1 || true

# ── 5. 剥离 Gatekeeper 隔离属性（ad-hoc 签名免公证的关键一步）──
echo "==> 剥离隔离属性 (xattr -cr)"
xattr -cr "$dest" 2>/dev/null || sudo xattr -cr "$dest"

echo
echo "✔ 安装完成！打开方式："
echo "    open -a FluentSpeech   （或从启动台/访达打开）"
echo
echo "首次若仍提示「无法验证开发者」：访达里右键 FluentSpeech.app → 打开 → 仍要打开。"
echo "首次点「开始」会弹麦克风授权窗，允许即可（音频仅在本机处理）。"
