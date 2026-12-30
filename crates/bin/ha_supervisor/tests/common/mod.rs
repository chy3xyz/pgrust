#![allow(dead_code)]

use std::collections::BTreeMap;
use std::fs;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixDatagram;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use openssl::asn1::Asn1Time;
use openssl::bn::BigNum;
use openssl::ec::{EcGroup, EcKey};
use openssl::hash::MessageDigest;
use openssl::nid::Nid;
use openssl::pkey::{PKey, Private};
use openssl::ssl::{SslAcceptor, SslMethod, SslVerifyMode};
use openssl::x509::extension::{
    BasicConstraints, ExtendedKeyUsage, KeyUsage, SubjectAlternativeName,
};
use openssl::x509::{X509Name, X509NameBuilder, X509};
use serde_json::{json, Value};

use pgrust_ha_supervisor::aux::{
    AuxControl, AuxFenceResult, AuxPromoteResult, AuxRoleInfo, AuxStatus,
};
use pgrust_ha_supervisor::config::{AuxConfig, Config, EtcdConfig};
use pgrust_ha_supervisor::etcd::{b64_decode, b64_encode, parse_tolerant_i64, parse_tolerant_u64};
use pgrust_ha_supervisor::fence::{FenceOutcome, FenceRequest, FenceRunner};

static UNIQUE: AtomicU64 = AtomicU64::new(0);

pub struct TempDir {
    path: PathBuf,
}

