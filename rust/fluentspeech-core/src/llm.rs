//! Port of `FluentSpeechCore/LLM/*` (ARCHITECTURE.md §6.3, §9).
//!
//! Two wire formats behind one structured-output pipeline:
//! - OpenAI-compatible (DeepSeek/OpenAI/Ollama/OpenRouter): `response_format` json_schema strict,
//!   tier-3 fallback to json_object with the schema inlined into the prompt.
//! - Anthropic native (Claude): tool_use + strict `input_schema` (no json_object fallback).
//!
//! Production-backed: request bodies are built with [`serde_json::Value`] and responses are parsed
//! with serde_json; the 3-tier caller is an `async fn` generic over a `send` closure so it is both
//! unit-testable (inject an instant-future mock) and production-backed (via
//! [`call_structured_with_client`] + a real [`reqwest::Client`]).

use std::fmt;
use std::future::Future;

use serde_json::{json, Value};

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
/// omitted here (host layer owns identity).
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

/// Plain HTTP request envelope. The adapters build this; [`call_structured`] converts it into a
/// real `reqwest::Request` (see [`send_reqwest`]). Kept as a plain struct so request-construction
/// and [`SecretScrubber::redacted`] are unit-testable without a live socket.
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
        let schema: Value = serde_json::from_str(&request.schema_json)
            .map_err(|_| LlmError::InvalidResponse("schema is not valid JSON".into()))?;
        let body = json!({
            "model": self.config.model,
            "messages": [
                {"role": "system", "content": request.system_prompt},
                {"role": "user", "content": request.user_message},
            ],
            "temperature": request.temperature,
            "max_tokens": request.max_tokens,
            "response_format": {
                "type": "json_schema",
                "json_schema": {
                    "name": request.schema_name,
                    "strict": true,
                    "schema": schema,
                },
            },
        });
        Ok(HttpRequest {
            method: "POST".into(),
            url,
            headers: vec![
                ("Content-Type".into(), "application/json".into()),
                ("Authorization".into(), format!("Bearer {}", api_key)),
            ],
            body: serde_json::to_string(&body)
                .map_err(|e| LlmError::InvalidResponse(e.to_string()))?,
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
        let body = json!({
            "model": self.config.model,
            "messages": [
                {"role": "system", "content": request.system_prompt},
                {"role": "user", "content": inlined},
            ],
            "temperature": request.temperature,
            "max_tokens": request.max_tokens,
            "response_format": {"type": "json_object"},
        });
        Ok(HttpRequest {
            method: "POST".into(),
            url,
            headers: vec![
                ("Content-Type".into(), "application/json".into()),
                ("Authorization".into(), format!("Bearer {}", api_key)),
            ],
            body: serde_json::to_string(&body)
                .map_err(|e| LlmError::InvalidResponse(e.to_string()))?,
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
        let schema: Value = serde_json::from_str(&request.schema_json)
            .map_err(|_| LlmError::InvalidResponse("schema is not valid JSON".into()))?;
        let body = json!({
            "model": self.config.model,
            "max_tokens": request.max_tokens,
            "temperature": request.temperature,
            "system": [
                {
                    "type": "text",
                    "text": request.system_prompt,
                    "cache_control": {"type": "ephemeral"},
                }
            ],
            "messages": [
                {"role": "user", "content": request.user_message},
            ],
            "tools": [
                {
                    "name": request.schema_name,
                    "description": "Return the analysis result as a structured object.",
                    "input_schema": schema,
                }
            ],
            "tool_choice": {"type": "tool", "name": request.schema_name},
        });
        Ok(HttpRequest {
            method: "POST".into(),
            url,
            headers: vec![
                ("Content-Type".into(), "application/json".into()),
                ("x-api-key".into(), api_key.to_string()),
                ("anthropic-version".into(), "2023-06-01".into()),
            ],
            body: serde_json::to_string(&body)
                .map_err(|e| LlmError::InvalidResponse(e.to_string()))?,
        })
    }
}

// ===========================================================================
// Response extraction (serde_json-backed)
// ===========================================================================

/// OpenAI/DeepSeek: pull the `content` string from `choices[0].message.content`. The content is
/// itself a JSON object serialized as a string; we return that inner object text for the caller to
/// deserialize into typed structs at the decode boundary.
pub fn extract_structured_openai(body: &str) -> Result<String, LlmError> {
    let v: Value = serde_json::from_str(body)
        .map_err(|e| LlmError::InvalidResponse(format!("body is not valid JSON: {e}")))?;
    let content = v
        .get("choices")
        .and_then(|c| c.as_array())
        .and_then(|c| c.first())
        .and_then(|c| c.get("message"))
        .and_then(|m| m.get("content"))
        .and_then(|c| c.as_str())
        .ok_or(LlmError::NoStructuredOutput)?;
    Ok(content.to_string())
}

/// Anthropic: pull the `input` object from the `content[].input` tool_use block. Returns the object
/// serialized back to a JSON string.
pub fn extract_structured_anthropic(body: &str) -> Result<String, LlmError> {
    let v: Value = serde_json::from_str(body)
        .map_err(|e| LlmError::InvalidResponse(format!("body is not valid JSON: {e}")))?;
    let content = v
        .get("content")
        .and_then(|c| c.as_array())
        .ok_or(LlmError::NoStructuredOutput)?;
    for item in content {
        if item.get("type").and_then(|t| t.as_str()) == Some("tool_use") {
            if let Some(input) = item.get("input") {
                return serde_json::to_string(input)
                    .map_err(|e| LlmError::InvalidResponse(e.to_string()));
            }
        }
    }
    Err(LlmError::NoStructuredOutput)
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
// 3-tier control flow (ARCHITECTURE.md §6.3) — async, transport-injectable
// ===========================================================================

/// Convert the plain [`HttpRequest`] envelope into a real HTTP round-trip via [`reqwest::Client`].
/// This is the production transport used by [`call_structured_with_client`].
async fn send_reqwest(
    client: reqwest::Client,
    req: HttpRequest,
) -> Result<(u16, String), LlmError> {
    use reqwest::header::{HeaderName, HeaderValue};
    let method = reqwest::Method::from_bytes(req.method.as_bytes())
        .map_err(|e| LlmError::Transport(format!("bad method: {e}")))?;
    let url = reqwest::Url::parse(&req.url)
        .map_err(|e| LlmError::BadEndpoint(format!("{}: {e}", req.url)))?;
    let mut http_req = reqwest::Request::new(method, url);
    {
        let headers = http_req.headers_mut();
        for (k, v) in &req.headers {
            let name = HeaderName::from_bytes(k.as_bytes())
                .map_err(|e| LlmError::Transport(format!("bad header name {k}: {e}")))?;
            let value = HeaderValue::from_str(v.as_str())
                .map_err(|e| LlmError::Transport(format!("bad header value: {e}")))?;
            headers.append(name, value);
        }
    }
    *http_req.body_mut() = Some(req.body.into());
    let resp = client
        .execute(http_req)
        .await
        .map_err(|e| LlmError::Transport(e.to_string()))?;
    let status = resp.status().as_u16();
    let text = resp
        .text()
        .await
        .map_err(|e| LlmError::Transport(e.to_string()))?;
    Ok((status, text))
}

/// One strict-tier attempt: build the strict request, `send` it, and on 2xx extract the structured
/// object. On non-2xx returns the scrubbed HTTP error.
async fn try_strict<F, Fut>(
    config: &ProviderConfig,
    request: &StructuredRequest,
    api_key: &str,
    send: &F,
) -> Result<String, LlmError>
where
    F: Fn(HttpRequest) -> Fut,
    Fut: Future<Output = Result<(u16, String), LlmError>>,
{
    let req = match config.wire_format {
        WireFormat::OpenAICompatible => {
            OpenAICompatAdapter::new(config.clone()).build_request(request, api_key)?
        }
        WireFormat::Anthropic => {
            AnthropicAdapter::new(config.clone()).build_request(request, api_key)?
        }
    };
    let (status, body) = send(req).await?;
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

/// Tier-3 (OpenAI-only) attempt: json_object mode.
async fn try_json_object<F, Fut>(
    config: &ProviderConfig,
    request: &StructuredRequest,
    api_key: &str,
    send: &F,
) -> Result<String, LlmError>
where
    F: Fn(HttpRequest) -> Fut,
    Fut: Future<Output = Result<(u16, String), LlmError>>,
{
    let req =
        OpenAICompatAdapter::new(config.clone()).build_json_object_request(request, api_key)?;
    let (status, body) = send(req).await?;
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
/// Generic over a `send` closure so the tier logic is unit-testable (inject an instant-future mock)
/// AND production-backed (via [`call_structured_with_client`]). Returns the structured object as a
/// JSON text (serde_json parses it into typed structs at the call site, mirroring Swift's
/// `[String: Any]` decode boundary).
pub async fn call_structured<F, Fut>(
    config: &ProviderConfig,
    request: &StructuredRequest,
    api_key: &str,
    send: F,
) -> Result<String, LlmError>
where
    F: Fn(HttpRequest) -> Fut,
    Fut: Future<Output = Result<(u16, String), LlmError>>,
{
    let first_err = match try_strict(config, request, api_key, &send).await {
        Ok(s) => return Ok(s),
        Err(e) => e,
    };
    let nudged = request.nudged();
    if let Ok(s) = try_strict(config, &nudged, api_key, &send).await {
        return Ok(s);
    }
    if config.wire_format == WireFormat::OpenAICompatible {
        if let Ok(s) = try_json_object(config, request, api_key, &send).await {
            return Ok(s);
        }
    }
    Err(first_err)
}

/// Production entry point: run [`call_structured`] against a real [`reqwest::Client`]. Each tier's
/// [`HttpRequest`] is converted to a `reqwest::Request` by [`send_reqwest`] and sent over TLS
/// (`rustls` + `ring`, no system TLS deps).
pub async fn call_structured_with_client(
    client: &reqwest::Client,
    config: &ProviderConfig,
    request: &StructuredRequest,
    api_key: &str,
) -> Result<String, LlmError> {
    let send = |req: HttpRequest| send_reqwest(client.clone(), req);
    call_structured(config, request, api_key, send).await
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

    /// Mirror of LLMTests.testOpenAIExtractParsesContentString — now via serde_json.
    #[test]
    fn openai_extract_parses_content_string() {
        let payload = "{\"choices\":[{\"message\":{\"content\":\"{\\\"triggers\\\":[],\\\"topic_estimate\\\":\\\"x\\\",\\\"overall_assessment\\\":\\\"y\\\"}\"}}]}";
        let s = extract_structured_openai(payload).unwrap();
        assert!(s.contains("topic_estimate"));
        assert!(s.contains("\"x\""));
        assert!(s.contains("\"y\""));
    }

    /// Mirror of LLMTests.testAnthropicExtractParsesToolUseInput — now via serde_json.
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
    fn openai_json_object_request_shape() {
        let cfg = ProviderConfig::defaults(ProviderKind::Deepseek, "deepseek-chat");
        let adapter = OpenAICompatAdapter::new(cfg);
        let req = StructuredRequest::new("sys", "u", schema(), "realtime_result", 0.0, 1024);
        let http = adapter.build_json_object_request(&req, "sk-test").unwrap();
        assert!(http.body.contains("\"json_object\""));
        assert!(!http.body.contains("\"json_schema\""));
        assert!(http.body.contains("仅返回 JSON 对象"));
    }

    /// serde_json preserves the exact schema bytes through build_request (parse + re-emit).
    #[test]
    fn schema_round_trips_through_serde_json() {
        let cfg = ProviderConfig::defaults(ProviderKind::Openai, "gpt-4o");
        let adapter = OpenAICompatAdapter::new(cfg);
        let req = StructuredRequest::new("sys", "u", schema(), "realtime_result", 0.0, 2048);
        let http = adapter.build_request(&req, "sk-x").unwrap();
        // The schema object survives parse → re-emit intact (key/value present, valid JSON).
        let body: Value = serde_json::from_str(&http.body).unwrap();
        let schema_obj = &body["response_format"]["json_schema"]["schema"];
        assert_eq!(schema_obj["type"], "object");
        assert_eq!(schema_obj["properties"]["topic_estimate"]["type"], "string");
        assert!(schema_obj["required"].is_array());
    }

    /// Build a mock `send` closure that drains `responses` in order and never panics (returns a
    /// Transport error once exhausted). Each call returns an instant `Ready` future.
    fn mock_send(
        responses: Vec<Result<(u16, String), LlmError>>,
    ) -> impl Fn(HttpRequest) -> std::future::Ready<Result<(u16, String), LlmError>> {
        // Reverse once at build time so each call is a single `borrow_mut().pop()` (no double
        // borrow) while still draining in the caller's insertion order.
        let cell = RefCell::new(responses.into_iter().rev().collect::<Vec<_>>());
        move |_req: HttpRequest| match cell.borrow_mut().pop() {
            Some(r) => std::future::ready(r),
            None => std::future::ready(Err(LlmError::Transport("no more mock responses".into()))),
        }
    }

    fn ok_body() -> String {
        // content is the JSON object string {"ok":true}
        "{\"choices\":[{\"message\":{\"content\":\"{\\\"ok\\\":true}\"}}]}".into()
    }

    #[tokio::test]
    async fn caller_succeeds_on_strict_tier1() {
        let cfg = ProviderConfig::defaults(ProviderKind::Deepseek, "deepseek-chat");
        let req = StructuredRequest::new("sys", "u", schema(), "r", 0.0, 1024);
        let send = mock_send(vec![Ok((200, ok_body()))]);
        let out = call_structured(&cfg, &req, "sk-x", send).await.unwrap();
        assert!(out.contains("\"ok\":true"));
    }

    #[tokio::test]
    async fn caller_falls_through_to_nudge_tier2() {
        let cfg = ProviderConfig::defaults(ProviderKind::Deepseek, "deepseek-chat");
        let req = StructuredRequest::new("sys", "u", schema(), "r", 0.0, 1024);
        let send = mock_send(vec![
            Ok((500, "server error".into())), // tier-1 HTTP error
            Ok((200, ok_body())),             // tier-2 (nudged) succeeds
        ]);
        let out = call_structured(&cfg, &req, "sk-x", send).await.unwrap();
        assert!(out.contains("\"ok\":true"));
    }

    #[tokio::test]
    async fn caller_falls_through_to_json_object_tier3() {
        let cfg = ProviderConfig::defaults(ProviderKind::Deepseek, "deepseek-chat");
        let req = StructuredRequest::new("sys", "u", schema(), "r", 0.0, 1024);
        let send = mock_send(vec![
            Ok((500, "x".into())), // tier-1
            Ok((500, "y".into())), // tier-2
            Ok((200, ok_body())),  // tier-3 json_object
        ]);
        let out = call_structured(&cfg, &req, "sk-x", send).await.unwrap();
        assert!(out.contains("\"ok\":true"));
    }

    #[tokio::test]
    async fn caller_surfaces_scrubbed_error_when_all_tiers_fail() {
        let cfg = ProviderConfig::defaults(ProviderKind::Deepseek, "deepseek-chat");
        let req = StructuredRequest::new("sys", "u", schema(), "r", 0.0, 1024);
        let send = mock_send(vec![
            Ok((500, "secret-leaked-xyz".into())), // tier-1
            Ok((500, "y".into())),                 // tier-2
            Ok((500, "z".into())),                 // tier-3
        ]);
        let err = call_structured(&cfg, &req, "secret-leaked-xyz", send)
            .await
            .unwrap_err();
        match err {
            LlmError::Http { body, .. } => {
                assert!(!body.contains("secret-leaked-xyz"), "key must be scrubbed");
                assert!(body.contains("<redacted>"));
            }
            other => panic!("expected Http error, got {:?}", other),
        }
    }

    #[tokio::test]
    async fn anthropic_caller_skips_json_object_tier() {
        // Anthropic has no tier-3; two failures surface the first error (only 2 sends happen).
        let cfg = ProviderConfig::defaults(ProviderKind::Anthropic, "claude-haiku-4-5");
        let req = StructuredRequest::new("sys", "u", schema(), "r", 0.0, 1024);
        let send = mock_send(vec![
            Ok((500, "a".into())),
            Ok((500, "b".into())),
            Ok((200, ok_body())), // would be tier-3 — must NOT be reached for Anthropic
        ]);
        let err = call_structured(&cfg, &req, "k", send).await.unwrap_err();
        assert!(matches!(err, LlmError::Http { .. }));
    }
}
