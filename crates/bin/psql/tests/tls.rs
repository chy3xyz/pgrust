//! End-to-end TLS tests for the bundled psql: sslmode matrix, CA/hostname
//! verification, client certs and key permissions, SCRAM-SHA-256-PLUS channel
//! binding, conninfo/URI/env options, and simple query/COPY framing over TLS,
//! against a fake PG v3 server built with rust-openssl acceptors.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use openssl::asn1::Asn1Time;
use openssl::bn::BigNum;
use openssl::ec::{EcGroup, EcKey};
use openssl::hash::MessageDigest;
use openssl::nid::Nid;
use openssl::pkey::{PKey, Private};
use openssl::ssl::{SslAcceptor, SslMethod, SslVerifyMode};
use openssl::symm::Cipher;
use openssl::x509::extension::{
    AuthorityKeyIdentifier, BasicConstraints, CrlNumber, ExtendedKeyUsage, SubjectAlternativeName,
};
use openssl::x509::{X509CrlBuilder, X509Name, X509NameBuilder, X509RevokedBuilder, X509};

const SSL_REQUEST_CODE: u32 = 80_877_103;

fn keypair() -> PKey<Private> {
    let group = EcGroup::from_curve_name(Nid::X9_62_PRIME256V1).unwrap();
    PKey::from_ec_key(EcKey::generate(&group).unwrap()).unwrap()
}

fn name(cn: &str) -> X509Name {
    let mut b = X509NameBuilder::new().unwrap();
    b.append_entry_by_nid(Nid::COMMONNAME, cn).unwrap();
    b.build()
}

fn rand_u32() -> u32 {
    let mut b = [0u8; 4];
    openssl::rand::rand_bytes(&mut b).unwrap();
    u32::from_le_bytes(b) & 0x7fff_ffff
}

fn cert(
    cn: &str,
    key: &PKey<Private>,
    issuer: Option<(&X509, &PKey<Private>)>,
    ca: bool,
    sans: Option<(&[&str], &[&str])>,
    client: bool,
) -> X509 {
    let mut b = X509::builder().unwrap();
    b.set_version(2).unwrap();
    let serial = BigNum::from_u32(rand_u32()).unwrap();
    b.set_serial_number(&serial.to_asn1_integer().unwrap())
        .unwrap();
    let subject = name(cn);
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
    if client {
        b.append_extension(ExtendedKeyUsage::new().client_auth().build().unwrap())
            .unwrap();
    }
    let signer = issuer.map_or(key, |(_, k)| k);
    b.sign(signer, MessageDigest::sha256()).unwrap();
    b.build()
}

fn write_mode(path: &Path, bytes: &[u8], mode: u32) {
    use std::os::unix::fs::PermissionsExt;
    std::fs::write(path, bytes).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
}

struct Certs {
    ca: PathBuf,
    wrong_ca: PathBuf,
    server_crt: PathBuf,
    server_key: PathBuf,
    client_crt: PathBuf,
    client_key: PathBuf,
    client_key_open: PathBuf,
    client_key_mismatch: PathBuf,
    client_key_enc: PathBuf,
    ca_key: PKey<Private>,
    ca_x509: X509,
    server_x509: X509,
}

fn gen_certs(dir: &Path) -> Certs {
    std::fs::create_dir_all(dir).unwrap();
    let ca_key = keypair();
    let ca = cert("w183-test-ca", &ca_key, None, true, None, false);
    let wrong_key = keypair();
    let wrong = cert("w183-wrong-ca", &wrong_key, None, true, None, false);
    let srv_key = keypair();
    let srv = cert(
        "localhost",
        &srv_key,
        Some((&ca, &ca_key)),
        false,
        Some((&["localhost"], &["127.0.0.1"])),
        false,
    );
    let cli_key = keypair();
    let cli = cert(
        "certuser",
        &cli_key,
        Some((&ca, &ca_key)),
        false,
        None,
        true,
    );
    let other_key = keypair();
    let c = Certs {
        ca: dir.join("ca.crt"),
        wrong_ca: dir.join("wrong-ca.crt"),
        server_crt: dir.join("server.crt"),
        server_key: dir.join("server.key"),
        client_crt: dir.join("client.crt"),
        client_key: dir.join("client.key"),
        client_key_open: dir.join("client-open.key"),
        client_key_mismatch: dir.join("other.key"),
        client_key_enc: dir.join("client-enc.key"),
        ca_key,
        ca_x509: ca.clone(),
        server_x509: srv.clone(),
    };
    write_mode(&c.ca, &ca.to_pem().unwrap(), 0o644);
    write_mode(&c.wrong_ca, &wrong.to_pem().unwrap(), 0o644);
    write_mode(&c.server_crt, &srv.to_pem().unwrap(), 0o644);
    write_mode(
        &c.server_key,
        &srv_key.private_key_to_pem_pkcs8().unwrap(),
        0o600,
    );
    write_mode(&c.client_crt, &cli.to_pem().unwrap(), 0o644);
    write_mode(
        &c.client_key,
        &cli_key.private_key_to_pem_pkcs8().unwrap(),
        0o600,
    );
    write_mode(
        &c.client_key_open,
        &cli_key.private_key_to_pem_pkcs8().unwrap(),
        0o644,
    );
    write_mode(
        &c.client_key_mismatch,
        &other_key.private_key_to_pem_pkcs8().unwrap(),
        0o600,
    );
    write_mode(
        &c.client_key_enc,
        &cli_key
            .private_key_to_pem_pkcs8_passphrase(Cipher::aes_256_cbc(), b"keypass")
            .unwrap(),
        0o600,
    );
    c
}

