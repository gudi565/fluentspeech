# 发版清单（免费路线 · ad-hoc 签名）

每次发新版按这个走。不花钱，产出可被 `install.sh` 和 Homebrew cask 使用的 GitHub Release。

## 0. 一次性准备

- GitHub 仓库已建好（下面记作 `gudi565/fluentspeech`）。
- （可选，给技术用户）建一个名为 `homebrew-tap` 的仓库，把 `Distribution/homebrew-tap/Casks/fluentspeech.rb` 放进去（路径 `Casks/fluentspeech.rb`）。
- `Distribution/install.sh` 和 `Casks/fluentspeech.rb` 里的 `gudi565/fluentspeech` 全部替换成你的仓库。

## 1. 出 DMG

```bash
scripts/build-app.sh release        # ad-hoc 签名的 .app（不花钱）
scripts/build-dmg.sh                # build/FluentSpeech-<ver>.dmg（带 /Applications 软链）
```

> 想要公证版（Gatekeeper 直通，需 $99/年 Developer ID）：用 `scripts/notarize.sh` 代替 `build-app.sh`，再 `scripts/build-dmg.sh --signed`。免费路线不用这步。

## 2. 算 SHA256

```bash
shasum -a 256 build/FluentSpeech-0.1.0.dmg
# → 一串 64 位十六进制，下一步要用
```

## 3. 传 GitHub Release

```bash
git tag v0.1.0 && git push origin v0.1.0
gh release create v0.1.0 build/FluentSpeech-0.1.0.dmg \
    --title "v0.1.0" --notes "首个可分发版本"
```

（没有 `gh`：网页上 New Release → 上传 DMG。文件名保持 `FluentSpeech-<version>.dmg`，install.sh 按 `.dmg` 后缀自动找。）

## 4. 更新 Homebrew cask（可选）

编辑 `homebrew-tap` 仓库里的 `Casks/fluentspeech.rb`：

```ruby
version "0.1.0"
sha256 "上一步那串 sha256"
```

提交。用户即可：

```bash
brew tap gudi565/homebrew-tap
brew install --cask --no-quarantine fluentspeech   # --no-quarantine 剥离 Gatekeeper 隔离
```

## 用户的三种安装方式（README 也会写）

| 方式 | 命令 | 适合 |
|---|---|---|
| 一行脚本 | `curl -fsSL https://raw.githubusercontent.com/gudi565/fluentspeech/main/Distribution/install.sh \| bash` | 任何人 |
| Homebrew | `brew tap gudi565/homebrew-tap && brew install --cask --no-quarantine fluentspeech` | 技术用户 |
| 手动 | 下载 DMG → 拖进 /Applications → `xattr -cr /Applications/FluentSpeech.app` | 不愿跑命令的人 |

## 注意

- 当前 whisper XCFramework 仅为 **arm64**（Apple Silicon）。Intel Mac 用户需源码构建或等 universal 版。
- ad-hoc 签名 → macOS 会带 quarantine 属性 → 必须由安装脚本/cask/用户 `xattr -cr` 剥离，否则首次打不开。
- 模型 466MB 首次启动自动下载（HuggingFace / hf-mirror），不随 DMG 分发。
