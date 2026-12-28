//! Client-side auth ladder: trust, cleartext password, md5, SCRAM-SHA-256 /
//! SCRAM-SHA-256-PLUS (channel binding), then ParameterStatus/BackendKeyData
//! collection up to ReadyForQuery. Cribbed from crates/interfaces/pgclient
//! (which mirrors libpq fe-auth.c / fe-auth-scram.c), retargeted at psql's
//! own blocking Conn.

use timingsafe_bcmp::timingsafe_bcmp;

use crate::conninfo::ChannelBinding;
use crate::proto::{be_i32, cstr_at, msg, parse_diag, Conn};

// AuthRequest codes (src/include/libpq/protocol.h).
const AUTH_REQ_OK: i32 = 0;
const AUTH_REQ_PASSWORD: i32 = 3;
const AUTH_REQ_MD5: i32 = 5;
const AUTH_REQ_GSS: i32 = 7;
const AUTH_REQ_GSS_CONT: i32 = 8;
const AUTH_REQ_SSPI: i32 = 9;
const AUTH_REQ_SASL: i32 = 10;
const AUTH_REQ_SASL_CONT: i32 = 11;
const AUTH_REQ_SASL_FIN: i32 = 12;

const OAUTHBEARER_NAME: &str = "OAUTHBEARER";

/// fe-auth.c supported_sasl_mechs[]: the mechanisms require_auth can name,
/// in table order (pg_scram_mech, pg_oauth_mech).
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum SaslMech {
    ScramSha256,
    OAuth,
}

const SUPPORTED_SASL_MECHS: [SaslMech; 2] = [SaslMech::ScramSha256, SaslMech::OAuth];

/// The connection's require_auth policy: libpq-int.h's auth_required /
/// allowed_auth_methods / allowed_sasl_mechs[2], filled by fe-connect.c
/// connectOptions2 and consulted by fe-auth.c check_expected_areq and
/// pg_SASL_init. `require_auth` is the option text (None when the option was
/// never set); an explicit empty value keeps the calloc'd defaults but still
/// arms the checks.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct AuthPolicy {
    require_auth: Option<String>,
    auth_required: bool,
    allowed_auth_methods: u32,
    allowed_sasl_mechs: [Option<SaslMech>; 2],
    channel_binding: ChannelBinding,
    sslcertmode_require: bool,
}

// What the connection has established by the time an AuthRequest is vetted
// (check_expected_areq's reads of conn->*).
#[derive(Clone, Copy, Default)]
struct AreqState {
    client_finished_auth: bool,
    channel_bound: bool,
    ssl_cert_requested: bool,
    ssl_cert_sent: bool,
}

#[derive(Clone, Copy, Debug)]
struct SelectedSasl {
    mech: SaslMech,
    name: &'static str,
    password_needed: bool,
}

fn error_text(f: &crate::proto::ErrorFields) -> String {
    let mut out = format!("{}:  {}", f.severity, f.primary);
    if !f.detail.is_empty() {
        out.push_str(&format!("\nDETAIL:  {}", f.detail));
    }
    if !f.hint.is_empty() {
        out.push_str(&format!("\nHINT:  {}", f.hint));
    }
    out
}