fn build_crl(certs: &Certs, revoke_server: bool) -> Vec<u8> {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64;
    let mut b = X509CrlBuilder::new().unwrap();
    b.set_issuer_name(certs.ca_x509.subject_name()).unwrap();
    b.set_last_update(&Asn1Time::from_unix(now - 3600).unwrap())
        .unwrap();
    b.set_next_update(&Asn1Time::from_unix(now + 86400).unwrap())
        .unwrap();
    let dummy = X509::builder().unwrap();
    let ctx = dummy.x509v3_context(Some(certs.ca_x509.as_ref()), None);
    let aki = AuthorityKeyIdentifier::new()
        .issuer(true)
        .build(&ctx)
        .unwrap();
    b.append_extension(aki).unwrap();
    let num = CrlNumber::new(BigNum::from_u32(1).unwrap())
        .unwrap()
        .build()
        .unwrap();
    b.append_extension(num).unwrap();
    if revoke_server {
        let mut r = X509RevokedBuilder::new().unwrap();
        r.set_revocation_date(&Asn1Time::from_unix(now - 60).unwrap())
            .unwrap();
        r.set_serial_number(certs.server_x509.serial_number())
            .unwrap();
        b.add_revoked(r.build()).unwrap();
        b.sort().unwrap();
    }
    b.sign(&certs.ca_key, MessageDigest::sha256()).unwrap();
    b.build().unwrap().to_pem().unwrap()
}

fn work_dir(tag: &str) -> PathBuf {
    static N: AtomicUsize = AtomicUsize::new(0);
    let n = N.fetch_add(1, Ordering::Relaxed);
    let p = std::env::temp_dir().join(format!(
        "pgrust-psql-tls-{}-{}-{}",
        tag,
        std::process::id(),
        n
    ));
    let _ = std::fs::remove_dir_all(&p);
    std::fs::create_dir_all(&p).unwrap();
    p
}

fn b64(data: &[u8]) -> String {
    let mut dst = vec![0u8; pg_b64::pg_b64_enc_len(data.len() as i32) as usize];
    let dstlen = dst.len() as i32;
    let n = pg_b64::pg_b64_encode(data, data.len() as i32, &mut dst, dstlen);
    assert!(n >= 0);
    String::from_utf8_lossy(&dst[..n as usize]).into_owned()
}