impl TempDir {
    pub fn new(tag: &str) -> Self {
        let mut path = std::env::temp_dir();
        let n = UNIQUE.fetch_add(1, Ordering::SeqCst);
        path.push(format!("pgrust-ha-{tag}-{}-{n}", std::process::id()));
        fs::create_dir_all(&path).unwrap();
        let path = fs::canonicalize(&path).unwrap();
        TempDir { path }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn file(&self, name: &str) -> PathBuf {
        self.path.join(name)
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

pub fn write_mode(path: &Path, bytes: &[u8], mode: u32) {
    fs::write(path, bytes).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(mode)).unwrap();
}

pub struct Pki {
    pub ca_cert: PathBuf,
    pub server_cert: PathBuf,
    pub server_key: PathBuf,
    pub client_cert: PathBuf,
    pub client_key: PathBuf,
    pub wrong_ca_cert: PathBuf,
    pub wrong_client_cert: PathBuf,
    pub wrong_client_key: PathBuf,
    pub wrong_host_cert: PathBuf,
    pub wrong_host_key: PathBuf,
}

fn ec_key() -> PKey<Private> {
    let group = EcGroup::from_curve_name(Nid::X9_62_PRIME256V1).unwrap();
    PKey::from_ec_key(EcKey::generate(&group).unwrap()).unwrap()
}

fn x509_name(cn: &str) -> X509Name {
    let mut b = X509NameBuilder::new().unwrap();
    b.append_entry_by_nid(Nid::COMMONNAME, cn).unwrap();
    b.build()
}

fn rand_u32() -> u32 {
    let mut b = [0u8; 4];
    openssl::rand::rand_bytes(&mut b).unwrap();
    u32::from_le_bytes(b) & 0x7fff_ffff
}

fn make_cert(
    cn: &str,
    key: &PKey<Private>,
    issuer: Option<(&X509, &PKey<Private>)>,
    ca: bool,
    server_auth: bool,
    client_auth: bool,
    sans: Option<(&[&str], &[&str])>,
) -> X509 {
    let mut b = X509::builder().unwrap();
    b.set_version(2).unwrap();
    let serial = BigNum::from_u32(rand_u32().max(1)).unwrap();
    b.set_serial_number(&serial.to_asn1_integer().unwrap())
        .unwrap();
    let subject = x509_name(cn);
    b.set_subject_name(&subject).unwrap();
    match issuer {
        Some((ic, _)) => b.set_issuer_name(ic.subject_name()).unwrap(),
        None => b.set_issuer_name(&subject).unwrap(),
    }
    b.set_pubkey(key).unwrap();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64;
    b.set_not_before(&Asn1Time::from_unix(now - 3600).unwrap())
        .unwrap();
    b.set_not_after(&Asn1Time::days_from_now(2).unwrap())
        .unwrap();
    let bc = if ca {
        BasicConstraints::new().critical().ca().build().unwrap()
    } else {
        BasicConstraints::new().build().unwrap()
    };
    b.append_extension(bc).unwrap();
    if ca {
        b.append_extension(
            KeyUsage::new()
                .critical()
                .key_cert_sign()
                .crl_sign()
                .build()
                .unwrap(),
        )
        .unwrap();
    }
    if server_auth {
        b.append_extension(ExtendedKeyUsage::new().server_auth().build().unwrap())
            .unwrap();
    }
    if client_auth {
        b.append_extension(ExtendedKeyUsage::new().client_auth().build().unwrap())
            .unwrap();
    }
    if let Some((dns, ips)) = sans {
        let mut san = SubjectAlternativeName::new();
        for d in dns {
            san.dns(d);
        }
        for i in ips {
            san.ip(i);
        }
        let ctx = b.x509v3_context(issuer.map(|(c, _)| &**c), None);
        let ext = san.build(&ctx).unwrap();
        b.append_extension(ext).unwrap();
    }
    let signer = issuer.map_or(key, |(_, k)| k);
    b.sign(signer, MessageDigest::sha256()).unwrap();
    b.build()
}

pub fn gen_pki(dir: &Path) -> Pki {
    fs::create_dir_all(dir).unwrap();
    let ca_key = ec_key();
    let ca = make_cert("pgrust-ha-test-ca", &ca_key, None, true, false, false, None);
    let srv_key = ec_key();
    let srv = make_cert(
        "localhost",
        &srv_key,
        Some((&ca, &ca_key)),
        false,
        true,
        false,
        Some((&["localhost"], &["127.0.0.1"])),
    );
    let cli_key = ec_key();
    let cli = make_cert(
        "pgrust-ha-client",
        &cli_key,
        Some((&ca, &ca_key)),
        false,
        false,
        true,
        None,
    );
    let wrong_ca_key = ec_key();
    let wrong_ca = make_cert("wrong-ca", &wrong_ca_key, None, true, false, false, None);
    let wrong_cli_key = ec_key();
    let wrong_cli = make_cert(
        "wrong-client",
        &wrong_cli_key,
        Some((&wrong_ca, &wrong_ca_key)),
        false,
        false,
        true,
        None,
    );
    let wrong_host_key = ec_key();
    let wrong_host = make_cert(
        "other.example",
        &wrong_host_key,
        Some((&ca, &ca_key)),
        false,
        true,
        false,
        Some((&["other.example"], &["192.0.2.10"])),
    );
    let pki = Pki {
        ca_cert: dir.join("ca.crt"),
        server_cert: dir.join("server.crt"),
        server_key: dir.join("server.key"),
        client_cert: dir.join("client.crt"),
        client_key: dir.join("client.key"),
        wrong_ca_cert: dir.join("wrong-ca.crt"),
        wrong_client_cert: dir.join("wrong-client.crt"),
        wrong_client_key: dir.join("wrong-client.key"),
        wrong_host_cert: dir.join("wrong-host.crt"),
        wrong_host_key: dir.join("wrong-host.key"),
    };
    write_mode(&pki.ca_cert, &ca.to_pem().unwrap(), 0o644);
    write_mode(&pki.server_cert, &srv.to_pem().unwrap(), 0o644);
    write_mode(
        &pki.server_key,
        &srv_key.private_key_to_pem_pkcs8().unwrap(),
        0o600,
    );
    write_mode(&pki.client_cert, &cli.to_pem().unwrap(), 0o644);
    write_mode(
        &pki.client_key,
        &cli_key.private_key_to_pem_pkcs8().unwrap(),
        0o600,
    );
    write_mode(&pki.wrong_ca_cert, &wrong_ca.to_pem().unwrap(), 0o644);
    write_mode(&pki.wrong_client_cert, &wrong_cli.to_pem().unwrap(), 0o644);
    write_mode(
        &pki.wrong_client_key,
        &wrong_cli_key.private_key_to_pem_pkcs8().unwrap(),
        0o600,
    );
    write_mode(&pki.wrong_host_cert, &wrong_host.to_pem().unwrap(), 0o644);
    write_mode(
        &pki.wrong_host_key,
        &wrong_host_key.private_key_to_pem_pkcs8().unwrap(),
        0o600,
    );
    pki
}

pub fn make_config(tmp: &Path, node_id: &str, etcd_url: &str, pki: &Pki) -> Config {
    Config {
        schema: "pgrust-ha-supervisor-config-v1".into(),
        cluster_id: "test-cluster".into(),
        node_id: node_id.into(),
        etcd: EtcdConfig {
            endpoints: vec![etcd_url.into()],
            ca_file: pki.ca_cert.to_string_lossy().into_owned(),
            cert_file: pki.client_cert.to_string_lossy().into_owned(),
            key_file: pki.client_key.to_string_lossy().into_owned(),
            auth_user: None,
            auth_password_file: None,
            request_timeout_ms: 1000,
            allow_insecure_http: true,
        },
        key_prefix: "/pgrust/test-cluster/ha".into(),
        lease_ttl_seconds: 10,
        renew_interval_ms: 100,
        fencing_command: None,
        fencing_timeout_seconds: 1,
        aux: AuxConfig {
            url: "https://127.0.0.1:1".into(),
            ca_file: pki.ca_cert.to_string_lossy().into_owned(),
            cert_file: pki.client_cert.to_string_lossy().into_owned(),
            key_file: pki.client_key.to_string_lossy().into_owned(),
            incarnation: "1".into(),
        },
        lease_state_file: tmp
            .join("pgrust-ha-lease.state")
            .to_string_lossy()
            .into_owned(),
        poll_interval_ms: 100,
        watchdog_notify: false,
    }
}

pub fn config_json(
    node_id: &str,
    etcd_url: &str,
    aux_url: &str,
    pki: &Pki,
    lease_state: &Path,
) -> Value {
    json!({
        "schema": "pgrust-ha-supervisor-config-v1",
        "cluster_id": "test-cluster",
        "node_id": node_id,
        "etcd": {
            "endpoints": [etcd_url],
            "ca_file": pki.ca_cert.to_string_lossy(),
            "cert_file": pki.client_cert.to_string_lossy(),
            "key_file": pki.client_key.to_string_lossy(),
            "auth_user": null,
            "auth_password_file": null,
            "request_timeout_ms": 1000,
            "allow_insecure_http": etcd_url.starts_with("http://"),
        },
        "key_prefix": "/pgrust/test-cluster/ha",
        "lease_ttl_seconds": 10,
        "renew_interval_ms": 1000,
        "fencing_command": null,
        "fencing_timeout_seconds": 10,
        "aux": {
            "url": aux_url,
            "ca_file": pki.ca_cert.to_string_lossy(),
            "cert_file": pki.client_cert.to_string_lossy(),
            "key_file": pki.client_key.to_string_lossy(),
            "incarnation": "1",
        },
        "lease_state_file": lease_state.to_string_lossy(),
        "poll_interval_ms": 500,
        "watchdog_notify": false,
    })
}

// ---------------------------------------------------------------------------
// Fake etcd v3 HTTP/JSON gateway

#[derive(Clone, Debug)]
pub struct FakeKv {
    pub value: Vec<u8>,
    pub create_revision: u64,
    pub mod_revision: u64,
    pub version: u64,
    pub lease: i64,
}

#[derive(Clone, Debug)]
pub struct FakeLease {
    pub ttl: i64,
}

#[derive(Clone, Debug)]
pub struct RequestLog {
    pub path: String,
    pub body: Value,
    pub auth: Option<String>,
}

#[derive(Clone, Debug, Default)]
pub struct FakeBehavior {
    pub fail_keepalive_http500: bool,
    pub keepalive_zero_ttl: bool,
    pub ambiguous_txn_apply_then_500: bool,
    pub fail_txn_http500: bool,
    pub fail_range_http500: bool,
    pub fail_grant_http500: bool,
    pub fail_all_http500: bool,
    pub inject_conflict_before_txn: Option<(Vec<u8>, Vec<u8>)>,
}

#[derive(Debug)]
pub struct FakeEtcdState {
    pub revision: u64,
    pub keys: BTreeMap<Vec<u8>, FakeKv>,
    pub leases: BTreeMap<i64, FakeLease>,
    pub next_lease: i64,
    pub auth: Option<(String, String)>,
    pub token: String,
    pub requests: Vec<RequestLog>,
    pub behavior: FakeBehavior,
}

impl FakeEtcdState {
    fn header(&self) -> Value {
        json!({
            "cluster_id": "1",
            "member_id": "1",
            "revision": self.revision.to_string(),
            "raft_term": "1",
        })
    }

    fn put(&mut self, key: Vec<u8>, value: Vec<u8>, lease: i64) -> Result<(), String> {
        if lease > 0 && !self.leases.contains_key(&lease) {
            return Err(format!("lease {lease} not found"));
        }
        self.revision = self.revision.saturating_add(1);
        let rev = self.revision;
        match self.keys.get_mut(&key) {
            Some(kv) => {
                kv.value = value;
                kv.mod_revision = rev;
                kv.version = kv.version.saturating_add(1);
                kv.lease = lease;
            }
            None => {
                self.keys.insert(
                    key,
                    FakeKv {
                        value,
                        create_revision: rev,
                        mod_revision: rev,
                        version: 1,
                        lease,
                    },
                );
            }
        }
        Ok(())
    }

    fn delete(&mut self, key: &[u8]) {
        if self.keys.remove(key).is_some() {
            self.revision = self.revision.saturating_add(1);
        }
    }

    fn lease_revoke(&mut self, id: i64) {
        if self.leases.remove(&id).is_some() {
            let doomed: Vec<Vec<u8>> = self
                .keys
                .iter()
                .filter(|(_, kv)| kv.lease == id)
                .map(|(k, _)| k.clone())
                .collect();
            for key in doomed {
                if self.keys.remove(&key).is_some() {
                    self.revision = self.revision.saturating_add(1);
                }
            }
        }
    }
}

pub struct FakeEtcd {
    addr: SocketAddr,
    state: Arc<Mutex<FakeEtcdState>>,
    shutdown: Arc<AtomicBool>,
    handle: Option<JoinHandle<()>>,
}

impl FakeEtcd {
    pub fn start(auth: Option<(&str, &str)>) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        listener.set_nonblocking(true).unwrap();
        let state = Arc::new(Mutex::new(FakeEtcdState {
            revision: 1,
            keys: BTreeMap::new(),
            leases: BTreeMap::new(),
            next_lease: 100,
            auth: auth.map(|(u, p)| (u.to_string(), p.to_string())),
            token: "fake-etcd-token".into(),
            requests: Vec::new(),
            behavior: FakeBehavior::default(),
        }));
        let shutdown = Arc::new(AtomicBool::new(false));
        let st = state.clone();
        let sd = shutdown.clone();
        let handle = thread::spawn(move || {
            while !sd.load(Ordering::SeqCst) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        let _ = stream.set_nonblocking(false);
                        handle_etcd_conn(stream, &st);
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(2));
                    }
                    Err(_) => break,
                }
            }
        });
        FakeEtcd {
            addr,
            state,
            shutdown,
            handle: Some(handle),
        }
    }

    pub fn url(&self) -> String {
        format!("http://{}", self.addr)
    }

    pub fn state(&self) -> Arc<Mutex<FakeEtcdState>> {
        self.state.clone()
    }

    pub fn with_state<R>(&self, f: impl FnOnce(&mut FakeEtcdState) -> R) -> R {
        let mut guard = self.state.lock().unwrap();
        f(&mut guard)
    }

    pub fn key(&self, key: &str) -> Option<Vec<u8>> {
        self.with_state(|s| s.keys.get(key.as_bytes()).map(|kv| kv.value.clone()))
    }

    pub fn key_lease(&self, key: &str) -> Option<i64> {
        self.with_state(|s| s.keys.get(key.as_bytes()).map(|kv| kv.lease))
    }

    pub fn set_behavior(&self, f: impl FnOnce(&mut FakeBehavior)) {
        self.with_state(|s| f(&mut s.behavior));
    }

    pub fn expire_all_leases(&self) {
        expire_all_leases_in(&self.state);
    }

    pub fn seed_key(&self, key: &str, value: &[u8]) {
        self.with_state(|s| {
            s.revision = s.revision.saturating_add(1);
            let rev = s.revision;
            s.keys.insert(
                key.as_bytes().to_vec(),
                FakeKv {
                    value: value.to_vec(),
                    create_revision: rev,
                    mod_revision: rev,
                    version: 1,
                    lease: 0,
                },
            );
        });
    }

    pub fn delete_key(&self, key: &str) {
        self.with_state(|s| {
            s.keys.remove(key.as_bytes());
        });
    }

    pub fn requests(&self) -> Vec<RequestLog> {
        self.with_state(|s| s.requests.clone())
    }

    pub fn count_requests(&self, path: &str) -> usize {
        self.with_state(|s| s.requests.iter().filter(|r| r.path == path).count())
    }

    pub fn clear_requests(&self) {
        self.with_state(|s| s.requests.clear());
    }
}

