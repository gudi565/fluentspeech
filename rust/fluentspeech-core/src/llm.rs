//! Port of `FluentSpeechCore/LLM/*` (ARCHITECTURE.md §6.3, §9).
//!
//! Two wire formats behind one structured-output pipeline:
//! - OpenAI-compatible (DeepSeek/OpenAI/Ollama/OpenRouter): `response_format` json_schema strict,
//!   tier-3 fallback to json_object with the schema inlined into the prompt.
//! - Anthropic native (Claude): tool_use + strict `input_schema` (no json_object fallback).
//!
//! STD-ONLY: a tiny `Json` builder + recursive-descent parser stands in for
//! `serde_json` / `JSONSerialization` (crates.io is blocked by a dead local proxy; serde_json
//! hot-swaps in later). The response extractors use std-only string search for the known shapes;
//! serde_json replaces them too once available.

use std::fmt;

// ===========================================================================
// Errors
// ===========================================================================

#[derive(Debug, Clone, PartialEq)]
pub enum LlmError {
    BadEndpoint(String),
    InvalidResponse(String),
    Http { status: u16, body: String },
    NoStructuredOutput,
    Transport(String),
}

impl fmt::Display for LlmError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            LlmError::BadEndpoint(s) => write!(f, "无效的接口地址：{}", s),
            LlmError::InvalidResponse(s) => write!(f, "响应无法解析：{}", s),
            LlmError::Http { status, .. } => write!(f, "HTTP {}", status),
            LlmError::NoStructuredOutput => write!(f, "模型未返回结构化输出"),
            LlmError::Transport(s) => write!(f, "传输错误：{}", s),
        }
    }
}

impl std::error::Error for LlmError {}

// ===========================================================================
// Provider config — explicit wire-format selection (never inferred from URL)
// ===========================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WireFormat {
    OpenAICompatible,
    Anthropic,
}

impl WireFormat {
    pub fn localized_title(self) -> &'static str {
        match self {
            WireFormat::OpenAICompatible => "OpenAI 兼容 (DeepSeek / OpenAI / Ollama / OpenRouter)",
            WireFormat::Anthropic => "Anthropic 原生 (Claude)",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProviderKind {
    Deepseek,
    Openai,
    Anthropic,
    Ollama,
    Openrouter,
    Custom,
}

impl ProviderKind {
    /// Lowercase key matching Swift's `rawValue` (used for `keychain_account`).
    pub fn as_str(self) -> &'static str {
        match self {
            ProviderKind::Deepseek => "deepseek",
            ProviderKind::Openai => "openai",
            ProviderKind::Anthropic => "anthropic",
            ProviderKind::Ollama => "ollama",
            ProviderKind::Openrouter => "openrouter",
            ProviderKind::Custom => "custom",
        }
    }
    pub fn localized_title(self) -> &'static str {
        match self {
            ProviderKind::Deepseek => "DeepSeek",
            ProviderKind::Openai => "OpenAI",
            ProviderKind::Anthropic => "Anthropic Claude",
            ProviderKind::Ollama => "Ollama (本地)",
            ProviderKind::Openrouter => "OpenRouter",
            ProviderKind::Custom => "自定义",
        }
    }
    pub fn default_wire(self) -> WireFormat {
        match self {
            ProviderKind::Anthropic => WireFormat::Anthropic,
            _ => WireFormat::OpenAICompatible,
        }
    }
    pub fn default_endpoint(self) -> &'static str {
        match self {
            ProviderKind::Deepseek => "https://api.deepseek.com/chat/completions",
            ProviderKind::Openai => "https://api.openai.com/v1/chat/completions",
            ProviderKind::Anthropic => "https://api.anthropic.com/v1/messages",
            ProviderKind::Ollama => "http://localhost:11434/v1/chat/completions",
            ProviderKind::Openrouter => "https://openrouter.ai/api/v1/chat/completions",
            ProviderKind::Custom => "",
        }
    }
    /// DeepSeek/Ollama: local or PRC-reachable; OpenAI/Anthropic: US-hosted. Drives the egress notice.
    pub fn jurisdiction_note(self) -> &'static str {
        match self {
            ProviderKind::Deepseek | ProviderKind::Ollama | ProviderKind::Custom => {
                "本地或中国大陆"
            }
            ProviderKind::Openai | ProviderKind::Anthropic | ProviderKind::Openrouter => {
                "美国/海外"
            }
        }
    }
}

/// Wire-format + endpoint config. The Swift struct also carries a UUID `id` for SwiftUI identity;
/// omitted here (std-only — no `uuid` crate).
#[derive(Debug, Clone, PartialEq)]
pub struct ProviderConfig {
    pub wire_format: WireFormat,
    pub provider_kind: ProviderKind,
    pub endpoint: String,
    pub model: String,
    pub keychain_account: String,
}

impl ProviderConfig {
    pub fn defaults(kind: ProviderKind, model: &str) -> Self {
        Self {
            wire_format: kind.default_wire(),
            provider_kind: kind,
            endpoint: kind.default_endpoint().to_string(),
            model: model.to_string(),
            keychain_account: format!("provider-{}", kind.as_str()),
        }
    }

