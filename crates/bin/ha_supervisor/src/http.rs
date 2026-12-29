//! Minimal bounded HTTP/1.1 client for the etcd v3 JSON gateway and the
//! pgrust instance_aux mTLS control API. Uses std TcpStream plus rust-openssl
//! (CA/client cert/key, hostname/IP verification, TLS 1.2+; no verification
//! bypass). Plain HTTP is only accepted when the caller explicitly passed
//! `allow_http` (etcd test/development option); aux always requires HTTPS.

use std::io::{Read, Write};
use std::net::{IpAddr, SocketAddr, TcpStream, ToSocketAddrs};
use std::time::{Duration, Instant};

use openssl::ssl::{
    HandshakeError, SslConnector, SslFiletype, SslMethod, SslStream, SslVerifyMode, SslVersion,
};

pub const MAX_REQUEST_BODY: usize = 1024 * 1024;
pub const MAX_RESPONSE_BODY: usize = 4 * 1024 * 1024;
pub const MAX_HEAD: usize = 16 * 1024;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Endpoint {
    pub scheme: String,
    pub host: String,
    pub port: u16,
    pub host_header: String,
}

impl Endpoint {
    /// Parse an http(s) origin (no userinfo, path, query or fragment).
    pub fn parse(raw: &str, allow_http: bool) -> Result<Self, String> {
        if raw.is_empty() || raw.len() > 2048 {
            return Err("endpoint URL is empty or too long".into());
        }
        if raw.chars().any(|c| c.is_whitespace() || c.is_control()) {
            return Err("endpoint URL contains whitespace or control characters".into());
        }
        let Some((scheme, rest)) = raw.split_once("://") else {
            return Err(format!("endpoint \"{raw}\" has no scheme"));
        };
        let scheme_lower = scheme.to_ascii_lowercase();
        if scheme_lower != "https" && scheme_lower != "http" {
            return Err(format!(
                "endpoint \"{raw}\" must use https (or explicit http test mode)"
            ));
        }
        if scheme_lower == "http" && !allow_http {
            return Err(format!(
                "endpoint \"{raw}\" uses plaintext http but allow_insecure_http is false"
            ));
        }
        if scheme_lower != scheme {
            return Err(format!("endpoint \"{raw}\" scheme must be lowercase"));
        }
        let authority = rest.strip_suffix('/').unwrap_or(rest);
        if authority.is_empty() {
            return Err(format!("endpoint \"{raw}\" has no host"));
        }
        if authority.contains(['/', '?', '#', '@', '\\', ' ']) {
            return Err(format!(
                "endpoint \"{raw}\" must be an origin without path/userinfo"
            ));
        }
        let (host, port_text, bracketed) = if let Some(after_bracket) = authority.strip_prefix('[')
        {
            let Some((host, tail)) = after_bracket.split_once(']') else {
                return Err(format!("endpoint \"{raw}\" has an unterminated IPv6 host"));
            };
            let Some(port) = tail.strip_prefix(':') else {
                return Err(format!("endpoint \"{raw}\" must include :port"));
            };
            if host.is_empty() || host.contains(['[', ']', '%']) {
                return Err(format!("endpoint \"{raw}\" has an invalid IPv6 host"));
            }
            (host.to_string(), port, true)
        } else {
            let Some((host, port)) = authority.rsplit_once(':') else {
                return Err(format!("endpoint \"{raw}\" must include :port"));
            };
            if host.is_empty() || host.contains(':') {
                return Err(format!("endpoint \"{raw}\" has an invalid host"));
            }
            (host.to_string(), port, false)
        };
        if host.chars().any(|c| c.is_control()) {
            return Err(format!("endpoint \"{raw}\" has an invalid host"));
        }
        if !bracketed {
            if let Err(err) = host.parse::<IpAddr>() {
                if err.to_string().contains("invalid") && host.contains(':') {
                    return Err(format!("endpoint \"{raw}\" has an invalid host"));
                }
                let valid_dns = !host.is_empty()
                    && host.len() <= 253
                    && host
                        .chars()
                        .all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '-' || c == '_');
                if !valid_dns {
                    return Err(format!("endpoint \"{raw}\" has an invalid host"));
                }
            }
        } else if host.parse::<std::net::Ipv6Addr>().is_err() {
            return Err(format!("endpoint \"{raw}\" has an invalid IPv6 address"));
        }
        let Ok(port) = port_text.parse::<u16>() else {
            return Err(format!("endpoint \"{raw}\" has an invalid port"));
        };
        if port == 0 {
            return Err(format!("endpoint \"{raw}\" has port 0"));
        }
        let host_header = if bracketed {
            format!("[{host}]:{port}")
        } else {
            format!("{host}:{port}")
        };
        Ok(Endpoint {
            scheme: scheme_lower,
            host,
            port,
            host_header,
        })
    }

    pub fn is_https(&self) -> bool {
        self.scheme == "https"
    }
}

