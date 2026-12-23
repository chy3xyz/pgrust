//! Client-side TLS for the bundled psql: SSLRequest / direct-negotiation
//! handshake, root CA / CRL / client cert+key setup, SNI and ALPN, hostname
//! verification, the channel-binding certificate hash, and a blocking
//! Transport over `openssl::ssl::SslStream`.
//!
//! Adapted from pgclient's secure.rs (the libpq fe-secure-openssl.c port)
//! with the same option names, validation order and error texts. Uses the
//! safe rust-openssl stream API; only the per-connection client-certificate
//! callback needs openssl-sys FFI (to record whether the server requested a
//! certificate, for sslcertmode=require).

use std::cell::Cell;
use std::io::{Read, Write};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, TcpStream};
use std::str::FromStr;

use openssl::error::ErrorStack;
use openssl::hash::MessageDigest;
use openssl::nid::Nid;
use openssl::pkey::PKey;
use openssl::ssl::{
    ErrorCode, HandshakeError, Ssl, SslContextBuilder, SslFiletype, SslMethod, SslMode, SslOptions,
    SslStream, SslVerifyMode, SslVersion,
};
use openssl::x509::store::X509Lookup;
use openssl::x509::verify::X509VerifyFlags;
use openssl::x509::X509;

use crate::conninfo::opt;
use crate::proto::{SslInfo, Transport};

const ALPN_PROTOS: &[u8] = b"\x0apostgresql";
const PG_ALPN_PROTOCOL: &[u8] = b"postgresql";
const ROOT_CERT_FILE: &str = ".postgresql/root.crt";
const ROOT_CRL_FILE: &str = ".postgresql/root.crl";
const USER_CERT_FILE: &str = ".postgresql/postgresql.crt";
const USER_KEY_FILE: &str = ".postgresql/postgresql.key";
const MIN_OPENSSL_TLS_VERSION: &str = "TLSv1.2";
const MAX_OPENSSL_TLS_VERSION: &str = "TLSv1.3";

const PROTO_HINT_REASONS: [libc::c_int; 11] = [
    191,  // SSL_R_NO_PROTOCOLS_AVAILABLE
    258,  // SSL_R_UNSUPPORTED_PROTOCOL
    116,  // SSL_R_BAD_PROTOCOL_VERSION_NUMBER
    252,  // SSL_R_UNKNOWN_PROTOCOL
    254,  // SSL_R_UNKNOWN_SSL_VERSION
    259,  // SSL_R_UNSUPPORTED_SSL_VERSION
    266,  // SSL_R_WRONG_SSL_VERSION
    267,  // SSL_R_WRONG_VERSION_NUMBER
    1070, // SSL_R_TLSV1_ALERT_PROTOCOL_VERSION
    166,  // SSL_R_VERSION_TOO_HIGH
    396,  // SSL_R_VERSION_TOO_LOW
];

extern "C" {
    fn SSL_CTX_set_cert_cb(
        ctx: *mut openssl_sys::SSL_CTX,
        cb: Option<extern "C" fn(*mut openssl_sys::SSL, *mut libc::c_void) -> libc::c_int>,
        arg: *mut libc::c_void,
    );
}

// cert_cb's bookkeeping (fe-secure-openssl.c): whether the server asked for
// a client certificate and whether one was on hand to send.
struct CertFlags {
    requested: Cell<bool>,
    sent: Cell<bool>,
}

extern "C" fn cert_cb(ssl: *mut openssl_sys::SSL, arg: *mut libc::c_void) -> libc::c_int {
    // SAFETY: OpenSSL passes the CertFlags pointer registered in initialize;
    // it outlives the handshake, and SSL_get_certificate only reads the SSL.
    unsafe {
        let flags = &*(arg as *const CertFlags);
        flags.requested.set(true);
        if !openssl_sys::SSL_get_certificate(ssl).is_null() {
            flags.sent.set(true);
        }
    }
    1
}

pub(crate) struct ClientTls {
    // Declared first so the SSL session is torn down before the peer cert
    // and callback flags it references.
    stream: SslStream<TcpStream>,
    peer: X509,
    flags: Box<CertFlags>,
}