pub fn expire_all_leases_in(state: &Arc<Mutex<FakeEtcdState>>) {
    let mut s = state.lock().unwrap();
    let ids: Vec<i64> = s.leases.keys().copied().collect();
    for id in ids {
        s.lease_revoke(id);
    }
}

impl Drop for FakeEtcd {
    fn drop(&mut self) {
        self.shutdown.store(true, Ordering::SeqCst);
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

fn read_http_request(
    stream: &mut impl Read,
) -> Option<(String, String, BTreeMap<String, String>, Vec<u8>)> {
    let mut buf = Vec::new();
    let mut tmp = [0u8; 4096];
    let head_end = loop {
        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos + 4;
        }
        if buf.len() > 32 * 1024 {
            return None;
        }
        let n = stream.read(&mut tmp).ok()?;
        if n == 0 {
            return None;
        }
        buf.extend_from_slice(&tmp[..n]);
    };
    let head = std::str::from_utf8(&buf[..head_end - 4]).ok()?.to_string();
    let mut lines = head.split("\r\n");
    let first = lines.next()?;
    let mut parts = first.split_whitespace();
    let method = parts.next()?.to_string();
    let path = parts.next()?.to_string();
    let mut headers = BTreeMap::new();
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_string());
        }
    }
    let len: usize = headers
        .get("content-length")
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    let mut body = buf.split_off(head_end);
    while body.len() < len {
        let n = stream.read(&mut tmp).ok()?;
        if n == 0 {
            break;
        }
        body.extend_from_slice(&tmp[..n]);
    }
    body.truncate(len);
    Some((method, path, headers, body))
}