fn b64_decode(s: &str) -> Vec<u8> {
    let mut dst = vec![0u8; pg_b64::pg_b64_dec_len(s.len() as i32).max(0) as usize];
    let dstlen = dst.len() as i32;
    let n = pg_b64::pg_b64_decode(s.as_bytes(), s.len() as i32, &mut dst, dstlen);
    assert!(n >= 0, "bad base64 {s}");
    dst.truncate(n as usize);
    dst
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum AuthMode {
    Trust,
    Scram { plus_offer: bool },
}

struct ServerConfig {
    tls_enabled: bool,
    acceptor: Option<SslAcceptor>,
    require_client_cert: bool,
    auth: AuthMode,
    password: &'static str,
    cert_hash: Vec<u8>,
}

fn send_msg<W: Write>(w: &mut W, t: u8, body: &[u8]) -> std::io::Result<()> {
    let mut m = vec![t];
    m.extend_from_slice(&((body.len() as u32 + 4).to_be_bytes()));
    m.extend_from_slice(body);
    w.write_all(&m)?;
    w.flush()
}

fn read_msg<R: Read>(r: &mut R) -> std::io::Result<(u8, Vec<u8>)> {
    let mut t = [0u8; 1];
    r.read_exact(&mut t)?;
    let mut hdr = [0u8; 4];
    r.read_exact(&mut hdr)?;
    let len = u32::from_be_bytes(hdr) as usize;
    let mut body = vec![0u8; len.saturating_sub(4)];
    r.read_exact(&mut body)?;
    Ok((t[0], body))
}

fn row_description(cols: &[(&str, u32, i16)]) -> Vec<u8> {
    let mut b = (cols.len() as u16).to_be_bytes().to_vec();
    for (name, oid, typlen) in cols {
        b.extend_from_slice(name.as_bytes());
        b.push(0);
        b.extend_from_slice(&0i32.to_be_bytes());
        b.extend_from_slice(&0i16.to_be_bytes());
        b.extend_from_slice(&oid.to_be_bytes());
        b.extend_from_slice(&typlen.to_be_bytes());
        b.extend_from_slice(&(-1i32).to_be_bytes());
        b.extend_from_slice(&0i16.to_be_bytes());
    }
    b
}

fn data_row(cols: &[Option<&str>]) -> Vec<u8> {
    let mut b = (cols.len() as u16).to_be_bytes().to_vec();
    for c in cols {
        match c {
            Some(v) => {
                b.extend_from_slice(&(v.len() as i32).to_be_bytes());
                b.extend_from_slice(v.as_bytes());
            }
            None => b.extend_from_slice(&(-1i32).to_be_bytes()),
        }
    }
    b
}

fn error_response(code: &str, primary: &str) -> Vec<u8> {
    let mut b = b"SERROR\0C".to_vec();
    b.extend_from_slice(code.as_bytes());
    b.push(0);
    b.push(b'M');
    b.extend_from_slice(primary.as_bytes());
    b.extend_from_slice(b"\0\0");
    b
}

fn find_attr<'a>(fields: &'a [&'a str], name: char) -> Option<&'a str> {
    fields
        .iter()
        .find(|f| f.starts_with(name) && f.as_bytes().get(1) == Some(&b'='))
        .map(|f| &f[2..])
}

fn send_auth_ok<S: Read + Write>(s: &mut S, tls: bool) -> std::io::Result<()> {
    send_msg(s, b'R', &0i32.to_be_bytes())?;
    for (k, v) in [
        ("server_version", "18.7"),
        ("standard_conforming_strings", "on"),
        ("client_encoding", "UTF8"),
        ("is_superuser", "off"),
    ] {
        let mut b = k.as_bytes().to_vec();
        b.push(0);
        b.extend_from_slice(v.as_bytes());
        b.push(0);
        send_msg(s, b'S', &b)?;
    }
    let mut bk = 4242i32.to_be_bytes().to_vec();
    bk.extend_from_slice(&0i32.to_be_bytes());
    send_msg(s, b'K', &bk)?;
    let _ = tls;
    send_msg(s, b'Z', b"I")
}

fn scram_server_exchange<S: Read + Write>(
    s: &mut S,
    cfg: &ServerConfig,
    tls: bool,
    client_initial_msg: &[u8],
) -> std::io::Result<Result<bool, ()>> {
    let nul = client_initial_msg
        .iter()
        .position(|&b| b == 0)
        .unwrap_or(client_initial_msg.len());
    let mech = String::from_utf8_lossy(&client_initial_msg[..nul]).into_owned();
    let mut pos = nul + 1;
    if pos + 4 > client_initial_msg.len() {
        return Ok(Err(()));
    }
    let ilen = u32::from_be_bytes([
        client_initial_msg[pos],
        client_initial_msg[pos + 1],
        client_initial_msg[pos + 2],
        client_initial_msg[pos + 3],
    ]) as usize;
    pos += 4;
    if pos + ilen > client_initial_msg.len() {
        return Ok(Err(()));
    }
    let initial = String::from_utf8_lossy(&client_initial_msg[pos..pos + ilen]).into_owned();
    let Some(header_end) = initial.find(",,") else {
        return Ok(Err(()));
    };
    let client_first_bare = &initial[header_end + 2..];
    let cf_fields: Vec<&str> = client_first_bare.split(',').collect();
    let Some(client_nonce) = find_attr(&cf_fields, 'r') else {
        return Ok(Err(()));
    };
    let server_nonce = format!("{client_nonce}5rvt");
    let salt = b"0123456789abcdef";
    let iterations = 4096i32;
    let server_first = format!("r={server_nonce},s={},i={iterations}", b64(salt));
    let mut body = 11i32.to_be_bytes().to_vec();
    body.extend_from_slice(server_first.as_bytes());
    send_msg(s, b'R', &body)?;

    let (t, final_body) = read_msg(s)?;
    if t != b'p' {
        return Ok(Err(()));
    }
    let final_str = String::from_utf8_lossy(&final_body).into_owned();
    let Some(proof_pos) = final_str.rfind(",p=") else {
        return Ok(Err(()));
    };
    let client_final_wo_proof = &final_str[..proof_pos];
    let proof_b64 = &final_str[proof_pos + 3..];
    let ff: Vec<&str> = client_final_wo_proof.split(',').collect();
    let Some(cbind) = find_attr(&ff, 'c') else {
        return Ok(Err(()));
    };
    let plus = mech == scram_common::SCRAM_SHA_256_PLUS_NAME;
    if plus {
        let mut expected = b"p=tls-server-end-point,,".to_vec();
        expected.extend_from_slice(&cfg.cert_hash);
        if cbind != b64(&expected) {
            let _ = send_msg(
                s,
                b'E',
                &error_response("28P01", "channel binding mismatch"),
            );
            return Ok(Err(()));
        }
    } else if cbind != "biws" && cbind != "eSws" {
        let _ = send_msg(
            s,
            b'E',
            &error_response("28P01", "bad channel binding flag"),
        );
        return Ok(Err(()));
    }
    if plus && !tls {
        let _ = send_msg(s, b'E', &error_response("28P01", "PLUS without TLS"));
        return Ok(Err(()));
    }
    let salted =
        scram_common::scram_salted_password(cfg.password.as_bytes(), salt, iterations).unwrap();
    let client_key = scram_common::scram_client_key(&salted);
    let stored_key = scram_common::scram_h(&client_key);
    let auth_message = format!("{client_first_bare},{server_first},{client_final_wo_proof}");
    let client_sig = pg_hmac::hmac_sha256(&stored_key, auth_message.as_bytes());
    let mut expected_proof = client_key;
    for (p, s) in expected_proof.iter_mut().zip(client_sig.iter()) {
        *p ^= s;
    }
    if b64_decode(proof_b64) != expected_proof {
        let _ = send_msg(
            s,
            b'E',
            &error_response("28P01", "password authentication failed"),
        );
        return Ok(Err(()));
    }
    let server_key = scram_common::scram_server_key(&salted);
    let server_sig = pg_hmac::hmac_sha256(&server_key, auth_message.as_bytes());
    let sfinal = format!("v={}", b64(&server_sig));
    let mut body = 12i32.to_be_bytes().to_vec();
    body.extend_from_slice(sfinal.as_bytes());
    send_msg(s, b'R', &body)?;
    Ok(Ok(plus))
}

fn copy_response_body() -> Vec<u8> {
    vec![0, 0, 1, 0, 0]
}

fn handle_proto<S: Read + Write>(
    stream: &mut S,
    cfg: &ServerConfig,
    tls: bool,
    initial_startup: Option<Vec<u8>>,
) -> std::io::Result<()> {
    let startup = match initial_startup {
        Some(b) => b,
        None => {
            let mut len_buf = [0u8; 4];
            stream.read_exact(&mut len_buf)?;
            let len = u32::from_be_bytes(len_buf) as usize;
            let mut b = vec![0u8; len.saturating_sub(4)];
            stream.read_exact(&mut b)?;
            b
        }
    };
    let _ = startup;

    match cfg.auth {
        AuthMode::Trust => send_auth_ok(stream, tls)?,
        AuthMode::Scram { plus_offer } => {
            let mut mechs = Vec::new();
            if plus_offer {
                mechs.extend_from_slice(scram_common::SCRAM_SHA_256_PLUS_NAME.as_bytes());
                mechs.push(0);
            }
            mechs.extend_from_slice(scram_common::SCRAM_SHA_256_NAME.as_bytes());
            mechs.push(0);
            mechs.push(0);
            let mut body = 10i32.to_be_bytes().to_vec();
            body.extend_from_slice(&mechs);
            send_msg(stream, b'R', &body)?;
            let (t, pbody) = read_msg(stream)?;
            if t != b'p' {
                return Ok(());
            }
            if scram_server_exchange(stream, cfg, tls, &pbody)?.is_err() {
                return Ok(());
            }
            send_auth_ok(stream, tls)?;
        }
    }

    loop {
        let (t, body) = match read_msg(stream) {
            Ok(m) => m,
            Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(()),
            Err(e) => return Err(e),
        };
        match t {
            b'Q' => {
                let q =
                    String::from_utf8_lossy(&body[..body.len().saturating_sub(1)]).to_lowercase();
                if q.contains("select ssl") {
                    send_msg(stream, b'T', &row_description(&[("ssl", 25, -1)]))?;
                    send_msg(
                        stream,
                        b'D',
                        &data_row(&[Some(if tls { "t" } else { "f" })]),
                    )?;
                    send_msg(stream, b'C', b"SELECT 1\0")?;
                } else if q.contains("division") {
                    send_msg(stream, b'E', &error_response("22012", "division by zero"))?;
                } else if q.contains("copy") && q.contains("to stdout") {
                    send_msg(stream, b'H', &copy_response_body())?;
                    send_msg(stream, b'd', b"1\tone\n")?;
                    send_msg(stream, b'c', &[])?;
                    send_msg(stream, b'C', b"COPY 1\0")?;
                } else if q.contains("copy") && q.contains("from stdin") {
                    send_msg(stream, b'G', &copy_response_body())?;
                    let mut rows = 0usize;
                    loop {
                        let (mt, _mb) = read_msg(stream)?;
                        match mt {
                            b'd' => rows += 1,
                            b'c' => break,
                            b'f' => {
                                rows = 0;
                                break;
                            }
                            _ => {}
                        }
                    }
                    let tag = format!("COPY {rows}");
                    let mut c = tag.into_bytes();
                    c.push(0);
                    send_msg(stream, b'C', &c)?;
                } else if q.contains("select 1") {
                    send_msg(stream, b'T', &row_description(&[("?column?", 23, 4)]))?;
                    send_msg(stream, b'D', &data_row(&[Some("1")]))?;
                    send_msg(stream, b'C', b"SELECT 1\0")?;
                } else {
                    send_msg(stream, b'C', b"OK\0")?;
                }
                send_msg(stream, b'Z', b"I")?;
            }
            b'X' => return Ok(()),
            _ => {}
        }
    }
}

fn handle_conn(
    mut stream: TcpStream,
    cfg: &ServerConfig,
    tls_count: &AtomicUsize,
    plain_count: &AtomicUsize,
) {
    let _ = stream.set_nodelay(true);
    let mut first = [0u8; 4];
    if stream.read_exact(&mut first).is_err() {
        return;
    }
    let len = u32::from_be_bytes(first) as usize;
    if len == 8 {
        let mut code = [0u8; 4];
        if stream.read_exact(&mut code).is_err() {
            return;
        }
        if u32::from_be_bytes(code) == SSL_REQUEST_CODE {
            if cfg.tls_enabled {
                if stream.write_all(b"S").is_err() || stream.flush().is_err() {
                    return;
                }
                let Some(acceptor) = cfg.acceptor.as_ref() else {
                    return;
                };
                match acceptor.accept(stream) {
                    Ok(mut tls_stream) => {
                        if cfg.require_client_cert && tls_stream.ssl().peer_certificate().is_none()
                        {
                            return;
                        }
                        tls_count.fetch_add(1, Ordering::Relaxed);
                        let _ = handle_proto(&mut tls_stream, cfg, true, None);
                    }
                    Err(_) => {}
                }
            } else {
                if stream.write_all(b"N").is_err() || stream.flush().is_err() {
                    return;
                }
                let mut len_buf = [0u8; 4];
                if stream.read_exact(&mut len_buf).is_err() {
                    return;
                }
                let slen = u32::from_be_bytes(len_buf) as usize;
                let mut body = vec![0u8; slen.saturating_sub(4)];
                if stream.read_exact(&mut body).is_err() {
                    return;
                }
                plain_count.fetch_add(1, Ordering::Relaxed);
                let _ = handle_proto(&mut stream, cfg, false, Some(body));
            }
        }
    } else {
        // Plain startup packet (no SSLRequest): allow/prefer fallback path.
        let mut body = vec![0u8; len.saturating_sub(4)];
        if stream.read_exact(&mut body).is_err() {
            return;
        }
        plain_count.fetch_add(1, Ordering::Relaxed);
        let _ = handle_proto(&mut stream, cfg, false, Some(body));
    }
}

struct FakeServer {
    port: u16,
    tls_count: Arc<AtomicUsize>,
    plain_count: Arc<AtomicUsize>,
    stop: Arc<AtomicBool>,
    handle: Option<JoinHandle<()>>,
}

impl Drop for FakeServer {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

fn start_server(
    dir: &Path,
    certs: &Certs,
    tls_enabled: bool,
    auth: AuthMode,
    password: &'static str,
    require_client_cert: bool,
) -> std::io::Result<FakeServer> {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let port = listener.local_addr()?.port();
    listener.set_nonblocking(true)?;
    let acceptor = if tls_enabled {
        let mut b = SslAcceptor::mozilla_intermediate_v5(SslMethod::tls())?;
        let _ = dir;
        b.set_certificate_chain_file(&certs.server_crt)?;
        b.set_private_key_file(&certs.server_key, openssl::ssl::SslFiletype::PEM)?;
        b.check_private_key()?;
        b.set_ca_file(&certs.ca)?;
        if require_client_cert {
            b.set_verify(SslVerifyMode::PEER | SslVerifyMode::FAIL_IF_NO_PEER_CERT);
        } else {
            b.set_verify(SslVerifyMode::NONE);
        }
        Some(b.build())
    } else {
        None
    };
    let server_pem = std::fs::read(&certs.server_crt)?;
    let server_x509 = X509::from_pem(&server_pem)?;
    let cert_hash = server_x509.digest(MessageDigest::sha256())?.to_vec();
    let cfg = Arc::new(ServerConfig {
        tls_enabled,
        acceptor,
        require_client_cert,
        auth,
        password,
        cert_hash,
    });
    let tls_count = Arc::new(AtomicUsize::new(0));
    let plain_count = Arc::new(AtomicUsize::new(0));
    let stop = Arc::new(AtomicBool::new(false));
    let tls_count2 = Arc::clone(&tls_count);
    let plain_count2 = Arc::clone(&plain_count);
    let stop2 = Arc::clone(&stop);
    let handle = std::thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(30);
        while !stop2.load(Ordering::Relaxed) && Instant::now() < deadline {
            match listener.accept() {
                Ok((stream, _)) => {
                    let _ = stream.set_nonblocking(false);
                    handle_conn(stream, &cfg, &tls_count2, &plain_count2);
                }
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(2));
                }
                Err(_) => break,
            }
        }
    });
    Ok(FakeServer {
        port,
        tls_count,
        plain_count,
        stop,
        handle: Some(handle),
    })
}