impl ClientTls {
    fn cert_requested(&self) -> bool {
        self.flags.requested.get()
    }

    fn cert_sent(&self) -> bool {
        self.flags.sent.get()
    }

    fn peer_certificate_hash(&self) -> Result<Vec<u8>, String> {
        peer_certificate_hash(&self.peer)
    }
}

impl Transport for ClientTls {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        loop {
            match self.stream.read(buf) {
                Ok(n) => return Ok(n),
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e),
            }
        }
    }

    fn write_all(&mut self, mut buf: &[u8]) -> std::io::Result<()> {
        while !buf.is_empty() {
            match self.stream.write(buf) {
                Ok(0) => {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::WriteZero,
                        "failed to write whole buffer",
                    ))
                }
                Ok(n) => buf = &buf[n..],
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e),
            }
        }
        Ok(())
    }

    fn ssl_in_use(&self) -> bool {
        true
    }

    fn cert_state(&self) -> (bool, bool) {
        (self.cert_requested(), self.cert_sent())
    }

    fn peer_cert_hash(&self) -> Result<Vec<u8>, String> {
        self.peer_certificate_hash()
    }
    fn ssl_info(&self) -> Option<SslInfo> {
        let ssl = self.stream.ssl();
        let cipher = ssl.current_cipher();
        Some(SslInfo {
            library: "OpenSSL",
            protocol: ssl.version_str().to_string(),
            key_bits: cipher
                .map(|c| c.bits().secret.to_string())
                .unwrap_or_else(|| "0".to_string()),
            cipher: cipher
                .map(|c| c.name().to_string())
                .unwrap_or_else(|| "unknown".to_string()),
            compression: false,
            alpn: ssl
                .selected_alpn_protocol()
                .map(|p| String::from_utf8_lossy(p).into_owned())
                .filter(|p| !p.is_empty()),
        })
    }
    fn set_timeouts(&mut self, timeout: Option<std::time::Duration>) {
        let stream = self.stream.get_ref();
        let _ = stream.set_read_timeout(timeout);
        let _ = stream.set_write_timeout(timeout);
    }
    fn clear_timeouts(&mut self) {
        let stream = self.stream.get_ref();
        let _ = stream.set_read_timeout(None);
        let _ = stream.set_write_timeout(None);
    }
}

fn pem_looks_encrypted(bytes: &[u8]) -> bool {
    bytes.windows(b"ENCRYPTED".len()).any(|w| w == b"ENCRYPTED")
}

fn errmessage(stack: &ErrorStack) -> String {
    let Some(err) = stack.errors().first() else {
        return "no SSL error reported".to_string();
    };
    if let Some(reason) = err.reason() {
        return reason.to_string();
    }
    format!("SSL error code {}", err.code())
}

fn err_now() -> String {
    errmessage(&ErrorStack::get())
}

fn protocol_version_to_openssl(v: &str) -> Option<SslVersion> {
    if v.eq_ignore_ascii_case("TLSv1") {
        Some(SslVersion::TLS1)
    } else if v.eq_ignore_ascii_case("TLSv1.1") {
        Some(SslVersion::TLS1_1)
    } else if v.eq_ignore_ascii_case("TLSv1.2") {
        Some(SslVersion::TLS1_2)
    } else if v.eq_ignore_ascii_case("TLSv1.3") {
        Some(SslVersion::TLS1_3)
    } else {
        None
    }
}

fn nonempty<'a>(opts: &'a [(String, String)], key: &str) -> Option<&'a str> {
    opt(opts, key).filter(|v| !v.is_empty())
}

fn path_exists(path: &str) -> bool {
    std::fs::metadata(path).is_ok()
}

fn io_err_text(err: &std::io::Error) -> String {
    crate::input::io_errmsg(err)
}

struct Pending {
    ssl: Ssl,
    flags: Box<CertFlags>,
}