fn write_http_response(
    stream: &mut impl Write,
    status: u16,
    body: &[u8],
    chunked: bool,
) -> std::io::Result<()> {
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        404 => "Not Found",
        409 => "Conflict",
        500 => "Internal Server Error",
        _ => "Status",
    };
    if chunked {
        write!(
            stream,
            "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
        )?;
        write!(stream, "{:x}\r\n", body.len())?;
        stream.write_all(body)?;
        stream.write_all(b"\r\n0\r\n\r\n")?;
    } else {
        write!(
            stream,
            "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            body.len()
        )?;
        stream.write_all(body)?;
    }
    stream.flush()
}

fn handle_etcd_conn(mut stream: TcpStream, state: &Arc<Mutex<FakeEtcdState>>) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));
    let Some((method, path, headers, body)) = read_http_request(&mut stream) else {
        return;
    };
    let parsed: Value = if body.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&body).unwrap_or(Value::Null)
    };
    let auth = headers.get("authorization").cloned();
    let (status, response, chunked) = {
        let mut st = state.lock().unwrap();
        st.requests.push(RequestLog {
            path: path.clone(),
            body: parsed.clone(),
            auth: auth.clone(),
        });
        if method != "POST" {
            (404, json!({"error": "method_not_allowed"}), false)
        } else if path == "/v3/auth/authenticate" {
            let name = parsed.get("name").and_then(Value::as_str).unwrap_or("");
            let password = parsed.get("password").and_then(Value::as_str).unwrap_or("");
            match &st.auth {
                Some((u, p)) if u == name && p == password => (
                    200,
                    json!({"header": st.header(), "token": st.token}),
                    false,
                ),
                _ => (
                    400,
                    json!({"error":"etcdserver: authentication failed, invalid user ID or password","code":3,"message":"etcdserver: authentication failed"}),
                    false,
                ),
            }
        } else if st.auth.is_some() && auth.as_deref() != Some(st.token.as_str()) {
            (
                401,
                json!({"error":"etcdserver: invalid auth token","code":3}),
                false,
            )
        } else if st.behavior.fail_all_http500 {
            (500, json!({"error":"injected failure"}), false)
        } else {
            match path.as_str() {
                "/v3/lease/grant" => {
                    if st.behavior.fail_grant_http500 {
                        (500, json!({"error":"grant failed"}), false)
                    } else {
                        let ttl =
                            parsed.get("TTL").and_then(parse_tolerant_u64).unwrap_or(0) as i64;
                        st.next_lease += 1;
                        let id = st.next_lease;
                        st.leases.insert(id, FakeLease { ttl });
                        (
                            200,
                            json!({"header": st.header(), "ID": id.to_string(), "TTL": ttl.to_string()}),
                            false,
                        )
                    }
                }
                "/v3/lease/keepalive" => {
                    if st.behavior.fail_keepalive_http500 {
                        (500, json!({"error":"keepalive failed"}), false)
                    } else {
                        let id = parsed.get("ID").and_then(parse_tolerant_i64).unwrap_or(0);
                        let lease = st.leases.get(&id).cloned();
                        match lease {
                            Some(l) if !st.behavior.keepalive_zero_ttl => (
                                200,
                                json!({"result":{"header": st.header(), "ID": id.to_string(), "TTL": l.ttl.to_string()}}),
                                true,
                            ),
                            _ => (
                                200,
                                json!({"result":{"header": st.header(), "ID": id.to_string()}}),
                                true,
                            ),
                        }
                    }
                }
                "/v3/lease/revoke" => {
                    let id = parsed.get("ID").and_then(parse_tolerant_i64).unwrap_or(0);
                    st.lease_revoke(id);
                    (200, json!({"header": st.header()}), false)
                }
                "/v3/kv/range" => {
                    if st.behavior.fail_range_http500 {
                        (500, json!({"error":"range failed"}), false)
                    } else {
                        let key = parsed
                            .get("key")
                            .and_then(Value::as_str)
                            .and_then(|s| b64_decode(s).ok())
                            .unwrap_or_default();
                        let mut resp = json!({"header": st.header()});
                        if let Some(kv) = st.keys.get(&key) {
                            let mut item = json!({
                                "key": b64_encode(&key),
                                "value": b64_encode(&kv.value),
                                "create_revision": kv.create_revision.to_string(),
                                "mod_revision": kv.mod_revision.to_string(),
                                "version": kv.version.to_string(),
                            });
                            if kv.lease > 0 {
                                item["lease"] = Value::String(kv.lease.to_string());
                            }
                            resp["kvs"] = json!([item]);
                            resp["count"] = Value::String("1".into());
                        } else {
                            resp["count"] = Value::String("0".into());
                        }
                        (200, resp, false)
                    }
                }
                "/v3/kv/txn" => {
                    if st.behavior.fail_txn_http500 {
                        (500, json!({"error":"txn failed"}), false)
                    } else {
                        if let Some((key, value)) = st.behavior.inject_conflict_before_txn.take() {
                            let _ = st.put(key, value, 0);
                        }
                        let mut ok = true;
                        if let Some(compares) = parsed.get("compare").and_then(Value::as_array) {
                            for cmp in compares {
                                if !eval_compare(&st, cmp) {
                                    ok = false;
                                    break;
                                }
                            }
                        }
                        let ops_key = if ok { "success" } else { "failure" };
                        let mut ops_err = None;
                        if let Some(ops) = parsed.get(ops_key).and_then(Value::as_array) {
                            for op in ops {
                                if let Err(e) = apply_txn_op(&mut st, op) {
                                    ops_err = Some(e);
                                    break;
                                }
                            }
                        }
                        if let Some(e) = ops_err {
                            (400, json!({"error": e}), false)
                        } else {
                            let ambiguous = st.behavior.ambiguous_txn_apply_then_500;
                            if ambiguous {
                                st.behavior.ambiguous_txn_apply_then_500 = false;
                                (500, json!({"error":"ambiguous after apply"}), false)
                            } else if ok {
                                let resp = json!({
                                    "header": st.header(),
                                    "succeeded": true,
                                    "responses": [{"response_put": {"header": {"revision": st.revision.to_string()}}}],
                                });
                                (200, resp, false)
                            } else {
                                (200, json!({"header": st.header()}), false)
                            }
                        }
                    }
                }
                other => (
                    404,
                    json!({"error": format!("unknown path {other}")}),
                    false,
                ),
            }
        }
    };
    let body = serde_json::to_vec(&response).unwrap();
    let _ = write_http_response(&mut stream, status, &body, chunked);
}