/// Build a client TLS connector from CA, client certificate and private key
/// PEM files. Requires verification of the peer, TLS 1.2+, and a matching
/// client key.
pub fn build_tls_connector(
    ca_file: &str,
    cert_file: &str,
    key_file: &str,
) -> Result<SslConnector, String> {
    for (label, path) in [
        ("CA", ca_file),
        ("certificate", cert_file),
        ("private key", key_file),
    ] {
        let meta = std::fs::symlink_metadata(path)
            .map_err(|e| format!("could not stat {label} file \"{path}\": {e}"))?;
        if meta.file_type().is_dir() {
            return Err(format!("{label} file \"{path}\" is a directory"));
        }
        std::fs::File::open(path)
            .map_err(|e| format!("could not open {label} file \"{path}\": {e}"))?;
    }
    let mut b = SslConnector::builder(SslMethod::tls_client())
        .map_err(|e| format!("TLS client setup failed: {e}"))?;
    b.set_ca_file(ca_file)
        .map_err(|e| format!("could not load CA file \"{ca_file}\": {e}"))?;
    b.set_certificate_chain_file(cert_file)
        .map_err(|e| format!("could not load certificate file \"{cert_file}\": {e}"))?;
    b.set_private_key_file(key_file, SslFiletype::PEM)
        .map_err(|e| format!("could not load private key file \"{key_file}\": {e}"))?;
    b.check_private_key()
        .map_err(|e| format!("private key does not match certificate: {e}"))?;
    b.set_verify(SslVerifyMode::PEER);
    b.set_min_proto_version(Some(SslVersion::TLS1_2))
        .map_err(|e| format!("could not require TLS 1.2+: {e}"))?;
    Ok(b.build())
}

#[derive(Debug)]
pub struct HttpResponse {
    pub status: u16,
    pub body: Vec<u8>,
}

fn deadline_left(deadline: Instant) -> Result<Duration, String> {
    let now = Instant::now();
    if now >= deadline {
        return Err("request timeout".into());
    }
    Ok(deadline.saturating_duration_since(now))
}

fn connect_stream(
    ep: &Endpoint,
    timeout: Duration,
    deadline: Instant,
) -> Result<TcpStream, String> {
    let addrs: Vec<SocketAddr> = match ep.host.parse::<IpAddr>() {
        Ok(ip) => vec![SocketAddr::new(ip, ep.port)],
        Err(_) => (ep.host.as_str(), ep.port)
            .to_socket_addrs()
            .map_err(|e| format!("resolve {}: {e}", ep.host))?
            .collect(),
    };
    if addrs.is_empty() {
        return Err(format!("resolve {}: no addresses", ep.host));
    }
    let mut last_err = String::from("connect failed");
    for addr in addrs {
        let left = deadline_left(deadline)?;
        let _ = timeout;
        match TcpStream::connect_timeout(&addr, left) {
            Ok(stream) => {
                stream
                    .set_nodelay(true)
                    .map_err(|e| format!("TCP setup: {e}"))?;
                let left = deadline_left(deadline)?;
                stream
                    .set_read_timeout(Some(left))
                    .map_err(|e| format!("TCP timeout setup: {e}"))?;
                stream
                    .set_write_timeout(Some(left))
                    .map_err(|e| format!("TCP timeout setup: {e}"))?;
                return Ok(stream);
            }
            Err(e) => last_err = format!("connect {}: {e}", ep.host_header),
        }
    }
    Err(last_err)
}