// initialize_SSL (fe-secure-openssl.c): the per-connection SSL_CTX and SSL
// object, loaded with root store, CRLs, client certificate and key.
fn initialize(opts: &[(String, String)], host: &str) -> Result<Pending, String> {
    let sslmode = opt(opts, "sslmode").unwrap_or("prefer");
    let sslcert = nonempty(opts, "sslcert");
    let sslkey = nonempty(opts, "sslkey");
    let sslrootcert = nonempty(opts, "sslrootcert");
    let sslcrl = nonempty(opts, "sslcrl");
    let sslcrldir = nonempty(opts, "sslcrldir");
    let homedir = if sslcert.is_none()
        || sslkey.is_none()
        || sslrootcert.is_none()
        || (sslcrl.is_none() && sslcrldir.is_none())
    {
        crate::commands::home_dir()
    } else {
        None
    };

    let mut ctx = SslContextBuilder::new(SslMethod::tls_client())
        .map_err(|e| format!("could not create SSL context: {}", errmessage(&e)))?;
    let flags = Box::new(CertFlags {
        requested: Cell::new(false),
        sent: Cell::new(false),
    });
    // SAFETY: the callback only dereferences `flags`, which Pending/ClientTls
    // keeps alive for at least as long as the SSL object that can call it.
    unsafe {
        SSL_CTX_set_cert_cb(
            ctx.as_ptr(),
            Some(cert_cb),
            flags.as_ref() as *const CertFlags as *mut libc::c_void,
        );
    }
    ctx.set_options(SslOptions::NO_SSLV2 | SslOptions::NO_SSLV3);
    if let Some(v) = nonempty(opts, "ssl_min_protocol_version") {
        let ver = protocol_version_to_openssl(v)
            .ok_or_else(|| format!("invalid value \"{v}\" for minimum SSL protocol version"))?;
        ctx.set_min_proto_version(Some(ver)).map_err(|e| {
            format!(
                "could not set minimum SSL protocol version: {}",
                errmessage(&e)
            )
        })?;
    }
    if let Some(v) = nonempty(opts, "ssl_max_protocol_version") {
        let ver = protocol_version_to_openssl(v)
            .ok_or_else(|| format!("invalid value \"{v}\" for maximum SSL protocol version"))?;
        ctx.set_max_proto_version(Some(ver)).map_err(|e| {
            format!(
                "could not set maximum SSL protocol version: {}",
                errmessage(&e)
            )
        })?;
    }
    ctx.set_mode(SslMode::ACCEPT_MOVING_WRITE_BUFFER);

    let rootfile = match (sslrootcert, &homedir) {
        (Some(f), _) => f.to_string(),
        (None, Some(h)) => format!("{h}/{ROOT_CERT_FILE}"),
        (None, None) => String::new(),
    };
    let have_rootcert = if rootfile == "system" {
        ctx.set_default_verify_paths().map_err(|e| {
            format!(
                "could not load system root certificate paths: {}",
                errmessage(&e)
            )
        })?;
        true
    } else if !rootfile.is_empty() && path_exists(&rootfile) {
        ctx.set_ca_file(&rootfile).map_err(|e| {
            format!(
                "could not read root certificate file \"{rootfile}\": {}",
                errmessage(&e)
            )
        })?;
        let crl_default;
        let (fname, dname) = match (sslcrl, sslcrldir, &homedir) {
            (None, None, Some(h)) => {
                crl_default = format!("{h}/{ROOT_CRL_FILE}");
                let f = if path_exists(&crl_default) {
                    Some(crl_default.as_str())
                } else {
                    None
                };
                (f, None)
            }
            (f, d, _) => (f, d),
        };
        if fname.is_some() || dname.is_some() {
            let mut loaded_crl = false;
            if let Some(f) = fname {
                if let Ok(l) = ctx.cert_store_mut().add_lookup(X509Lookup::file()) {
                    if matches!(l.load_crl_file(f, SslFiletype::PEM), Ok(n) if n > 0) {
                        loaded_crl = true;
                    }
                }
            }
            if let Some(d) = dname {
                if path_exists(d) {
                    if let Ok(lookup) = ctx.cert_store_mut().add_lookup(X509Lookup::hash_dir()) {
                        if lookup.add_dir(d, SslFiletype::PEM).is_ok() {
                            loaded_crl = true;
                        }
                    }
                }
            }
            // libpq only enables CRL verification if the CRL locations
            // could actually be loaded; missing CRLs are silently ignored.
            if loaded_crl {
                let _ = ctx
                    .cert_store_mut()
                    .set_flags(X509VerifyFlags::CRL_CHECK | X509VerifyFlags::CRL_CHECK_ALL);
            }
        }
        true
    } else {
        if sslmode.starts_with('v') {
            return Err(if rootfile.is_empty() {
                "could not get home directory to locate root certificate file\n\
                 Either provide the file, use the system's trusted roots with sslrootcert=system, or change sslmode to disable server certificate verification."
                    .to_string()
            } else {
                format!(
                    "root certificate file \"{rootfile}\" does not exist\n\
                     Either provide the file, use the system's trusted roots with sslrootcert=system, or change sslmode to disable server certificate verification."
                )
            });
        }
        false
    };

    let certfile = match (sslcert, &homedir) {
        (Some(f), _) => f.to_string(),
        (None, Some(h)) => format!("{h}/{USER_CERT_FILE}"),
        (None, None) => String::new(),
    };
    let sslcertmode = opt(opts, "sslcertmode").unwrap_or("allow");
    let have_cert = if sslcertmode.starts_with('d') || certfile.is_empty() {
        false
    } else {
        match std::fs::metadata(&certfile) {
            Err(e) => {
                let raw = e.raw_os_error();
                if raw == Some(libc::ENOENT) || raw == Some(libc::ENOTDIR) {
                    false
                } else {
                    return Err(format!(
                        "could not open certificate file \"{certfile}\": {}",
                        io_err_text(&e)
                    ));
                }
            }
            Ok(_) => {
                ctx.set_certificate_chain_file(&certfile).map_err(|e| {
                    format!(
                        "could not read certificate file \"{certfile}\": {}",
                        errmessage(&e)
                    )
                })?;
                true
            }
        }
    };

    if let Some(keylog) = nonempty(opts, "sslkeylogfile") {
        let path = keylog.to_string();
        ctx.set_keylog_callback(move |_, line| {
            let mut oo = std::fs::OpenOptions::new();
            oo.create(true).append(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                oo.mode(0o600);
            }
            match oo.open(&path) {
                Ok(mut f) => {
                    if let Err(e) = writeln!(f, "{line}") {
                        eprintln!(
                            "WARNING: could not write to SSL key logging file \"{path}\": {}",
                            io_err_text(&e)
                        );
                    }
                }
                Err(e) => eprintln!(
                    "WARNING: could not open SSL key logging file \"{path}\": {}",
                    io_err_text(&e)
                ),
            }
        });
    }

    let keyfile = match (have_cert, sslkey, &homedir) {
        (true, Some(k), _) => k.to_string(),
        (_, _, Some(h)) => format!("{h}/{USER_KEY_FILE}"),
        _ => String::new(),
    };
    if have_cert && !keyfile.is_empty() {
        let md = match std::fs::metadata(&keyfile) {
            Ok(md) => md,
            Err(e) if e.raw_os_error() == Some(libc::ENOENT) => {
                return Err(format!(
                    "certificate present, but not private key file \"{keyfile}\""
                ))
            }
            Err(e) => {
                return Err(format!(
                    "could not stat private key file \"{keyfile}\": {}",
                    io_err_text(&e)
                ))
            }
        };
        if !md.is_file() {
            return Err(format!(
                "private key file \"{keyfile}\" is not a regular file"
            ));
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            let mode = md.mode();
            let bad = if md.uid() == 0 {
                mode & (libc::S_IWGRP | libc::S_IXGRP | libc::S_IRWXO) as u32
            } else {
                mode & (libc::S_IRWXG | libc::S_IRWXO) as u32
            };
            if bad != 0 {
                return Err(format!(
                    "private key file \"{keyfile}\" has group or world access; file must have permissions u=rw (0600) or less if owned by the current user, or permissions u=rw,g=r (0640) or less if owned by root"
                ));
            }
        }
        let bytes = std::fs::read(&keyfile)
            .map_err(|e| format!("could not load private key file \"{keyfile}\": {e}"))?;
        let sslpassword = nonempty(opts, "sslpassword");
        let pem = match sslpassword {
            Some(pw) => PKey::private_key_from_pem_passphrase(&bytes, pw.as_bytes()),
            None => {
                let encrypted = pem_looks_encrypted(&bytes);
                let can_prompt = crate::prompt::have_tty();
                let mut prompted = false;
                let res = PKey::private_key_from_pem_callback(&bytes, |buf| {
                    if prompted || !can_prompt {
                        return Ok(0);
                    }
                    prompted = true;
                    let pw = crate::prompt::simple_prompt("Enter PEM pass phrase: ", false);
                    if pw.is_empty() || pw.len() > buf.len() {
                        return Ok(0);
                    }
                    buf[..pw.len()].copy_from_slice(pw.as_bytes());
                    Ok(pw.len())
                });
                match res {
                    Ok(k) => Ok(k),
                    Err(_) if encrypted && !can_prompt => {
                        return Err(format!(
                            "could not load private key file \"{keyfile}\": key file is encrypted and no sslpassword was provided (and no terminal is available)"
                        ))
                    }
                    Err(e) => Err(e),
                }
            }
        };
        let pkey = match pem {
            Ok(k) => k,
            Err(pem_err) => match PKey::private_key_from_der(&bytes) {
                Ok(k) => k,
                Err(_) => {
                    return Err(format!(
                        "could not load private key file \"{keyfile}\": {}",
                        errmessage(&pem_err)
                    ))
                }
            },
        };
        ctx.set_private_key(&pkey).map_err(|e| {
            if e.to_string().contains("key values mismatch") {
                format!(
                    "certificate does not match private key file \"{keyfile}\": {}",
                    errmessage(&e)
                )
            } else {
                format!(
                    "could not load private key file \"{keyfile}\": {}",
                    errmessage(&e)
                )
            }
        })?;
    }
    if have_cert {
        ctx.check_private_key().map_err(|_| {
            format!(
                "certificate does not match private key file \"{keyfile}\": {}",
                err_now()
            )
        })?;
    }
    if have_rootcert {
        ctx.set_verify(SslVerifyMode::PEER);
    }
    if opt(opts, "sslcompression").unwrap_or("0").starts_with('0') {
        ctx.set_options(SslOptions::NO_COMPRESSION);
    } else {
        ctx.clear_options(SslOptions::NO_COMPRESSION);
    }

    let context = ctx.build();
    let mut ssl = Ssl::new(&context)
        .map_err(|e| format!("could not establish SSL connection: {}", errmessage(&e)))?;
    drop(context);

    // RFC 6066: no SNI for a literal IP address.
    if opt(opts, "sslsni").unwrap_or("1").starts_with('1')
        && !host.is_empty()
        && !(host.bytes().all(|b| b.is_ascii_digit() || b == b'.') || host.contains(':'))
    {
        ssl.set_hostname(host).map_err(|e| {
            format!(
                "could not set SSL Server Name Indication (SNI): {}",
                errmessage(&e)
            )
        })?;
    }
    ssl.set_alpn_protos(ALPN_PROTOS)
        .map_err(|e| format!("could not set SSL ALPN extension: {}", errmessage(&e)))?;
    Ok(Pending { ssl, flags })
}