fn eval_compare(st: &FakeEtcdState, cmp: &Value) -> bool {
    let key = cmp
        .get("key")
        .and_then(Value::as_str)
        .and_then(|s| b64_decode(s).ok())
        .unwrap_or_default();
    let kv = st.keys.get(&key);
    let target = cmp
        .get("target")
        .and_then(Value::as_str)
        .unwrap_or("VERSION");
    let result = cmp.get("result").and_then(Value::as_str).unwrap_or("EQUAL");
    let actual: i64 = match target {
        "VERSION" => kv.map(|k| k.version as i64).unwrap_or(0),
        "CREATE" => kv.map(|k| k.create_revision as i64).unwrap_or(0),
        "MOD" => kv.map(|k| k.mod_revision as i64).unwrap_or(0),
        "LEASE" => kv.map(|k| k.lease).unwrap_or(0),
        "VALUE" => {
            let want = cmp
                .get("value")
                .and_then(Value::as_str)
                .and_then(|s| b64_decode(s).ok())
                .unwrap_or_default();
            let got = kv.map(|k| k.value.clone()).unwrap_or_default();
            let eq = kv.is_some() && got == want;
            return match result {
                "EQUAL" => eq,
                "NOT_EQUAL" => !eq,
                _ => false,
            };
        }
        _ => 0,
    };
    let field = match target {
        "CREATE" => "create_revision",
        "MOD" => "mod_revision",
        "LEASE" => "lease",
        _ => "version",
    };
    let want = cmp.get(field).and_then(parse_tolerant_u64).unwrap_or(0) as i64;
    match result {
        "EQUAL" => actual == want,
        "NOT_EQUAL" => actual != want,
        "GREATER" => actual > want,
        "LESS" => actual < want,
        _ => false,
    }
}

