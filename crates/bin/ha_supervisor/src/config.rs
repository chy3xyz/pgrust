//! Strict owner-only JSON configuration parsing and offline validation for
//! the etcd-backed HA supervisor.

use std::collections::BTreeSet;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Component, Path};

use serde_json::{Map, Value};

use crate::http::{build_tls_connector, Endpoint, MAX_RESPONSE_BODY};
use crate::lease::validate_node_id;

pub const CONFIG_SCHEMA: &str = "pgrust-ha-supervisor-config-v1";
const MAX_CONFIG_BYTES: u64 = 1024 * 1024;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EtcdConfig {
    pub endpoints: Vec<String>,
    pub ca_file: String,
    pub cert_file: String,
    pub key_file: String,
    pub auth_user: Option<String>,
    pub auth_password_file: Option<String>,
    pub request_timeout_ms: u64,
    pub allow_insecure_http: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AuxConfig {
    pub url: String,
    pub ca_file: String,
    pub cert_file: String,
    pub key_file: String,
    pub incarnation: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Config {
    pub schema: String,
    pub cluster_id: String,
    pub node_id: String,
    pub etcd: EtcdConfig,
    pub key_prefix: String,
    pub lease_ttl_seconds: u64,
    pub renew_interval_ms: u64,
    pub fencing_command: Option<Vec<String>>,
    pub fencing_timeout_seconds: u64,
    pub aux: AuxConfig,
    pub lease_state_file: String,
    pub poll_interval_ms: u64,
    pub watchdog_notify: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FileValidation {
    pub etcd_tls: String,
    pub aux_tls: String,
    pub auth_configured: bool,
    pub fencing_executable: Option<String>,
    pub lease_state_status: String,
}

impl Config {
    pub fn ttl_ms(&self) -> u64 {
        self.lease_ttl_seconds.saturating_mul(1000)
    }
}

fn err_ctx(ctx: &str, message: impl AsRef<str>) -> String {
    format!("config {ctx}: {}", message.as_ref())
}

fn expect_object<'a>(
    v: &'a Value,
    ctx: &str,
    required: &[&str],
) -> Result<&'a Map<String, Value>, String> {
    let obj = v
        .as_object()
        .ok_or_else(|| err_ctx(ctx, "must be a JSON object"))?;
    let allowed: BTreeSet<&str> = required.iter().copied().collect();
    for key in obj.keys() {
        if !allowed.contains(key.as_str()) {
            return Err(err_ctx(ctx, format!("unknown field \"{key}\"")));
        }
    }
    for key in required {
        if !obj.contains_key(*key) {
            return Err(err_ctx(ctx, format!("missing field \"{key}\"")));
        }
    }
    Ok(obj)
}

fn req_str<'a>(obj: &'a Map<String, Value>, key: &str, ctx: &str) -> Result<&'a str, String> {
    obj.get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| err_ctx(ctx, format!("\"{key}\" must be a string")))
}

fn opt_str<'a>(
    obj: &'a Map<String, Value>,
    key: &str,
    ctx: &str,
) -> Result<Option<&'a str>, String> {
    match obj.get(key) {
        Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s)),
        Some(_) => Err(err_ctx(ctx, format!("\"{key}\" must be a string or null"))),
        None => Err(err_ctx(ctx, format!("missing field \"{key}\""))),
    }
}

fn req_u64(obj: &Map<String, Value>, key: &str, ctx: &str) -> Result<u64, String> {
    let value = obj
        .get(key)
        .ok_or_else(|| err_ctx(ctx, format!("missing field \"{key}\"")))?;
    let Some(n) = value.as_u64() else {
        return Err(err_ctx(
            ctx,
            format!("\"{key}\" must be a non-negative integer"),
        ));
    };
    Ok(n)
}

fn req_bool(obj: &Map<String, Value>, key: &str, ctx: &str) -> Result<bool, String> {
    obj.get(key)
        .and_then(Value::as_bool)
        .ok_or_else(|| err_ctx(ctx, format!("\"{key}\" must be a boolean")))
}

fn validate_abs_path(raw: &str, ctx: &str) -> Result<(), String> {
    if raw.is_empty() || raw.len() > 4096 {
        return Err(err_ctx(ctx, "path is empty or too long"));
    }
    if raw.contains('\0') || raw.chars().any(|c| c.is_control()) {
        return Err(err_ctx(ctx, "path contains NUL or control characters"));
    }
    let path = Path::new(raw);
    if !path.is_absolute() {
        return Err(err_ctx(ctx, "path must be absolute"));
    }
    for component in path.components() {
        if matches!(component, Component::ParentDir | Component::CurDir) {
            return Err(err_ctx(ctx, "path must not contain . or .. components"));
        }
    }
    if path.file_name().is_none() {
        return Err(err_ctx(ctx, "path must name a file"));
    }
    Ok(())
}