struct RunResult {
    rc: i32,
    out: String,
    err: String,
}

fn run_psql(args: &[String], envs: &[(&str, &str)], stdin: Option<&str>, home: &Path) -> RunResult {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_psql"));
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        // SAFETY: setsid() is async-signal-safe and only detaches the
        // controlling terminal so /dev/tty prompts do not block tests.
        unsafe {
            cmd.pre_exec(|| {
                libc::setsid();
                Ok(())
            });
        }
    }
    cmd.env_clear();
    cmd.env("HOME", home);
    cmd.env("PSQL_INTERACTIVE", "0");
    for (k, v) in envs {
        cmd.env(k, v);
    }
    cmd.args(args);
    cmd.stdin(if stdin.is_some() {
        Stdio::piped()
    } else {
        Stdio::null()
    });
    cmd.stdout(Stdio::piped());
    cmd.stderr(Stdio::piped());
    let mut child = cmd.spawn().expect("spawn psql");
    if let Some(script) = stdin {
        if let Some(mut stdin_pipe) = child.stdin.take() {
            let _ = stdin_pipe.write_all(script.as_bytes());
        }
    }
    let out = child.wait_with_output().expect("wait psql");
    RunResult {
        rc: out.status.code().unwrap_or(-1),
        out: String::from_utf8_lossy(&out.stdout).into_owned(),
        err: String::from_utf8_lossy(&out.stderr).into_owned(),
    }
}