fn apply_txn_op(st: &mut FakeEtcdState, op: &Value) -> Result<(), String> {
    if let Some(put) = op.get("request_put").and_then(Value::as_object) {
        let key = put
            .get("key")
            .and_then(Value::as_str)
            .and_then(|s| b64_decode(s).ok())
            .ok_or_else(|| "bad put key".to_string())?;
        let value = put
            .get("value")
            .and_then(Value::as_str)
            .and_then(|s| b64_decode(s).ok())
            .unwrap_or_default();
        let lease = put.get("lease").and_then(parse_tolerant_i64).unwrap_or(0);
        st.put(key, value, lease)?;
    } else if let Some(del) = op.get("request_delete").and_then(Value::as_object) {
        let key = del
            .get("key")
            .and_then(Value::as_str)
            .and_then(|s| b64_decode(s).ok())
            .ok_or_else(|| "bad delete key".to_string())?;
        st.delete(&key);
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Mock aux for engine tests

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AuxCall {
    Status,
    Role,
    Fence {
        fenced: bool,
        epoch: u64,
        incarnation: String,
        reason: String,
    },
    Promote {
        epoch: u64,
        incarnation: String,
        expected_term: u64,
        wait_seconds: u64,
    },
}

#[derive(Clone, Debug)]
pub struct MockAuxState {
    pub role: String,
    pub fenced: bool,
    pub epoch: u64,
    pub incarnation: Option<String>,
    pub term: Option<u64>,
    pub fail_status: bool,
    pub fail_fence: bool,
    pub fail_promote: bool,
    pub promote_no_effect: bool,
    pub calls: Vec<AuxCall>,
}

impl MockAuxState {
    pub fn new() -> Self {
        MockAuxState {
            role: "standby".into(),
            fenced: false,
            epoch: 1,
            incarnation: Some("1".into()),
            term: Some(1),
            fail_status: false,
            fail_fence: false,
            fail_promote: false,
            promote_no_effect: false,
            calls: Vec::new(),
        }
    }

    pub fn status_obj(&self) -> AuxStatus {
        AuxStatus {
            role: self.role.clone(),
            fenced: self.fenced,
            epoch: self.epoch,
            incarnation: self.incarnation.clone(),
            term: self.term,
        }
    }
}

#[derive(Clone)]
pub struct MockAux {
    pub state: Arc<Mutex<MockAuxState>>,
    pub promote_hook: Arc<Mutex<Option<Box<dyn FnMut() + Send>>>>,
}

impl MockAux {
    pub fn new() -> Self {
        MockAux {
            state: Arc::new(Mutex::new(MockAuxState::new())),
            promote_hook: Arc::new(Mutex::new(None)),
        }
    }

    pub fn with_promote_hook(self, hook: impl FnMut() + Send + 'static) -> Self {
        *self.promote_hook.lock().unwrap() = Some(Box::new(hook));
        self
    }

    pub fn handle(&self) -> Arc<Mutex<MockAuxState>> {
        self.state.clone()
    }

    pub fn set_primary(&self, role: &str, fenced: bool) {
        let mut s = self.state.lock().unwrap();
        s.role = role.into();
        s.fenced = fenced;
    }

    pub fn set_epoch(&self, epoch: u64) {
        self.state.lock().unwrap().epoch = epoch;
    }

    pub fn calls(&self) -> Vec<AuxCall> {
        self.state.lock().unwrap().calls.clone()
    }

    pub fn fence_calls(&self) -> Vec<AuxCall> {
        self.calls()
            .into_iter()
            .filter(|c| matches!(c, AuxCall::Fence { .. }))
            .collect()
    }

    pub fn promote_calls(&self) -> Vec<AuxCall> {
        self.calls()
            .into_iter()
            .filter(|c| matches!(c, AuxCall::Promote { .. }))
            .collect()
    }
}

impl AuxControl for MockAux {
    fn status(&mut self) -> Result<AuxStatus, String> {
        let mut s = self.state.lock().unwrap();
        s.calls.push(AuxCall::Status);
        if s.fail_status {
            return Err("mock status failure".into());
        }
        Ok(s.status_obj())
    }

    fn role(&mut self) -> Result<AuxRoleInfo, String> {
        let mut s = self.state.lock().unwrap();
        s.calls.push(AuxCall::Role);
        if s.fail_status {
            return Err("mock role failure".into());
        }
        let st = s.status_obj();
        Ok(AuxRoleInfo {
            role: st.role,
            term: st.term,
            timeline: Some(1),
            fenced: st.fenced,
            incarnation: st.incarnation,
        })
    }

    fn fence(
        &mut self,
        fenced: bool,
        epoch: u64,
        incarnation: &str,
        reason: &str,
    ) -> Result<AuxFenceResult, String> {
        let mut s = self.state.lock().unwrap();
        s.calls.push(AuxCall::Fence {
            fenced,
            epoch,
            incarnation: incarnation.to_string(),
            reason: reason.to_string(),
        });
        if s.fail_fence {
            return Err("mock fence failure".into());
        }
        s.fenced = fenced;
        Ok(AuxFenceResult {
            fenced,
            terminated: Some(0),
        })
    }

    fn promote(
        &mut self,
        epoch: u64,
        incarnation: &str,
        expected_term: u64,
        wait_seconds: u64,
    ) -> Result<AuxPromoteResult, String> {
        let result = {
            let mut s = self.state.lock().unwrap();
            s.calls.push(AuxCall::Promote {
                epoch,
                incarnation: incarnation.to_string(),
                expected_term,
                wait_seconds,
            });
            if s.fail_promote {
                Err("mock promote failure".into())
            } else {
                if !s.promote_no_effect {
                    s.role = "primary".into();
                    s.fenced = false;
                    s.epoch = s.epoch.max(epoch);
                    s.term = Some(expected_term);
                }
                Ok(AuxPromoteResult {
                    promoted: true,
                    term: Some(expected_term),
                    timeline: Some(1),
                })
            }
        };
        if let Some(hook) = self.promote_hook.lock().unwrap().as_mut() {
            hook();
        }
        result
    }
}

pub struct MockFence {
    pub outcome: FenceOutcome,
    pub calls: Arc<Mutex<Vec<FenceRequest>>>,
    pub on_run: Arc<Mutex<Option<Box<dyn FnMut() + Send>>>>,
}

impl Clone for MockFence {
    fn clone(&self) -> Self {
        MockFence {
            outcome: self.outcome.clone(),
            calls: self.calls.clone(),
            on_run: self.on_run.clone(),
        }
    }
}

impl MockFence {
    pub fn confirmed() -> Self {
        MockFence {
            outcome: FenceOutcome::Confirmed,
            calls: Arc::new(Mutex::new(Vec::new())),
            on_run: Arc::new(Mutex::new(None)),
        }
    }

    pub fn outcome(outcome: FenceOutcome) -> Self {
        MockFence {
            outcome,
            calls: Arc::new(Mutex::new(Vec::new())),
            on_run: Arc::new(Mutex::new(None)),
        }
    }

    pub fn with_hook(self, hook: impl FnMut() + Send + 'static) -> Self {
        *self.on_run.lock().unwrap() = Some(Box::new(hook));
        self
    }

    pub fn requests(&self) -> Vec<FenceRequest> {
        self.calls.lock().unwrap().clone()
    }
}

impl FenceRunner for MockFence {
    fn run(&mut self, req: &FenceRequest) -> FenceOutcome {
        self.calls.lock().unwrap().push(req.clone());
        if let Some(hook) = self.on_run.lock().unwrap().as_mut() {
            hook();
        }
        self.outcome.clone()
    }
}

// ---------------------------------------------------------------------------
// Fake mTLS aux server for TLS/config/CLI integration tests

#[derive(Clone, Debug)]
pub struct FakeAuxState {
    pub role: String,
    pub fenced: bool,
    pub epoch: u64,
    pub incarnation: String,
    pub term: u64,
    pub timeline: u64,
    pub fail_status: bool,
    pub fail_fence: bool,
    pub fail_promote: bool,
    pub promote_no_effect: bool,
    pub calls: Vec<String>,
}

impl FakeAuxState {
    pub fn new() -> Self {
        FakeAuxState {
            role: "standby".into(),
            fenced: false,
            epoch: 1,
            incarnation: "1".into(),
            term: 1,
            timeline: 1,
            fail_status: false,
            fail_fence: false,
            fail_promote: false,
            promote_no_effect: false,
            calls: Vec::new(),
        }
    }
}

pub struct FakeAuxTls {
    addr: SocketAddr,
    pub state: Arc<Mutex<FakeAuxState>>,
    shutdown: Arc<AtomicBool>,
    handle: Option<JoinHandle<()>>,
}

impl FakeAuxTls {
    pub fn start(pki: &Pki) -> Result<Self, String> {
        Self::start_with(pki, &pki.server_cert, &pki.server_key)
    }

    pub fn start_with(pki: &Pki, server_cert: &Path, server_key: &Path) -> Result<Self, String> {
        let listener = TcpListener::bind("127.0.0.1:0").map_err(|e| e.to_string())?;
        let addr = listener.local_addr().map_err(|e| e.to_string())?;
        listener.set_nonblocking(true).map_err(|e| e.to_string())?;
        let mut b = SslAcceptor::mozilla_intermediate_v5(SslMethod::tls_server())
            .map_err(|e| e.to_string())?;
        b.set_certificate_chain_file(server_cert)
            .map_err(|e| e.to_string())?;
        b.set_private_key_file(server_key, openssl::ssl::SslFiletype::PEM)
            .map_err(|e| e.to_string())?;
        b.check_private_key().map_err(|e| e.to_string())?;
        b.set_ca_file(&pki.ca_cert).map_err(|e| e.to_string())?;
        let names = X509Name::load_client_ca_file(&pki.ca_cert).map_err(|e| e.to_string())?;
        b.set_client_ca_list(names);
        b.set_verify(SslVerifyMode::PEER | SslVerifyMode::FAIL_IF_NO_PEER_CERT);
        let acceptor = b.build();
        let state = Arc::new(Mutex::new(FakeAuxState::new()));
        let shutdown = Arc::new(AtomicBool::new(false));
        let st = state.clone();
        let sd = shutdown.clone();
        let handle = thread::spawn(move || {
            while !sd.load(Ordering::SeqCst) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        let _ = stream.set_nonblocking(false);
                        let _ = stream.set_read_timeout(Some(Duration::from_secs(3)));
                        let _ = stream.set_write_timeout(Some(Duration::from_secs(3)));
                        match acceptor.accept(stream) {
                            Ok(mut tls) => handle_aux_conn(&mut tls, &st),
                            Err(_) => continue,
                        }
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(2));
                    }
                    Err(_) => break,
                }
            }
        });
        Ok(FakeAuxTls {
            addr,
            state,
            shutdown,
            handle: Some(handle),
        })
    }

    pub fn url(&self) -> String {
        format!("https://127.0.0.1:{}", self.addr.port())
    }

    pub fn state(&self) -> Arc<Mutex<FakeAuxState>> {
        self.state.clone()
    }
}

