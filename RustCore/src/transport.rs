//! Codex app-server stdio transport: request framing, strict envelope
//! parsing, and a session driver — proven offline against a fake
//! transport.
//!
//! The shipped Swift app does not talk to `codex app-server` (Codex
//! pings go through the Work chat; usage comes from the web surface).
//! Reading provider-reported Codex limits and discovering models
//! through the provider's own local CLI interface is new wiring for the
//! Rust engine, per the goal. This module owns the wire format; the
//! caller owns the process. Nothing here spawns `codex`, and tests use
//! a scripted fake transport — no live traffic.
//!
//! # Verified schema facts (local `generate-json-schema`, Codex 0.166.0)
//!
//! - Requests are JSON-RPC objects requiring `id` (string or int64) and
//!   `method`; `params` is optional unless the method requires it.
//! - `initialize` params require `clientInfo {name, version}`
//!   (`capabilities` is optional with all-default fields — omitted here).
//! - After the initialize response the client sends the `initialized`
//!   notification (`ClientNotification` schema).
//! - `account/rateLimits/read` requires only `id` + `method`
//!   (`GetAccountRateLimitsParams | null`, both optional) — `params` is
//!   omitted entirely.
//! - `model/list` params are all optional: `cursor`, `includeHidden`,
//!   `limit` (uint32). Discovery passes `includeHidden: true` so every
//!   model is displayed; hidden rows still fail closed in `discovery`.
//! - Notifications carry `method` and no `id`.
//!
//! # Strict inbound parsing
//!
//! Inbound lines are parsed with serde_json (audited standard parser),
//! never a hand-rolled scanner. On top of grammar validity the envelope
//! check enforces, fail-closed:
//!
//! - Lines over [`MAX_LINE_BYTES`] are rejected before parsing.
//! - Duplicate or unknown top-level keys are rejected (manual visitor;
//!   derived structs would also catch duplicates, but the explicit
//!   visitor keeps the rule obvious and total). A notification may also
//!   carry the CLI's optional unsigned `emittedAtMs` timestamp.
//! - `id` must be an integer (this crate issues integer ids only):
//!   string/float/null ids are malformed.
//! - Exactly one outcome per line: `id` requires exactly one of
//!   `result` / `error` / `method` (server request); `params` is only
//!   valid alongside `method`. Anything else is malformed.
//! - Server-initiated requests are surfaced as
//!   [`SessionError::UnsupportedCallback`] by the driver — never
//!   auto-answered: the session is torn down instead.
//! - Responses whose `id` does not match the outstanding request are
//!   [`SessionError::MismatchedId`], never silently accepted.

use serde::Deserialize;
use serde::de::{self, Visitor};
use serde_json::{Value, json};

/// Maximum accepted inbound line length in bytes. App-server payloads
/// (rate limits, model pages) are far below this; the cap exists so a
/// runaway peer cannot force unbounded buffering.
pub const MAX_LINE_BYTES: usize = 1_048_576;

/// Maximum `model/list` pages the driver will walk in one discovery.
pub const MAX_MODEL_LIST_PAGES: usize = 100;

/// Maximum notifications skipped while awaiting one response. A peer
/// that never answers but keeps notifying fails closed at this bound
/// instead of looping forever.
pub const MAX_NOTICES_PER_RESPONSE: usize = 100;

// ---------------------------------------------------------------------------
// Outbound framing (serde_json construction; exact schema shapes above)
// ---------------------------------------------------------------------------

/// `initialize` request. `capabilities` omitted (all-default fields).
pub fn initialize_request(id: i64, client_name: &str, client_version: &str) -> String {
    // Serializing a constructed Value to a String cannot fail.
    serde_json::to_string(&json!({
        "id": id,
        "method": "initialize",
        "params": {"clientInfo": {"name": client_name, "version": client_version}},
    }))
    .expect("serializing a constructed Value cannot fail")
}

/// Notification sent after a successful `initialize` response.
pub fn initialized_notification() -> String {
    serde_json::to_string(&json!({"method": "initialized"}))
        .expect("serializing a constructed Value cannot fail")
}

/// `account/read` requires a params object on the installed CLI.
/// Explicitly disable token refresh for the read-only probe.
pub fn account_read_request(id: i64) -> String {
    serde_json::to_string(&json!({
        "id": id, "method": "account/read", "params": {"refreshToken": false},
    }))
    .expect("serializing a constructed Value cannot fail")
}

/// `account/login/start` request for the supported ChatGPT device-code flow.
pub fn device_code_login_start_request(id: i64) -> String {
    serde_json::to_string(&json!({
        "id": id,
        "method": "account/login/start",
        "params": {"type": "chatgptDeviceCode"},
    }))
    .expect("serializing a constructed Value cannot fail")
}

/// Validated, displayable details returned by the device-code login flow.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct DeviceCodeLoginStart {
    pub login_id: String,
    pub user_code: String,
    pub verification_url: String,
}

impl DeviceCodeLoginStart {
    fn from_result(result: &Value) -> Result<Self, SessionError> {
        let login_id = result.get("loginId").and_then(Value::as_str);
        let user_code = result.get("userCode").and_then(Value::as_str);
        let verification_url = result.get("verificationUrl").and_then(Value::as_str);
        let valid_url = verification_url.filter(|url| supported_verification_url(url));

        if result.get("type").and_then(Value::as_str) != Some("chatgptDeviceCode") {
            return Err(SessionError::Malformed(
                "invalid device-code login response".to_string(),
            ));
        }
        let (Some(login_id), Some(user_code), Some(verification_url)) = (
            valid_login_text(login_id, 256),
            valid_login_text(user_code, 128),
            valid_url,
        ) else {
            return Err(SessionError::Malformed(
                "invalid device-code login response".to_string(),
            ));
        };

        Ok(Self {
            login_id: login_id.to_string(),
            user_code: user_code.to_string(),
            verification_url: verification_url.to_string(),
        })
    }
}

fn valid_login_text(value: Option<&str>, max_bytes: usize) -> Option<&str> {
    value.filter(|text| {
        !text.is_empty()
            && text.len() <= max_bytes
            && text.trim() == *text
            && !text.chars().any(char::is_control)
    })
}

fn supported_verification_url(url: &str) -> bool {
    let Some(remainder) = url.strip_prefix("https://") else {
        return false;
    };
    let authority_end = remainder.find(['/', '?', '#']).unwrap_or(remainder.len());
    let authority = &remainder[..authority_end];
    authority.eq_ignore_ascii_case("auth.openai.com")
        && remainder.as_bytes().get(authority_end) == Some(&b'/')
        && !remainder[authority_end..]
            .chars()
            .any(|character| character.is_whitespace() || character == '\\')
}

/// `account/rateLimits/read` request. `params` omitted (schema-valid:
/// the method requires only `id` and `method`).
pub fn rate_limits_request(id: i64) -> String {
    serde_json::to_string(&json!({"id": id, "method": "account/rateLimits/read"}))
        .expect("serializing a constructed Value cannot fail")
}

