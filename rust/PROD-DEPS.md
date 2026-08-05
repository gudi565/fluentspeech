# Rust 核心接生产依赖（std-only → crates.io）

`fluentspeech-core` 现为 **std-only**（因构建机的 7897 代理挡了 crates.io）。所有 trait/接口已对齐 Swift，真依赖只是把占位实现**热替换**。代理恢复后，一次 `cargo add` + 改对应文件即可。

## 前置：让 cargo 走国内镜像（秒级）
```bash
# ~/.cargo/config.toml 已配好 rsproxy：
#   [source.crates-io] replace-with = "rsproxy-sparse"
#   [source.rsproxy-sparse] registry = "sparse+https://rsproxy.cn/index/"
# 若你机器上 cargo 也被系统代理(127.0.0.1:7897)挡：先关代理或让 Clash 放行 static.crates.io / rsproxy.cn
```

## 替换映射（std-only 占位 → 生产 crate）

| 文件 | std-only 占位 | 生产 crate | 改动 |
|---|---|---|---|
| `tokenizer.rs` | `CharTokenizer`（CJK 逐字 + 英文词） | `jieba-rs` | `Tokenizer` trait 不变；`JiebaTokenizer` 用 `jieba_rs::Jieba::token` 实现；默认换用它（精度对齐 Apple NLTokenizer） |
| `llm.rs` | mini `Json` + 字符串 `extract_*` + `HttpTransport` trait | `serde` + `serde_json` + `reqwest`(+`tokio`) | `Json`→`serde_json::Value`；`#[derive(Deserialize)]` 解响应；`HttpTransport`→`reqwest::Client`（async）；3-tier caller 改 async；`SecretScrubber.redacted` 对 `reqwest::Request` |
| `db.rs` | `SCHEMA` 常量 + `Database` trait + `// TODO(rusqlite)` | `rusqlite`（bundled） | 实现 `RusqliteDatabase(Connection)`：`open_in_memory`/`open(path)`，`execute_batch(SCHEMA)` 建表，`prepare`+`bind` 跑 CRUD；`flush_segment`/`upsert_emotion_words` 用事务；其余 SQL 已在 TODO 块里写好 |

## 一次性命令
```bash
cd rust
cargo add jieba-rs serde serde_json --no-default-features
cargo add reqwest --features json,rustls-tls --no-default-features
cargo add tokio --features rt-multi-thread,macros
cargo add rusqlite --features bundled
# 然后按上表改 tokenizer.rs / llm.rs / db.rs 的实现，跑：
cargo fmt && cargo clippy --all-targets -- -D warnings && cargo test
```

## 不变的保证
- trait 签名/记录结构/scoring 与 report 的数学/JSON schema —— **全部不动**，Tauri 上层无感。
- 所有移植单测（60 项）必须在替换后仍绿；jieba-rs 接入后，`fillers`/`vague_word` 的中英夹杂测试用真实分词重跑（预期更准）。
- `SCHEMA` 逐字节对齐 Swift 迁移 SQL 的测试（db.rs）替换后仍要过——rusqlite `execute_batch(SCHEMA)` 在 in-memory 库上建表即验证。

> 何时做：等 7897 代理恢复 / 在网络通畅的机器上。std-only 版本已是 Swift 100% 对齐，不阻塞 Mac 产品；接真依赖主要是为 Tauri 的 jieba 分词精度 + 真 LLM HTTP + 真 SQLite 写入。