fn query_ssl(conninfo: &str, envs: &[(&str, &str)], home: &Path) -> RunResult {
    let args = vec![
        conninfo.to_string(),
        "-X".to_string(),
        "-At".to_string(),
        "-c".to_string(),
        "select ssl".to_string(),
    ];
    run_psql(&args, envs, None, home)
}

fn conninfo(port: u16, extra: &str) -> String {
    format!("host=127.0.0.1 port={port} user=u dbname=postgres {extra}")
}

#[test]
fn tls_query_copy_and_uri_env_matrix() {
    let work = work_dir("query");
    let certs = gen_certs(&work.join("certs"));
    let home = work.join("home");
    std::fs::create_dir_all(&home).unwrap();
    let srv = start_server(&work, &certs, true, AuthMode::Trust, "", false).unwrap();
    let ca = certs.ca.to_string_lossy().into_owned();
    let port = srv.port;

    // verify-full via conninfo with DNS host + hostaddr, SAN match.
    let r = query_ssl(
        &format!(
            "host=localhost hostaddr=127.0.0.1 port={port} user=u dbname=postgres sslmode=verify-full sslrootcert={ca}"
        ),
        &[],
        &home,
    );
    assert_eq!(r.rc, 0, "stderr: {}", r.err);
    assert_eq!(r.out, "t\n");
    assert!(srv.tls_count.load(Ordering::Relaxed) >= 1);

    // verify-full via IP SAN.
    let r = query_ssl(
        &conninfo(port, &format!("sslmode=verify-full sslrootcert={ca}")),
        &[],
        &home,
    );
    assert_eq!(r.rc, 0, "stderr: {}", r.err);
    assert_eq!(r.out, "t\n");

    // postgresql:// URI query parameter form.
    let uri =
        format!("postgresql://u@127.0.0.1:{port}/postgres?sslmode=verify-full&sslrootcert={ca}");
    let r = query_ssl(&uri, &[], &home);
    assert_eq!(r.rc, 0, "stderr: {}", r.err);
    assert_eq!(r.out, "t\n");

    // PG* environment defaults.
    let r = query_ssl(
        &format!("host=127.0.0.1 port={port} user=u dbname=postgres"),
        &[("PGSSLMODE", "verify-full"), ("PGSSLROOTCERT", &ca)],
        &home,
    );
    assert_eq!(r.rc, 0, "stderr: {}", r.err);
    assert_eq!(r.out, "t\n");

    // COPY OUT / COPY IN and an error over TLS framing.
    let r = run_psql(
        &[
            conninfo(port, &format!("sslmode=verify-full sslrootcert={ca}")),
            "-X".into(),
            "-q".into(),
            "-c".into(),
            "COPY t TO STDOUT".into(),
        ],
        &[],
        None,
        &home,
    );
    assert_eq!(r.rc, 0, "stderr: {}", r.err);
    assert_eq!(r.out, "1\tone\n");

    let script = "COPY t FROM STDIN;\n1\tone\n2\ttwo\n\\.\n\\conninfo\n";
    let r = run_psql(
        &[
            conninfo(port, &format!("sslmode=verify-full sslrootcert={ca}")),
            "-X".into(),
        ],
        &[],
        Some(script),
        &home,
    );
    assert_eq!(r.rc, 0, "stderr: {}", r.err);
    assert!(r.out.contains("COPY 2"), "out: {}", r.out);
    assert!(r.out.contains("SSL Connection"), "out: {}", r.out);
    assert!(r.out.contains("true"), "out: {}", r.out);

    let r = run_psql(
        &[
            conninfo(port, &format!("sslmode=verify-full sslrootcert={ca}")),
            "-X".into(),
            "-At".into(),
            "-c".into(),
            "select division".into(),
        ],
        &[],
        None,
        &home,
    );
    assert_ne!(r.rc, 0);
    assert!(r.err.contains("ERROR:  division by zero"), "err: {}", r.err);

    drop(srv);
    let _ = std::fs::remove_dir_all(&work);
}