/// `model/list` request. Only set fields are emitted; `params` is
/// omitted entirely when nothing is set. Pass `include_hidden = true`
/// to discover every model for display (hidden rows fail closed at
/// catalog conversion; see `discovery`).
pub fn model_list_request(
    id: i64,
    cursor: Option<&str>,
    include_hidden: bool,
    limit: Option<u32>,
) -> String {
    let mut params = serde_json::Map::new();
    if let Some(cursor) = cursor {
        params.insert("cursor".to_string(), json!(cursor));
    }
    if include_hidden {
        params.insert("includeHidden".to_string(), json!(true));
    }
    if let Some(limit) = limit {
        params.insert("limit".to_string(), json!(limit));
    }
    let mut request = json!({"id": id, "method": "model/list"});
    if !params.is_empty() {
        request["params"] = Value::Object(params);
    }
    serde_json::to_string(&request).expect("serializing a constructed Value cannot fail")
}

// ---------------------------------------------------------------------------
// Strict inbound envelope parsing
// ---------------------------------------------------------------------------

/// One parsed inbound JSON-RPC envelope. Payloads stay as
/// [`serde_json::Value`] for the typed adapters (`codex`, `discovery`).
#[derive(Clone, Debug, PartialEq)]
pub enum ParsedLine {
    /// `id` + `result`: the response to our outstanding request.
    Result { id: i64, result: Value },
    /// `id` + `error`: our outstanding request failed at the server.
    Error { id: i64, error: Value },
    /// `id` + `method`: a server-initiated request (callback). The
    /// session driver rejects these; they are never auto-answered.
    ServerRequest {
        id: i64,
        method: String,
        params: Option<Value>,
    },
    /// `method` with no `id`: a notification.
    Notification {
        method: String,
        params: Option<Value>,
    },
}

/// Why a line was rejected.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum ParseLineError {
    /// Line exceeded the byte limit (checked before parsing).
    TooLong { limit: usize },
    /// Invalid JSON, duplicate/unknown keys, non-integer id, or an
    /// ambiguous envelope shape (see module docs).
    Malformed(String),
}

impl std::fmt::Display for ParseLineError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::TooLong { limit } => write!(f, "line exceeds {limit} bytes"),
            Self::Malformed(reason) => write!(f, "malformed line: {reason}"),
        }
    }
}

impl std::error::Error for ParseLineError {}

/// Raw envelope fields before shape classification. Presence of
/// `result`/`error` is tracked separately from null payloads via the
/// double-`Option`.
struct EnvelopeProbe {
    id: Option<i64>,
    method: Option<String>,
    params: Option<Value>,
    result: Option<Option<Value>>,
    error: Option<Option<Value>>,
}

impl<'de> Deserialize<'de> for EnvelopeProbe {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        struct ProbeVisitor;

        impl<'de> Visitor<'de> for ProbeVisitor {
            type Value = EnvelopeProbe;

            fn expecting(&self, formatter: &mut std::fmt::Formatter) -> std::fmt::Result {
                formatter.write_str("a JSON-RPC envelope object")
            }

            fn visit_map<A>(self, mut map: A) -> Result<Self::Value, A::Error>
            where
                A: serde::de::MapAccess<'de>,
            {
                let mut probe = EnvelopeProbe {
                    id: None,
                    method: None,
                    params: None,
                    result: None,
                    error: None,
                };
                let mut seen_id = false;
                let mut seen_method = false;
                let mut seen_params = false;
                let mut seen_emitted_at_ms = false;
                while let Some(key) = map.next_key::<String>()? {
                    match key.as_str() {
                        "id" => {
                            if seen_id {
                                return Err(de::Error::custom("duplicate envelope key `id`"));
                            }
                            seen_id = true;
                            probe.id = map.next_value::<Option<i64>>()?;
                        }
                        "method" => {
                            if seen_method {
                                return Err(de::Error::custom("duplicate envelope key `method`"));
                            }
                            seen_method = true;
                            probe.method = map.next_value::<Option<String>>()?;
                        }
                        "params" => {
                            if seen_params {
                                return Err(de::Error::custom("duplicate envelope key `params`"));
                            }
                            seen_params = true;
                            probe.params = map.next_value::<Option<Value>>()?;
                        }
                        "emittedAtMs" => {
                            if seen_emitted_at_ms {
                                return Err(de::Error::custom("duplicate notification timestamp"));
                            }
                            seen_emitted_at_ms = true;
                            map.next_value::<u64>()?;
                        }
                        "result" => {
                            if probe.result.is_some() {
                                return Err(de::Error::custom("duplicate envelope key `result`"));
                            }
                            probe.result = Some(map.next_value::<Option<Value>>()?);
                        }
                        "error" => {
                            if probe.error.is_some() {
                                return Err(de::Error::custom("duplicate envelope key `error`"));
                            }
                            probe.error = Some(map.next_value::<Option<Value>>()?);
                        }
                        _ => return Err(de::Error::custom("unknown envelope key")),
                    }
                }
                if seen_id && probe.id.is_none() {
                    return Err(de::Error::custom("null envelope id"));
                }
                if seen_emitted_at_ms
                    && (seen_id
                        || probe.method.is_none()
                        || probe.result.is_some()
                        || probe.error.is_some())
                {
                    return Err(de::Error::custom("timestamp outside notification"));
                }
                Ok(probe)
            }
        }

        deserializer.deserialize_map(ProbeVisitor)
    }
}

fn parse_with_limit(line: &str, limit: usize) -> Result<ParsedLine, ParseLineError> {
    if line.len() > limit {
        return Err(ParseLineError::TooLong { limit });
    }
    let probe: EnvelopeProbe = serde_json::from_str(line).map_err(|e| {
        // Type errors may embed raw message fields. Keep only location data.
        ParseLineError::Malformed(format!("invalid envelope at {}:{}", e.line(), e.column()))
    })?;

    let present = [
        probe.result.is_some(),
        probe.error.is_some(),
        probe.method.is_some(),
    ]
    .into_iter()
    .filter(|present| *present)
    .count();

    match probe.id {
        Some(id) => {
            if present != 1 {
                return Err(ParseLineError::Malformed(
                    "id requires exactly one of result/error/method".to_string(),
                ));
            }
            if probe.result.is_some() {
                let result = probe.result.flatten().unwrap_or(Value::Null);
                if probe.params.is_some() && probe.method.is_none() {
                    return Err(ParseLineError::Malformed(
                        "params is only valid with method".to_string(),
                    ));
                }
                Ok(ParsedLine::Result { id, result })
            } else if probe.error.is_some() {
                let error = probe.error.flatten().unwrap_or(Value::Null);
                if probe.params.is_some() && probe.method.is_none() {
                    return Err(ParseLineError::Malformed(
                        "params is only valid with method".to_string(),
                    ));
                }
                Ok(ParsedLine::Error { id, error })
            } else {
                // present == 1 and not result/error => method.
                Ok(ParsedLine::ServerRequest {
                    id,
                    method: probe.method.expect("method present by shape check"),
                    params: probe.params,
                })
            }
        }
        None => {
            if probe.method.is_some() && probe.result.is_none() && probe.error.is_none() {
                Ok(ParsedLine::Notification {
                    method: probe.method.expect("method present by shape check"),
                    params: probe.params,
                })
            } else {
                Err(ParseLineError::Malformed(
                    "no id and not a bare notification".to_string(),
                ))
            }
        }
    }
}

/// Parse and strictly classify one inbound line (see module docs for
/// the fail-closed rules). [`MAX_LINE_BYTES`] applies.
pub fn parse_line(line: &str) -> Result<ParsedLine, ParseLineError> {
    parse_with_limit(line, MAX_LINE_BYTES)
}