fn handshake_error(err: HandshakeError<TcpStream>, opts: &[(String, String)]) -> String {
    match err {
        HandshakeError::SetupFailure(stack) => {
            format!("could not establish SSL connection: {}", errmessage(&stack))
        }
        HandshakeError::Failure(mid) | HandshakeError::WouldBlock(mid) => {
            let e = mid.error();
            let code = e.code();
            let vcode = mid.ssl().verify_result();
            match code {
                ErrorCode::SYSCALL => {
                    if let Some(io) = e.io_error() {
                        if vcode.as_raw()
                            == openssl_sys::X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT_LOCALLY
                            && opt(opts, "sslrootcert") == Some("system")
                        {
                            format!(
                                "SSL error: certificate verify failed: {}",
                                vcode.error_string()
                            )
                        } else if io.raw_os_error().is_some() {
                            format!("SSL SYSCALL error: {}", io_err_text(io))
                        } else {
                            format!("SSL SYSCALL error: {io}")
                        }
                    } else {
                        "SSL SYSCALL error: EOF detected".to_string()
                    }
                }
                ErrorCode::SSL => {
                    let mut msg = match e.ssl_error() {
                        Some(stack) => format!("SSL error: {}", errmessage(stack)),
                        None => format!("SSL error: {e}"),
                    };
                    if let Some(stack) = e.ssl_error() {
                        let reason = stack.errors().first().map(|x| x.reason_code());
                        if reason.is_some_and(|r| PROTO_HINT_REASONS.contains(&r)) {
                            msg.push('\n');
                            msg.push_str(&format!(
                                "This may indicate that the server does not support any SSL protocol version between {} and {}.",
                                opt(opts, "ssl_min_protocol_version").unwrap_or(MIN_OPENSSL_TLS_VERSION),
                                opt(opts, "ssl_max_protocol_version").unwrap_or(MAX_OPENSSL_TLS_VERSION)
                            ));
                        }
                    }
                    msg
                }
                ErrorCode::ZERO_RETURN => "SSL connection has been closed unexpectedly".to_string(),
                _ => format!("SSL error: {e}"),
            }
        }
    }
}