#[test]
fn sslmode_matrix_and_negative_paths() {
    let work = work_dir("modes");
    let certs = gen_certs(&work.join("certs"));
    let home = work.join("home");
    std::fs::create_dir_all(&home).unwrap();
    let ca = certs.ca.to_string_lossy().into_owned();
    let wrong_ca = certs.wrong_ca.to_string_lossy().into_owned();
    let plain = start_server(&work, &certs, false, AuthMode::Trust, "", false).unwrap();
    let tls = start_server(&work, &certs, true, AuthMode::Trust, "", false).unwrap();
    let pp = plain.port;
    let tp = tls.port;

    // Plain server: disable/prefer/allow connect in plaintext; require and
    // verify-* fail closed (no silent downgrade).
    for mode in ["disable", "prefer", "allow", "sslmode=disable"] {
        let extra = if mode.contains('=') {
            mode.to_string()
        } else {
            format!("sslmode={mode}")
        };
        let r = query_ssl(&conninfo(pp, &extra), &[], &home);
        assert_eq!(r.rc, 0, "{mode}: stderr: {}", r.err);
        assert_eq!(r.out, "f\n", "{mode}");
    }
    for mode in ["require", "verify-ca", "verify-full"] {
        let r = query_ssl(
            &conninfo(pp, &format!("sslmode={mode} sslrootcert={ca}")),
            &[],
            &home,
        );
        assert_eq!(r.rc, 2, "{mode} on plain server: {}", r.out);
        assert!(
            r.err
                .contains("server does not support SSL, but SSL was required"),
            "{mode}: {}",
            r.err
        );
    }

    // TLS server: require/verify-ca/verify-full/prefer succeed; allow tries
    // plaintext first and gets plaintext on a server that allows it.
    for extra in [
        "sslmode=require".to_string(),
        format!("sslmode=verify-ca sslrootcert={ca}"),
        format!("sslmode=verify-full sslrootcert={ca}"),
        "sslmode=prefer".to_string(),
    ] {
        let r = query_ssl(&conninfo(tp, &extra), &[], &home);
        assert_eq!(r.rc, 0, "{extra}: stderr: {}", r.err);
        assert_eq!(r.out, "t\n", "{extra}");
    }
    {
        let r = query_ssl(&conninfo(tp, "sslmode=allow"), &[], &home);
        assert_eq!(r.rc, 0, "allow: {}", r.err);
        assert_eq!(r.out, "f\n", "allow must prefer plaintext first");
        assert!(tls.plain_count.load(Ordering::Relaxed) >= 1);
    }
    // verify-full with host=localhost hostaddr=127.0.0.1 maps name to addr.
    {
        let r = query_ssl(
            &format!(
                "host=localhost hostaddr=127.0.0.1 port={tp} user=u dbname=postgres sslmode=verify-full sslrootcert={ca}"
            ),
            &[],
            &home,
        );
        assert_eq!(r.rc, 0, "hostaddr verify: {}", r.err);
        assert_eq!(r.out, "t\n");
    }

    // Negatives: wrong CA, hostname mismatch, hostaddr without host,
    // missing default root cert, validation errors before dial.
    let r = query_ssl(
        &conninfo(tp, &format!("sslmode=verify-ca sslrootcert={wrong_ca}")),
        &[],
        &home,
    );
    assert_eq!(r.rc, 2);
    assert!(
        r.err.contains("SSL error: certificate verify failed"),
        "{}",
        r.err
    );

    let r = query_ssl(
        &format!(
            "host=wrong.example hostaddr=127.0.0.1 port={tp} user=u dbname=postgres sslmode=verify-full sslrootcert={ca}"
        ),
        &[],
        &home,
    );
    assert_eq!(r.rc, 2);
    assert!(
        r.err.contains("does not match host name \"wrong.example\""),
        "{}",
        r.err
    );

    let r = query_ssl(
        &format!(
            "hostaddr=127.0.0.1 port={tp} user=u dbname=postgres sslmode=verify-full sslrootcert={ca}"
        ),
        &[],
        &home,
    );
    assert_eq!(r.rc, 2);
    assert!(
        r.err
            .contains("host name must be specified for a verified SSL connection"),
        "{}",
        r.err
    );

    let r = query_ssl(&conninfo(tp, "sslmode=verify-ca"), &[], &home);
    assert_eq!(r.rc, 2);
    assert!(r.err.contains("root certificate file"), "{}", r.err);

    for (extra, need) in [
        ("sslmode=bogus", "invalid sslmode value: \"bogus\""),
        (
            "sslnegotiation=direct",
            "weak sslmode \"prefer\" may not be used with sslnegotiation=direct",
        ),
        (
            "sslnegotiation=direct sslmode=allow",
            "weak sslmode \"allow\" may not be used with sslnegotiation=direct",
        ),
        (
            "sslrootcert=system sslmode=require",
            "weak sslmode \"require\" may not be used with sslrootcert=system",
        ),
        (
            "channel_binding=bogus",
            "invalid channel_binding value: \"bogus\"",
        ),
        (
            "ssl_min_protocol_version=TLSv1.3 ssl_max_protocol_version=TLSv1.2",
            "invalid SSL protocol version range",
        ),
        ("gssencmode=require", "gssencmode value \"require\" invalid"),
    ] {
        let before = tls.tls_count.load(Ordering::Relaxed);
        let r = query_ssl(&conninfo(tp, extra), &[], &home);
        assert_eq!(r.rc, 2, "{extra}");
        assert!(r.err.contains(need), "{extra}: {}", r.err);
        assert_eq!(
            tls.tls_count.load(Ordering::Relaxed),
            before,
            "{extra} dialed before validation"
        );
    }

    // sslcertmode=require fails closed when the server does not request a
    // client cert (trust server, no client CA verification request).
    let r = query_ssl(
        &conninfo(tp, "sslmode=require sslcertmode=require"),
        &[],
        &home,
    );
    assert_eq!(r.rc, 2);
    assert!(
        r.err.contains("server did not request an SSL certificate"),
        "{}",
        r.err
    );

    drop(tls);
    drop(plain);
    let _ = std::fs::remove_dir_all(&work);
}

