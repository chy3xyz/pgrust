//! pgrust.instance_aux mTLS control/status client. Production always uses
//! HTTPS with CA/client cert/key verification; failures and malformed JSON are
//! errors and are never translated into promotion success.

use std::time::Duration;

use openssl::ssl::SslConnector;
use serde_json::{json, Value};

use crate::config::Config;
use crate::etcd::parse_tolerant_u64;
use crate::http::{build_tls_connector, request as http_request, Endpoint};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AuxStatus {
    pub role: String,
    pub fenced: bool,
    pub epoch: u64,
    pub incarnation: Option<String>,
    pub term: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AuxRoleInfo {
    pub role: String,
    pub term: Option<u64>,
    pub timeline: Option<u64>,
    pub fenced: bool,
    pub incarnation: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AuxFenceResult {
    pub fenced: bool,
    pub terminated: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AuxPromoteResult {
    pub promoted: bool,
    pub term: Option<u64>,
    pub timeline: Option<u64>,
}

pub trait AuxControl {
    fn status(&mut self) -> Result<AuxStatus, String>;
    fn role(&mut self) -> Result<AuxRoleInfo, String>;
    fn fence(
        &mut self,
        fenced: bool,
        epoch: u64,
        incarnation: &str,
        reason: &str,
    ) -> Result<AuxFenceResult, String>;
    fn promote(
        &mut self,
        epoch: u64,
        incarnation: &str,
        expected_term: u64,
        wait_seconds: u64,
    ) -> Result<AuxPromoteResult, String>;
}

pub struct AuxClient {
    endpoint: Endpoint,
    tls: SslConnector,
    default_timeout: Duration,
}

fn truncate_err(s: &str) -> String {
    s.chars().filter(|c| !c.is_control()).take(240).collect()
}

impl AuxClient {
    pub fn from_config(cfg: &Config) -> Result<Self, String> {
        let timeout_ms = cfg.etcd.request_timeout_ms.clamp(1000, 60_000);
        Self::new(
            &cfg.aux.url,
            &cfg.aux.ca_file,
            &cfg.aux.cert_file,
            &cfg.aux.key_file,
            timeout_ms,
        )
    }

    pub fn new(
        url: &str,
        ca_file: &str,
        cert_file: &str,
        key_file: &str,
        timeout_ms: u64,
    ) -> Result<Self, String> {
        let endpoint = Endpoint::parse(url, false)?;
        if !endpoint.is_https() {
            return Err("aux URL must use https".into());
        }
        let tls = build_tls_connector(ca_file, cert_file, key_file)?;
        let timeout_ms = if timeout_ms == 0 { 1000 } else { timeout_ms };
        Ok(AuxClient {
            endpoint,
            tls,
            default_timeout: Duration::from_millis(timeout_ms),
        })
    }

    fn exchange(
        &self,
        method: &str,
        path: &str,
        body: Option<&Value>,
        timeout: Duration,
    ) -> Result<Value, String> {
        let bytes = match body {
            Some(v) => serde_json::to_vec(v).map_err(|e| format!("encode aux request: {e}"))?,
            None => Vec::new(),
        };
        let resp = http_request(
            &self.endpoint,
            Some(&self.tls),
            timeout,
            method,
            path,
            &[],
            &bytes,
        )
        .map_err(|e| format!("aux {path}: {e}"))?;
        if !(200..300).contains(&resp.status) {
            let detail = match serde_json::from_slice::<Value>(&resp.body) {
                Ok(v) => {
                    let err = v.get("error").and_then(Value::as_str);
                    let msg = v.get("message").and_then(Value::as_str);
                    match (err, msg) {
                        (Some(e), Some(m)) if e != m => truncate_err(&format!("{e}: {m}")),
                        (Some(e), _) => truncate_err(e),
                        (None, Some(m)) => truncate_err(m),
                        (None, None) => String::new(),
                    }
                }
                Err(_) => String::new(),
            };
            if detail.is_empty() {
                return Err(format!("aux {path}: HTTP {}", resp.status));
            }
            return Err(format!("aux {path}: HTTP {}: {detail}", resp.status));
        }
        let value: Value = serde_json::from_slice(&resp.body)
            .map_err(|e| format!("aux {path}: invalid JSON response: {e}"))?;
        if !value.is_object() {
            return Err(format!("aux {path}: response is not a JSON object"));
        }
        Ok(value)
    }
}

pub fn parse_aux_status(v: &Value) -> Result<AuxStatus, String> {
    let obj = v
        .as_object()
        .ok_or_else(|| "status is not a JSON object".to_string())?;
    let role = obj
        .get("role")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "status missing role".to_string())?
        .to_string();
    let fenced = obj
        .get("fenced")
        .and_then(Value::as_bool)
        .ok_or_else(|| "status missing fenced".to_string())?;
    let epoch = obj
        .get("epoch")
        .and_then(parse_tolerant_u64)
        .ok_or_else(|| "status missing epoch".to_string())?;
    let incarnation = obj
        .get("identity")
        .and_then(Value::as_object)
        .and_then(|id| id.get("incarnation"))
        .and_then(Value::as_str)
        .map(str::to_string);
    let term = obj.get("term").and_then(parse_tolerant_u64);
    Ok(AuxStatus {
        role,
        fenced,
        epoch,
        incarnation,
        term,
    })
}

pub fn parse_aux_role(v: &Value) -> Result<AuxRoleInfo, String> {
    let obj = v
        .as_object()
        .ok_or_else(|| "role response is not a JSON object".to_string())?;
    let role = obj
        .get("role")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "role response missing role".to_string())?
        .to_string();
    let fenced = obj
        .get("fenced")
        .and_then(Value::as_bool)
        .ok_or_else(|| "role response missing fenced".to_string())?;
    let term = obj.get("term").and_then(parse_tolerant_u64);
    let timeline = obj.get("timeline").and_then(parse_tolerant_u64);
    let incarnation = obj
        .get("incarnation")
        .and_then(Value::as_str)
        .map(str::to_string);
    Ok(AuxRoleInfo {
        role,
        term,
        timeline,
        fenced,
        incarnation,
    })
}

impl AuxControl for AuxClient {
    fn status(&mut self) -> Result<AuxStatus, String> {
        let v = self.exchange("GET", "/v1/status", None, self.default_timeout)?;
        parse_aux_status(&v)
    }

    fn role(&mut self) -> Result<AuxRoleInfo, String> {
        let v = self.exchange("GET", "/v1/role", None, self.default_timeout)?;
        parse_aux_role(&v)
    }

    fn fence(
        &mut self,
        fenced: bool,
        epoch: u64,
        incarnation: &str,
        reason: &str,
    ) -> Result<AuxFenceResult, String> {
        let body = json!({
            "fenced": fenced,
            "epoch": epoch,
            "incarnation": incarnation,
            "reason": reason,
        });
        let v = self.exchange("POST", "/v1/fence", Some(&body), self.default_timeout)?;
        let obj = v
            .as_object()
            .ok_or_else(|| "fence response is not an object".to_string())?;
        let resp_fenced = obj
            .get("fenced")
            .and_then(Value::as_bool)
            .ok_or_else(|| "fence response missing fenced".to_string())?;
        if resp_fenced != fenced {
            return Err("aux fence response fenced flag mismatch".into());
        }
        let terminated = obj.get("terminated").and_then(parse_tolerant_u64);
        Ok(AuxFenceResult {
            fenced: resp_fenced,
            terminated,
        })
    }

    fn promote(
        &mut self,
        epoch: u64,
        incarnation: &str,
        expected_term: u64,
        wait_seconds: u64,
    ) -> Result<AuxPromoteResult, String> {
        let body = json!({
            "epoch": epoch,
            "incarnation": incarnation,
            "expected_term": expected_term,
            "wait_seconds": wait_seconds,
        });
        let timeout = Duration::from_secs(wait_seconds.saturating_add(2).min(620));
        let v = self.exchange("POST", "/v1/promote", Some(&body), timeout)?;
        let obj = v
            .as_object()
            .ok_or_else(|| "promote response is not an object".to_string())?;
        let promoted = obj
            .get("promoted")
            .and_then(Value::as_bool)
            .ok_or_else(|| "promote response missing promoted".to_string())?;
        if !promoted {
            return Err("aux promote response reported promoted=false".into());
        }
        let term = obj.get("term").and_then(parse_tolerant_u64);
        let timeline = obj.get("timeline").and_then(parse_tolerant_u64);
        Ok(AuxPromoteResult {
            promoted,
            term,
            timeline,
        })
    }
}