/// Perform one HTTP/1.1 request/response over a fresh connection. `method` is
/// "GET" or "POST"; `body` is bounded by MAX_REQUEST_BODY; the response head
/// and body are bounded.
pub fn request(
    ep: &Endpoint,
    tls: Option<&SslConnector>,
    timeout: Duration,
    method: &str,
    path: &str,
    headers: &[(&str, String)],
    body: &[u8],
) -> Result<HttpResponse, String> {
    if !path.starts_with('/') || path.contains(['\r', '\n', ' ']) {
        return Err("invalid HTTP path".into());
    }
    if body.len() > MAX_REQUEST_BODY {
        return Err("HTTP request body too large".into());
    }
    if method != "GET" && method != "POST" {
        return Err("unsupported HTTP method".into());
    }
    if ep.is_https() && tls.is_none() {
        return Err("HTTPS endpoint but no TLS connector configured".into());
    }
    let deadline = Instant::now() + timeout;
    let mut stream = connect_stream(ep, timeout, deadline)?;
    let mut req = Vec::with_capacity(256 + body.len());
    req.extend_from_slice(method.as_bytes());
    req.push(b' ');
    req.extend_from_slice(path.as_bytes());
    req.extend_from_slice(b" HTTP/1.1\r\nHost: ");
    req.extend_from_slice(ep.host_header.as_bytes());
    req.extend_from_slice(
        b"\r\nUser-Agent: pgrust-ha/0.1\r\nAccept: application/json\r\nConnection: close\r\n",
    );
    for (name, value) in headers {
        if value.contains(['\r', '\n']) || name.contains(['\r', '\n', ':']) {
            return Err("invalid HTTP header".into());
        }
        req.extend_from_slice(name.as_bytes());
        req.extend_from_slice(b": ");
        req.extend_from_slice(value.as_bytes());
        req.extend_from_slice(b"\r\n");
    }
    if method == "POST" {
        req.extend_from_slice(b"Content-Type: application/json\r\nContent-Length: ");
        req.extend_from_slice(body.len().to_string().as_bytes());
        req.extend_from_slice(b"\r\n");
    }
    req.extend_from_slice(b"\r\n");
    if method == "POST" {
        req.extend_from_slice(body);
    }

    if ep.is_https() {
        let Some(connector) = tls else {
            return Err("HTTPS endpoint but no TLS connector configured".into());
        };
        let config = connector
            .configure()
            .map_err(|e| format!("TLS configure: {e}"))?;
        let mut ssl_stream: SslStream<TcpStream> = match config.connect(&ep.host, stream) {
            Ok(s) => s,
            Err(HandshakeError::Failure(e)) => {
                return Err(format!(
                    "TLS handshake with {} failed: {}",
                    ep.host_header,
                    e.error()
                ));
            }
            Err(HandshakeError::SetupFailure(e)) => {
                return Err(format!("TLS setup for {} failed: {}", ep.host_header, e));
            }
            Err(HandshakeError::WouldBlock(_)) => {
                return Err(format!("TLS handshake with {} timed out", ep.host_header));
            }
        };
        let left = deadline_left(deadline)?;
        ssl_stream
            .get_mut()
            .set_read_timeout(Some(left))
            .map_err(|e| format!("TLS timeout setup: {e}"))?;
        ssl_stream
            .get_mut()
            .set_write_timeout(Some(left))
            .map_err(|e| format!("TLS timeout setup: {e}"))?;
        write_all_deadline(&mut ssl_stream, &req, deadline)?;
        read_response(&mut ssl_stream, deadline)
    } else {
        let left = deadline_left(deadline)?;
        stream
            .set_read_timeout(Some(left))
            .map_err(|e| format!("TCP timeout setup: {e}"))?;
        stream
            .set_write_timeout(Some(left))
            .map_err(|e| format!("TCP timeout setup: {e}"))?;
        write_all_deadline(&mut stream, &req, deadline)?;
        read_response(&mut stream, deadline)
    }
}