#[test]
fn client_certificates_and_key_permissions() {
    let work = work_dir("certs");
    let certs = gen_certs(&work.join("certs"));
    let home = work.join("home");
    std::fs::create_dir_all(&home).unwrap();
    let ca = certs.ca.to_string_lossy().into_owned();
    let cert = certs.client_crt.to_string_lossy().into_owned();
    let key = certs.client_key.to_string_lossy().into_owned();
    let key_open = certs.client_key_open.to_string_lossy().into_owned();
    let key_mismatch = certs.client_key_mismatch.to_string_lossy().into_owned();
    let srv = start_server(&work, &certs, true, AuthMode::Trust, "", true).unwrap();
    let p = srv.port;

    let r = query_ssl(
        &conninfo(
            p,
            &format!("sslmode=verify-full sslrootcert={ca} sslcert={cert} sslkey={key}"),
        ),
        &[],
        &home,
    );
    assert_eq!(r.rc, 0, "client cert: {}", r.err);
    assert_eq!(r.out, "t\n");

    let r = query_ssl(
        &conninfo(
            p,
            &format!("sslmode=verify-full sslrootcert={ca} sslcert={cert} sslkey={key_open}"),
        ),
        &[],
        &home,
    );
    assert_eq!(r.rc, 2);
    assert!(r.err.contains("has group or world access"), "{}", r.err);

    let r = query_ssl(
        &conninfo(
            p,
            &format!("sslmode=verify-full sslrootcert={ca} sslcert={cert} sslkey={key_mismatch}"),
        ),
        &[],
        &home,
    );
    assert_eq!(r.rc, 2);
    assert!(
        r.err.contains("certificate does not match private key"),
        "{}",
        r.err
    );

    let r = query_ssl(
        &conninfo(
            p,
            &format!(
                "sslmode=verify-full sslrootcert={ca} sslcert={cert} sslkey={}/missing.key",
                work.join("certs").display()
            ),
        ),
        &[],
        &home,
    );
    assert_eq!(r.rc, 2);
    assert!(
        r.err.contains("certificate present, but not private key"),
        "{}",
        r.err
    );

    drop(srv);
    let _ = std::fs::remove_dir_all(&work);
}

#[test]
fn scram_plus_channel_binding_and_wrong_password() {
    let work = work_dir("scram");
    let certs = gen_certs(&work.join("certs"));
    let home = work.join("home");
    std::fs::create_dir_all(&home).unwrap();
    let ca = certs.ca.to_string_lossy().into_owned();
    let srv = start_server(
        &work,
        &certs,
        true,
        AuthMode::Scram { plus_offer: true },
        "secret",
        false,
    )
    .unwrap();
    let tp = srv.port;
    let ci = conninfo(tp, &format!("sslmode=verify-full sslrootcert={ca}"));

    let r = query_ssl(&ci, &[("PGPASSWORD", "secret")], &home);
    assert_eq!(r.rc, 0, "prefer binding: {}", r.err);
    assert_eq!(r.out, "t\n");

    let r = query_ssl(
        &format!("{ci} channel_binding=require"),
        &[("PGPASSWORD", "secret")],
        &home,
    );
    assert_eq!(r.rc, 0, "require binding: {}", r.err);
    assert_eq!(r.out, "t\n");

    let r = query_ssl(
        &format!("{ci} channel_binding=disable"),
        &[("PGPASSWORD", "secret")],
        &home,
    );
    assert_eq!(r.rc, 0, "disable binding: {}", r.err);
    assert_eq!(r.out, "t\n");

    let r = query_ssl(
        &format!("{ci} channel_binding=require"),
        &[("PGPASSWORD", "wrong")],
        &home,
    );
    assert_ne!(r.rc, 0);
    assert!(
        r.err.contains("password authentication failed")
            || r.err.contains("incorrect server signature"),
        "{}",
        r.err
    );

    // Server only offers non-PLUS SCRAM: require must fail closed.
    let no_plus = start_server(
        &work,
        &certs,
        true,
        AuthMode::Scram { plus_offer: false },
        "secret",
        false,
    )
    .unwrap();
    let r = query_ssl(
        &conninfo(
            no_plus.port,
            &format!("sslmode=verify-full sslrootcert={ca} channel_binding=require"),
        ),
        &[("PGPASSWORD", "secret")],
        &home,
    );
    assert_ne!(r.rc, 0);
    assert!(
        r.err
            .contains("channel binding is required, but server did not offer"),
        "{}",
        r.err
    );

    // channel_binding=require over cleartext is refused before password.
    let plain = start_server(
        &work,
        &certs,
        false,
        AuthMode::Scram { plus_offer: false },
        "secret",
        false,
    )
    .unwrap();
    let r = query_ssl(
        &conninfo(plain.port, "sslmode=disable channel_binding=require"),
        &[("PGPASSWORD", "secret")],
        &home,
    );
    assert_ne!(r.rc, 0);
    assert!(
        r.err
            .contains("channel binding required, but SSL not in use"),
        "{}",
        r.err
    );

    drop(no_plus);
    drop(plain);
    drop(srv);
    let _ = std::fs::remove_dir_all(&work);
}

