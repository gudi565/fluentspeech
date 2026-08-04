# CWhisper — whisper.cpp 系统模块封装（休眠）

这个目录**当前不是 SPM target**（故意，保持默认构建可用）。它是把静态链接的 whisper.cpp
暴露为 `import CWhisper` 的封装。`Sources/FluentSpeechCore/Transcription/TranscriptionEngine.swift`
里的 `CWhisperBackend`（在 `#if canImport(CWhisper)` 内）只有在 CWhisper target 存在时才会编译。

## 启用步骤（在用户机器，一次性）

1. 产出 XCFramework（需要 cmake + Xcode）：
   ```bash
   scripts/build-whisper-xcframework.sh
   # → Vendor/whisper.xcframework
   ```
2. 在 `Package.swift` 取消注释下面的封装块（见文件末尾注释），加入：
   ```swift
   .binaryTarget(name: "whisper", path: "Vendor/whisper.xcframework"),
   .systemLibrary(
       name: "CWhisper",
       path: "Sources/CWhisper",
       pkgConfig: "whisper",   // 或通过 linkerSettings 链接
       linkerSettings: [.linkedLibrary("whisper"), .linkedLibrary("ggml")]
   ),
   ```
   并把 `"CWhisper"`、`"whisper"` 加入 `FluentSpeechCore` 的 dependencies。

3. `swift build` → `canImport(CWhisper)` 为 true → `CWhisperBackend` 生效，`WhisperEngine`
   用真实 `whisper_full`，`NullWhisperBackend` 退居默认。

## 为什么默认禁用

- 静态 XCFramework 体积大（数百 MB），不入库。
- 沙箱无 cmake，无法在此构建/验证 C 侧。
- 默认链路（`NullWhisperBackend`）保持「麦克风 → VAD → 引擎 → 字幕 → 分析」全链可编译可测试，
  只是转写环节在模型未就绪时诚实停机（不冒充结果）。

## 锁定版本

whisper.cpp tag `v1.7.4`（`scripts/build-whisper-xcframework.sh` 的 `WHISPER_TAG`）。模型格式版本
随 tag 存储，加载时校验，不匹配拒绝（§11.4）——GGML 格式与 C API 跨版本会变。