pub fn validate_key_prefix(prefix: &str) -> Result<(), String> {
    if prefix.len() < 2 || prefix.len() > 256 {
        return Err("key_prefix must be 2..=256 bytes".into());
    }
    let Some(rest) = prefix.strip_prefix('/') else {
        return Err("key_prefix must start with '/'".into());
    };
    if rest.ends_with('/') || rest.contains("//") {
        return Err("key_prefix must not contain empty components or a trailing '/'".into());
    }
    for part in rest.split('/') {
        if part.is_empty() || part == "." || part == ".." {
            return Err("key_prefix contains an unsafe component".into());
        }
        if !part.chars().all(|c| {
            c.is_ascii_lowercase() || c.is_ascii_digit() || c == '.' || c == '_' || c == '-'
        }) {
            return Err("key_prefix components must be lowercase [a-z0-9._-]".into());
        }
    }
    Ok(())
}

fn validate_auth_user(user: &str) -> Result<(), String> {
    if user.is_empty() || user.len() > 128 {
        return Err("etcd.auth_user must be 1..=128 bytes".into());
    }
    if !user
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-' | '@'))
    {
        return Err("etcd.auth_user contains unsafe characters".into());
    }
    Ok(())
}

fn validate_fencing_command(cmd: &Value) -> Result<Option<Vec<String>>, String> {
    if cmd.is_null() {
        return Ok(None);
    }
    let Some(items) = cmd.as_array() else {
        return Err("fencing_command must be null or an array of strings".into());
    };
    if items.is_empty() || items.len() > 128 {
        return Err("fencing_command must contain 1..=128 argv elements".into());
    }
    let mut argv = Vec::with_capacity(items.len());
    for (idx, item) in items.iter().enumerate() {
        let Some(s) = item.as_str() else {
            return Err("fencing_command elements must be strings".into());
        };
        if s.is_empty() || s.len() > 4096 {
            return Err("fencing_command elements must be non-empty and <= 4096 bytes".into());
        }
        if s.contains('\0') {
            return Err("fencing_command must not contain NUL".into());
        }
        if idx == 0 {
            validate_abs_path(s, "fencing_command[0]")?;
        }
        argv.push(s.to_string());
    }
    Ok(Some(argv))
}