// ---------------------------------------------------------------------------
// Session driver over a caller-owned line transport
// ---------------------------------------------------------------------------

/// A line-oriented bidirectional transport (one JSON object per line).
/// The caller owns the real process/pipe; tests substitute a fake.
///
/// Production contract: this crate ships NO production transport.
/// Whoever connects one must guarantee, at their layer, that (a)
/// received lines are length-bounded before buffering (the driver
/// additionally rejects lines over [`MAX_LINE_BYTES`] at parse time,
/// but an unbounded reader could exhaust memory first) and (b) every
/// read is time-bounded, so a stalled peer surfaces as `None`/EOF
/// rather than blocking the session forever. Do not wire a process
/// pipe whose reader lacks both bounds.
pub trait LineTransport {
    fn send_line(&mut self, line: &str);
    fn recv_line(&mut self) -> Option<String>;
}

/// Session failures. The FIRST error of any kind leaves the session
/// permanently unusable (see `Session`): the driver never guesses,
/// retries with a substituted request, answers server callbacks, or
/// resumes a desynchronized stream. Later calls replay the stored
/// error without touching the transport; only a fresh `Session` over
/// a fresh transport recovers. Error values never carry raw server
/// payloads (see `ServerError`), which may contain private data.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum SessionError {
    /// Transport closed (EOF) while awaiting a response.
    Closed,
    /// Inbound line exceeded [`MAX_LINE_BYTES`].
    TooLong { limit: usize },
    /// Inbound line failed strict envelope parsing, or a pagination
    /// cursor had an unexpected type.
    Malformed(String),
    /// Response id did not match the outstanding request id.
    MismatchedId { expected: i64, got: i64 },
    /// Server returned an `error` for our request. Redacted by
    /// design: only the request id and the integer `code` (if the
    /// server sent one) are kept. The raw error payload — message,
    /// data, anything else — is dropped, never stored or displayed,
    /// because it may contain private account data.
    ServerError { id: i64, code: Option<i64> },
    /// More than [`MAX_NOTICES_PER_RESPONSE`] notifications arrived
    /// while awaiting one response.
    TooManyNotices { limit: usize },
    /// Server initiated a request (callback) mid-session. Unsupported:
    /// never auto-answered; tear the session down.
    UnsupportedCallback { id: i64 },
    /// Request id space exhausted (i64 overflow guard).
    IdExhausted,
    /// `model/list` pagination exceeded [`MAX_MODEL_LIST_PAGES`].
    PaginationLimit,
    /// The device-code login completed unsuccessfully. Provider error
    /// text is intentionally discarded because it may contain private data.
    DeviceCodeLoginFailed,
}

impl std::fmt::Display for SessionError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Closed => write!(f, "transport closed while awaiting response"),
            Self::TooLong { limit } => write!(f, "line exceeds {limit} bytes"),
            Self::Malformed(reason) => write!(f, "malformed line: {reason}"),
            Self::MismatchedId { expected, got } => {
                write!(
                    f,
                    "response id {got} does not match outstanding request {expected}"
                )
            }
            Self::ServerError { id, code } => match code {
                Some(code) => write!(f, "server error for request {id} (code {code})"),
                None => write!(f, "server error for request {id}"),
            },
            Self::TooManyNotices { limit } => {
                write!(
                    f,
                    "more than {limit} notifications while awaiting a response"
                )
            }
            Self::UnsupportedCallback { id } => {
                write!(f, "unsupported server callback (id {id})")
            }
            Self::IdExhausted => write!(f, "request id space exhausted"),
            Self::PaginationLimit => write!(f, "model/list pagination limit exceeded"),
            Self::DeviceCodeLoginFailed => write!(f, "device-code login was not completed"),
        }
    }
}

impl std::error::Error for SessionError {}

impl From<ParseLineError> for SessionError {
    fn from(error: ParseLineError) -> Self {
        match error {
            ParseLineError::TooLong { limit } => Self::TooLong { limit },
            ParseLineError::Malformed(reason) => Self::Malformed(reason),
        }
    }
}

/// Minimal synchronous app-server session: sequential request/response
/// with strict id correlation, notifications skipped while awaiting a
/// response (bounded by [`MAX_NOTICES_PER_RESPONSE`]), everything else
/// an error.
///
/// Unusable-state rule: the first error of any kind poisons the
/// session permanently. There is deliberately no reset/retry API —
/// correlation, framing, callback, flood, EOF, and pagination errors
/// all mean the stream can no longer be trusted to align requests
/// with responses. Every later call replays the stored error without
/// sending or reading anything. Recovery is a fresh `Session` over a
/// fresh transport.
pub struct Session<T: LineTransport> {
    transport: T,
    next_id: i64,
    failure: Option<SessionError>,
    device_code_login_id: Option<String>,
    device_code_login_completed: bool,
}

impl<T: LineTransport> Session<T> {
    pub fn new(transport: T, first_id: i64) -> Self {
        Self {
            transport,
            next_id: first_id,
            failure: None,
            device_code_login_id: None,
            device_code_login_completed: false,
        }
    }

    /// Access the underlying transport (e.g. a fake's sent-line log).
    pub fn transport(&mut self) -> &mut T {
        &mut self.transport
    }

    fn alloc_id(&mut self) -> Result<i64, SessionError> {
        let id = self.next_id;
        self.next_id = self
            .next_id
            .checked_add(1)
            .ok_or(SessionError::IdExhausted)?;
        Ok(id)
    }

    /// Send one request built by `build(id)` and await its matching
    /// result. Notifications are skipped up to
    /// [`MAX_NOTICES_PER_RESPONSE`]; mismatched ids, server errors,
    /// server callbacks, malformed lines, and EOF are errors. Any
    /// error poisons the session (see `Session` docs).
    fn call(&mut self, build: impl FnOnce(i64) -> String) -> Result<Value, SessionError> {
        if let Some(failure) = &self.failure {
            return Err(failure.clone());
        }
        match self.call_inner(build) {
            Ok(result) => Ok(result),
            Err(error) => {
                self.failure = Some(error.clone());
                Err(error)
            }
        }
    }

    fn call_inner(&mut self, build: impl FnOnce(i64) -> String) -> Result<Value, SessionError> {
        let id = self.alloc_id()?;
        self.transport.send_line(&build(id));
        let mut notices = 0usize;
        loop {
            let line = self.transport.recv_line().ok_or(SessionError::Closed)?;
            match parse_line(&line)? {
                ParsedLine::Result { id: got, result } => {
                    if got == id {
                        return Ok(result);
                    }
                    return Err(SessionError::MismatchedId { expected: id, got });
                }
                ParsedLine::Error { id: got, error } => {
                    if got == id {
                        // Redacted: keep only the integer code, drop
                        // message/data and everything else (private
                        // data must never reach error storage/display).
                        let code = error.get("code").and_then(Value::as_i64);
                        return Err(SessionError::ServerError { id: got, code });
                    }
                    return Err(SessionError::MismatchedId { expected: id, got });
                }
                ParsedLine::Notification { .. } => {
                    notices += 1;
                    if notices > MAX_NOTICES_PER_RESPONSE {
                        return Err(SessionError::TooManyNotices {
                            limit: MAX_NOTICES_PER_RESPONSE,
                        });
                    }
                    continue;
                }
                ParsedLine::ServerRequest { id: got, .. } => {
                    return Err(SessionError::UnsupportedCallback { id: got });
                }
            }
        }
    }