    /// Endpoint override if set, else the provider default. Empty for `custom` w/o override → error.
    pub fn resolved_endpoint(&self) -> Result<&str, LlmError> {
        let ep = if self.endpoint.is_empty() {
            self.provider_kind.default_endpoint()
        } else {
            &self.endpoint
        };
        if ep.is_empty() {
            return Err(LlmError::BadEndpoint(self.endpoint.clone()));
        }
        Ok(ep)
    }
}

// ===========================================================================
// Structured request
// ===========================================================================

#[derive(Debug, Clone, PartialEq)]
pub struct StructuredRequest {
    pub system_prompt: String,
    pub user_message: String,
    pub schema_json: String, // JSON-encoded JSON Schema (the object schema)
    pub schema_name: String, // "realtime_result" | "report"
    pub temperature: f64,
    pub max_tokens: usize,
}

impl StructuredRequest {
    pub fn new(
        system_prompt: &str,
        user_message: &str,
        schema_json: &str,
        schema_name: &str,
        temperature: f64,
        max_tokens: usize,
    ) -> Self {
        Self {
            system_prompt: system_prompt.to_string(),
            user_message: user_message.to_string(),
            schema_json: schema_json.to_string(),
            schema_name: schema_name.to_string(),
            temperature,
            max_tokens,
        }
    }

    /// Tier-2 copy (ARCHITECTURE.md §6.3): append an explicit "only valid JSON" instruction and
    /// raise the token budget by 1024.
    pub fn nudged(&self) -> StructuredRequest {
        let extra =
            "\n\n[重要] 必须只返回符合 schema 的合法 JSON 对象，不要包含任何解释或代码围栏。";
        StructuredRequest {
            system_prompt: format!("{}{}", self.system_prompt, extra),
            user_message: self.user_message.clone(),
            schema_json: self.schema_json.clone(),
            schema_name: self.schema_name.clone(),
            temperature: self.temperature,
            max_tokens: self.max_tokens + 1024,
        }
    }
}

// ===========================================================================
// HTTP request envelope
// ===========================================================================

/// Plain HTTP request envelope. std-only — the real transport (reqwest) hot-swaps in later.
#[derive(Debug, Clone, PartialEq)]
pub struct HttpRequest {
    pub method: String,
    pub url: String,
    pub headers: Vec<(String, String)>,
    pub body: String,
}

impl HttpRequest {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.as_str())
    }
}

// ===========================================================================
// Tiny std-only JSON value builder + parser (stands in for serde_json)
// ===========================================================================

#[derive(Debug, Clone, PartialEq)]
pub enum Json {
    Null,
    Bool(bool),
    F64(f64),
    I64(i64),
    Str(String),
    Arr(Vec<Json>),
    /// Insertion-ordered pairs — deterministic output (stable prefixes matter for Anthropic caching).
    Obj(Vec<(String, Json)>),
}

impl Json {
    pub fn obj(pairs: &[(&str, Json)]) -> Json {
        Json::Obj(
            pairs
                .iter()
                .map(|(k, v)| (k.to_string(), v.clone()))
                .collect(),
        )
    }
    pub fn arr(items: &[Json]) -> Json {
        Json::Arr(items.to_vec())
    }
    pub fn s<T: Into<String>>(v: T) -> Json {
        Json::Str(v.into())
    }

    pub fn to_string(&self) -> String {
        let mut out = String::new();
        self.write(&mut out);
        out
    }

    fn write(&self, out: &mut String) {
        match self {
            Json::Null => out.push_str("null"),
            Json::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
            Json::F64(x) => {
                if x.is_finite() {
                    out.push_str(&format!("{}", x));
                } else {
                    out.push_str("null"); // JSON has no NaN/Infinity
                }
            }
            Json::I64(n) => out.push_str(&format!("{}", n)),
            Json::Str(s) => {
                out.push('"');
                escape_string_into(s, out);
                out.push('"');
            }
            Json::Arr(items) => {
                out.push('[');
                for (i, it) in items.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    it.write(out);
                }
                out.push(']');
            }
            Json::Obj(pairs) => {
                out.push('{');
                for (i, (k, v)) in pairs.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    out.push('"');
                    escape_string_into(k, out);
                    out.push('"');
                    out.push(':');
                    v.write(out);
                }
                out.push('}');
            }
        }
    }
}

