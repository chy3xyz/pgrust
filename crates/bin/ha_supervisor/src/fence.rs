//! External fencing command runner: direct argv exec (no shell), safe
//! environment only (`PGRUST_FENCE_*`), bounded timeout, stdout/stderr
//! discarded so raw provider output never reaches logs, exit 0 = confirmed.

use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use crate::config::Config;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FenceRequest {
    pub cluster_id: String,
    pub old_node_id: String,
    pub old_term: u64,
    pub new_term: u64,
    pub reason: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum FenceOutcome {
    Confirmed,
    NotConfigured,
    NonZero(i32),
    Signaled,
    TimedOut,
    SpawnFailed(String),
}

impl FenceOutcome {
    pub fn confirmed(&self) -> bool {
        matches!(self, FenceOutcome::Confirmed)
    }

    pub fn summary(&self) -> String {
        match self {
            FenceOutcome::Confirmed => "confirmed".into(),
            FenceOutcome::NotConfigured => "unconfirmed:no_fencing_command".into(),
            FenceOutcome::NonZero(code) => format!("unconfirmed:exit_code={code}"),
            FenceOutcome::Signaled => "unconfirmed:terminated_by_signal".into(),
            FenceOutcome::TimedOut => "unconfirmed:timeout".into(),
            FenceOutcome::SpawnFailed(e) => format!("unconfirmed:spawn_failed={e}"),
        }
    }
}

pub trait FenceRunner {
    fn run(&mut self, req: &FenceRequest) -> FenceOutcome;
}

pub struct CommandFenceRunner {
    command: Option<Vec<String>>,
    timeout: Duration,
}

impl CommandFenceRunner {
    pub fn from_config(cfg: &Config) -> Result<Self, String> {
        let Some(argv) = &cfg.fencing_command else {
            return Ok(CommandFenceRunner {
                command: None,
                timeout: Duration::from_secs(cfg.fencing_timeout_seconds),
            });
        };
        if argv.is_empty() || argv[0].is_empty() {
            return Err("fencing_command must not be empty".into());
        }
        Ok(CommandFenceRunner {
            command: Some(argv.clone()),
            timeout: Duration::from_secs(cfg.fencing_timeout_seconds),
        })
    }

    pub fn new(command: Option<Vec<String>>, timeout: Duration) -> Result<Self, String> {
        if let Some(argv) = &command {
            if argv.is_empty() || argv[0].is_empty() {
                return Err("fencing command must not be empty".into());
            }
        }
        Ok(CommandFenceRunner { command, timeout })
    }
}

impl FenceRunner for CommandFenceRunner {
    fn run(&mut self, req: &FenceRequest) -> FenceOutcome {
        let Some(argv) = &self.command else {
            return FenceOutcome::NotConfigured;
        };
        let Some(program) = argv.first() else {
            return FenceOutcome::NotConfigured;
        };
        let mut cmd = Command::new(program);
        if argv.len() > 1 {
            cmd.args(&argv[1..]);
        }
        cmd.env_clear();
        cmd.env("PGRUST_FENCE_NODE", &req.old_node_id);
        cmd.env("PGRUST_FENCE_TERM", req.old_term.to_string());
        cmd.env("PGRUST_FENCE_NEW_TERM", req.new_term.to_string());
        cmd.env("PGRUST_FENCE_CLUSTER", &req.cluster_id);
        cmd.env("PGRUST_FENCE_REASON", &req.reason);
        cmd.stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        let mut child = match cmd.spawn() {
            Ok(child) => child,
            Err(e) => return FenceOutcome::SpawnFailed(e.to_string()),
        };
        let deadline = Instant::now() + self.timeout;
        loop {
            match child.try_wait() {
                Ok(Some(status)) => {
                    if status.success() {
                        return FenceOutcome::Confirmed;
                    }
                    return match status.code() {
                        Some(code) => FenceOutcome::NonZero(code),
                        None => FenceOutcome::Signaled,
                    };
                }
                Ok(None) => {
                    if Instant::now() >= deadline {
                        let _ = child.kill();
                        let _ = child.wait();
                        return FenceOutcome::TimedOut;
                    }
                    std::thread::sleep(Duration::from_millis(10));
                }
                Err(e) => {
                    let _ = child.kill();
                    let _ = child.wait();
                    return FenceOutcome::SpawnFailed(e.to_string());
                }
            }
        }
    }
}