    /// `initialize` handshake, then the `initialized` notification.
    pub fn initialize(
        &mut self,
        client_name: &str,
        client_version: &str,
    ) -> Result<(), SessionError> {
        self.call(|id| initialize_request(id, client_name, client_version))?;
        self.transport.send_line(&initialized_notification());
        Ok(())
    }

    /// `account/read`; returns the `result` payload as JSON for
    /// `codex::GetAccountResponse` subscription-auth verification.
    pub fn account_json(&mut self) -> Result<String, SessionError> {
        Ok(self.call(account_read_request)?.to_string())
    }

    /// Begin ChatGPT device-code authorization. The returned URL is
    /// restricted to OpenAI's HTTPS auth host before it can reach UI code.
    /// A session owns at most one login flow so optional completion IDs
    /// remain unambiguous on this dedicated app-server connection.
    pub fn begin_device_code_login(&mut self) -> Result<DeviceCodeLoginStart, SessionError> {
        if self.device_code_login_id.is_some() {
            let error = SessionError::Malformed("device-code login already started".to_string());
            self.failure = Some(error.clone());
            return Err(error);
        }
        let result = self.call(device_code_login_start_request)?;
        match DeviceCodeLoginStart::from_result(&result) {
            Ok(login) => {
                self.device_code_login_id = Some(login.login_id.clone());
                Ok(login)
            }
            Err(error) => {
                self.failure = Some(error.clone());
                Err(error)
            }
        }
    }

    /// Wait for the completion notification belonging to the single
    /// device-code login started on this session. Only a completion that
    /// echoes the explicit start-response ID is accepted; uncorrelated
    /// completions are ignored under the notification bound. Server error
    /// text is redacted.
    pub fn wait_for_device_code_login_completion(
        &mut self,
        expected_login_id: &str,
    ) -> Result<(), SessionError> {
        if let Some(failure) = &self.failure {
            return Err(failure.clone());
        }
        let result = self.wait_for_device_code_login_completion_inner(expected_login_id);
        if let Err(error) = &result {
            self.failure = Some(error.clone());
        }
        result
    }

    fn wait_for_device_code_login_completion_inner(
        &mut self,
        expected_login_id: &str,
    ) -> Result<(), SessionError> {
        if valid_login_text(Some(expected_login_id), 256).is_none() {
            return Err(SessionError::Malformed(
                "invalid device-code login id".to_string(),
            ));
        }
        if self.device_code_login_id.as_deref() != Some(expected_login_id)
            || self.device_code_login_completed
        {
            return Err(SessionError::Malformed(
                "device-code login completion did not match active login".to_string(),
            ));
        }

        let mut notices = 0usize;
        loop {
            let line = self.transport.recv_line().ok_or(SessionError::Closed)?;
            match parse_line(&line)? {
                ParsedLine::Notification { method, params } => {
                    if method != "account/login/completed" {
                        notices += 1;
                        if notices > MAX_NOTICES_PER_RESPONSE {
                            return Err(SessionError::TooManyNotices {
                                limit: MAX_NOTICES_PER_RESPONSE,
                            });
                        }
                        continue;
                    }

                    let correlated = params
                        .as_ref()
                        .and_then(|params| params.get("loginId"))
                        .and_then(Value::as_str)
                        == Some(expected_login_id);
                    if !correlated {
                        notices += 1;
                        if notices > MAX_NOTICES_PER_RESPONSE {
                            return Err(SessionError::TooManyNotices {
                                limit: MAX_NOTICES_PER_RESPONSE,
                            });
                        }
                        continue;
                    }

                    let Some(params) = params else {
                        return Err(SessionError::Malformed(
                            "invalid device-code login completion".to_string(),
                        ));
                    };
                    let Some(success) = params.get("success").and_then(Value::as_bool) else {
                        return Err(SessionError::Malformed(
                            "invalid device-code login completion".to_string(),
                        ));
                    };
                    if success {
                        self.device_code_login_completed = true;
                        return Ok(());
                    }
                    return Err(SessionError::DeviceCodeLoginFailed);
                }
                ParsedLine::ServerRequest { id, .. } => {
                    return Err(SessionError::UnsupportedCallback { id });
                }
                ParsedLine::Result { .. } | ParsedLine::Error { .. } => {
                    return Err(SessionError::Malformed(
                        "unexpected response while awaiting device-code login".to_string(),
                    ));
                }
            }
        }
    }

    /// `account/rateLimits/read`; returns the `result` payload as JSON
    /// for `codex::GetAccountRateLimitsResponse::from_json`.
    pub fn rate_limits_json(&mut self) -> Result<String, SessionError> {
        Ok(self.call(rate_limits_request)?.to_string())
    }