fn escape_string_into(s: &str, out: &mut String) {
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\u{08}' => out.push_str("\\b"),
            '\u{0C}' => out.push_str("\\f"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
}

/// Minimal recursive-descent JSON parser (std-only). Accepts schema payloads from `Schema.encode`
/// and round-trips `Json::to_string` output. serde_json replaces it later.
pub fn parse_json(input: &str) -> Result<Json, String> {
    let bytes = input.as_bytes();
    let mut i = 0usize;
    let v = parse_value(bytes, &mut i)?;
    skip_ws(bytes, &mut i);
    Ok(v)
}

fn skip_ws(b: &[u8], i: &mut usize) {
    while *i < b.len() && matches!(b[*i], b' ' | b'\t' | b'\n' | b'\r') {
        *i += 1;
    }
}

/// Lead-byte → UTF-8 sequence length. Continuation bytes never start a sequence in valid input.
fn utf8_len(b: u8) -> usize {
    if b < 0x80 {
        1
    } else if b >> 5 == 0b110 {
        2
    } else if b >> 4 == 0b1110 {
        3
    } else if b >> 3 == 0b11110 {
        4
    } else {
        1
    }
}

fn parse_value(b: &[u8], i: &mut usize) -> Result<Json, String> {
    skip_ws(b, i);
    if *i >= b.len() {
        return Err("unexpected end of input".into());
    }
    match b[*i] {
        b'{' => parse_object(b, i),
        b'[' => parse_array(b, i),
        b'"' => parse_string(b, i).map(Json::Str),
        b't' | b'f' => parse_bool(b, i),
        b'n' => parse_null(b, i),
        b'-' | b'0'..=b'9' => parse_number(b, i),
        c => Err(format!("unexpected char '{}'", c as char)),
    }
}

fn parse_object(b: &[u8], i: &mut usize) -> Result<Json, String> {
    *i += 1; // consume '{'
    let mut pairs = Vec::new();
    skip_ws(b, i);
    if *i < b.len() && b[*i] == b'}' {
        *i += 1;
        return Ok(Json::Obj(pairs));
    }
    loop {
        skip_ws(b, i);
        if *i >= b.len() || b[*i] != b'"' {
            return Err("expected object key".into());
        }
        let key = parse_string(b, i)?;
        skip_ws(b, i);
        if *i >= b.len() || b[*i] != b':' {
            return Err("expected ':' after key".into());
        }
        *i += 1;
        let val = parse_value(b, i)?;
        pairs.push((key, val));
        skip_ws(b, i);
        if *i >= b.len() {
            return Err("unterminated object".into());
        }
        match b[*i] {
            b',' => *i += 1,
            b'}' => {
                *i += 1;
                return Ok(Json::Obj(pairs));
            }
            c => return Err(format!("expected ',' or '}}', got '{}'", c as char)),
        }
    }
}

fn parse_array(b: &[u8], i: &mut usize) -> Result<Json, String> {
    *i += 1; // consume '['
    let mut items = Vec::new();
    skip_ws(b, i);
    if *i < b.len() && b[*i] == b']' {
        *i += 1;
        return Ok(Json::Arr(items));
    }
    loop {
        let val = parse_value(b, i)?;
        items.push(val);
        skip_ws(b, i);
        if *i >= b.len() {
            return Err("unterminated array".into());
        }
        match b[*i] {
            b',' => *i += 1,
            b']' => {
                *i += 1;
                return Ok(Json::Arr(items));
            }
            c => return Err(format!("expected ',' or ']', got '{}'", c as char)),
        }
    }
}

fn parse_string(b: &[u8], i: &mut usize) -> Result<String, String> {
    // b[*i] == '"'
    *i += 1;
    let mut s = String::new();
    while *i < b.len() {
        let c = b[*i];
        if c == b'"' {
            *i += 1;
            return Ok(s);
        } else if c == b'\\' {
            *i += 1;
            if *i >= b.len() {
                return Err("unterminated escape".into());
            }
            match b[*i] {
                b'"' => s.push('"'),
                b'\\' => s.push('\\'),
                b'/' => s.push('/'),
                b'n' => s.push('\n'),
                b't' => s.push('\t'),
                b'r' => s.push('\r'),
                b'b' => s.push('\u{08}'),
                b'f' => s.push('\u{0C}'),
                b'u' => {
                    if *i + 4 >= b.len() {
                        return Err("bad \\u escape".into());
                    }
                    let hex =
                        std::str::from_utf8(&b[*i + 1..*i + 5]).map_err(|_| "bad \\u utf8")?;
                    let n = u32::from_str_radix(hex, 16).map_err(|_| "bad \\u hex")?;
                    if let Some(ch) = char::from_u32(n) {
                        s.push(ch);
                    }
                    *i += 4;
                }
                other => return Err(format!("bad escape '\\{}'", other as char)),
            }
            *i += 1;
        } else {
            let len = utf8_len(c);
            if *i + len > b.len() {
                return Err("bad utf8 in string".into());
            }
            let chunk = std::str::from_utf8(&b[*i..*i + len]).map_err(|_| "bad utf8")?;
            s.push_str(chunk);
            *i += len;
        }
    }
    Err("unterminated string".into())
}

fn parse_bool(b: &[u8], i: &mut usize) -> Result<Json, String> {
    if b.len() >= *i + 4 && &b[*i..*i + 4] == b"true" {
        *i += 4;
        Ok(Json::Bool(true))
    } else if b.len() >= *i + 5 && &b[*i..*i + 5] == b"false" {
        *i += 5;
        Ok(Json::Bool(false))
    } else {
        Err("bad literal".into())
    }
}

fn parse_null(b: &[u8], i: &mut usize) -> Result<Json, String> {
    if b.len() >= *i + 4 && &b[*i..*i + 4] == b"null" {
        *i += 4;
        Ok(Json::Null)
    } else {
        Err("bad literal".into())
    }
}

fn parse_number(b: &[u8], i: &mut usize) -> Result<Json, String> {
    let start = *i;
    while *i < b.len() {
        match b[*i] {
            b'0'..=b'9' | b'-' | b'+' | b'.' | b'e' | b'E' => *i += 1,
            _ => break,
        }
    }
    let text = std::str::from_utf8(&b[start..*i]).map_err(|_| "bad number utf8")?;
    if text.contains('.') || text.contains('e') || text.contains('E') {
        let f: f64 = text.parse().map_err(|_| format!("bad float '{}'", text))?;
        Ok(Json::F64(f))
    } else {
        text.parse::<i64>()
            .map(Json::I64)
            .or_else(|_| text.parse::<f64>().map(Json::F64))
            .map_err(|_| format!("bad number '{}'", text))
    }
}

// ===========================================================================
// Adapters
// ===========================================================================

/// OpenAI-compatible: DeepSeek / OpenAI / Ollama / OpenRouter. Structured output via
/// `response_format: json_schema strict`. temperature: 0.
pub struct OpenAICompatAdapter {
    pub config: ProviderConfig,
}

impl OpenAICompatAdapter {
    pub fn new(config: ProviderConfig) -> Self {
        Self { config }
    }

    /// Tier-1 strict request (json_schema). Embeds the JSON Schema verbatim (parsed, then re-emitted).
    pub fn build_request(
        &self,
        request: &StructuredRequest,
        api_key: &str,
    ) -> Result<HttpRequest, LlmError> {
        let url = self.config.resolved_endpoint()?.to_string();
        let schema = parse_json(&request.schema_json)
            .map_err(|_| LlmError::InvalidResponse("schema is not valid JSON".into()))?;
        let body = Json::obj(&[
            ("model", Json::s(self.config.model.clone())),
            (
                "messages",
                Json::arr(&[
                    Json::obj(&[
                        ("role", Json::s("system")),
                        ("content", Json::s(request.system_prompt.clone())),
                    ]),
                    Json::obj(&[
                        ("role", Json::s("user")),
                        ("content", Json::s(request.user_message.clone())),
                    ]),
                ]),
            ),
            ("temperature", Json::F64(request.temperature)),
            ("max_tokens", Json::I64(request.max_tokens as i64)),
            (
                "response_format",
                Json::obj(&[
                    ("type", Json::s("json_schema")),
                    (
                        "json_schema",
                        Json::obj(&[
                            ("name", Json::s(request.schema_name.clone())),
                            ("strict", Json::Bool(true)),
                            ("schema", schema),
                        ]),
                    ),
                ]),
            ),
        ]);
        Ok(HttpRequest {
            method: "POST".into(),
            url,
            headers: vec![
                ("Content-Type".into(), "application/json".into()),
                ("Authorization".into(), format!("Bearer {}", api_key)),
            ],
            body: body.to_string(),
        })
    }

    /// Tier-3 fallback (ARCHITECTURE.md §6.3): json_object mode with the schema inlined into the
    /// user message, for providers whose strict json_schema support is unreliable on nested schemas.
    pub fn build_json_object_request(
        &self,
        request: &StructuredRequest,
        api_key: &str,
    ) -> Result<HttpRequest, LlmError> {
        let url = self.config.resolved_endpoint()?.to_string();
        let inlined = format!(
            "{}\n\n请严格按如下 JSON Schema 输出（仅返回 JSON 对象）：\n{}",
            request.user_message, request.schema_json
        );
        let body = Json::obj(&[
            ("model", Json::s(self.config.model.clone())),
            (
                "messages",
                Json::arr(&[
                    Json::obj(&[
                        ("role", Json::s("system")),
                        ("content", Json::s(request.system_prompt.clone())),
                    ]),
                    Json::obj(&[("role", Json::s("user")), ("content", Json::s(inlined))]),
                ]),
            ),
            ("temperature", Json::F64(request.temperature)),
            ("max_tokens", Json::I64(request.max_tokens as i64)),
            (
                "response_format",
                Json::obj(&[("type", Json::s("json_object"))]),
            ),
        ]);
        Ok(HttpRequest {
            method: "POST".into(),
            url,
            headers: vec![
                ("Content-Type".into(), "application/json".into()),
                ("Authorization".into(), format!("Bearer {}", api_key)),
            ],
            body: body.to_string(),
        })
    }
}

/// Anthropic native: structured output via tool_use + strict `input_schema` (the two adapters do
/// NOT share one envelope — ARCHITECTURE.md §9.2). The frozen system prefix gets cache_control.
pub struct AnthropicAdapter {
    pub config: ProviderConfig,
}

impl AnthropicAdapter {
    pub fn new(config: ProviderConfig) -> Self {
        Self { config }
    }

    pub fn build_request(
        &self,
        request: &StructuredRequest,
        api_key: &str,
    ) -> Result<HttpRequest, LlmError> {
        let url = self.config.resolved_endpoint()?.to_string();
        let schema = parse_json(&request.schema_json)
            .map_err(|_| LlmError::InvalidResponse("schema is not valid JSON".into()))?;
        let body = Json::obj(&[
            ("model", Json::s(self.config.model.clone())),
            ("max_tokens", Json::I64(request.max_tokens as i64)),
            ("temperature", Json::F64(request.temperature)),
            (
                "system",
                Json::arr(&[Json::obj(&[
                    ("type", Json::s("text")),
                    ("text", Json::s(request.system_prompt.clone())),
                    (
                        "cache_control",
                        Json::obj(&[("type", Json::s("ephemeral"))]),
                    ),
                ])]),
            ),
            (
                "messages",
                Json::arr(&[Json::obj(&[
                    ("role", Json::s("user")),
                    ("content", Json::s(request.user_message.clone())),
                ])]),
            ),
            (
                "tools",
                Json::arr(&[Json::obj(&[
                    ("name", Json::s(request.schema_name.clone())),
                    (
                        "description",
                        Json::s("Return the analysis result as a structured object."),
                    ),
                    ("input_schema", schema),
                ])]),
            ),
            (
                "tool_choice",
                Json::obj(&[
                    ("type", Json::s("tool")),
                    ("name", Json::s(request.schema_name.clone())),
                ]),
            ),
        ]);
        Ok(HttpRequest {
            method: "POST".into(),
            url,
            headers: vec![
                ("Content-Type".into(), "application/json".into()),
                ("x-api-key".into(), api_key.to_string()),
                ("anthropic-version".into(), "2023-06-01".into()),
            ],
            body: body.to_string(),
        })
    }
}

// ===========================================================================
// Response extraction (std-only string search — serde_json replaces this later)
// ===========================================================================

/// OpenAI/DeepSeek: pull the `content` string from `choices[0].message.content`. The content is
/// itself a JSON object serialized as a string; we return that inner object text.
pub fn extract_structured_openai(body: &str) -> Result<String, LlmError> {
    let key = "\"content\"";
    let idx = body.find(key).ok_or(LlmError::NoStructuredOutput)?;
    let b = body.as_bytes();
    let mut i = idx + key.len();
    while i < b.len() && (b[i].is_ascii_whitespace() || b[i] == b':') {
        i += 1;
    }
    if i >= b.len() || b[i] != b'"' {
        return Err(LlmError::InvalidResponse(
            "content is not a JSON string".into(),
        ));
    }
    i += 1; // opening quote
    let mut out = String::new();
    while i < b.len() {
        let c = b[i];
        if c == b'\\' {
            i += 1;
            if i >= b.len() {
                break;
            }
            match b[i] {
                b'"' => out.push('"'),
                b'\\' => out.push('\\'),
                b'/' => out.push('/'),
                b'n' => out.push('\n'),
                b't' => out.push('\t'),
                b'r' => out.push('\r'),
                b'b' => out.push('\u{08}'),
                b'f' => out.push('\u{0C}'),
                b'u' => {
                    if i + 4 >= b.len() {
                        return Err(LlmError::InvalidResponse("bad \\u in content".into()));
                    }
                    let hex = std::str::from_utf8(&b[i + 1..i + 5])
                        .map_err(|_| LlmError::InvalidResponse("bad \\u utf8".into()))?;
                    let n = u32::from_str_radix(hex, 16)
                        .map_err(|_| LlmError::InvalidResponse("bad \\u hex".into()))?;
                    if let Some(ch) = char::from_u32(n) {
                        out.push(ch);
                    }
                    i += 4;
                }
                _ => {}
            }
            i += 1;
        } else if c == b'"' {
            return Ok(out);
        } else {
            let len = utf8_len(c);
            if i + len > b.len() {
                return Err(LlmError::InvalidResponse("bad utf8 in content".into()));
            }
            out.push_str(std::str::from_utf8(&b[i..i + len]).unwrap_or(""));
            i += len;
        }
    }
    Err(LlmError::InvalidResponse(
        "unterminated content string".into(),
    ))
}

/// Anthropic: pull the `input` object from `content[].input` (the tool_use block). Returns the
/// object text (balanced braces, string-aware).
pub fn extract_structured_anthropic(body: &str) -> Result<String, LlmError> {
    let key = "\"input\"";
    let idx = body.find(key).ok_or(LlmError::NoStructuredOutput)?;
    let b = body.as_bytes();
    let mut i = idx + key.len();
    while i < b.len() && (b[i].is_ascii_whitespace() || b[i] == b':') {
        i += 1;
    }
    if i >= b.len() || b[i] != b'{' {
        return Err(LlmError::InvalidResponse(
            "input is not a JSON object".into(),
        ));
    }
    let start = i;
    let mut depth: i32 = 0;
    let mut in_str = false;
    let mut esc = false;
    while i < b.len() {
        let c = b[i];
        if in_str {
            if esc {
                esc = false;
            } else if c == b'\\' {
                esc = true;
            } else if c == b'"' {
                in_str = false;
            }
        } else if c == b'"' {
            in_str = true;
        } else if c == b'{' {
            depth += 1;
        } else if c == b'}' {
            depth -= 1;
            if depth == 0 {
                return Ok(body[start..=i].to_string());
            }
        }
        i += 1;
    }
    Err(LlmError::InvalidResponse(
        "unterminated input object".into(),
    ))
}

// ===========================================================================
// Secret scrubbing (ARCHITECTURE.md §9.3) — every network/error/log path routes through here.
// ===========================================================================

pub struct SecretScrubber;

impl SecretScrubber {
    const SENSITIVE: &'static [&'static str] = &[
        "authorization",
        "x-api-key",
        "proxy-authorization",
        "cookie",
    ];

    fn is_sensitive(name: &str) -> bool {
        let lower = name.to_ascii_lowercase();
        Self::SENSITIVE.iter().any(|s| *s == lower)
    }

    /// Safe to log: redacts sensitive headers, includes method + URL + sanitized header list.
    pub fn redacted(req: &HttpRequest) -> String {
        let mut dump = format!("{} {}\n", req.method, req.url);
        let mut headers = req.headers.clone();
        headers.sort_by_key(|a| a.0.to_ascii_lowercase());
        for (k, v) in &headers {
            let value = if Self::is_sensitive(k) {
                "<redacted>"
            } else {
                v.as_str()
            };
            dump.push_str(&format!("  {}: {}\n", k, value));
        }
        dump
    }

    /// Scrub known secret substrings from arbitrary text (error bodies, logs).
    pub fn scrub(text: &str, secrets: &[&str]) -> String {
        let mut out = text.to_string();
        for s in secrets {
            if !s.is_empty() {
                out = out.replace(s, "<redacted>");
            }
        }
        out
    }
}