fn write_all_deadline(
    stream: &mut impl Write,
    data: &[u8],
    deadline: Instant,
) -> Result<(), String> {
    let mut off = 0usize;
    while off < data.len() {
        deadline_left(deadline)?;
        match stream.write(&data[off..]) {
            Ok(0) => return Err("connection closed while writing request".into()),
            Ok(n) => off += n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(format!("write request: {e}")),
        }
    }
    deadline_left(deadline)?;
    stream.flush().map_err(|e| format!("flush request: {e}"))
}

fn read_chunk(stream: &mut impl Read, buf: &mut [u8], deadline: Instant) -> Result<usize, String> {
    deadline_left(deadline)?;
    loop {
        match stream.read(buf) {
            Ok(n) => return Ok(n),
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {
                deadline_left(deadline)?;
            }
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) =>
            {
                return Err("request timeout".into());
            }
            Err(e) => return Err(format!("read response: {e}")),
        }
    }
}

fn read_response(stream: &mut impl Read, deadline: Instant) -> Result<HttpResponse, String> {
    let mut raw = Vec::new();
    let mut tmp = [0u8; 4096];
    let head_end = loop {
        if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos + 4;
        }
        if raw.len() > MAX_HEAD {
            return Err("HTTP response head too large".into());
        }
        let n = read_chunk(stream, &mut tmp, deadline)?;
        if n == 0 {
            return Err("HTTP connection closed before response head".into());
        }
        raw.extend_from_slice(&tmp[..n]);
    };
    if head_end > MAX_HEAD {
        return Err("HTTP response head too large".into());
    }
    let head_text = std::str::from_utf8(&raw[..head_end - 4])
        .map_err(|_| "HTTP response head is not UTF-8".to_string())?;
    let mut lines = head_text.split("\r\n");
    let status_line = lines
        .next()
        .ok_or_else(|| "missing HTTP status line".to_string())?;
    let mut parts = status_line.split_whitespace();
    let version = parts.next().unwrap_or("");
    let status_text = parts
        .next()
        .ok_or_else(|| "missing HTTP status code".to_string())?;
    if !version.starts_with("HTTP/1.") {
        return Err("unsupported HTTP version".into());
    }
    let status = status_text
        .parse::<u16>()
        .map_err(|_| "invalid HTTP status code".to_string())?;
    let mut content_length: Option<usize> = None;
    let mut chunked = false;
    for line in lines {
        if line.is_empty() {
            continue;
        }
        let Some((name, value)) = line.split_once(':') else {
            return Err("malformed HTTP response header".into());
        };
        let name = name.trim().to_ascii_lowercase();
        let value = value.trim();
        if name == "content-length" {
            let len = value
                .parse::<usize>()
                .map_err(|_| "invalid Content-Length".to_string())?;
            if len > MAX_RESPONSE_BODY {
                return Err("HTTP response body too large".into());
            }
            match content_length {
                Some(old) if old != len => return Err("conflicting Content-Length headers".into()),
                _ => content_length = Some(len),
            }
        } else if name == "transfer-encoding" {
            let lower = value.to_ascii_lowercase();
            if lower.split(',').any(|v| v.trim() == "chunked") {
                chunked = true;
            } else if !lower.is_empty() {
                return Err("unsupported Transfer-Encoding".into());
            }
        }
    }
    let mut body_buf = raw.split_off(head_end);
    let body = if chunked {
        read_chunked(body_buf, stream, deadline)?
    } else if let Some(len) = content_length {
        while body_buf.len() < len {
            let n = read_chunk(stream, &mut tmp, deadline)?;
            if n == 0 {
                return Err("HTTP response body truncated".into());
            }
            if body_buf.len() + n > MAX_RESPONSE_BODY {
                return Err("HTTP response body too large".into());
            }
            body_buf.extend_from_slice(&tmp[..n]);
        }
        body_buf.truncate(len);
        body_buf
    } else {
        loop {
            let n = read_chunk(stream, &mut tmp, deadline)?;
            if n == 0 {
                break;
            }
            if body_buf.len() + n > MAX_RESPONSE_BODY {
                return Err("HTTP response body too large".into());
            }
            body_buf.extend_from_slice(&tmp[..n]);
        }
        body_buf
    };
    Ok(HttpResponse { status, body })
}

