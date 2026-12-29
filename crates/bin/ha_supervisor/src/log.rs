//! Structured JSON log lines (stderr by default; capture sink for tests).
//! Callers must never include secrets (passwords, tokens, raw fencing command
//! output) in log fields.

use std::io::Write;
use std::sync::{Arc, Mutex};

use serde_json::{Map, Value};

use crate::lease::now_unix_ms;

#[derive(Clone)]
enum Sink {
    Stderr,
    Buffer(Arc<Mutex<Vec<u8>>>),
}

#[derive(Clone)]
pub struct Logger {
    sink: Sink,
    cluster_id: String,
    node_id: String,
}

impl Logger {
    pub fn stderr(cluster_id: &str, node_id: &str) -> Self {
        Logger {
            sink: Sink::Stderr,
            cluster_id: cluster_id.to_string(),
            node_id: node_id.to_string(),
        }
    }

    pub fn capture(cluster_id: &str, node_id: &str) -> (Self, Arc<Mutex<Vec<u8>>>) {
        let buf = Arc::new(Mutex::new(Vec::new()));
        (
            Logger {
                sink: Sink::Buffer(buf.clone()),
                cluster_id: cluster_id.to_string(),
                node_id: node_id.to_string(),
            },
            buf,
        )
    }

    pub fn event(&self, level: &str, action: &str, extra: Value) {
        let mut map = match extra {
            Value::Object(m) => m,
            _ => Map::new(),
        };
        map.insert("ts_unix_ms".into(), Value::from(now_unix_ms()));
        map.insert("level".into(), Value::from(level));
        map.insert("component".into(), Value::from("pgrust-ha"));
        map.insert("cluster_id".into(), Value::from(self.cluster_id.clone()));
        map.insert("node_id".into(), Value::from(self.node_id.clone()));
        map.insert("action".into(), Value::from(action));
        let mut line = match serde_json::to_string(&Value::Object(map)) {
            Ok(s) => s,
            Err(_) => format!(
                "{{\"level\":\"{level}\",\"action\":\"{action}\",\"log_error\":\"serialize\"}}"
            ),
        };
        line.push('\n');
        match &self.sink {
            Sink::Stderr => {
                let mut err = std::io::stderr().lock();
                let _ = err.write_all(line.as_bytes());
                let _ = err.flush();
            }
            Sink::Buffer(buf) => match buf.lock() {
                Ok(mut guard) => {
                    guard.extend_from_slice(line.as_bytes());
                }
                Err(poisoned) => {
                    poisoned.into_inner().extend_from_slice(line.as_bytes());
                }
            },
        }
    }

    pub fn info(&self, action: &str, extra: Value) {
        self.event("info", action, extra);
    }

    pub fn warn(&self, action: &str, extra: Value) {
        self.event("warn", action, extra);
    }

    pub fn error(&self, action: &str, extra: Value) {
        self.event("error", action, extra);
    }
}