impl AuthPolicy {
    /// connectOptions2's "parse and validate require_auth option"
    /// (fe-connect.c:1469-1723).
    pub(crate) fn parse(require_auth: Option<&str>) -> Result<AuthPolicy, String> {
        let mut pol = AuthPolicy {
            require_auth: require_auth.map(str::to_string),
            auth_required: false,
            allowed_auth_methods: 0,
            allowed_sasl_mechs: [None; 2],
            channel_binding: ChannelBinding::Prefer,
            sslcertmode_require: false,
        };
        let Some(s) = require_auth else {
            return Ok(pol);
        };
        if s.is_empty() {
            return Ok(pol);
        }
        // By default, start from an empty set of allowed methods and
        // mechanisms, and add to it.
        pol.auth_required = true;
        pol.allowed_auth_methods = 0;
        pol.allowed_sasl_mechs = [None; 2];
        let mut negated = false;
        // parse_comma_separated_list: fields are cut at every comma with no
        // trimming, so an empty field is an (invalid) empty method name.
        for (idx, part) in s.split(',').enumerate() {
            let first = idx == 0;
            let duplicate = || {
                Err(format!(
                    "require_auth method \"{part}\" is specified more than once"
                ))
            };
            // Check for negation, e.g. '!password'. If one element is
            // negated, they all have to be.
            let method = if let Some(rest) = part.strip_prefix('!') {
                if first {
                    // Switch to a permissive set of allowed methods and
                    // mechanisms, and subtract from it.
                    pol.auth_required = false;
                    pol.allowed_auth_methods = u32::MAX;
                    pol.allowed_sasl_mechs =
                        [Some(SUPPORTED_SASL_MECHS[0]), Some(SUPPORTED_SASL_MECHS[1])];
                } else if !negated {
                    return Err(format!(
                        "negative require_auth method \"{part}\" cannot be mixed with non-negative methods"
                    ));
                }
                negated = true;
                rest
            } else if negated {
                return Err(format!(
                    "require_auth method \"{part}\" cannot be mixed with negative methods"
                ));
            } else {
                part
            };

            let mut bits: u32 = 0;
            let mut mech: Option<SaslMech> = None;
            match method {
                // First group: methods that can be handled solely with the
                // authentication request codes.
                "password" => bits = 1 << AUTH_REQ_PASSWORD,
                "md5" => bits = 1 << AUTH_REQ_MD5,
                "gss" => bits = (1 << AUTH_REQ_GSS) | (1 << AUTH_REQ_GSS_CONT),
                "sspi" => bits = (1 << AUTH_REQ_SSPI) | (1 << AUTH_REQ_GSS_CONT),
                // Next group: SASL mechanisms, tracked separately since they
                // all share the same request codes.
                "scram-sha-256" => mech = Some(SaslMech::ScramSha256),
                "oauth" => mech = Some(SaslMech::OAuth),
                // Final group: meta-options. "none" lets the user explicitly
                // allow (or disallow) connections where the server sends no
                // authentication challenge, such as trust and cert auth.
                "none" => {
                    if negated {
                        if pol.auth_required {
                            return duplicate();
                        }
                        pol.auth_required = true;
                    } else {
                        if !pol.auth_required {
                            return duplicate();
                        }
                        pol.auth_required = false;
                    }
                    continue; // avoid the bitmask manipulation below
                }
                _ => return Err(format!("invalid require_auth value: \"{method}\"")),
            }

            if let Some(m) = mech {
                // Update the mechanism set only; the method bitmask is
                // updated for SASL further down.
                let slot = pol.allowed_sasl_mechs.iter().position(|x| *x == Some(m));
                if negated {
                    let Some(i) = slot else {
                        return duplicate();
                    };
                    pol.allowed_sasl_mechs[i] = None;
                } else {
                    if slot.is_some() {
                        return duplicate();
                    }
                    let Some(i) = pol.allowed_sasl_mechs.iter().position(Option::is_none) else {
                        return Err("internal error: no space in allowed_sasl_mechs".into());
                    };
                    pol.allowed_sasl_mechs[i] = Some(m);
                }
            } else if negated {
                if pol.allowed_auth_methods & bits == 0 {
                    return duplicate();
                }
                pol.allowed_auth_methods &= !bits;
            } else {
                if pol.allowed_auth_methods & bits == bits {
                    return duplicate();
                }
                pol.allowed_auth_methods |= bits;
            }
        }
        // Finally, allow SASL authentication requests if (and only if) any
        // mechanism is allowed: add the SASL bits in the standard case,
        // remove them in the negated case.
        let sasl_bits = (1 << AUTH_REQ_SASL) | (1 << AUTH_REQ_SASL_CONT) | (1 << AUTH_REQ_SASL_FIN);
        let allowed = pol.allowed_sasl_mechs.iter().any(Option::is_some);
        if !negated && allowed {
            pol.allowed_auth_methods |= sasl_bits;
        } else if negated && !allowed {
            pol.allowed_auth_methods &= !sasl_bits;
        }
        Ok(pol)
    }

    pub(crate) fn with_channel_binding(mut self, mode: ChannelBinding) -> Self {
        self.channel_binding = mode;
        self
    }

    pub(crate) fn with_sslcertmode_require(mut self, required: bool) -> Self {
        self.sslcertmode_require = required;
        self
    }

    /// fe-auth.c check_expected_areq: sslcertmode, require_auth, then channel
    /// binding, in libpq's order.
    fn check_expected_areq(&self, areq: i32, st: AreqState) -> Result<(), String> {
        if self.sslcertmode_require && areq == AUTH_REQ_OK {
            if !st.ssl_cert_requested {
                return Err("server did not request an SSL certificate".into());
            } else if !st.ssl_cert_sent {
                return Err("server accepted connection without a valid SSL certificate".into());
            }
        }
        self.check_require_auth(areq, st.client_finished_auth)?;
        if self.channel_binding == ChannelBinding::Require {
            match areq {
                AUTH_REQ_SASL | AUTH_REQ_SASL_CONT | AUTH_REQ_SASL_FIN => {}
                AUTH_REQ_OK if st.channel_bound => {}
                AUTH_REQ_OK => {
                    return Err("channel binding required, but server authenticated client without channel binding".into());
                }
                _ => {
                    return Err("channel binding required but not supported by server's authentication request".into());
                }
            }
        }
        Ok(())
    }

    /// pg_SASL_init's first check (fe-auth.c:446): SCRAM under
    /// channel_binding=require needs a TLS transport.
    fn check_sasl_transport(&self, ssl_in_use: bool) -> Result<(), String> {
        if self.channel_binding == ChannelBinding::Require && !ssl_in_use {
            return Err("channel binding required, but SSL not in use".into());
        }
        Ok(())
    }

