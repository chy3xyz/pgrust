//! Minimal etcd v3 HTTP/JSON gateway client: lease grant/keepalive/revoke,
//! linearizable kv range, CAS txn, and auth token handling. JSON int64 fields
//! are accepted as decimal strings or numbers (etcd gateway emits strings).

use std::time::Duration;

use openssl::ssl::SslConnector;
use serde_json::{json, Map, Value};

use crate::config::{read_auth_password, Config, EtcdConfig};
use crate::http::{request as http_request, Endpoint, HttpResponse};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct KeyValue {
    pub key: Vec<u8>,
    pub value: Vec<u8>,
    pub create_revision: u64,
    pub mod_revision: u64,
    pub version: u64,
    pub lease: i64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RangeResult {
    pub header_revision: u64,
    pub kvs: Vec<KeyValue>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CompareTarget {
    Version,
    Create,
    Mod,
    Value,
    Lease,
}

impl CompareTarget {
    fn as_str(self) -> &'static str {
        match self {
            CompareTarget::Version => "VERSION",
            CompareTarget::Create => "CREATE",
            CompareTarget::Mod => "MOD",
            CompareTarget::Value => "VALUE",
            CompareTarget::Lease => "LEASE",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CompareResult {
    Equal,
    NotEqual,
    Greater,
    Less,
}

impl CompareResult {
    fn as_str(self) -> &'static str {
        match self {
            CompareResult::Equal => "EQUAL",
            CompareResult::NotEqual => "NOT_EQUAL",
            CompareResult::Greater => "GREATER",
            CompareResult::Less => "LESS",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Compare {
    pub key: Vec<u8>,
    pub target: CompareTarget,
    pub result: CompareResult,
    pub int_value: u64,
    pub bytes_value: Vec<u8>,
}

impl Compare {
    pub fn create_revision(key: Vec<u8>, revision: u64) -> Self {
        Compare {
            key,
            target: CompareTarget::Create,
            result: CompareResult::Equal,
            int_value: revision,
            bytes_value: Vec::new(),
        }
    }

    pub fn mod_revision(key: Vec<u8>, revision: u64) -> Self {
        Compare {
            key,
            target: CompareTarget::Mod,
            result: CompareResult::Equal,
            int_value: revision,
            bytes_value: Vec::new(),
        }
    }

    pub fn value(key: Vec<u8>, value: Vec<u8>) -> Self {
        Compare {
            key,
            target: CompareTarget::Value,
            result: CompareResult::Equal,
            int_value: 0,
            bytes_value: value,
        }
    }

    fn to_json(&self) -> Value {
        let mut m = Map::new();
        m.insert("result".into(), Value::String(self.result.as_str().into()));
        m.insert("target".into(), Value::String(self.target.as_str().into()));
        m.insert("key".into(), Value::String(b64_encode(&self.key)));
        match self.target {
            CompareTarget::Version => {
                m.insert("version".into(), Value::String(self.int_value.to_string()));
            }
            CompareTarget::Create => {
                m.insert(
                    "create_revision".into(),
                    Value::String(self.int_value.to_string()),
                );
            }
            CompareTarget::Mod => {
                m.insert(
                    "mod_revision".into(),
                    Value::String(self.int_value.to_string()),
                );
            }
            CompareTarget::Lease => {
                m.insert("lease".into(), Value::String(self.int_value.to_string()));
            }
            CompareTarget::Value => {
                m.insert("value".into(), Value::String(b64_encode(&self.bytes_value)));
            }
        }
        Value::Object(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TxnOp {
    Put {
        key: Vec<u8>,
        value: Vec<u8>,
        lease: Option<i64>,
    },
    Delete {
        key: Vec<u8>,
    },
    Range {
        key: Vec<u8>,
        range_end: Option<Vec<u8>>,
    },
}

impl TxnOp {
    fn to_json(&self) -> Value {
        match self {
            TxnOp::Put { key, value, lease } => {
                let mut put = Map::new();
                put.insert("key".into(), Value::String(b64_encode(key)));
                put.insert("value".into(), Value::String(b64_encode(value)));
                if let Some(id) = lease {
                    put.insert("lease".into(), Value::String(id.to_string()));
                }
                let mut op = Map::new();
                op.insert("request_put".into(), Value::Object(put));
                Value::Object(op)
            }
            TxnOp::Delete { key } => {
                let mut del = Map::new();
                del.insert("key".into(), Value::String(b64_encode(key)));
                let mut op = Map::new();
                op.insert("request_delete".into(), Value::Object(del));
                Value::Object(op)
            }
            TxnOp::Range { key, range_end } => {
                let mut rng = Map::new();
                rng.insert("key".into(), Value::String(b64_encode(key)));
                if let Some(end) = range_end {
                    rng.insert("range_end".into(), Value::String(b64_encode(end)));
                }
                let mut op = Map::new();
                op.insert("request_range".into(), Value::Object(rng));
                Value::Object(op)
            }
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct TxnRequest {
    pub compare: Vec<Compare>,
    pub success: Vec<TxnOp>,
    pub failure: Vec<TxnOp>,
}

impl TxnRequest {
    fn to_json(&self) -> Value {
        let compare: Vec<Value> = self.compare.iter().map(Compare::to_json).collect();
        let success: Vec<Value> = self.success.iter().map(TxnOp::to_json).collect();
        let failure: Vec<Value> = self.failure.iter().map(TxnOp::to_json).collect();
        let mut m = Map::new();
        m.insert("compare".into(), Value::Array(compare));
        m.insert("success".into(), Value::Array(success));
        if !failure.is_empty() {
            m.insert("failure".into(), Value::Array(failure));
        }
        Value::Object(m)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TxnResponse {
    pub header_revision: u64,
    pub succeeded: bool,
}

struct AuthState {
    user: String,
    password: String,
}

/// etcd v3 HTTP/JSON client. Secrets (auth password and token) are never
/// included in errors or Debug output (the type deliberately has no Debug).
pub struct EtcdClient {
    endpoints: Vec<Endpoint>,
    tls: Option<SslConnector>,
    timeout: Duration,
    auth: Option<AuthState>,
    token: Option<String>,
    current: usize,
}

pub fn b64_encode(data: &[u8]) -> String {
    if data.is_empty() {
        return String::new();
    }
    let cap = (data.len() / 3 + 1) * 4;
    let mut out = vec![0u8; cap];
    let len = match i32::try_from(data.len()) {
        Ok(n) => n,
        Err(_) => return String::new(),
    };
    let dstlen = match i32::try_from(out.len()) {
        Ok(n) => n,
        Err(_) => return String::new(),
    };
    let n = pg_b64::pg_b64_encode(data, len, &mut out, dstlen);
    if n <= 0 {
        return String::new();
    }
    out.truncate(n as usize);
    String::from_utf8(out).unwrap_or_default()
}

pub fn b64_decode(text: &str) -> Result<Vec<u8>, String> {
    let src = text.as_bytes();
    if src.is_empty() {
        return Ok(Vec::new());
    }
    let cap = (src.len() / 4 + 1) * 3 + 3;
    let mut out = vec![0u8; cap];
    let len = i32::try_from(src.len()).map_err(|_| "base64 field too large".to_string())?;
    let dstlen = i32::try_from(out.len()).map_err(|_| "base64 field too large".to_string())?;
    let n = pg_b64::pg_b64_decode(src, len, &mut out, dstlen);
    if n < 0 {
        return Err("invalid base64 in etcd response".into());
    }
    out.truncate(n as usize);
    Ok(out)
}

pub fn parse_tolerant_u64(v: &Value) -> Option<u64> {
    match v {
        Value::Number(n) => n
            .as_u64()
            .or_else(|| n.as_i64().and_then(|i| u64::try_from(i).ok())),
        Value::String(s) => s.trim().parse::<u64>().ok(),
        _ => None,
    }
}

pub fn parse_tolerant_i64(v: &Value) -> Option<i64> {
    match v {
        Value::Number(n) => n
            .as_i64()
            .or_else(|| n.as_u64().and_then(|u| i64::try_from(u).ok())),
        Value::String(s) => s.trim().parse::<i64>().ok(),
        _ => None,
    }
}

fn sanitize_error_text(s: &str) -> String {
    let cleaned: String = s.chars().filter(|c| !c.is_control()).take(240).collect();
    cleaned
}

fn json_error(v: &Value) -> Option<String> {
    let err = v
        .get("error")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty());
    let msg = v
        .get("message")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty());
    match (err, msg) {
        (Some(e), Some(m)) if e != m => Some(sanitize_error_text(&format!("{e}: {m}"))),
        (Some(e), _) => Some(sanitize_error_text(e)),
        (None, Some(m)) => Some(sanitize_error_text(m)),
        (None, None) => None,
    }
}

fn http_error_summary(path: &str, status: u16, body: &[u8]) -> String {
    let detail = match serde_json::from_slice::<Value>(body) {
        Ok(v) => json_error(&v).unwrap_or_default(),
        Err(_) => String::new(),
    };
    if detail.is_empty() {
        format!("etcd {path}: HTTP {status}")
    } else {
        format!("etcd {path}: HTTP {status}: {detail}")
    }
}

fn object_field<'a>(
    v: &'a Value,
    field: &str,
    ctx: &str,
) -> Result<&'a Map<String, Value>, String> {
    v.get(field)
        .and_then(Value::as_object)
        .ok_or_else(|| format!("etcd {ctx}: missing/invalid \"{field}\" object"))
}

fn unwrap_result(v: &Value) -> &Value {
    match v.get("result") {
        Some(inner) if inner.is_object() => inner,
        _ => v,
    }
}

impl EtcdClient {
    pub fn from_config(cfg: &Config) -> Result<Self, String> {
        Self::from_etcd_config(&cfg.etcd)
    }

    pub fn from_etcd_config(ec: &EtcdConfig) -> Result<Self, String> {
        let timeout_ms = ec.request_timeout_ms;
        if timeout_ms == 0 {
            return Err("etcd request_timeout_ms must be > 0".into());
        }
        let auth = match (&ec.auth_user, &ec.auth_password_file) {
            (Some(user), Some(file)) => {
                let password = read_auth_password(file)?;
                Some(AuthState {
                    user: user.clone(),
                    password,
                })
            }
            (None, None) => None,
            _ => return Err("etcd auth_user/auth_password_file must be paired".into()),
        };
        Self::new(
            &ec.endpoints,
            &ec.ca_file,
            &ec.cert_file,
            &ec.key_file,
            ec.allow_insecure_http,
            timeout_ms,
            auth.map(|a| (a.user, a.password)),
        )
    }

    /// Construct a client directly. `auth` is (user, password) when etcd auth
    /// is enabled. TLS materials are loaded when any endpoint uses https.
    pub fn new(
        endpoints: &[String],
        ca_file: &str,
        cert_file: &str,
        key_file: &str,
        allow_insecure_http: bool,
        timeout_ms: u64,
        auth: Option<(String, String)>,
    ) -> Result<Self, String> {
        if endpoints.is_empty() {
            return Err("etcd endpoints is empty".into());
        }
        let mut parsed = Vec::with_capacity(endpoints.len());
        let mut any_https = false;
        for raw in endpoints {
            let ep = Endpoint::parse(raw, allow_insecure_http)?;
            if ep.is_https() {
                any_https = true;
            }
            parsed.push(ep);
        }
        let tls = if any_https {
            Some(crate::http::build_tls_connector(
                ca_file, cert_file, key_file,
            )?)
        } else {
            None
        };
        let auth_state = auth.map(|(user, password)| AuthState { user, password });
        Ok(EtcdClient {
            endpoints: parsed,
            tls,
            timeout: Duration::from_millis(timeout_ms),
            auth: auth_state,
            token: None,
            current: 0,
        })
    }

    fn raw_call(
        &mut self,
        path: &str,
        body: &[u8],
        auth_token: Option<&str>,
    ) -> Result<HttpResponse, String> {
        let n = self.endpoints.len();
        let mut last_err = String::from("no endpoints");
        for offset in 0..n {
            let idx = (self.current + offset) % n;
            let ep = self.endpoints[idx].clone();
            let tls = if ep.is_https() {
                self.tls.as_ref()
            } else {
                None
            };
            let headers = match auth_token {
                Some(token) => vec![("Authorization", token.to_string())],
                None => Vec::new(),
            };
            match http_request(&ep, tls, self.timeout, "POST", path, &headers, body) {
                Ok(resp) => {
                    if resp.status >= 500 {
                        last_err = format!("endpoint {}: HTTP {}", ep.host_header, resp.status);
                        continue;
                    }
                    self.current = idx;
                    return Ok(resp);
                }
                Err(e) => {
                    last_err = format!("endpoint {}: {}", ep.host_header, e);
                }
            }
        }
        Err(format!("etcd request failed on all endpoints: {last_err}"))
    }

    fn authenticate(&mut self) -> Result<(), String> {
        let Some(auth) = self.auth.as_ref() else {
            return Ok(());
        };
        let user = auth.user.clone();
        let password = auth.password.clone();
        let body = serde_json::to_vec(&json!({"name": user, "password": password}))
            .map_err(|e| format!("encode auth request: {e}"))?;
        let resp = self.raw_call("/v3/auth/authenticate", &body, None)?;
        if !(200..300).contains(&resp.status) {
            return Err(http_error_summary(
                "/v3/auth/authenticate",
                resp.status,
                &resp.body,
            ));
        }
        let value: Value = serde_json::from_slice(&resp.body)
            .map_err(|e| format!("etcd auth: invalid JSON response: {e}"))?;
        if let Some(error) = json_error(&value) {
            return Err(format!("etcd auth error: {error}"));
        }
        let inner = unwrap_result(&value);
        let token = inner
            .get("token")
            .and_then(Value::as_str)
            .filter(|t| !t.is_empty())
            .ok_or_else(|| "etcd auth response missing token".to_string())?;
        self.token = Some(token.to_string());
        Ok(())
    }

    fn ensure_token(&mut self) -> Result<(), String> {
        if self.auth.is_none() || self.token.is_some() {
            return Ok(());
        }
        self.authenticate()
    }

    fn call(&mut self, path: &str, body: &Value) -> Result<Value, String> {
        let bytes = serde_json::to_vec(body).map_err(|e| format!("encode etcd request: {e}"))?;
        for attempt in 0..2 {
            self.ensure_token()?;
            let token = self.token.clone();
            let resp = self.raw_call(path, &bytes, token.as_deref())?;
            if (resp.status == 401 || resp.status == 403) && self.auth.is_some() && attempt == 0 {
                self.token = None;
                continue;
            }
            if !(200..300).contains(&resp.status) {
                return Err(http_error_summary(path, resp.status, &resp.body));
            }
            let value: Value = serde_json::from_slice(&resp.body)
                .map_err(|e| format!("etcd {path}: invalid JSON response: {e}"))?;
            if let Some(error) = json_error(&value) {
                return Err(format!("etcd {path} error: {error}"));
            }
            return Ok(value);
        }
        Err(format!("etcd {path}: authentication failed"))
    }

    pub fn lease_grant(&mut self, ttl_seconds: u64) -> Result<i64, String> {
        let body = json!({"TTL": ttl_seconds});
        let value = self.call("/v3/lease/grant", &body)?;
        let inner = unwrap_result(&value);
        let id = inner
            .get("ID")
            .and_then(parse_tolerant_i64)
            .ok_or_else(|| "etcd lease grant response missing ID".to_string())?;
        if id <= 0 {
            return Err("etcd lease grant returned non-positive ID".into());
        }
        Ok(id)
    }

    pub fn lease_keepalive(&mut self, lease_id: i64) -> Result<i64, String> {
        let body = json!({"ID": lease_id.to_string()});
        let value = self.call("/v3/lease/keepalive", &body)?;
        let inner = unwrap_result(&value);
        let resp_id = inner.get("ID").and_then(parse_tolerant_i64);
        if let Some(rid) = resp_id {
            if rid != lease_id {
                return Err("etcd lease keepalive response ID mismatch".into());
            }
        }
        let ttl = inner
            .get("TTL")
            .and_then(parse_tolerant_i64)
            .ok_or_else(|| "etcd lease keepalive returned no TTL".to_string())?;
        if ttl <= 0 {
            return Err("etcd lease keepalive TTL is zero (lease expired or not found)".into());
        }
        Ok(ttl)
    }

    pub fn lease_revoke(&mut self, lease_id: i64) -> Result<(), String> {
        let body = json!({"ID": lease_id.to_string()});
        let _ = self.call("/v3/lease/revoke", &body)?;
        Ok(())
    }

    pub fn kv_range(&mut self, key: &[u8]) -> Result<RangeResult, String> {
        let body = json!({"key": b64_encode(key)});
        let value = self.call("/v3/kv/range", &body)?;
        let header = object_field(&value, "header", "/v3/kv/range")?;
        let header_revision = header
            .get("revision")
            .and_then(parse_tolerant_u64)
            .ok_or_else(|| "etcd range response missing header.revision".to_string())?;
        let mut kvs = Vec::new();
        match value.get("kvs") {
            None | Some(Value::Null) => {}
            Some(Value::Array(items)) => {
                for item in items {
                    let obj = item
                        .as_object()
                        .ok_or_else(|| "etcd range kvs entry is not an object".to_string())?;
                    let key_b64 = obj
                        .get("key")
                        .and_then(Value::as_str)
                        .ok_or_else(|| "etcd range kv missing key".to_string())?;
                    let key = b64_decode(key_b64)?;
                    let value_bytes = match obj.get("value") {
                        None | Some(Value::Null) => Vec::new(),
                        Some(Value::String(s)) => b64_decode(s)?,
                        Some(_) => return Err("etcd range kv value is not a string".into()),
                    };
                    let create_revision = obj
                        .get("create_revision")
                        .and_then(parse_tolerant_u64)
                        .unwrap_or(0);
                    let mod_revision = obj
                        .get("mod_revision")
                        .and_then(parse_tolerant_u64)
                        .unwrap_or(0);
                    let version = obj.get("version").and_then(parse_tolerant_u64).unwrap_or(0);
                    let lease = obj.get("lease").and_then(parse_tolerant_i64).unwrap_or(0);
                    kvs.push(KeyValue {
                        key,
                        value: value_bytes,
                        create_revision,
                        mod_revision,
                        version,
                        lease,
                    });
                }
            }
            Some(_) => return Err("etcd range kvs is not an array".into()),
        }
        Ok(RangeResult {
            header_revision,
            kvs,
        })
    }

    pub fn kv_txn(&mut self, txn: &TxnRequest) -> Result<TxnResponse, String> {
        let value = self.call("/v3/kv/txn", &txn.to_json())?;
        let header = object_field(&value, "header", "/v3/kv/txn")?;
        let header_revision = header
            .get("revision")
            .and_then(parse_tolerant_u64)
            .ok_or_else(|| "etcd txn response missing header.revision".to_string())?;
        let succeeded = match value.get("succeeded") {
            None | Some(Value::Null) => false,
            Some(Value::Bool(b)) => *b,
            Some(_) => return Err("etcd txn succeeded is not a boolean".into()),
        };
        if let Some(responses) = value.get("responses") {
            if !responses.is_null() && !responses.is_array() {
                return Err("etcd txn responses is not an array".into());
            }
        }
        Ok(TxnResponse {
            header_revision,
            succeeded,
        })
    }
}