    /// Walk `model/list` pages (including hidden models, for display)
    /// until `nextCursor` is absent/null; returns each page's `result`
    /// payload as JSON for `discovery::ModelListPage` deserialization.
    /// Fails closed past [`MAX_MODEL_LIST_PAGES`] or on a non-string
    /// cursor, rather than looping or truncating silently.
    pub fn model_list_pages_json(&mut self) -> Result<Vec<String>, SessionError> {
        let mut pages = Vec::new();
        let mut cursor: Option<String> = None;
        // Cursors already sent: a repeated cursor is cyclic/stale
        // pagination, detected immediately instead of looping to
        // the page cap (or the process layer's outbound bound).
        let mut seen_cursors: Vec<String> = Vec::new();
        loop {
            if let Some(sent_cursor) = &cursor {
                if seen_cursors.contains(sent_cursor) {
                    self.failure = Some(SessionError::PaginationLimit);
                    return Err(SessionError::PaginationLimit);
                }
                seen_cursors.push(sent_cursor.clone());
            }
            let result = self.call(|id| model_list_request(id, cursor.as_deref(), true, None))?;
            let next_cursor = match result.get("nextCursor") {
                None | Some(Value::Null) => None,
                Some(Value::String(s)) if !s.is_empty() => Some(s.clone()),
                Some(_) => {
                    let error = SessionError::Malformed(
                        "model/list nextCursor is not a non-empty string".to_string(),
                    );
                    self.failure = Some(error.clone());
                    return Err(error);
                }
            };
            pages.push(result.to_string());
            match next_cursor {
                None => return Ok(pages),
                Some(next) => {
                    if pages.len() >= MAX_MODEL_LIST_PAGES {
                        self.failure = Some(SessionError::PaginationLimit);
                        return Err(SessionError::PaginationLimit);
                    }
                    cursor = Some(next);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::codex::GetAccountRateLimitsResponse;
    use crate::discovery::{ModelListPage, catalog_from_pages};
    use crate::picker::{self, Billing};
    use crate::{Provenance, Window};
    use std::collections::{BTreeMap, BTreeSet, VecDeque};

    // -- outbound framing ---------------------------------------------------

    #[test]
    fn initialize_request_shape() {
        assert_eq!(
            initialize_request(1, "ai-session-tracker", "0.1.0"),
            "{\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"ai-session-tracker\",\"version\":\"0.1.0\"}}}"
        );
    }

    #[test]
    fn initialized_notification_shape() {
        assert_eq!(initialized_notification(), "{\"method\":\"initialized\"}");
    }

    #[test]
    fn device_code_login_start_uses_subscription_flow_and_returns_validated_details() {
        let fake = FakeTransport::raw(&[
            "{\"id\":7,\"result\":{\"type\":\"chatgptDeviceCode\",\"loginId\":\"login-7\",\"userCode\":\"ABCD-EFGH\",\"verificationUrl\":\"https://auth.openai.com/codex/device\"}}",
        ]);
        let mut session = Session::new(fake, 7);

        let login = session.begin_device_code_login().unwrap();

        assert_eq!(login.login_id, "login-7");
        assert_eq!(login.user_code, "ABCD-EFGH");
        assert_eq!(
            login.verification_url,
            "https://auth.openai.com/codex/device"
        );
        assert_eq!(
            session.transport().sent,
            vec!["{\"id\":7,\"method\":\"account/login/start\",\"params\":{\"type\":\"chatgptDeviceCode\"}}".to_string()]
        );
    }

    #[test]
    fn device_code_login_waits_for_matching_completion_after_unrelated_notice() {
        let fake = FakeTransport::raw(&[
            "{\"id\":7,\"result\":{\"type\":\"chatgptDeviceCode\",\"loginId\":\"login-7\",\"userCode\":\"ABCD-EFGH\",\"verificationUrl\":\"https://auth.openai.com/codex/device\"}}",
            "{\"method\":\"account/updated\",\"params\":{}}",
            "{\"method\":\"account/login/completed\",\"params\":{\"success\":true,\"loginId\":\"login-7\"}}",
        ]);
        let mut session = Session::new(fake, 7);
        let login = session.begin_device_code_login().unwrap();

        session
            .wait_for_device_code_login_completion(&login.login_id)
            .unwrap();

        assert_eq!(session.transport().sent.len(), 1);
    }

    #[test]
    fn device_code_login_rejects_a_second_start_on_the_same_session() {
        let fake = FakeTransport::raw(&[
            "{\"id\":7,\"result\":{\"type\":\"chatgptDeviceCode\",\"loginId\":\"login-7\",\"userCode\":\"ABCD-EFGH\",\"verificationUrl\":\"https://auth.openai.com/codex/device\"}}",
        ]);
        let mut session = Session::new(fake, 7);
        session.begin_device_code_login().unwrap();

        let error = session.begin_device_code_login().unwrap_err();

        assert_eq!(
            error,
            SessionError::Malformed("device-code login already started".to_string())
        );
        assert_eq!(session.transport().sent.len(), 1);
    }

    #[test]
    fn device_code_login_ignores_uncorrelated_completion_variants_until_matching() {
        const START: &str = "{\"id\":7,\"result\":{\"type\":\"chatgptDeviceCode\",\"loginId\":\"login-7\",\"userCode\":\"ABCD-EFGH\",\"verificationUrl\":\"https://auth.openai.com/codex/device\"}}";
        let uncorrelated = [
            "{\"method\":\"account/login/completed\",\"params\":{\"success\":true}}",
            "{\"method\":\"account/login/completed\",\"params\":{\"success\":false,\"loginId\":null}}",
            "{\"method\":\"account/login/completed\",\"params\":{\"success\":true,\"loginId\":7}}",
            "{\"method\":\"account/login/completed\",\"params\":{\"success\":false,\"loginId\":\"another-login\"}}",
        ];
        const MATCHED: &str = "{\"method\":\"account/login/completed\",\"params\":{\"success\":true,\"loginId\":\"login-7\"}}";
        let mut lines = vec![START];
        lines.extend(uncorrelated);
        lines.push(MATCHED);

        let fake = FakeTransport::raw(&lines);
        let mut session = Session::new(fake, 7);
        let login = session.begin_device_code_login().unwrap();

        session
            .wait_for_device_code_login_completion(&login.login_id)
            .unwrap();

        assert!(session.transport().raw.is_empty());
        assert_eq!(session.transport().sent.len(), 1);
    }

    #[test]
    fn device_code_login_failure_does_not_expose_server_error_text() {
        let fake = FakeTransport::raw(&[
            "{\"id\":7,\"result\":{\"type\":\"chatgptDeviceCode\",\"loginId\":\"login-7\",\"userCode\":\"ABCD-EFGH\",\"verificationUrl\":\"https://auth.openai.com/codex/device\"}}",
            "{\"method\":\"account/login/completed\",\"params\":{\"success\":false,\"loginId\":\"login-7\",\"error\":\"private-provider-error-marker\"}}",
        ]);
        let mut session = Session::new(fake, 7);
        let login = session.begin_device_code_login().unwrap();

        let error = session
            .wait_for_device_code_login_completion(&login.login_id)
            .unwrap_err();

        assert_eq!(error, SessionError::DeviceCodeLoginFailed);
        assert!(!error.to_string().contains("private-provider-error-marker"));
    }

    #[test]
    fn device_code_login_bounds_uncorrelated_completion_notifications() {
        const START: &str = "{\"id\":7,\"result\":{\"type\":\"chatgptDeviceCode\",\"loginId\":\"login-7\",\"userCode\":\"ABCD-EFGH\",\"verificationUrl\":\"https://auth.openai.com/codex/device\"}}";
        const UNMATCHED: &str = "{\"method\":\"account/login/completed\",\"params\":{\"success\":true,\"loginId\":\"another-login\"}}";
        const MATCHED: &str = "{\"method\":\"account/login/completed\",\"params\":{\"success\":true,\"loginId\":\"login-7\"}}";

        for (count, should_exceed_limit) in [
            (MAX_NOTICES_PER_RESPONSE, false),
            (MAX_NOTICES_PER_RESPONSE + 1, true),
        ] {
            let mut lines = vec![START];
            lines.extend(vec![UNMATCHED; count]);
            lines.push(MATCHED);
            let fake = FakeTransport::raw(&lines);
            let mut session = Session::new(fake, 7);
            let login = session.begin_device_code_login().unwrap();
            let result = session.wait_for_device_code_login_completion(&login.login_id);

            if should_exceed_limit {
                let expected = SessionError::TooManyNotices {
                    limit: MAX_NOTICES_PER_RESPONSE,
                };
                assert_eq!(result, Err(expected.clone()));
                assert_eq!(session.rate_limits_json(), Err(expected));
                assert_eq!(session.transport().sent.len(), 1);
            } else {
                result.unwrap();
                assert!(session.transport().raw.is_empty());
            }
        }
    }

    #[test]
    fn device_code_login_start_rejects_untrusted_verification_urls() {
        let fake = FakeTransport::raw(&[
            "{\"id\":7,\"result\":{\"type\":\"chatgptDeviceCode\",\"loginId\":\"login-7\",\"userCode\":\"ABCD-EFGH\",\"verificationUrl\":\"https://auth.openai.com.evil.example/codex/device\"}}",
        ]);
        let mut session = Session::new(fake, 7);

        assert!(matches!(
            session.begin_device_code_login(),
            Err(SessionError::Malformed(message)) if message == "invalid device-code login response"
        ));
    }

    #[test]
    fn device_code_login_start_rejects_mismatched_response_type() {
        let fake = FakeTransport::raw(&[
            "{\"id\":7,\"result\":{\"type\":\"chatgpt\",\"loginId\":\"login-7\",\"userCode\":\"ABCD-EFGH\",\"verificationUrl\":\"https://auth.openai.com/codex/device\"}}",
        ]);
        let mut session = Session::new(fake, 7);

        assert!(matches!(
            session.begin_device_code_login(),
            Err(SessionError::Malformed(message)) if message == "invalid device-code login response"
        ));
    }

    #[test]
    fn account_read_request_requires_params_and_disables_token_refresh() {
        assert_eq!(
            account_read_request(5),
            "{\"id\":5,\"method\":\"account/read\",\"params\":{\"refreshToken\":false}}"
        );
    }

    #[test]
    fn rate_limits_request_omits_optional_params() {
        assert_eq!(
            rate_limits_request(7),
            "{\"id\":7,\"method\":\"account/rateLimits/read\"}"
        );
    }

    #[test]
    fn model_list_request_emits_only_set_fields() {
        assert_eq!(
            model_list_request(3, None, false, None),
            "{\"id\":3,\"method\":\"model/list\"}"
        );
        assert_eq!(
            model_list_request(3, Some("abc"), true, Some(50)),
            "{\"id\":3,\"method\":\"model/list\",\"params\":{\"cursor\":\"abc\",\"includeHidden\":true,\"limit\":50}}"
        );
        assert_eq!(
            model_list_request(3, None, true, None),
            "{\"id\":3,\"method\":\"model/list\",\"params\":{\"includeHidden\":true}}"
        );
    }

    #[test]
    fn request_strings_are_json_escaped() {
        // Quote, backslash, newline, tab, a raw control char, unicode.
        assert_eq!(
            initialize_request(-2, "a\"b\\c\nd\te\u{1}fé", "1"),
            "{\"id\":-2,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"a\\\"b\\\\c\\nd\\te\\u0001fé\",\"version\":\"1\"}}}"
        );
        assert_eq!(
            model_list_request(1, Some("x\"y\nz"), false, None),
            "{\"id\":1,\"method\":\"model/list\",\"params\":{\"cursor\":\"x\\\"y\\nz\"}}"
        );
    }

    // -- strict inbound parsing ---------------------------------------------

    #[test]
    fn parses_result_error_notification_and_server_request() {
        assert_eq!(
            parse_line("{\"id\":3,\"result\":{\"rateLimits\":{}}}").unwrap(),
            ParsedLine::Result {
                id: 3,
                result: json!({"rateLimits": {}}),
            }
        );
        assert_eq!(
            parse_line("{\"id\":4,\"error\":{\"code\":-32601,\"message\":\"unknown\"}}").unwrap(),
            ParsedLine::Error {
                id: 4,
                error: json!({"code": -32601, "message": "unknown"}),
            }
        );
        assert_eq!(
            parse_line("{\"method\":\"account/rateLimits/updated\",\"params\":{}}").unwrap(),
            ParsedLine::Notification {
                method: "account/rateLimits/updated".to_string(),
                params: Some(json!({})),
            }
        );
        assert_eq!(
            parse_line("{\"id\":9,\"method\":\"attestation/generate\",\"params\":{}}").unwrap(),
            ParsedLine::ServerRequest {
                id: 9,
                method: "attestation/generate".to_string(),
                params: Some(json!({})),
            }
        );
        // result:null is present-with-null, distinct from absent.
        assert_eq!(
            parse_line("{\"id\":5,\"result\":null}").unwrap(),
            ParsedLine::Result {
                id: 5,
                result: Value::Null,
            }
        );
        // Nested fake ids are payload, not envelope.
        assert_eq!(
            parse_line("{\"id\":1,\"result\":{\"id\":999,\"s\":\"{\\\"id\\\":5}\"}}").unwrap(),
            ParsedLine::Result {
                id: 1,
                result: json!({"id": 999, "s": "{\"id\":5}"}),
            }
        );
    }

    #[test]
    fn accepts_only_one_unsigned_timestamp_and_only_on_a_notification() {
        assert!(matches!(
            parse_line(
                r#"{"method":"remoteControl/status/changed","params":{},"emittedAtMs":1760000000000}"#
            ),
            Ok(ParsedLine::Notification { .. })
        ));
        for line in [
            r#"{"id":2,"method":"callback","emittedAtMs":1}"#,
            r#"{"id":2,"result":{},"emittedAtMs":1}"#,
            r#"{"method":"notice","emittedAtMs":1,"emittedAtMs":2}"#,
            r#"{"method":"notice","emittedAtMs":-1}"#,
            r#"{"method":"notice","emittedAtMs":"1"}"#,
            r#"{"id":null,"method":"notice","emittedAtMs":1}"#,
        ] {
            assert!(
                matches!(parse_line(line), Err(ParseLineError::Malformed(_))),
                "{line}"
            );
        }
    }

    #[test]
    fn duplicate_or_unknown_envelope_keys_are_rejected() {
        for line in [
            "{\"id\":1,\"id\":2,\"result\":{}}",
            "{\"id\":null,\"id\":5,\"result\":{}}",
            "{\"id\":1,\"result\":{},\"result\":{}}",
            "{\"method\":\"x\",\"method\":\"y\"}",
            "{\"id\":1,\"result\":{},\"bogus\":1}",
            "{\"id\":1,\"result\":{},\"trace\":{}}",
        ] {
            assert!(
                matches!(parse_line(line), Err(ParseLineError::Malformed(_))),
                "must reject: {line}"
            );
        }
    }

    #[test]
    fn ambiguous_shapes_and_bad_ids_are_rejected() {
        for line in [
            "",                                          // empty
            "not json",                                  // garbage
            "[1,2]",                                     // non-object
            "{\"id\":1,\"result\":{",                    // truncated
            "{\"id\":1,\"result\":{}} extra",            // trailing junk
            "{\"id\":\"1\",\"result\":{}}",              // string id
            "{\"id\":1.5,\"result\":{}}",                // float id
            "{\"id\":null,\"result\":{}}",               // null id
            "{\"id\":1}",                                // id, no outcome
            "{\"result\":{}}",                           // outcome, no id
            "{\"id\":1,\"result\":{},\"error\":{}}",     // result + error
            "{\"id\":1,\"method\":\"x\",\"result\":{}}", // callback + result
            "{\"id\":1,\"result\":{},\"params\":{}}",    // params without method
            "{\"id\":1,\"error\":{},\"params\":{}}",     // params without method
            "{\"method\":5}",                            // non-string method
        ] {
            assert!(
                matches!(parse_line(line), Err(ParseLineError::Malformed(_))),
                "must reject: {line}"
            );
        }
    }

    #[test]
    fn overlong_lines_are_rejected_before_parsing() {
        let line = format!("{{\"id\":1,\"result\":\"{}\"}}", "x".repeat(64));
        assert_eq!(
            parse_with_limit(&line, 32),
            Err(ParseLineError::TooLong { limit: 32 })
        );
        // The production cap constant is the driver's default.
        assert_eq!(MAX_LINE_BYTES, 1_048_576);
    }

    // -- fake stdio transport + session driver -------------------------------

    /// Scripted transport: raw reply lines queued verbatim, or JSON
    /// templates whose `id` is rewritten to the outstanding request id.
    struct FakeTransport {
        raw: VecDeque<String>,
        templates: VecDeque<Value>,
        repeat_last_template: bool,
        last_template: Option<Value>,
        sent: Vec<String>,
    }

    impl FakeTransport {
        fn raw(lines: &[&str]) -> Self {
            Self {
                raw: lines.iter().map(|s| s.to_string()).collect(),
                templates: VecDeque::new(),
                repeat_last_template: false,
                last_template: None,
                sent: Vec::new(),
            }
        }

        fn templated(templates: Vec<Value>, repeat_last_template: bool) -> Self {
            Self {
                raw: VecDeque::new(),
                templates: templates.into(),
                repeat_last_template,
                last_template: None,
                sent: Vec::new(),
            }
        }
    }

    impl LineTransport for FakeTransport {
        fn send_line(&mut self, line: &str) {
            self.sent.push(line.to_string());
        }

        fn recv_line(&mut self) -> Option<String> {
            if let Some(line) = self.raw.pop_front() {
                return Some(line);
            }
            let mut template = self.templates.pop_front()?;
            if self.templates.is_empty() && self.repeat_last_template {
                self.templates.push_back(template.clone());
            }
            self.last_template = Some(template.clone());
            if let Some(last_sent) = self.sent.last() {
                if let Ok(request) = serde_json::from_str::<Value>(last_sent) {
                    if let (Some(id), Some(slot)) = (request.get("id"), template.get_mut("id")) {
                        *slot = id.clone();
                    }
                }
            }
            Some(template.to_string())
        }
    }

    #[test]
    fn initialize_handshake_sends_initialized_notification() {
        let fake = FakeTransport::templated(vec![json!({"id": 0, "result": {}})], false);
        let mut session = Session::new(fake, 1);
        session.initialize("ai-session-tracker", "0.1.0").unwrap();
        let sent = &session.transport().sent;
        assert_eq!(sent.len(), 2);
        assert_eq!(
            sent[0],
            initialize_request(1, "ai-session-tracker", "0.1.0")
        );
        assert_eq!(sent[1], initialized_notification());
    }

    #[test]
    fn initialize_server_error_aborts_without_notification() {
        let fake = FakeTransport::raw(&[
            "{\"id\":1,\"error\":{\"code\":-32600,\"message\":\"bad clientInfo\"}}",
        ]);
        let mut session = Session::new(fake, 1);
        let error = session.initialize("x", "1").unwrap_err();
        assert!(matches!(error, SessionError::ServerError { id: 1, .. }));
        assert_eq!(session.transport().sent.len(), 1);
    }

    #[test]
    fn notifications_while_awaiting_result_are_skipped() {
        let fake = FakeTransport::raw(&[
            "{\"method\":\"account/updated\",\"params\":{}}",
            "{\"id\":1,\"result\":{}}",
        ]);
        let mut session = Session::new(fake, 1);
        session.initialize("x", "1").unwrap();
        assert_eq!(session.transport().sent.len(), 2);
    }

    #[test]
    fn mismatched_response_id_is_rejected() {
        let fake = FakeTransport::raw(&["{\"id\":42,\"result\":{}}"]);
        let mut session = Session::new(fake, 1);
        assert_eq!(
            session.initialize("x", "1").unwrap_err(),
            SessionError::MismatchedId {
                expected: 1,
                got: 42
            }
        );
    }

    #[test]
    fn server_callbacks_are_never_auto_answered() {
        let fake =
            FakeTransport::raw(&["{\"id\":9,\"method\":\"attestation/generate\",\"params\":{}}"]);
        let mut session = Session::new(fake, 1);
        assert_eq!(
            session.initialize("x", "1").unwrap_err(),
            SessionError::UnsupportedCallback { id: 9 }
        );
        // Only the initialize request went out; no reply was fabricated.
        assert_eq!(session.transport().sent.len(), 1);
    }

    #[test]
    fn closed_transport_and_duplicate_keys_fail_session() {
        let mut session = Session::new(FakeTransport::raw(&[]), 1);
        assert_eq!(
            session.initialize("x", "1").unwrap_err(),
            SessionError::Closed
        );

        let mut session = Session::new(
            FakeTransport::raw(&["{\"id\":1,\"id\":1,\"result\":{}}"]),
            1,
        );
        assert!(matches!(
            session.initialize("x", "1").unwrap_err(),
            SessionError::Malformed(_)
        ));
    }

    fn model_json(slug: &str, efforts: &[&str], hidden: bool) -> Value {
        json!({
            "model": slug,
            "displayName": format!("{slug} display"),
            "description": "synthetic model",
            "hidden": hidden,
            "isDefault": false,
            "defaultReasoningEffort": efforts.first().copied().unwrap_or("low"),
            "supportedReasoningEfforts": efforts
                .iter()
                .map(|e| json!({"description": format!("{e} effort"), "reasoningEffort": e}))
                .collect::<Vec<_>>(),
        })
    }

    #[test]
    fn model_pagination_and_rate_limits_integration() {
        // Full scripted session over the fake transport: initialize,
        // three model/list pages, then account/rateLimits/read — all
        // through the real builders, strict parser, and adapters.
        let page = |data: Vec<Value>, cursor: Option<&str>| json!({"id": 0, "result": {"data": data, "nextCursor": cursor}});
        let fake = FakeTransport::templated(
            vec![
                json!({"id": 0, "result": {}}), // initialize (id -> 1)
                page(
                    vec![
                        model_json("a", &["low"], false),
                        model_json("b", &["low"], false),
                    ],
                    Some("cursor-2"),
                ),
                page(
                    vec![
                        model_json("c", &["high"], false),
                        model_json("a", &["low"], false),
                    ],
                    Some("cursor-3"),
                ),
                page(
                    vec![model_json("d", &[], false), model_json("e", &["low"], true)],
                    None,
                ),
                json!({"id": 0, "result": {"rateLimits": {
                    "primary": {"usedPercent": 25, "resetsAt": 2000, "windowDurationMins": 300},
                    "secondary": {"usedPercent": 60, "resetsAt": 9000, "windowDurationMins": 10080},
                }}}),
            ],
            false,
        );
        let mut session = Session::new(fake, 1);
        session.initialize("ai-session-tracker", "0.1.0").unwrap();

        let page_jsons = session.model_list_pages_json().unwrap();
        assert_eq!(page_jsons.len(), 3);
        let rate_json = session.rate_limits_json().unwrap();
        // Cursor chain was actually sent, with hidden models included.
        // Sent layout: [initialize, initialized, page1, page2, page3, rateLimits].
        let sent = &session.transport().sent;
        assert_eq!(sent.len(), 6);
        assert!(
            sent[3].contains("\"cursor\":\"cursor-2\""),
            "sent: {}",
            sent[3]
        );
        assert!(
            sent[4].contains("\"cursor\":\"cursor-3\""),
            "sent: {}",
            sent[4]
        );
        assert!(sent[2].contains("\"includeHidden\":true"));
        // Full verified order: initialize first, rate-limits last.
        assert!(
            sent[0].contains("\"method\":\"initialize\""),
            "sent: {}",
            sent[0]
        );
        assert_eq!(sent[1], initialized_notification());
        assert!(
            sent[5].contains("\"method\":\"account/rateLimits/read\""),
            "sent: {}",
            sent[5]
        );

        let pages: Vec<ModelListPage> = page_jsons
            .iter()
            .map(|j| serde_json::from_str(j).unwrap())
            .collect();
        let included: BTreeSet<String> = ["a", "b", "c", "d", "e"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        let weights: BTreeMap<String, f64> = [("a", 1.0), ("b", 2.0), ("c", 3.0), ("d", 4.0)]
            .iter()
            .map(|(k, v)| (k.to_string(), *v))
            .collect();
        let catalog = catalog_from_pages(&pages, "codex-app-server", &included, &weights);
        let slugs: Vec<&str> = catalog.iter().map(|m| m.slug.as_str()).collect();
        assert_eq!(slugs, ["a", "b", "c", "d", "e"]);
        assert_eq!(catalog[0].billing, Billing::Included); // identical dup deduped
        assert_eq!(catalog[4].billing, Billing::Unknown); // hidden fails closed
        assert_eq!(
            picker::resolve(&catalog, "codex-app-server", None),
            picker::Resolution::Auto {
                slug: "a".to_string(),
                effort: Some("low".to_string()),
            }
        );

        let response = GetAccountRateLimitsResponse::from_json(&rate_json).unwrap();
        let quotas = response.quotas(100);
        assert_eq!(quotas.len(), 2);
        assert_eq!(quotas[0].window, Window::Session);
        assert_eq!(quotas[0].remaining_percent, Some(75.0));
        assert_eq!(quotas[0].resets_at_unix, Some(2000));
        assert_eq!(quotas[0].provenance, Provenance::Reported);
        assert_eq!(quotas[1].window, Window::Weekly);
        assert_eq!(quotas[1].remaining_percent, Some(40.0));
        assert_eq!(quotas[1].resets_at_unix, Some(9000));
    }

    #[test]
    fn pagination_never_loops_forever_on_a_stuck_cursor() {
        let stuck = json!({"id": 0, "result": {
            "data": [model_json("a", &["low"], false)],
            "nextCursor": "again",
        }});
        let fake = FakeTransport::templated(vec![stuck], true);
        let mut session = Session::new(fake, 1);
        assert_eq!(
            session.model_list_pages_json().unwrap_err(),
            SessionError::PaginationLimit
        );
        // Cyclic cursor detected on the repeat: first page (no
        // cursor) plus one request with cursor "again" — never a
        // third identical request.
        assert_eq!(session.transport().sent.len(), 2);
    }

    // -- unusable state, notice bound, redaction ------------------------------

    /// After a correlation error the session is permanently unusable:
    /// later calls replay the stored error and send nothing. There is
    /// no reset path; only a fresh session recovers. `sent` is the
    /// test-visible proof nothing more went on the wire.
    #[test]
    fn session_is_unusable_after_correlation_error_and_never_resends() {
        let mut session = Session::new(FakeTransport::raw(&["{\"id\":42,\"result\":{}}"]), 1);
        let first = session.initialize("x", "1").unwrap_err();
        assert_eq!(
            first,
            SessionError::MismatchedId {
                expected: 1,
                got: 42
            }
        );
        assert_eq!(session.transport().sent.len(), 1);

        // Reset safety: neither re-initialize nor other calls recover,
        // resend, or change the error.
        assert_eq!(session.initialize("x", "1").unwrap_err(), first);
        assert_eq!(session.rate_limits_json().unwrap_err(), first);
        assert_eq!(session.model_list_pages_json().unwrap_err(), first);
        assert_eq!(session.transport().sent.len(), 1);

        // A fresh session over a fresh transport is the only recovery.
        let mut fresh = Session::new(FakeTransport::raw(&["{\"id\":1,\"result\":{}}"]), 1);
        fresh.initialize("x", "1").unwrap();
    }

    #[test]
    fn session_is_unusable_after_framing_and_callback_errors() {
        // Framing: duplicate envelope keys.
        let mut session = Session::new(
            FakeTransport::raw(&["{\"id\":1,\"id\":1,\"result\":{}}"]),
            1,
        );
        let first = session.initialize("x", "1").unwrap_err();
        assert!(matches!(first, SessionError::Malformed(_)));
        assert_eq!(session.rate_limits_json().unwrap_err(), first);
        assert_eq!(session.transport().sent.len(), 1);

        // Unsupported server callback.
        let mut session = Session::new(
            FakeTransport::raw(&["{\"id\":9,\"method\":\"attestation/generate\",\"params\":{}}"]),
            1,
        );
        let first = session.initialize("x", "1").unwrap_err();
        assert!(matches!(first, SessionError::UnsupportedCallback { .. }));
        assert_eq!(session.initialize("x", "1").unwrap_err(), first);
        assert_eq!(session.transport().sent.len(), 1);
    }

    #[test]
    fn notifications_while_awaiting_are_bounded() {
        let notice = "{\"method\":\"account/updated\",\"params\":{}}";
        let script = |notices: usize| {
            let mut lines: Vec<String> = (0..notices).map(|_| notice.to_string()).collect();
            lines.push("{\"id\":1,\"result\":{}}".to_string());
            lines
        };

        // Exactly at the bound: still succeeds.
        let lines = script(MAX_NOTICES_PER_RESPONSE);
        let refs: Vec<&str> = lines.iter().map(String::as_str).collect();
        let mut session = Session::new(FakeTransport::raw(&refs), 1);
        session.initialize("x", "1").unwrap();

        // One past the bound: fails closed, and poisons the session.
        let lines = script(MAX_NOTICES_PER_RESPONSE + 1);
        let refs: Vec<&str> = lines.iter().map(String::as_str).collect();
        let mut session = Session::new(FakeTransport::raw(&refs), 1);
        let error = session.initialize("x", "1").unwrap_err();
        assert_eq!(
            error,
            SessionError::TooManyNotices {
                limit: MAX_NOTICES_PER_RESPONSE
            }
        );
        assert_eq!(session.rate_limits_json().unwrap_err(), error);
    }

    #[test]
    fn server_error_payload_is_redacted_never_stored_or_displayed() {
        let secret = "SECRET_TOKEN_DO_NOT_LEAK";
        let line = format!(
            "{{\"id\":1,\"error\":{{\"code\":-32600,\"message\":\"failure for {secret}\",\"data\":{{\"token\":\"{secret}\"}}}}}}"
        );
        let mut session = Session::new(FakeTransport::raw(&[&line]), 1);
        let error = session.initialize("x", "1").unwrap_err();
        assert_eq!(
            error,
            SessionError::ServerError {
                id: 1,
                code: Some(-32600)
            }
        );
        // Neither Display nor Debug may contain any payload fragment.
        let shown = format!("{error}");
        let debugged = format!("{error:?}");
        assert!(!shown.contains(secret), "display leaked: {shown}");
        assert!(!debugged.contains(secret), "debug leaked: {debugged}");
        assert!(!shown.contains("failure for"), "display leaked: {shown}");
        assert_eq!(shown, "server error for request 1 (code -32600)");
    }

    #[test]
    fn malformed_envelopes_and_callback_names_are_not_logged_verbatim() {
        for line in [
            r#"{"PRIVATE_VALUE":1,"id":1,"result":{}}"#,
            r#"{"id":"PRIVATE_VALUE","result":{}}"#,
            r#"{"id":9,"method":"PRIVATE_VALUE"}"#,
        ] {
            let mut session = Session::new(FakeTransport::raw(&[line]), 1);
            let error = session.initialize("x", "1").unwrap_err();
            assert!(!format!("{error:?} {error}").contains("PRIVATE_VALUE"));
        }
    }

    #[test]
    fn server_error_without_integer_code_redacts_to_none() {
        let mut session = Session::new(
            FakeTransport::raw(&["{\"id\":1,\"error\":{\"message\":\"boom\"}}"]),
            1,
        );
        assert_eq!(
            session.initialize("x", "1").unwrap_err(),
            SessionError::ServerError { id: 1, code: None }
        );
    }
}
