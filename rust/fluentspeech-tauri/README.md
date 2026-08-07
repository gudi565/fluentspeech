# fluentspeech-tauri — 跨平台 GUI（Tauri 2）

Windows + macOS 通用的桌面应用。前端是纯 HTML+JS（三栏布局），后端调 Rust pipeline（audio→whisper→core）。

## 前置

1. Rust toolchain + cmake（`pip3 install cmake`，确保 `cmake` 在 PATH）
2. tauri-cli：`cargo install tauri-cli`（或 `npm install -D @tauri-apps/cli`）
3. Whisper 模型：`~/Library/Application Support/FluentSpeech/models/ggml-small.bin`（macOS）
   或 `%APPDATA%/FluentSpeech/models/ggml-small.bin`（Windows）
4. 麦克风权限（首次运行时系统会弹窗）

## 开发

```bash
cd rust/fluentspeech-tauri
cargo tauri dev    # 启动 webview + 热重载
```

## 生产构建

```bash
cargo tauri build  # 产出：macOS .app/.dmg，Windows .exe/.msi
```

> 需要先放图标到 `icons/`（32x32.png, 128x128.png, icon.icns, icon.ico）。
> 可用 `cargo tauri icon path/to/source.png` 自动生成全套。

## 当前功能（MVP）

- 「录制 10 秒」→ 麦克风采集 → whisper-rs 转写 → 填充词/模糊词检测 → 结果显示
- 三栏布局：字幕 + 分析（填充词/模糊词计数） + 详细结果
- 同一份 Rust 核心（fluentspeech-core）+ 同一个模型（ggml-small.bin），跨 Mac/Windows

## 待做（P3+）

- 流式 partial（边说边出字，需 VAD 分段 + Tauri 事件推送）
- 深度报告（LLM 调用 + 可视化渲染）
- 设置页（API Key / 模型选择 / 引擎偏好）
- 历史趋势（Swift Charts → 前端 chart 库）
- Windows 代码签名（SmartScreen 友好）
