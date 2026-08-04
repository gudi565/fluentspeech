# Sparkle 自动更新（一键启用）

Sparkle 接线**已全部就位**，只是默认不拉依赖（仓库较大，离线/弱网会拖垮 `swift build`）。下面这一步即可激活；激活后 `UpdaterController` 自动启动、按 `SUFeedURL` 定期检查更新。

## 1) 加依赖（唯一需要改的代码）

`Package.swift` 顶部加：

```swift
dependencies: [
    .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
],
```

`FluentSpeechApp` target 的 `dependencies` 加一行：

```swift
.executableTarget(
    name: "FluentSpeechApp",
    dependencies: [
        "FluentSpeechCore",
        .product(name: "Sparkle", package: "Sparkle"),
    ],
    path: "Sources/FluentSpeechApp"
),
```

`Sources/FluentSpeechApp/UpdaterController.swift` 已写好且被 `#if canImport(Sparkle)` 包裹——加了上面的依赖后它**自动生效**；`AppDelegate.applicationDidFinishLaunching` 里已经调用 `UpdaterController.start()`。

> 弱网克隆失败（`HTTP2 framing` / `partial file`）时：`git clone --depth 1 https://github.com/sparkle-project/Sparkle` 单独浅克隆一次让缓存落地，或直接 vendor `Sparkle.framework` 用 `.binaryTarget`（参考 CWhisper 的接法）。

## 2) 生成 EdDSA 密钥（一次性）

```bash
# 在 Sparkle 仓库里：
ruby ./bin/generate_keys
# → 打印一对 EdDSA 公钥/私钥。私钥存进钥匙串（generate_keys 已自动存）；
#   公钥贴进 Info.plist 的 SUPublicEDKey（替换 REPLACE_WITH_EDDSA_PUBKEY）。
```

`scripts/build-app.sh` 与 `scripts/notarize.sh` 的 Info.plist 已含占位键：
- `SUFeedURL` → 你的 appcast.xml 公网地址
- `SUPublicEDKey` → 上一步的 EdDSA 公钥
- `SUEnableAutomaticChecks=true`、`SUScheduledCheckInterval=86400`（每天一次）

## 3) 每次发版签名更新包

```bash
scripts/notarize.sh              # 出签名+公证版 build/FluentSpeech.app
scripts/build-dmg.sh --signed    # 打 DMG（FluentSpeech-<ver>.dmg）
# 用 Sparkle 的 sign_update 给 DMG 生成签名 + 字节数：
ruby /path/to/Sparkle/bin/sign_update build/FluentSpeech-0.1.0.dmg
# → "sparkle:edSignature='xxxx' length='12345678'"
```

把输出贴进 `Distribution/appcast.xml` 对应 `<item>` 的 `<enclosure>`（`url` 指向该 DMG 的公网地址，`sparkle:edSignature` 和 `length` 用上面输出）。上传 appcast.xml + DMG 到你的静态托管（GitHub Release / CDN），`SUFeedURL` 指向 appcast.xml。

用户侧打开 App 后，Sparkle 自动向 `SUFeedURL` 拉取 appcast，用 `SUPublicEDKey` 验签，弹更新窗。

## 校验

激活依赖后 `swift build` 应出现 `import Sparkle` 编译通过；运行 App → 菜单「检查更新…」（Sparkle 自动加）或启动时自动检查。
