use serde_json::Value;
use types_core::init::BackendType;
use types_error::{PgResult, LOG};

use crate::http::Response;
use crate::json::JsonOut;

fn session_mask() -> u32 {
    (1u32 << BackendType::Backend as u32) | (1u32 << BackendType::WalSender as u32)
}

fn terminate_sessions() -> i64 {
    let n = pmchild_seams::count_children::call(session_mask());
    pmchild_seams::signal_children::call(procsignal::signums::SIGTERM, session_mask());
    n as i64
}

/// Fencing refuses new client connections and terminates every session;
/// the server itself, recovery and the aux keep running.
pub(crate) fn run(v: &Value, caller: &str) -> PgResult<Response> {
    let Some(fenced) = v.get("fenced").and_then(Value::as_bool) else {
        return Ok(Response::error(400, "bad_request", "\"fenced\" (boolean) is required"));
    };
    let reason = v.get("reason").and_then(Value::as_str).unwrap_or("");
    let mut p = crate::state::current();
    p.fenced = fenced;
    p.reason = if fenced { reason.to_string() } else { String::new() };
    crate::state::store(&p)?;
    let terminated = if fenced { terminate_sessions() } else { 0 };
    instaux_seams::fence_changed::call_if(|f| f(fenced));
    let _ = elog::elog(
        LOG,
        format!(
            "instance aux: {} by \"{caller}\"{}",
            if fenced { "fenced" } else { "unfenced" },
            if reason.is_empty() { String::new() } else { format!(": {reason}") }
        ),
    );
    let mut j = JsonOut::new();
    j.open(None);
    j.bool(Some("fenced"), fenced);
    j.int(Some("terminated"), terminated);
    j.close();
    Ok(Response::json(200, j.finish()))
}

/// Fence on behalf of the HA lease monitor. Idempotent: an already-fenced
/// instance is not re-signaled or re-persisted. The in-memory fence is always
/// set even if persisting the state file fails (never leave a primary writable).
pub(crate) fn monitor_fence(reason: &str) {
    if init_small::instaux::fenced() {
        return;
    }
    let mut p = crate::state::current();
    p.fenced = true;
    p.reason = reason.to_string();
    let persisted = crate::state::store(&p);
    if persisted.is_err() {
        init_small::instaux::set_fenced(true);
        *pgsync::lock(&crate::shared::SHARED.fence_reason) = reason.to_string();
    }
    let terminated = terminate_sessions();
    instaux_seams::fence_changed::call_if(|f| f(true));
    let _ = elog::elog(
        LOG,
        format!(
            "instance aux: fenced by HA lease monitor: {reason} (terminated {terminated} session(s))"
        ),
    );
    if let Err(e) = persisted {
        let _ = elog::elog(
            LOG,
            format!("instance aux: could not persist HA fence state: {}", e.message()),
        );
    }
}