// open_client_SSL: the handshake, direct-SSL ALPN check, peer certificate,
// and verify-full's name check.
pub(crate) fn connect(
    stream: TcpStream,
    opts: &[(String, String)],
    host: &str,
    direct: bool,
) -> Result<ClientTls, String> {
    let Pending { ssl, flags } = initialize(opts, host)?;
    let stream = ssl.connect(stream).map_err(|e| handshake_error(e, opts))?;

    if direct {
        match stream.ssl().selected_alpn_protocol() {
            None => return Err(
                "direct SSL connection was established without ALPN protocol negotiation extension"
                    .into(),
            ),
            Some(p) if p != PG_ALPN_PROTOCOL => {
                return Err("SSL connection was established with unexpected ALPN protocol".into())
            }
            Some(_) => {}
        }
    }

    let Some(peer) = stream.ssl().peer_certificate() else {
        return Err(format!("certificate could not be obtained: {}", err_now()));
    };
    verify_peer_name_matches_certificate(opts, host, &peer)?;
    Ok(ClientTls {
        stream,
        peer,
        flags,
    })
}

// pgtls_get_peer_certificate_hash: the tls-server-end-point channel-binding
// data (RFC 5929: MD5/SHA-1 signatures hash with SHA-256).
pub(crate) fn peer_certificate_hash(peer: &X509) -> Result<Vec<u8>, String> {
    let nid = peer.signature_algorithm().object().nid();
    // RFC 5929: weak MD5/SHA-1 signatures are hashed with SHA-256, while
    // stronger signature algorithms use their own digest. The certificate's
    // algorithm OID is a signature-with-hash OID (RSA/ECDSA/DSA), not a bare
    // digest NID.
    let algo = match nid {
        Nid::MD5
        | Nid::MD5WITHRSA
        | Nid::MD5WITHRSAENCRYPTION
        | Nid::SHA1
        | Nid::SHA1WITHRSA
        | Nid::SHA1WITHRSAENCRYPTION
        | Nid::DSAWITHSHA1
        | Nid::ECDSA_WITH_SHA1 => MessageDigest::sha256(),
        Nid::SHA256 | Nid::SHA256WITHRSAENCRYPTION | Nid::ECDSA_WITH_SHA256 => {
            MessageDigest::sha256()
        }
        Nid::SHA384 | Nid::SHA384WITHRSAENCRYPTION | Nid::ECDSA_WITH_SHA384 => {
            MessageDigest::sha384()
        }
        Nid::SHA512 | Nid::SHA512WITHRSAENCRYPTION | Nid::ECDSA_WITH_SHA512 => {
            MessageDigest::sha512()
        }
        nid => match MessageDigest::from_nid(nid) {
            Some(md) => md,
            None => {
                return Err(format!(
                    "could not find digest for NID {}",
                    nid.short_name().unwrap_or("undef")
                ))
            }
        },
    };
    match peer.digest(algo) {
        Ok(h) => Ok(h.to_vec()),
        Err(_) => Err("could not generate peer certificate hash".into()),
    }
}