    /// pg_SASL_init's mechanism choice (fe-auth.c:475): SCRAM-SHA-256-PLUS
    /// over TLS unless channel binding is disabled, else SCRAM-SHA-256 (or
    /// OAUTHBEARER). -PLUS offered in cleartext is a stripped-TLS symptom
    /// and fatal.
    fn select_sasl_mechanism(
        &self,
        mechs: &[String],
        ssl_in_use: bool,
    ) -> Result<SelectedSasl, String> {
        let mut selected: Option<SelectedSasl> = None;
        for m in mechs {
            if m == scram_common::SCRAM_SHA_256_PLUS_NAME {
                if !ssl_in_use {
                    return Err("server offered SCRAM-SHA-256-PLUS authentication over a non-SSL connection".into());
                }
                if self.channel_binding != ChannelBinding::Disable {
                    selected = Some(SelectedSasl {
                        mech: SaslMech::ScramSha256,
                        name: scram_common::SCRAM_SHA_256_PLUS_NAME,
                        password_needed: true,
                    });
                }
            } else if m == scram_common::SCRAM_SHA_256_NAME && selected.is_none() {
                selected = Some(SelectedSasl {
                    mech: SaslMech::ScramSha256,
                    name: scram_common::SCRAM_SHA_256_NAME,
                    password_needed: true,
                });
            } else if m == OAUTHBEARER_NAME && selected.is_none() {
                selected = Some(SelectedSasl {
                    mech: SaslMech::OAuth,
                    name: OAUTHBEARER_NAME,
                    password_needed: false,
                });
            }
        }
        selected.ok_or_else(|| {
            "none of the server's SASL authentication mechanisms are supported".into()
        })
    }

    fn check_require_auth(&self, areq: i32, client_finished_auth: bool) -> Result<(), String> {
        let Some(require_auth) = &self.require_auth else {
            return Ok(());
        };
        let (ok, reason) = match areq {
            AUTH_REQ_OK => {
                if !self.auth_required || client_finished_auth {
                    (true, None)
                } else {
                    (false, Some("server did not complete authentication"))
                }
            }
            // Not the default arm, to avoid bit-shifting past the end of the
            // allowed_auth_methods mask on an unexpected AuthRequest.
            AUTH_REQ_PASSWORD | AUTH_REQ_MD5 | AUTH_REQ_GSS | AUTH_REQ_GSS_CONT | AUTH_REQ_SSPI
            | AUTH_REQ_SASL | AUTH_REQ_SASL_CONT | AUTH_REQ_SASL_FIN => {
                (self.allowed_auth_methods & (1 << areq) != 0, None)
            }
            _ => (false, None),
        };
        if ok {
            return Ok(());
        }
        let reason = reason.unwrap_or_else(|| auth_method_description(areq));
        Err(format!(
            "authentication method requirement \"{require_auth}\" failed: {reason}"
        ))
    }

    /// pg_SASL_init's "Make sure require_auth is satisfied": the selected
    /// mechanism must be in the allowed list.
    fn check_sasl_mech(&self, mech: SaslMech, name: &str) -> Result<(), String> {
        let Some(require_auth) = &self.require_auth else {
            return Ok(());
        };
        if self.allowed_sasl_mechs.contains(&Some(mech)) {
            return Ok(());
        }
        Err(format!(
            "authentication method requirement \"{require_auth}\" failed: server requested {name} authentication"
        ))
    }

    /// pg_SASL_init's channel-binding check (fe-auth.c:577): after
    /// require_auth, require SCRAM-SHA-256-PLUS when binding is required.
    fn check_sasl_channel_binding(&self, name: &str) -> Result<(), String> {
        if self.channel_binding == ChannelBinding::Require
            && name != scram_common::SCRAM_SHA_256_PLUS_NAME
        {
            return Err(
                "channel binding is required, but server did not offer an authentication method that supports channel binding"
                    .into(),
            );
        }
        Ok(())
    }
}

/// fe-auth.c auth_method_description.
fn auth_method_description(areq: i32) -> &'static str {
    match areq {
        AUTH_REQ_PASSWORD => "server requested a cleartext password",
        AUTH_REQ_MD5 => "server requested a hashed password",
        AUTH_REQ_GSS | AUTH_REQ_GSS_CONT => "server requested GSSAPI authentication",
        AUTH_REQ_SSPI => "server requested SSPI authentication",
        AUTH_REQ_SASL | AUTH_REQ_SASL_CONT | AUTH_REQ_SASL_FIN => {
            "server requested SASL authentication"
        }
        _ => "server requested an unknown authentication type",
    }
}