/// Parse and validate configuration JSON (lexical checks only; filesystem and
/// TLS material checks live in `validate_runtime_files`).
pub fn parse_config(text: &str) -> Result<Config, String> {
    let value: Value =
        serde_json::from_str(text).map_err(|e| format!("config JSON parse error: {e}"))?;
    let root = expect_object(
        &value,
        "root",
        &[
            "schema",
            "cluster_id",
            "node_id",
            "etcd",
            "key_prefix",
            "lease_ttl_seconds",
            "renew_interval_ms",
            "fencing_command",
            "fencing_timeout_seconds",
            "aux",
            "lease_state_file",
            "poll_interval_ms",
            "watchdog_notify",
        ],
    )?;
    let schema = req_str(root, "schema", "root")?.to_string();
    if schema != CONFIG_SCHEMA {
        return Err(format!("config schema must be \"{CONFIG_SCHEMA}\""));
    }
    let cluster_id = req_str(root, "cluster_id", "root")?.to_string();
    validate_node_id(&cluster_id).map_err(|e| format!("config cluster_id: {e}"))?;
    let node_id = req_str(root, "node_id", "root")?.to_string();
    validate_node_id(&node_id).map_err(|e| format!("config node_id: {e}"))?;

    let etcd_val = root
        .get("etcd")
        .ok_or_else(|| "config root: missing field \"etcd\"".to_string())?;
    let etcd_obj = expect_object(
        etcd_val,
        "etcd",
        &[
            "endpoints",
            "ca_file",
            "cert_file",
            "key_file",
            "auth_user",
            "auth_password_file",
            "request_timeout_ms",
            "allow_insecure_http",
        ],
    )?;
    let allow_insecure_http = req_bool(etcd_obj, "allow_insecure_http", "etcd")?;
    let ep_val = etcd_obj
        .get("endpoints")
        .and_then(Value::as_array)
        .ok_or_else(|| "config etcd: \"endpoints\" must be a non-empty array".to_string())?;
    if ep_val.is_empty() || ep_val.len() > 32 {
        return Err("config etcd: endpoints must contain 1..=32 URLs".into());
    }
    let mut endpoints = Vec::with_capacity(ep_val.len());
    for (idx, item) in ep_val.iter().enumerate() {
        let Some(raw) = item.as_str() else {
            return Err("config etcd: endpoints must be strings".into());
        };
        let ep = Endpoint::parse(raw, allow_insecure_http)
            .map_err(|e| format!("config etcd.endpoints[{idx}]: {e}"))?;
        if ep.scheme == "http" && !allow_insecure_http {
            return Err("config etcd: plaintext endpoint requires allow_insecure_http=true".into());
        }
        endpoints.push(raw.to_string());
    }
    let ca_file = req_str(etcd_obj, "ca_file", "etcd")?.to_string();
    let cert_file = req_str(etcd_obj, "cert_file", "etcd")?.to_string();
    let key_file = req_str(etcd_obj, "key_file", "etcd")?.to_string();
    validate_abs_path(&ca_file, "etcd.ca_file")?;
    validate_abs_path(&cert_file, "etcd.cert_file")?;
    validate_abs_path(&key_file, "etcd.key_file")?;
    let auth_user = opt_str(etcd_obj, "auth_user", "etcd")?.map(str::to_string);
    let auth_password_file = opt_str(etcd_obj, "auth_password_file", "etcd")?.map(str::to_string);
    match (&auth_user, &auth_password_file) {
        (Some(user), Some(file)) => {
            validate_auth_user(user)?;
            validate_abs_path(file, "etcd.auth_password_file")?;
        }
        (None, None) => {}
        _ => {
            return Err(
                "config etcd: auth_user and auth_password_file must both be set or both null"
                    .into(),
            )
        }
    }
    let request_timeout_ms = req_u64(etcd_obj, "request_timeout_ms", "etcd")?;

    let key_prefix = req_str(root, "key_prefix", "root")?.to_string();
    validate_key_prefix(&key_prefix)?;
    let lease_ttl_seconds = req_u64(root, "lease_ttl_seconds", "root")?;
    let renew_interval_ms = req_u64(root, "renew_interval_ms", "root")?;
    let fencing_timeout_seconds = req_u64(root, "fencing_timeout_seconds", "root")?;
    let poll_interval_ms = req_u64(root, "poll_interval_ms", "root")?;
    let watchdog_notify = req_bool(root, "watchdog_notify", "root")?;

    if !(2..=3600).contains(&lease_ttl_seconds) {
        return Err("config lease_ttl_seconds must be 2..=3600".into());
    }
    let ttl_ms = lease_ttl_seconds
        .checked_mul(1000)
        .ok_or_else(|| "config lease_ttl_seconds overflow".to_string())?;
    if renew_interval_ms == 0 || renew_interval_ms > 60_000 {
        return Err("config renew_interval_ms must be 1..=60000".into());
    }
    let half_ttl = ttl_ms / 2;
    if renew_interval_ms >= half_ttl {
        return Err(
            "config renew_interval_ms must be strictly less than lease_ttl_seconds*1000/2".into(),
        );
    }
    if !(50..=60_000).contains(&request_timeout_ms) || request_timeout_ms > half_ttl {
        return Err(
            "config etcd.request_timeout_ms must be 50..=60000 and <= lease_ttl_ms/2".into(),
        );
    }
    if poll_interval_ms == 0 || poll_interval_ms > 60_000 || poll_interval_ms > ttl_ms {
        return Err("config poll_interval_ms must be 1..=60000 and <= lease_ttl_ms".into());
    }
    if !(1..=600).contains(&fencing_timeout_seconds) {
        return Err("config fencing_timeout_seconds must be 1..=600".into());
    }

    let fencing_command = validate_fencing_command(
        root.get("fencing_command")
            .ok_or_else(|| "config root: missing field \"fencing_command\"".to_string())?,
    )?;

    let aux_val = root
        .get("aux")
        .ok_or_else(|| "config root: missing field \"aux\"".to_string())?;
    let aux_obj = expect_object(
        aux_val,
        "aux",
        &["url", "ca_file", "cert_file", "key_file", "incarnation"],
    )?;
    let aux_url = req_str(aux_obj, "url", "aux")?.to_string();
    let aux_ep = Endpoint::parse(&aux_url, true).map_err(|e| format!("config aux.url: {e}"))?;
    if !aux_ep.is_https() {
        return Err("config aux.url must use https (mTLS required)".into());
    }
    let aux_ca = req_str(aux_obj, "ca_file", "aux")?.to_string();
    let aux_cert = req_str(aux_obj, "cert_file", "aux")?.to_string();
    let aux_key = req_str(aux_obj, "key_file", "aux")?.to_string();
    validate_abs_path(&aux_ca, "aux.ca_file")?;
    validate_abs_path(&aux_cert, "aux.cert_file")?;
    validate_abs_path(&aux_key, "aux.key_file")?;
    let incarnation = req_str(aux_obj, "incarnation", "aux")?.to_string();
    if incarnation.is_empty() || incarnation.len() > 64 {
        return Err("config aux.incarnation must be 1..=64 bytes".into());
    }
    if !incarnation
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
        || incarnation == "."
        || incarnation == ".."
    {
        return Err("config aux.incarnation contains unsafe characters".into());
    }

    let lease_state_file = req_str(root, "lease_state_file", "root")?.to_string();
    validate_abs_path(&lease_state_file, "lease_state_file")?;

    Ok(Config {
        schema,
        cluster_id,
        node_id,
        etcd: EtcdConfig {
            endpoints,
            ca_file,
            cert_file,
            key_file,
            auth_user,
            auth_password_file,
            request_timeout_ms,
            allow_insecure_http,
        },
        key_prefix,
        lease_ttl_seconds,
        renew_interval_ms,
        fencing_command,
        fencing_timeout_seconds,
        aux: AuxConfig {
            url: aux_url,
            ca_file: aux_ca,
            cert_file: aux_cert,
            key_file: aux_key,
            incarnation,
        },
        lease_state_file,
        poll_interval_ms,
        watchdog_notify,
    })
}