fn ipv4_inet_aton(host: &str) -> Option<Ipv4Addr> {
    let parts: Vec<&str> = host.split('.').collect();
    if parts.is_empty() || parts.len() > 4 {
        return None;
    }
    let mut vals = Vec::with_capacity(parts.len());
    for p in &parts {
        if p.is_empty() || !p.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        let v: u32 = p.parse().ok()?;
        vals.push(v);
    }
    let last = vals[parts.len() - 1];
    if parts.len() > 1 && vals[..parts.len() - 1].iter().any(|v| *v > 255) {
        return None;
    }
    let shift = 8 * (4 - (parts.len() - 1) as u32);
    let limit = if shift == 32 { u32::MAX } else { 1u32 << shift };
    if last >= limit {
        return None;
    }
    let mut v = 0u32;
    for x in &vals[..parts.len() - 1] {
        v = (v << 8) | *x;
    }
    v = (v << shift) | last;
    Some(Ipv4Addr::from(v))
}

fn parse_ip(host: &str) -> Option<IpAddr> {
    if let Ok(ip) = IpAddr::from_str(host) {
        return Some(ip);
    }
    ipv4_inet_aton(host).map(IpAddr::V4)
}

fn is_ip_address(host: &str) -> bool {
    parse_ip(host).is_some()
}