pub(crate) fn handshake(
    conn: &mut Conn,
    user: &str,
    password: Option<&str>,
    policy: &AuthPolicy,
) -> Result<(), String> {
    // libpq treats an empty password as absent (falls back to passfile and
    // reports "no password supplied" when the server asks for one).
    let password = password.filter(|p| !p.is_empty());
    // libpq conn->client_finished_auth: set once our half of an exchange is
    // done (password sent, SCRAM server signature verified); AuthenticationOk
    // under require_auth demands it.
    let mut client_finished_auth = false;
    let mut channel_bound = false;
    loop {
        let (t, mbody) = conn.read_message()?;
        match t {
            b'R' => {
                if mbody.len() < 4 {
                    return Err("received malformed authentication request from server".into());
                }
                let authtype = be_i32(&mbody[0..4]);
                let (ssl_cert_requested, ssl_cert_sent) = conn.ssl_cert_state();
                policy.check_expected_areq(
                    authtype,
                    AreqState {
                        client_finished_auth,
                        channel_bound,
                        ssl_cert_requested,
                        ssl_cert_sent,
                    },
                )?;
                match authtype {
                    AUTH_REQ_OK => {}
                    AUTH_REQ_PASSWORD => {
                        conn.used_password = true;
                        conn.password_requested = true;
                        let Some(pw) = password else {
                            return Err("fe_sendauth: no password supplied".into());
                        };
                        let mut b = pw.as_bytes().to_vec();
                        b.push(0);
                        conn_send(conn, &msg(b'p', &b))?;
                        client_finished_auth = true;
                    }
                    AUTH_REQ_MD5 => {
                        conn.used_password = true;
                        conn.password_requested = true;
                        let Some(pw) = password else {
                            return Err("fe_sendauth: no password supplied".into());
                        };
                        let Some(salt) = mbody.get(4..8) else {
                            return Err(
                                "received malformed MD5 authentication request from server".into(),
                            );
                        };
                        let stage1 = pg_md5::pg_md5_encrypt(pw.as_bytes(), user.as_bytes());
                        let hex = &stage1[3..];
                        let stage2 = pg_md5::pg_md5_encrypt(hex, salt);
                        let mut b = stage2.to_vec();
                        b.push(0);
                        conn_send(conn, &msg(b'p', &b))?;
                        client_finished_auth = true;
                    }
                    AUTH_REQ_SASL => {
                        let ssl_in_use = conn.ssl_in_use();
                        policy.check_sasl_transport(ssl_in_use)?;
                        let mut mechs = Vec::new();
                        let mut p = 4;
                        loop {
                            let Some(nul) = mbody[p..].iter().position(|&c| c == 0) else {
                                return Err(
                                    "fe_sendauth: invalid authentication request from server: invalid list of authentication mechanisms"
                                        .into(),
                                );
                            };
                            if nul == 0 {
                                break;
                            }
                            let (m, next) = cstr_at(&mbody, p);
                            mechs.push(m);
                            p = next;
                        }
                        let selected = policy.select_sasl_mechanism(&mechs, ssl_in_use)?;
                        if selected.password_needed {
                            conn.used_password = true;
                            conn.password_requested = true;
                        }
                        policy.check_sasl_mech(selected.mech, selected.name)?;
                        policy.check_sasl_channel_binding(selected.name)?;
                        if selected.mech == SaslMech::OAuth {
                            return Err(
                                "OAuth authentication is not supported by this psql port".into()
                            );
                        }
                        let Some(pw) = password else {
                            return Err("fe_sendauth: no password supplied".into());
                        };
                        scram_exchange(conn, pw, selected.name, policy, ssl_in_use)?;
                        client_finished_auth = true;
                        channel_bound = selected.name == scram_common::SCRAM_SHA_256_PLUS_NAME;
                    }
                    other => return Err(format!("authentication method {other} not supported")),
                }
            }
            b'S' | b'K' | b'N' | b'A' => conn.note_async(t, &mbody),
            b'E' => return Err(error_text(&parse_diag(&mbody))),
            b'Z' => {
                conn.txn_status = mbody.first().copied().unwrap_or(b'I');
                return Ok(());
            }
            other => {
                return Err(format!(
                    "unexpected message type \"{}\" during connection startup",
                    other as char
                ))
            }
        }
    }
}

fn conn_send(conn: &mut Conn, buf: &[u8]) -> Result<(), String> {
    // send_all is private to proto; route through a tiny shim.
    conn.send_raw(buf)
}

fn b64(data: &[u8]) -> String {
    let mut dst = vec![0u8; pg_b64::pg_b64_enc_len(data.len() as i32) as usize];
    let dstlen = dst.len() as i32;
    let n = pg_b64::pg_b64_encode(data, data.len() as i32, &mut dst, dstlen);
    assert!(n >= 0, "base64 encode failed");
    String::from_utf8_lossy(&dst[..n as usize]).into_owned()
}

fn b64_decode(s: &str) -> Result<Vec<u8>, String> {
    let mut dst = vec![0u8; pg_b64::pg_b64_dec_len(s.len() as i32) as usize];
    let dstlen = dst.len() as i32;
    let n = pg_b64::pg_b64_decode(s.as_bytes(), s.len() as i32, &mut dst, dstlen);
    if n < 0 {
        return Err("malformed base64 in SCRAM message".into());
    }
    dst.truncate(n as usize);
    Ok(dst)
}