impl Drop for FakeAuxTls {
    fn drop(&mut self) {
        self.shutdown.store(true, Ordering::SeqCst);
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

fn handle_aux_conn(stream: &mut impl ReadWrite, state: &Arc<Mutex<FakeAuxState>>) {
    let Some((method, path, _headers, body)) = read_http_request(stream) else {
        return;
    };
    let parsed: Value = if body.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&body).unwrap_or(Value::Null)
    };
    let (status, response) = {
        let mut st = state.lock().unwrap();
        st.calls.push(format!("{method} {path}"));
        if method == "GET" && path == "/v1/status" {
            if st.fail_status {
                (
                    500,
                    json!({"error":"status_failed","message":"injected status failure"}),
                )
            } else {
                (
                    200,
                    json!({
                        "schema": "pgrust.instance_aux.status/v1",
                        "identity": {"incarnation": st.incarnation, "cluster": "test-cluster"},
                        "role": st.role,
                        "fenced": st.fenced,
                        "epoch": st.epoch,
                        "term": st.term,
                        "timeline": st.timeline,
                    }),
                )
            }
        } else if method == "GET" && path == "/v1/role" {
            (
                200,
                json!({
                    "role": st.role,
                    "term": st.term,
                    "timeline": st.timeline,
                    "fenced": st.fenced,
                    "incarnation": st.incarnation,
                }),
            )
        } else if method == "POST" && path == "/v1/fence" {
            if st.fail_fence {
                (
                    500,
                    json!({"error":"fence_failed","message":"injected fence failure"}),
                )
            } else {
                let fenced = parsed
                    .get("fenced")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                st.fenced = fenced;
                st.calls.push(format!("fence={fenced}"));
                (200, json!({"fenced": fenced, "terminated": 0}))
            }
        } else if method == "POST" && path == "/v1/promote" {
            if st.fail_promote {
                (
                    504,
                    json!({"error":"promotion_timeout","message":"injected promote failure"}),
                )
            } else {
                let epoch = parsed
                    .get("epoch")
                    .and_then(parse_tolerant_u64)
                    .unwrap_or(st.epoch);
                let expected_term = parsed
                    .get("expected_term")
                    .and_then(parse_tolerant_u64)
                    .unwrap_or(st.term);
                if !st.promote_no_effect {
                    st.role = "primary".into();
                    st.fenced = false;
                    st.epoch = st.epoch.max(epoch);
                    st.term = expected_term;
                    st.timeline += 1;
                }
                (
                    200,
                    json!({"promoted": true, "term": st.term, "timeline": st.timeline}),
                )
            }
        } else {
            (
                404,
                json!({"error":"not_found","message":"unknown endpoint"}),
            )
        }
    };
    let body = serde_json::to_vec(&response).unwrap();
    let _ = write_http_response(stream, status, &body, false);
}