// wildcard_certificate_match (fe-secure-common.c).
fn wildcard_certificate_match(pattern: &str, string: &str) -> bool {
    let (lenpat, lenstr) = (pattern.len(), string.len());
    if lenpat < 3 || !pattern.starts_with("*.") || lenpat > lenstr {
        return false;
    }
    if !pattern[1..].eq_ignore_ascii_case(&string[lenstr - lenpat + 1..]) {
        return false;
    }
    match string.find('.') {
        Some(dot) => dot >= lenstr - lenpat,
        None => true,
    }
}

fn name_matches(host: &str, namedata: &[u8]) -> Result<(bool, String), String> {
    if host.is_empty() {
        return Err("host name must be specified".into());
    }
    if namedata.contains(&0) {
        return Err("SSL certificate's name contains embedded null".into());
    }
    let name = String::from_utf8_lossy(namedata).into_owned();
    let matched = name.eq_ignore_ascii_case(host) || wildcard_certificate_match(&name, host);
    Ok((matched, name))
}

fn ip_matches(host: &str, ipdata: &[u8]) -> Result<(bool, String), String> {
    if host.is_empty() {
        return Err("host name must be specified".into());
    }
    match ipdata.len() {
        4 => {
            let ip: [u8; 4] = [ipdata[0], ipdata[1], ipdata[2], ipdata[3]];
            let parsed = parse_ip(host);
            let matched = match parsed {
                Some(IpAddr::V4(v4)) => v4.octets() == ip,
                _ => false,
            };
            Ok((matched, Ipv4Addr::from(ip).to_string()))
        }
        16 => {
            let mut ip = [0u8; 16];
            ip.copy_from_slice(ipdata);
            let parsed = parse_ip(host);
            let matched = match parsed {
                Some(IpAddr::V6(v6)) => v6.octets() == ip,
                _ => false,
            };
            Ok((matched, Ipv6Addr::from(ip).to_string()))
        }
        n => Err(format!(
            "certificate contains IP address with invalid length {n}"
        )),
    }
}