struct BodyReader<'a, R: Read> {
    stream: &'a mut R,
    buf: Vec<u8>,
    pos: usize,
    deadline: Instant,
}

impl<'a, R: Read> BodyReader<'a, R> {
    fn new(initial: Vec<u8>, stream: &'a mut R, deadline: Instant) -> Self {
        BodyReader {
            stream,
            buf: initial,
            pos: 0,
            deadline,
        }
    }

    fn available(&self) -> usize {
        self.buf.len().saturating_sub(self.pos)
    }

    fn fill(&mut self) -> Result<(), String> {
        let mut tmp = [0u8; 4096];
        loop {
            let n = read_chunk(self.stream, &mut tmp, self.deadline)?;
            if n == 0 {
                return Err("HTTP chunked body truncated".into());
            }
            if self.buf.len() + n > MAX_RESPONSE_BODY + MAX_HEAD + 1024 {
                return Err("HTTP response body too large".into());
            }
            self.buf.extend_from_slice(&tmp[..n]);
            if self.available() > 0 {
                return Ok(());
            }
        }
    }

    fn read_line(&mut self) -> Result<String, String> {
        loop {
            if let Some(rel) = self.buf[self.pos..].windows(2).position(|w| w == b"\r\n") {
                let end = self.pos + rel;
                let bytes = self.buf[self.pos..end].to_vec();
                self.pos = end + 2;
                return String::from_utf8(bytes).map_err(|_| "invalid chunk line".to_string());
            }
            if self.available() > MAX_HEAD {
                return Err("chunk line too long".into());
            }
            self.fill()?;
        }
    }

    fn read_exact_bytes(&mut self, len: usize, out: &mut Vec<u8>) -> Result<(), String> {
        let mut remaining = len;
        while remaining > 0 {
            if self.available() == 0 {
                self.fill()?;
            }
            let take = remaining.min(self.available());
            out.extend_from_slice(&self.buf[self.pos..self.pos + take]);
            self.pos += take;
            remaining -= take;
        }
        Ok(())
    }
}

fn read_chunked(
    initial: Vec<u8>,
    stream: &mut impl Read,
    deadline: Instant,
) -> Result<Vec<u8>, String> {
    let mut reader = BodyReader::new(initial, stream, deadline);
    let mut out = Vec::new();
    loop {
        let line = reader.read_line()?;
        let size_text = line.split(';').next().unwrap_or("").trim();
        if size_text.is_empty() {
            return Err("empty chunk size".into());
        }
        let size =
            usize::from_str_radix(size_text, 16).map_err(|_| "invalid chunk size".to_string())?;
        if size == 0 {
            loop {
                let trailer = reader.read_line()?;
                if trailer.is_empty() {
                    return Ok(out);
                }
                if trailer.len() > MAX_HEAD {
                    return Err("chunk trailer too long".into());
                }
            }
        }
        if size > MAX_RESPONSE_BODY.saturating_sub(out.len()) {
            return Err("HTTP response body too large".into());
        }
        reader.read_exact_bytes(size, &mut out)?;
        let crlf = reader.read_line()?;
        if !crlf.is_empty() {
            return Err("missing CRLF after chunk".into());
        }
    }
}