pub trait ReadWrite: Read + Write {}
impl<T: Read + Write> ReadWrite for T {}

// ---------------------------------------------------------------------------
// Watchdog helper

pub struct WatchdogReceiver {
    pub path: PathBuf,
    pub sock: UnixDatagram,
}

impl WatchdogReceiver {
    pub fn new(dir: &Path) -> Self {
        let path = dir.join("notify.sock");
        let _ = fs::remove_file(&path);
        let sock = UnixDatagram::bind(&path).unwrap();
        sock.set_read_timeout(Some(Duration::from_millis(500)))
            .unwrap();
        WatchdogReceiver { path, sock }
    }

    pub fn recv(&self) -> Option<String> {
        let mut buf = [0u8; 256];
        match self.sock.recv(&mut buf) {
            Ok(n) => Some(String::from_utf8_lossy(&buf[..n]).into_owned()),
            Err(_) => None,
        }
    }
}

pub fn wait_until(mut pred: impl FnMut() -> bool, timeout: Duration) -> bool {
    let deadline = Instant::now() + timeout;
    loop {
        if pred() {
            return true;
        }
        if Instant::now() >= deadline {
            return false;
        }
        thread::sleep(Duration::from_millis(20));
    }
}

pub fn send_signal(pid: u32, signal: i32) {
    // SAFETY: test helper sends a signal to a child process we spawned.
    unsafe {
        libc::kill(pid as i32, signal);
    }
}

pub fn fake_pid() -> u32 {
    std::process::id()
}