fn verify_peer_name_guts(host: &str, peer: &X509) -> Result<(bool, usize, Option<String>), String> {
    let host_is_ip = is_ip_address(host);
    let mut names_examined = 0usize;
    let mut first_name: Option<String> = None;
    let mut check_cn = true;
    if let Some(sans) = peer.subject_alt_names() {
        for name in sans.iter() {
            let (is_dns, is_ip) = (name.dnsname().is_some(), name.ipaddress().is_some());
            if (host_is_ip && is_ip) || (!host_is_ip && is_dns) {
                check_cn = false;
            }
            let r = if let Some(dns) = name.dnsname() {
                names_examined += 1;
                name_matches(host, dns.as_bytes())?
            } else if let Some(ip) = name.ipaddress() {
                names_examined += 1;
                ip_matches(host, ip)?
            } else {
                continue;
            };
            first_name.get_or_insert(r.1);
            if r.0 {
                return Ok((true, names_examined, first_name));
            }
        }
    }
    if check_cn {
        if let Some(cn) = peer.subject_name().entries_by_nid(Nid::COMMONNAME).next() {
            names_examined += 1;
            let r = name_matches(host, cn.data().as_slice())?;
            first_name.get_or_insert(r.1);
            if r.0 {
                return Ok((true, names_examined, first_name));
            }
        }
    }
    Ok((false, names_examined, first_name))
}

fn verify_peer_name_matches_certificate(
    opts: &[(String, String)],
    host: &str,
    peer: &X509,
) -> Result<(), String> {
    if opt(opts, "sslmode") != Some("verify-full") {
        return Ok(());
    }
    if host.is_empty() {
        return Err("host name must be specified for a verified SSL connection".into());
    }
    let (matched, names_examined, first_name) = verify_peer_name_guts(host, peer)?;
    if matched {
        return Ok(());
    }
    let first_name = first_name.unwrap_or_default();
    Err(match names_examined {
        0 => "could not get server's host name from server certificate".to_string(),
        1 => format!("server certificate for \"{first_name}\" does not match host name \"{host}\""),
        n => format!(
            "server certificate for \"{first_name}\" (and {} other name{}) does not match host name \"{host}\"",
            n - 1,
            if n - 1 == 1 { "" } else { "s" }
        ),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wildcard_match_follows_libpq() {
        assert!(wildcard_certificate_match(
            "*.example.com",
            "db.example.com"
        ));
        assert!(wildcard_certificate_match(
            "*.EXAMPLE.com",
            "db.example.COM"
        ));
        assert!(!wildcard_certificate_match(
            "*.example.com",
            "a.db.example.com"
        ));
        assert!(!wildcard_certificate_match("*.example.com", "example.com"));
        assert!(!wildcard_certificate_match(
            "*example.com",
            "db.example.com"
        ));
        assert!(!wildcard_certificate_match("*.", "x."));
        assert!(!wildcard_certificate_match(
            "db.example.com",
            "db.example.com"
        ));
    }

    #[test]
    fn ip_address_detection_accepts_inet_aton_forms() {
        assert!(is_ip_address("127.0.0.1"));
        assert!(is_ip_address("127.1"));
        assert!(is_ip_address("::1"));
        assert!(!is_ip_address("localhost"));
        assert!(!is_ip_address(""));
    }

    #[test]
    fn name_and_ip_checks_match_libpq() {
        assert_eq!(
            name_matches("localhost", b"LOCALHOST").unwrap(),
            (true, "LOCALHOST".into())
        );
        assert_eq!(
            name_matches("localhost", b"other").unwrap(),
            (false, "other".into())
        );
        assert_eq!(
            name_matches("localhost", b"local\0host").unwrap_err(),
            "SSL certificate's name contains embedded null"
        );
        assert_eq!(
            ip_matches("127.0.0.1", &[127, 0, 0, 1]).unwrap(),
            (true, "127.0.0.1".into())
        );
        assert_eq!(
            ip_matches("127.0.0.2", &[127, 0, 0, 1]).unwrap(),
            (false, "127.0.0.1".into())
        );
        assert_eq!(
            ip_matches("::1", &[0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]).unwrap(),
            (true, "::1".into())
        );
        assert_eq!(
            ip_matches("::1", &[1, 2, 3]).unwrap_err(),
            "certificate contains IP address with invalid length 3"
        );
    }
}