// ===========================================================================
// Transport + 3-tier control flow (ARCHITECTURE.md §6.3)
// ===========================================================================

/// Injectable HTTP transport. The real impl (reqwest) hot-swaps in; tests inject a mock.
pub trait HttpTransport {
    fn send(&self, req: HttpRequest) -> Result<(u16, String), LlmError>;
}

fn try_strict(
    config: &ProviderConfig,
    request: &StructuredRequest,
    api_key: &str,
    transport: &dyn HttpTransport,
) -> Result<String, LlmError> {
    let req = match config.wire_format {
        WireFormat::OpenAICompatible => {
            OpenAICompatAdapter::new(config.clone()).build_request(request, api_key)?
        }
        WireFormat::Anthropic => {
            AnthropicAdapter::new(config.clone()).build_request(request, api_key)?
        }
    };
    let (status, body) = transport.send(req)?;
    if !(200..300).contains(&status) {
        return Err(LlmError::Http {
            status,
            body: SecretScrubber::scrub(&body, &[api_key]),
        });
    }
    match config.wire_format {
        WireFormat::OpenAICompatible => extract_structured_openai(&body),
        WireFormat::Anthropic => extract_structured_anthropic(&body),
    }
}

fn try_json_object(
    config: &ProviderConfig,
    request: &StructuredRequest,
    api_key: &str,
    transport: &dyn HttpTransport,
) -> Result<String, LlmError> {
    let req =
        OpenAICompatAdapter::new(config.clone()).build_json_object_request(request, api_key)?;
    let (status, body) = transport.send(req)?;
    if !(200..300).contains(&status) {
        return Err(LlmError::Http {
            status,
            body: SecretScrubber::scrub(&body, &[api_key]),
        });
    }
    extract_structured_openai(&body)
}