/// Read an owner-only (0600), non-symlink regular file with a size bound.
pub fn read_secure_file(path: &str, max_bytes: u64, label: &str) -> Result<Vec<u8>, String> {
    let meta = fs::symlink_metadata(path).map_err(|e| format!("{label} \"{path}\": {e}"))?;
    if meta.file_type().is_symlink() {
        return Err(format!("{label} \"{path}\" must not be a symlink"));
    }
    if !meta.file_type().is_file() {
        return Err(format!("{label} \"{path}\" must be a regular file"));
    }
    let mode = meta.permissions().mode() & 0o777;
    if mode != 0o600 {
        return Err(format!(
            "{label} \"{path}\" must have mode 0600 (found {:04o})",
            mode
        ));
    }
    if meta.len() > max_bytes {
        return Err(format!("{label} \"{path}\" is too large"));
    }
    let bytes = fs::read(path).map_err(|e| format!("could not read {label} \"{path}\": {e}"))?;
    if bytes.len() as u64 > max_bytes {
        return Err(format!("{label} \"{path}\" is too large"));
    }
    Ok(bytes)
}

pub fn load_config(path: &str) -> Result<Config, String> {
    validate_abs_path(path, "config file")?;
    let bytes = read_secure_file(path, MAX_CONFIG_BYTES, "config file")?;
    let text =
        std::str::from_utf8(&bytes).map_err(|_| "config file is not valid UTF-8".to_string())?;
    parse_config(text)
}

/// Read the first line of the etcd auth password file, enforcing owner-only
/// 0600 non-symlink regular file permissions. The secret is never logged.
pub fn read_auth_password(path: &str) -> Result<String, String> {
    let bytes = read_secure_file(path, 64 * 1024, "etcd auth password file")?;
    let text = std::str::from_utf8(&bytes)
        .map_err(|_| "etcd auth password file is not valid UTF-8".to_string())?;
    let first = text.lines().next().unwrap_or("");
    let line = first.strip_suffix('\r').unwrap_or(first);
    if line.is_empty() {
        return Err("etcd auth password file first line is empty".into());
    }
    if line.contains('\0') {
        return Err("etcd auth password file first line contains NUL".into());
    }
    if line.len() > 4096 {
        return Err("etcd auth password file first line is too long".into());
    }
    Ok(line.to_string())
}