#[test]
fn crl_revocation_keylogfile_and_conninfo_details() {
    let work = work_dir("crl-keylog");
    let certs = gen_certs(&work.join("certs"));
    let home = work.join("home");
    std::fs::create_dir_all(&home).unwrap();
    let ca = certs.ca.to_string_lossy().into_owned();
    let srv = start_server(&work, &certs, true, AuthMode::Trust, "", false).unwrap();
    let p = srv.port;
    let base = format!(
        "host=127.0.0.1 port={p} user=u dbname=postgres sslmode=verify-full sslrootcert={ca}"
    );

    let empty_crl = work.join("empty.crl");
    write_mode(&empty_crl, &build_crl(&certs, false), 0o644);
    let r = query_ssl(
        &format!("{base} sslcrl={}", empty_crl.display()),
        &[],
        &home,
    );
    assert_eq!(r.rc, 0, "empty CRL: {}", r.err);
    assert_eq!(r.out, "t\n");

    let revoked_crl = work.join("revoked.crl");
    write_mode(&revoked_crl, &build_crl(&certs, true), 0o644);
    let r = query_ssl(
        &format!("{base} sslcrl={}", revoked_crl.display()),
        &[],
        &home,
    );
    assert_eq!(r.rc, 2, "revoked CRL must fail: {}", r.out);
    assert!(
        r.err.contains("certificate revoked") || r.err.contains("certificate verify failed"),
        "{}",
        r.err
    );
    assert!(r.out.is_empty(), "{}", r.out);

    // Missing CRL location is silently ignored (libpq does not require CRL
    // unless it can be loaded).
    let r = query_ssl(
        &format!("{base} sslcrl={}", work.join("missing.crl").display()),
        &[],
        &home,
    );
    assert_eq!(r.rc, 0, "missing CRL should be ignored: {}", r.err);
    assert_eq!(r.out, "t\n");

    // sslkeylogfile creates a 0600 NSS keylog file.
    let keylog = work.join("keylog.txt");
    let r = query_ssl(
        &format!("{base} sslkeylogfile={}", keylog.display()),
        &[],
        &home,
    );
    assert_eq!(r.rc, 0, "keylogfile: {}", r.err);
    let bytes = std::fs::read(&keylog).unwrap();
    let text = String::from_utf8_lossy(&bytes);
    assert!(
        text.contains("CLIENT_HANDSHAKE_TRAFFIC_SECRET")
            || text.contains("SERVER_TRAFFIC_SECRET_0")
            || text.contains("CLIENT_TRAFFIC_SECRET_0"),
        "keylog content: {text}"
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&keylog).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "keylog mode {:o}", mode);
    }
    // A bad keylog path only warns; connection still succeeds.
    let bad_log = work.join("no-such-dir/keylog.txt");
    let r = query_ssl(
        &format!("{base} sslkeylogfile={}", bad_log.display()),
        &[],
        &home,
    );
    assert_eq!(r.rc, 0, "bad keylog path: {}", r.err);
    assert!(
        r.err.contains("could not open SSL key logging file"),
        "{}",
        r.err
    );

    // \conninfo shows libpq's six TLS detail rows.
    let r = run_psql(
        &[base.clone(), "-X".into(), "-c".into(), "\\conninfo".into()],
        &[],
        None,
        &home,
    );
    assert_eq!(r.rc, 0, "conninfo: {}", r.err);
    for key in [
        "SSL Connection",
        "SSL Library",
        "OpenSSL",
        "SSL Protocol",
        "TLSv1.",
        "SSL Key Bits",
        "SSL Cipher",
        "SSL Compression",
        "ALPN",
    ] {
        assert!(
            r.out.contains(key),
            "missing {key} in \\conninfo:\n{}",
            r.out
        );
    }

    drop(srv);
    let _ = std::fs::remove_dir_all(&work);
}

#[test]
fn encrypted_client_key_sslpassword_and_fail_closed_prompt() {
    let work = work_dir("enckey");
    let certs = gen_certs(&work.join("certs"));
    let home = work.join("home");
    std::fs::create_dir_all(&home).unwrap();
    let ca = certs.ca.to_string_lossy().into_owned();
    let cert = certs.client_crt.to_string_lossy().into_owned();
    let enc_key = certs.client_key_enc.to_string_lossy().into_owned();
    let srv = start_server(&work, &certs, true, AuthMode::Trust, "", true).unwrap();
    let p = srv.port;
    let ci = format!(
        "host=127.0.0.1 port={p} user=certuser dbname=postgres sslmode=verify-full sslrootcert={ca} sslcert={cert} sslkey={enc_key}"
    );

    // Correct sslpassword via conninfo works.
    let r = query_ssl(&format!("{ci} sslpassword=keypass"), &[], &home);
    assert_eq!(r.rc, 0, "sslpassword conninfo: {}", r.err);
    assert_eq!(r.out, "t\n");

    // Wrong sslpassword fails without leaking it.
    let r = query_ssl(&format!("{ci} sslpassword=wrong-keypass"), &[], &home);
    assert_eq!(r.rc, 2);
    assert!(
        r.err.contains("could not load private key file"),
        "{}",
        r.err
    );
    assert!(!r.err.contains("wrong-keypass"));

    // No sslpassword and no terminal: fail closed with a clear error, and
    // .pgpass is never consulted for the key passphrase.
    let pgpass = home.join(".pgpass");
    write_mode(&pgpass, b"*:*:*:*:keypass\n", 0o600);
    let r = query_ssl(&ci, &[], &home);
    assert_eq!(r.rc, 2, "no tty encrypted key: {}", r.out);
    assert!(
        r.err
            .contains("key file is encrypted and no sslpassword was provided"),
        "{}",
        r.err
    );
    assert!(!r.err.contains("keypass"));

    drop(srv);
    let _ = std::fs::remove_dir_all(&work);
}