fn scram_attr<'a>(fields: &'a [&'a str], name: char) -> Result<&'a str, String> {
    fields
        .iter()
        .find(|f| f.starts_with(name) && f.as_bytes().get(1) == Some(&b'='))
        .map(|f| &f[2..])
        .ok_or_else(|| format!("malformed SCRAM message (missing \"{name}\" attribute)"))
}

#[cfg(not(target_family = "wasm"))]
fn random_nonce() -> Result<[u8; scram_common::SCRAM_RAW_NONCE_LEN], String> {
    let mut raw = [0u8; scram_common::SCRAM_RAW_NONCE_LEN];
    let mut f = std::fs::File::open("/dev/urandom")
        .map_err(|e| format!("could not open /dev/urandom: {e}"))?;
    std::io::Read::read_exact(&mut f, &mut raw)
        .map_err(|_| "could not generate nonce".to_string())?;
    Ok(raw)
}

// wasm32-wasip1: no /dev/urandom. The SCRAM client nonce only needs
// uniqueness (it is sent in cleartext); derive it from time+pid via SHA-256.
#[cfg(target_family = "wasm")]
fn random_nonce() -> Result<[u8; scram_common::SCRAM_RAW_NONCE_LEN], String> {
    let mut seed = Vec::new();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default();
    seed.extend_from_slice(&now.as_nanos().to_le_bytes());
    seed.extend_from_slice(&std::process::id().to_le_bytes());
    let digest = pg_hmac::hmac_sha256(b"psql-scram-nonce", &seed);
    let mut raw = [0u8; scram_common::SCRAM_RAW_NONCE_LEN];
    let n = raw.len().min(digest.len());
    raw[..n].copy_from_slice(&digest[..n]);
    Ok(raw)
}

/// Mid-exchange 'R' message: pg_fe_sendauth vets its request code against
/// require_auth before the SASL continuation is consumed; anything but the
/// expected continue/final code is a protocol error.
fn expect_sasl_request(
    t: u8,
    mbody: &[u8],
    want: i32,
    what: &str,
    policy: &AuthPolicy,
) -> Result<(), String> {
    if t == b'R' && mbody.len() >= 4 {
        let code = be_i32(&mbody[0..4]);
        policy.check_expected_areq(code, AreqState::default())?;
        if code == want {
            return Ok(());
        }
    }
    Err(format!("expected SASL {what} message from server"))
}

// SCRAM-SHA-256 / SCRAM-SHA-256-PLUS client exchange. The gs2 header
// (fe-auth-scram.c:396) is "p=tls-server-end-point" for -PLUS, "y" when the
// client could bind but the server offered no -PLUS, else "n"; the
// client-final c= carries the same flag plus the peer certificate hash for
// -PLUS (tls-server-end-point).
fn scram_exchange(
    conn: &mut Conn,
    password: &str,
    mechanism: &str,
    policy: &AuthPolicy,
    ssl_in_use: bool,
) -> Result<(), String> {
    let plus = mechanism == scram_common::SCRAM_SHA_256_PLUS_NAME;
    let could_bind = policy.channel_binding != ChannelBinding::Disable && ssl_in_use;
    let gs2 = if plus {
        "p=tls-server-end-point,,"
    } else if could_bind {
        "y,,"
    } else {
        "n,,"
    };
    let cbind = if plus {
        let hash = conn.peer_certificate_hash()?;
        let mut input = gs2.as_bytes().to_vec();
        input.extend_from_slice(&hash);
        b64(&input)
    } else if could_bind {
        "eSws".to_string()
    } else {
        "biws".to_string()
    };

    let scratch = mcx::MemoryContext::new("psql scram");
    let prep = saslprep::pg_saslprep(scratch.mcx(), password.as_bytes())
        .ok()
        .flatten()
        .map(|v| v.as_slice().to_vec())
        .unwrap_or_else(|| password.as_bytes().to_vec());

    let raw_nonce = random_nonce()?;
    let client_nonce = b64(&raw_nonce);
    let client_first_bare = format!("n=,r={client_nonce}");

    let mut body = Vec::new();
    body.extend_from_slice(mechanism.as_bytes());
    body.push(0);
    let initial = format!("{gs2}{client_first_bare}");
    body.extend_from_slice(&((initial.len() as u32).to_be_bytes()));
    body.extend_from_slice(initial.as_bytes());
    conn.send_raw(&msg(b'p', &body))?;

    let (t, mbody) = conn.read_message()?;
    if t == b'E' {
        return Err(error_text(&parse_diag(&mbody)));
    }
    expect_sasl_request(t, &mbody, AUTH_REQ_SASL_CONT, "continue", policy)?;
    let server_first = String::from_utf8_lossy(&mbody[4..]).into_owned();
    let fields: Vec<&str> = server_first.split(',').collect();
    let server_nonce = scram_attr(&fields, 'r')?.to_string();
    // upstream d93ef413174d (18.4): Apply timingsafe_bcmp() in authentication paths
    let n = client_nonce.len();
    if server_nonce.len() < n
        || timingsafe_bcmp(&server_nonce.as_bytes()[..n], client_nonce.as_bytes()) != 0
    {
        return Err("invalid SCRAM response (nonce mismatch)".into());
    }
    let salt = scram_attr(&fields, 's').and_then(b64_decode)?;
    let iterations: i32 = match scram_attr(&fields, 'i').map(|s| s.parse::<i32>()) {
        Ok(Ok(v)) => v,
        _ => return Err("malformed SCRAM message (invalid iteration count)".into()),
    };

    let salted = scram_common::scram_salted_password(&prep, &salt, iterations)
        .map_err(|e| format!("SCRAM key derivation failed: {e:?}"))?;
    let client_key = scram_common::scram_client_key(&salted);
    let stored_key = scram_common::scram_h(&client_key);

    let client_final_wo_proof = format!("c={cbind},r={server_nonce}");
    let auth_message = format!("{client_first_bare},{server_first},{client_final_wo_proof}");
    let client_sig = pg_hmac::hmac_sha256(&stored_key, auth_message.as_bytes());
    let mut proof = client_key;
    for (p, s) in proof.iter_mut().zip(client_sig.iter()) {
        *p ^= s;
    }
    let client_final = format!("{client_final_wo_proof},p={}", b64(&proof));
    conn.send_raw(&msg(b'p', client_final.as_bytes()))?;

    let (t, mbody) = conn.read_message()?;
    if t == b'E' {
        return Err(error_text(&parse_diag(&mbody)));
    }
    expect_sasl_request(t, &mbody, AUTH_REQ_SASL_FIN, "final", policy)?;
    let server_final = String::from_utf8_lossy(&mbody[4..]).into_owned();
    let ffields: Vec<&str> = server_final.split(',').collect();
    let server_sig_b64 = scram_attr(&ffields, 'v')?.to_string();
    let server_key = scram_common::scram_server_key(&salted);
    let expected = b64(&pg_hmac::hmac_sha256(&server_key, auth_message.as_bytes()));
    // upstream d93ef413174d (18.4): Apply timingsafe_bcmp() in authentication paths
    if timingsafe_bcmp(server_sig_b64.as_bytes(), expected.as_bytes()) != 0 {
        return Err("incorrect server signature in SCRAM exchange".into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn areq(p: &AuthPolicy, code: i32) -> Result<(), String> {
        p.check_expected_areq(
            code,
            AreqState {
                client_finished_auth: false,
                ..Default::default()
            },
        )
    }

    #[test]
    fn require_auth_unset_allows_everything() {
        let p = AuthPolicy::parse(None).unwrap();
        for code in [0, 3, 5, 7, 8, 9, 10, 11, 12, 1, 99] {
            assert_eq!(areq(&p, code), Ok(()), "{code}");
        }
        assert!(p
            .check_sasl_mech(SaslMech::ScramSha256, "SCRAM-SHA-256")
            .is_ok());
        assert!(p.check_sasl_mech(SaslMech::OAuth, "OAUTHBEARER").is_ok());
    }

    #[test]
    fn require_auth_empty_arms_checks_with_defaults() {
        let p = AuthPolicy::parse(Some("")).unwrap();
        assert_eq!(areq(&p, 0), Ok(()));
        assert_eq!(
            areq(&p, 3).unwrap_err(),
            "authentication method requirement \"\" failed: server requested a cleartext password"
        );
        assert_eq!(
            areq(&p, 5).unwrap_err(),
            "authentication method requirement \"\" failed: server requested a hashed password"
        );
        assert_eq!(
            areq(&p, 10).unwrap_err(),
            "authentication method requirement \"\" failed: server requested SASL authentication"
        );
        assert_eq!(
            p.check_sasl_mech(SaslMech::ScramSha256, "SCRAM-SHA-256")
                .unwrap_err(),
            "authentication method requirement \"\" failed: server requested SCRAM-SHA-256 authentication"
        );
    }

    #[test]
    fn require_auth_scram_only() {
        let p = AuthPolicy::parse(Some("scram-sha-256")).unwrap();
        assert_eq!(
            areq(&p, 0).unwrap_err(),
            "authentication method requirement \"scram-sha-256\" failed: server did not complete authentication"
        );
        assert!(p
            .check_expected_areq(
                0,
                AreqState {
                    client_finished_auth: true,
                    ..Default::default()
                }
            )
            .is_ok());
        for code in [10, 11, 12] {
            assert_eq!(areq(&p, code), Ok(()), "{code}");
        }
        assert_eq!(
            areq(&p, 3).unwrap_err(),
            "authentication method requirement \"scram-sha-256\" failed: server requested a cleartext password"
        );
        assert_eq!(
            areq(&p, 5).unwrap_err(),
            "authentication method requirement \"scram-sha-256\" failed: server requested a hashed password"
        );
        assert_eq!(
            areq(&p, 7).unwrap_err(),
            "authentication method requirement \"scram-sha-256\" failed: server requested GSSAPI authentication"
        );
        assert_eq!(
            areq(&p, 8).unwrap_err(),
            "authentication method requirement \"scram-sha-256\" failed: server requested GSSAPI authentication"
        );
        assert_eq!(
            areq(&p, 9).unwrap_err(),
            "authentication method requirement \"scram-sha-256\" failed: server requested SSPI authentication"
        );
        assert_eq!(
            areq(&p, 2).unwrap_err(),
            "authentication method requirement \"scram-sha-256\" failed: server requested an unknown authentication type"
        );
        assert_eq!(
            p.check_sasl_mech(SaslMech::ScramSha256, "SCRAM-SHA-256-PLUS"),
            Ok(())
        );
        assert_eq!(
            p.check_sasl_mech(SaslMech::OAuth, "OAUTHBEARER")
                .unwrap_err(),
            "authentication method requirement \"scram-sha-256\" failed: server requested OAUTHBEARER authentication"
        );
    }

    #[test]
    fn require_auth_lists_and_none() {
        let p = AuthPolicy::parse(Some("password,md5")).unwrap();
        assert_eq!(areq(&p, 3), Ok(()));
        assert_eq!(areq(&p, 5), Ok(()));
        assert_eq!(
            areq(&p, 10).unwrap_err(),
            "authentication method requirement \"password,md5\" failed: server requested SASL authentication"
        );
        assert_eq!(
            areq(&p, 0).unwrap_err(),
            "authentication method requirement \"password,md5\" failed: server did not complete authentication"
        );

        let p = AuthPolicy::parse(Some("none")).unwrap();
        assert_eq!(areq(&p, 0), Ok(()));
        assert_eq!(
            areq(&p, 3).unwrap_err(),
            "authentication method requirement \"none\" failed: server requested a cleartext password"
        );

        let p = AuthPolicy::parse(Some("none,password")).unwrap();
        assert_eq!(areq(&p, 0), Ok(()));
        assert_eq!(areq(&p, 3), Ok(()));
        assert_eq!(
            areq(&p, 5).unwrap_err(),
            "authentication method requirement \"none,password\" failed: server requested a hashed password"
        );

        let p = AuthPolicy::parse(Some("scram-sha-256,none")).unwrap();
        assert_eq!(areq(&p, 0), Ok(()));
        assert_eq!(areq(&p, 10), Ok(()));

        // gss/sspi share the GSS_CONT bit.
        let p = AuthPolicy::parse(Some("gss")).unwrap();
        assert_eq!(areq(&p, 7), Ok(()));
        assert_eq!(areq(&p, 8), Ok(()));
        assert!(areq(&p, 9).is_err());
    }

    #[test]
    fn require_auth_negated() {
        let p = AuthPolicy::parse(Some("!password")).unwrap();
        assert_eq!(areq(&p, 0), Ok(()));
        assert_eq!(
            areq(&p, 3).unwrap_err(),
            "authentication method requirement \"!password\" failed: server requested a cleartext password"
        );
        assert_eq!(areq(&p, 5), Ok(()));
        assert_eq!(areq(&p, 10), Ok(()));
        assert!(p
            .check_sasl_mech(SaslMech::ScramSha256, "SCRAM-SHA-256")
            .is_ok());

        let p = AuthPolicy::parse(Some("!scram-sha-256")).unwrap();
        assert_eq!(areq(&p, 10), Ok(()));
        assert_eq!(
            p.check_sasl_mech(SaslMech::ScramSha256, "SCRAM-SHA-256")
                .unwrap_err(),
            "authentication method requirement \"!scram-sha-256\" failed: server requested SCRAM-SHA-256 authentication"
        );
        assert!(p.check_sasl_mech(SaslMech::OAuth, "OAUTHBEARER").is_ok());

        let p = AuthPolicy::parse(Some("!scram-sha-256,!oauth")).unwrap();
        assert_eq!(
            areq(&p, 10).unwrap_err(),
            "authentication method requirement \"!scram-sha-256,!oauth\" failed: server requested SASL authentication"
        );
        assert_eq!(areq(&p, 3), Ok(()));

        let p = AuthPolicy::parse(Some("!none")).unwrap();
        assert_eq!(
            areq(&p, 0).unwrap_err(),
            "authentication method requirement \"!none\" failed: server did not complete authentication"
        );
        assert_eq!(areq(&p, 3), Ok(()));
    }

    #[test]
    fn require_auth_diagnostics_match_libpq() {
        assert_eq!(
            AuthPolicy::parse(Some("bogus")).unwrap_err(),
            "invalid require_auth value: \"bogus\""
        );
        assert_eq!(
            AuthPolicy::parse(Some("!bogus")).unwrap_err(),
            "invalid require_auth value: \"bogus\""
        );
        assert!(AuthPolicy::parse(Some("")).is_ok());
        assert_eq!(
            AuthPolicy::parse(Some("password,")).unwrap_err(),
            "invalid require_auth value: \"\""
        );
        assert_eq!(
            AuthPolicy::parse(Some("password,!md5")).unwrap_err(),
            "negative require_auth method \"!md5\" cannot be mixed with non-negative methods"
        );
        assert_eq!(
            AuthPolicy::parse(Some("!password,md5")).unwrap_err(),
            "require_auth method \"md5\" cannot be mixed with negative methods"
        );
        assert_eq!(
            AuthPolicy::parse(Some("!none,password")).unwrap_err(),
            "require_auth method \"password\" cannot be mixed with negative methods"
        );
        assert_eq!(
            AuthPolicy::parse(Some("md5,md5")).unwrap_err(),
            "require_auth method \"md5\" is specified more than once"
        );
        assert_eq!(
            AuthPolicy::parse(Some("!scram-sha-256,!scram-sha-256")).unwrap_err(),
            "require_auth method \"!scram-sha-256\" is specified more than once"
        );
        assert_eq!(
            AuthPolicy::parse(Some("none,none")).unwrap_err(),
            "require_auth method \"none\" is specified more than once"
        );
        assert_eq!(
            AuthPolicy::parse(Some("!none,!none")).unwrap_err(),
            "require_auth method \"!none\" is specified more than once"
        );
        // gss and sspi overlap on GSS_CONT only: not a duplicate.
        assert!(AuthPolicy::parse(Some("gss,sspi")).is_ok());
    }

    #[test]
    fn sasl_selection_and_channel_binding_policy() {
        let mechs = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let p = AuthPolicy::parse(None).unwrap();
        let sel = p
            .select_sasl_mechanism(&mechs(&["SCRAM-SHA-256-PLUS", "SCRAM-SHA-256"]), true)
            .unwrap();
        assert_eq!(sel.mech, SaslMech::ScramSha256);
        assert_eq!(sel.name, "SCRAM-SHA-256-PLUS");
        assert!(sel.password_needed);

        let disabled = p.clone().with_channel_binding(ChannelBinding::Disable);
        let sel = disabled
            .select_sasl_mechanism(&mechs(&["SCRAM-SHA-256-PLUS", "SCRAM-SHA-256"]), true)
            .unwrap();
        assert_eq!(sel.name, "SCRAM-SHA-256");

        assert_eq!(
            p.select_sasl_mechanism(&mechs(&["SCRAM-SHA-256-PLUS"]), false)
                .unwrap_err(),
            "server offered SCRAM-SHA-256-PLUS authentication over a non-SSL connection"
        );
        assert_eq!(
            p.select_sasl_mechanism(&mechs(&["PLAIN"]), true)
                .unwrap_err(),
            "none of the server's SASL authentication mechanisms are supported"
        );

        let oauth = p
            .select_sasl_mechanism(&mechs(&["OAUTHBEARER"]), false)
            .unwrap();
        assert_eq!(oauth.mech, SaslMech::OAuth);
        assert!(!oauth.password_needed);

        let cb = p.clone().with_channel_binding(ChannelBinding::Require);
        assert_eq!(
            cb.check_sasl_transport(false).unwrap_err(),
            "channel binding required, but SSL not in use"
        );
        assert!(cb.check_sasl_transport(true).is_ok());
        assert_eq!(
            cb.check_sasl_channel_binding("SCRAM-SHA-256").unwrap_err(),
            "channel binding is required, but server did not offer an authentication method that supports channel binding"
        );
        assert!(cb.check_sasl_channel_binding("SCRAM-SHA-256-PLUS").is_ok());
    }

    #[test]
    fn check_expected_areq_order_and_sslcertmode() {
        let p = AuthPolicy::parse(Some("none"))
            .unwrap()
            .with_channel_binding(ChannelBinding::Require)
            .with_sslcertmode_require(true);
        // sslcertmode is checked first on AuthenticationOk.
        assert_eq!(
            p.check_expected_areq(0, AreqState::default()).unwrap_err(),
            "server did not request an SSL certificate"
        );
        assert_eq!(
            p.check_expected_areq(
                0,
                AreqState {
                    ssl_cert_requested: true,
                    ssl_cert_sent: false,
                    ..Default::default()
                }
            )
            .unwrap_err(),
            "server accepted connection without a valid SSL certificate"
        );
        assert_eq!(
            p.check_expected_areq(
                0,
                AreqState {
                    ssl_cert_requested: true,
                    ssl_cert_sent: true,
                    channel_bound: false,
                    ..Default::default()
                }
            )
            .unwrap_err(),
            "channel binding required, but server authenticated client without channel binding"
        );
        assert!(p
            .check_expected_areq(
                0,
                AreqState {
                    ssl_cert_requested: true,
                    ssl_cert_sent: true,
                    channel_bound: true,
                    ..Default::default()
                }
            )
            .is_ok());

        // require_auth is checked before channel_binding.
        let q = AuthPolicy::parse(Some("scram-sha-256"))
            .unwrap()
            .with_channel_binding(ChannelBinding::Require);
        assert_eq!(
            q.check_expected_areq(3, AreqState::default()).unwrap_err(),
            "authentication method requirement \"scram-sha-256\" failed: server requested a cleartext password"
        );
    }
}