pub fn validate_lease_state_path(path: &str, report_existing: bool) -> Result<String, String> {
    validate_abs_path(path, "lease_state_file")?;
    let p = Path::new(path);
    let parent = p
        .parent()
        .ok_or_else(|| "lease_state_file has no parent directory".to_string())?;
    let parent_meta = fs::symlink_metadata(parent)
        .map_err(|e| format!("lease_state_file parent \"{}\": {e}", parent.display()))?;
    if parent_meta.file_type().is_symlink() {
        return Err("lease_state_file parent directory must not be a symlink".into());
    }
    if !parent_meta.file_type().is_dir() {
        return Err("lease_state_file parent is not a directory".into());
    }
    match fs::symlink_metadata(p) {
        Ok(meta) => {
            if meta.file_type().is_symlink() {
                return Err("lease_state_file must not be a symlink".into());
            }
            if !meta.file_type().is_file() {
                return Err("lease_state_file must be a regular file".into());
            }
            let mode = meta.permissions().mode() & 0o777;
            if mode != 0o600 {
                return Err(format!(
                    "lease_state_file must have mode 0600 (found {:04o})",
                    mode
                ));
            }
            if meta.len() > 16 * 1024 {
                return Err("existing lease_state_file is too large".into());
            }
            let text = fs::read_to_string(p)
                .map_err(|e| format!("could not read lease_state_file: {e}"))?;
            if report_existing {
                crate::lease::parse_lease_state(&text)?;
                Ok("valid".into())
            } else {
                Ok("present".into())
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok("absent".into()),
        Err(e) => Err(format!("lease_state_file \"{path}\": {e}")),
    }
}

fn validate_fence_executable(cfg: &Config) -> Result<Option<String>, String> {
    let Some(argv) = &cfg.fencing_command else {
        return Ok(None);
    };
    let Some(program) = argv.first() else {
        return Err("fencing_command is empty".into());
    };
    let meta = fs::metadata(program).map_err(|e| format!("fencing_command \"{program}\": {e}"))?;
    if !meta.file_type().is_file() {
        return Err(format!(
            "fencing_command \"{program}\" is not a regular file"
        ));
    }
    let mode = meta.permissions().mode();
    if mode & 0o111 == 0 {
        return Err(format!("fencing_command \"{program}\" is not executable"));
    }
    Ok(Some(program.clone()))
}

fn validate_readable_file(path: &str, label: &str) -> Result<(), String> {
    let meta = fs::metadata(path).map_err(|e| format!("{label} \"{path}\": {e}"))?;
    if meta.file_type().is_dir() {
        return Err(format!("{label} \"{path}\" is a directory"));
    }
    if meta.len() > MAX_RESPONSE_BODY as u64 {
        return Err(format!("{label} \"{path}\" is too large"));
    }
    fs::File::open(path).map_err(|e| format!("{label} \"{path}\" is not readable: {e}"))?;
    Ok(())
}

/// Validate on-disk dependencies without performing any network/aux calls or
/// mutations. Used by both `check` and `run` startup.
pub fn validate_runtime_files(cfg: &Config) -> Result<FileValidation, String> {
    let etcd_all_http = cfg.etcd.allow_insecure_http
        && cfg.etcd.endpoints.iter().all(|ep| {
            Endpoint::parse(ep, true)
                .map(|e| !e.is_https())
                .unwrap_or(false)
        });
    let etcd_tls = if etcd_all_http {
        "explicit-insecure-http".into()
    } else {
        for (path, label) in [
            (&cfg.etcd.ca_file, "etcd CA file"),
            (&cfg.etcd.cert_file, "etcd client cert file"),
            (&cfg.etcd.key_file, "etcd client key file"),
        ] {
            validate_readable_file(path, label)?;
        }
        build_tls_connector(&cfg.etcd.ca_file, &cfg.etcd.cert_file, &cfg.etcd.key_file)
            .map_err(|e| format!("etcd TLS materials invalid: {e}"))?;
        "tls".into()
    };
    for (path, label) in [
        (&cfg.aux.ca_file, "aux CA file"),
        (&cfg.aux.cert_file, "aux client cert file"),
        (&cfg.aux.key_file, "aux client key file"),
    ] {
        validate_readable_file(path, label)?;
    }
    build_tls_connector(&cfg.aux.ca_file, &cfg.aux.cert_file, &cfg.aux.key_file)
        .map_err(|e| format!("aux TLS materials invalid: {e}"))?;
    let auth_configured = match (&cfg.etcd.auth_user, &cfg.etcd.auth_password_file) {
        (Some(_), Some(file)) => {
            let _ = read_auth_password(file)?;
            true
        }
        _ => false,
    };
    let fencing_executable = validate_fence_executable(cfg)?;
    let lease_state_status = validate_lease_state_path(&cfg.lease_state_file, true)?;
    Ok(FileValidation {
        etcd_tls,
        aux_tls: "tls".into(),
        auth_configured,
        fencing_executable,
        lease_state_status,
    })
}
