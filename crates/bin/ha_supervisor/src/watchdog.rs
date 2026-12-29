//! systemd sd_notify datagram support (READY=1, WATCHDOG=1, STOPPING=1).
//! Supports filesystem NOTIFY_SOCKET paths and (on Linux) `@name` abstract
//! sockets via std's safe SocketAddr APIs.

use std::os::unix::net::{SocketAddr, UnixDatagram};

pub struct Watchdog {
    enabled: bool,
    socket: Option<String>,
    send_failure_logged: bool,
}

impl Watchdog {
    pub fn from_config(notify: bool) -> Self {
        let socket = std::env::var("NOTIFY_SOCKET")
            .ok()
            .filter(|s| !s.is_empty());
        Self::for_socket(notify, socket)
    }

    pub fn for_socket(notify: bool, socket: Option<String>) -> Self {
        let socket = socket.filter(|s| !s.is_empty());
        Watchdog {
            enabled: notify && socket.is_some(),
            socket,
            send_failure_logged: false,
        }
    }

    pub fn disabled() -> Self {
        Watchdog {
            enabled: false,
            socket: None,
            send_failure_logged: false,
        }
    }

    pub fn enabled(&self) -> bool {
        self.enabled
    }

    pub fn send(&mut self, message: &str) -> Result<(), String> {
        if !self.enabled {
            return Ok(());
        }
        let Some(socket) = &self.socket else {
            return Ok(());
        };
        let sock = UnixDatagram::unbound().map_err(|e| format!("watchdog socket: {e}"))?;
        let addr = if let Some(name) = socket.strip_prefix('@') {
            parse_abstract(name)?
        } else {
            SocketAddr::from_pathname(socket)
                .map_err(|e| format!("NOTIFY_SOCKET \"{socket}\": {e}"))?
        };
        sock.send_to_addr(message.as_bytes(), &addr)
            .map_err(|e| format!("NOTIFY_SOCKET send: {e}"))?;
        Ok(())
    }

    fn send_quiet(&mut self, message: &str) -> bool {
        match self.send(message) {
            Ok(()) => {
                self.send_failure_logged = false;
                true
            }
            Err(_) => {
                self.send_failure_logged = true;
                false
            }
        }
    }

    pub fn ready(&mut self) {
        let _ = self.send_quiet("READY=1");
    }

    pub fn watchdog(&mut self) {
        let _ = self.send_quiet("WATCHDOG=1");
    }

    pub fn stopping(&mut self) {
        let _ = self.send_quiet("STOPPING=1");
    }

    pub fn last_send_failed(&self) -> bool {
        self.send_failure_logged
    }
}

#[cfg(target_os = "linux")]
fn parse_abstract(name: &str) -> Result<SocketAddr, String> {
    use std::os::linux::net::SocketAddrExt;
    if name.is_empty() {
        return Err("empty abstract NOTIFY_SOCKET".into());
    }
    SocketAddr::from_abstract_name(name.as_bytes())
        .map_err(|e| format!("abstract NOTIFY_SOCKET: {e}"))
}

#[cfg(not(target_os = "linux"))]
fn parse_abstract(_name: &str) -> Result<SocketAddr, String> {
    Err("abstract @NOTIFY_SOCKET is only supported on Linux".into())
}