/// 3-tier structured call:
/// 1) json_schema strict  2) strict + "only valid JSON" nudge + larger budget
/// 3) json_object with schema inlined (OpenAI-compat only). Anthropic surfaces the error after tier 2.
///
/// Returns the structured object as a JSON text (serde_json parses it into typed structs at the
/// call site, mirroring Swift's `[String: Any]` decode boundary).
pub fn call_structured(
    config: &ProviderConfig,
    request: &StructuredRequest,
    api_key: &str,
    transport: &dyn HttpTransport,
) -> Result<String, LlmError> {
    let first_err = match try_strict(config, request, api_key, transport) {
        Ok(s) => return Ok(s),
        Err(e) => e,
    };
    let nudged = request.nudged();
    if let Ok(s) = try_strict(config, &nudged, api_key, transport) {
        return Ok(s);
    }
    if config.wire_format == WireFormat::OpenAICompatible {
        if let Ok(s) = try_json_object(config, request, api_key, transport) {
            return Ok(s);
        }
    }
    Err(first_err)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;

    fn schema() -> &'static str {
        "{\"type\":\"object\",\"properties\":{\"topic_estimate\":{\"type\":\"string\"},\"overall_assessment\":{\"type\":\"string\"}},\"required\":[\"topic_estimate\",\"overall_assessment\"],\"additionalProperties\":false}"
    }

    /// Mirror of LLMTests.testOpenAIRequestShapeAndKeyIsolation
    #[test]
    fn openai_request_shape_and_key_isolation() {
        let cfg = ProviderConfig::defaults(ProviderKind::Deepseek, "deepseek-chat");
        let adapter = OpenAICompatAdapter::new(cfg);
        let req = StructuredRequest::new("sys", "u", schema(), "realtime_result", 0.0, 2048);
        let http = adapter.build_request(&req, "sk-test-secret-123").unwrap();

        assert_eq!(
            http.header("Authorization").unwrap(),
            "Bearer sk-test-secret-123"
        );
        assert_eq!(http.header("Content-Type").unwrap(), "application/json");
        assert_eq!(http.method, "POST");
        assert!(http.body.contains("response_format"));
        assert!(http.body.contains("json_schema"));
        assert!(http.body.contains("\"deepseek-chat\""));

        let dumped = SecretScrubber::redacted(&http);
        assert!(!dumped.contains("sk-test-secret-123"));
        assert!(dumped.contains("<redacted>"));
    }

    /// Mirror of LLMTests.testAnthropicRequestShapeAndKeyIsolation
    #[test]
    fn anthropic_request_shape_and_key_isolation() {
        let cfg = ProviderConfig::defaults(ProviderKind::Anthropic, "claude-haiku-4-5");
        let adapter = AnthropicAdapter::new(cfg);
        let req = StructuredRequest::new("sys", "u", schema(), "realtime_result", 0.0, 2048);
        let http = adapter.build_request(&req, "ant-key-secret-456").unwrap();

        assert_eq!(http.header("x-api-key").unwrap(), "ant-key-secret-456");
        assert_eq!(http.header("anthropic-version").unwrap(), "2023-06-01");
        assert_eq!(http.header("Content-Type").unwrap(), "application/json");
        assert!(http.body.contains("tools"));
        assert!(http.body.contains("input_schema"));
        assert!(http.body.contains("tool_choice"));

        let dumped = SecretScrubber::redacted(&http);
        assert!(!dumped.contains("ant-key-secret-456"));
    }

    /// Mirror of LLMTests.testOpenAIExtractParsesContentString
    #[test]
    fn openai_extract_parses_content_string() {
        let payload = "{\"choices\":[{\"message\":{\"content\":\"{\\\"triggers\\\":[],\\\"topic_estimate\\\":\\\"x\\\",\\\"overall_assessment\\\":\\\"y\\\"}\"}}]}";
        let s = extract_structured_openai(payload).unwrap();
        assert!(s.contains("topic_estimate"));
        assert!(s.contains("\"x\""));
        assert!(s.contains("\"y\""));
    }

    /// Mirror of LLMTests.testAnthropicExtractParsesToolUseInput
    #[test]
    fn anthropic_extract_parses_tool_use_input() {
        let payload = "{\"content\":[{\"type\":\"tool_use\",\"name\":\"realtime_result\",\"input\":{\"triggers\":[],\"topic_estimate\":\"t\",\"overall_assessment\":\"a\"}}]}";
        let s = extract_structured_anthropic(payload).unwrap();
        assert!(s.contains("topic_estimate"));
        assert!(s.contains("\"t\""));
        assert!(s.contains("\"a\""));
    }

    /// Mirror of LLMTests.testStructuredRequestNudge
    #[test]
    fn structured_request_nudge() {
        let req = StructuredRequest::new("sys", "u", "{}", "x", 0.0, 1024);
        let nudged = req.nudged();
        assert!(nudged.system_prompt.contains("合法 JSON"));
        assert_eq!(nudged.max_tokens, 2048);
    }

    /// Mirror of LLMTests.testScrubHelperRemovesSecretFromText
    #[test]
    fn scrub_helper_removes_secret_from_text() {
        let cleaned = SecretScrubber::scrub(
            "error: invalid key sk-test-secret-123",
            &["sk-test-secret-123"],
        );
        assert!(!cleaned.contains("sk-test-secret-123"));
        assert!(cleaned.contains("<redacted>"));
    }

    #[test]
    fn json_escapes_and_round_trips() {
        let j = Json::arr(&[
            Json::obj(&[
                ("k", Json::s("a\"b\nc")),
                ("n", Json::I64(3)),
                ("f", Json::F64(0.5)),
                ("b", Json::Bool(true)),
            ]),
            Json::Null,
        ]);
        let s = j.to_string();
        assert!(
            s.contains("\"k\":\"a\\\"b\\nc\""),
            "quotes/newlines must be escaped"
        );
        assert!(s.contains("\"n\":3"));
        assert!(s.contains("\"f\":0.5"));
        assert!(s.contains("true"));
        // round trip
        let parsed = parse_json(&s).unwrap();
        assert_eq!(parsed.to_string(), s);
    }

    #[test]
    fn openai_json_object_request_shape() {
        let cfg = ProviderConfig::defaults(ProviderKind::Deepseek, "deepseek-chat");
        let adapter = OpenAICompatAdapter::new(cfg);
        let req = StructuredRequest::new("sys", "u", schema(), "realtime_result", 0.0, 1024);
        let http = adapter.build_json_object_request(&req, "sk-test").unwrap();
        assert!(http.body.contains("\"json_object\""));
        assert!(!http.body.contains("\"json_schema\""));
        assert!(http.body.contains("仅返回 JSON 对象"));
    }

    struct MockTransport {
        responses: RefCell<Vec<Result<(u16, String), LlmError>>>,
    }
    impl MockTransport {
        fn new(rs: Vec<Result<(u16, String), LlmError>>) -> Self {
            Self {
                responses: RefCell::new(rs),
            }
        }
    }
    impl HttpTransport for MockTransport {
        fn send(&self, _req: HttpRequest) -> Result<(u16, String), LlmError> {
            let mut v = self.responses.borrow_mut();
            if v.is_empty() {
                Err(LlmError::Transport("no more mock responses".into()))
            } else {
                v.remove(0)
            }
        }
    }

    fn ok_body() -> String {
        // content is the JSON object string {"ok":true}
        "{\"choices\":[{\"message\":{\"content\":\"{\\\"ok\\\":true}\"}}]}".into()
    }

    #[test]
    fn caller_succeeds_on_strict_tier1() {
        let cfg = ProviderConfig::defaults(ProviderKind::Deepseek, "deepseek-chat");
        let req = StructuredRequest::new("sys", "u", schema(), "r", 0.0, 1024);
        let t = MockTransport::new(vec![Ok((200, ok_body()))]);
        let out = call_structured(&cfg, &req, "sk-x", &t).unwrap();
        assert!(out.contains("\"ok\":true"));
    }

    #[test]
    fn caller_falls_through_to_nudge_tier2() {
        let cfg = ProviderConfig::defaults(ProviderKind::Deepseek, "deepseek-chat");
        let req = StructuredRequest::new("sys", "u", schema(), "r", 0.0, 1024);
        let t = MockTransport::new(vec![
            Ok((500, "server error".into())), // tier-1 HTTP error
            Ok((200, ok_body())),             // tier-2 (nudged) succeeds
        ]);
        let out = call_structured(&cfg, &req, "sk-x", &t).unwrap();
        assert!(out.contains("\"ok\":true"));
    }

    #[test]
    fn caller_falls_through_to_json_object_tier3() {
        let cfg = ProviderConfig::defaults(ProviderKind::Deepseek, "deepseek-chat");
        let req = StructuredRequest::new("sys", "u", schema(), "r", 0.0, 1024);
        let t = MockTransport::new(vec![
            Ok((500, "x".into())), // tier-1
            Ok((500, "y".into())), // tier-2
            Ok((200, ok_body())),  // tier-3 json_object
        ]);
        let out = call_structured(&cfg, &req, "sk-x", &t).unwrap();
        assert!(out.contains("\"ok\":true"));
    }

    #[test]
    fn caller_surfaces_scrubbed_error_when_all_tiers_fail() {
        let cfg = ProviderConfig::defaults(ProviderKind::Deepseek, "deepseek-chat");
        let req = StructuredRequest::new("sys", "u", schema(), "r", 0.0, 1024);
        let t = MockTransport::new(vec![
            Ok((500, "secret-leaked-xyz".into())), // tier-1
            Ok((500, "y".into())),                 // tier-2
            Ok((500, "z".into())),                 // tier-3
        ]);
        let err = call_structured(&cfg, &req, "secret-leaked-xyz", &t).unwrap_err();
        match err {
            LlmError::Http { body, .. } => {
                assert!(!body.contains("secret-leaked-xyz"), "key must be scrubbed");
                assert!(body.contains("<redacted>"));
            }
            other => panic!("expected Http error, got {:?}", other),
        }
    }

    #[test]
    fn anthropic_caller_skips_json_object_tier() {
        // Anthropic has no tier-3; two failures surface the first error (only 2 sends happen).
        let cfg = ProviderConfig::defaults(ProviderKind::Anthropic, "claude-haiku-4-5");
        let req = StructuredRequest::new("sys", "u", schema(), "r", 0.0, 1024);
        let t = MockTransport::new(vec![
            Ok((500, "a".into())),
            Ok((500, "b".into())),
            Ok((200, ok_body())), // would be tier-3 — must NOT be reached for Anthropic
        ]);
        let err = call_structured(&cfg, &req, "k", &t).unwrap_err();
        assert!(matches!(err, LlmError::Http { .. }));
    }

    #[test]
    fn parse_json_handles_schema_and_unicode() {
        let s = "{\"type\":\"object\",\"emoji\":\"你好\",\"n\":-3,\"f\":2.5,\"arr\":[true,null]}";
        let j = parse_json(s).unwrap();
        let out = j.to_string();
        assert!(out.contains("\"emoji\":\"你好\""));
        assert!(out.contains("\"n\":-3"));
        assert!(out.contains("\"f\":2.5"));
        assert!(out.contains("[true,null]"));
    }
}
