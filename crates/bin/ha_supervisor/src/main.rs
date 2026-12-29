use std::process::ExitCode;

use pgrust_ha_supervisor::check::run_check;
use pgrust_ha_supervisor::config::{load_config, validate_runtime_files};
use pgrust_ha_supervisor::engine::Engine;
use pgrust_ha_supervisor::log::Logger;

const HELP: &str = "\
pgrust-ha - etcd v3 lease-backed HA supervisor for pgrust

USAGE:
    pgrust-ha --help
    pgrust-ha check --config FILE
    pgrust-ha run --config FILE [--once]

COMMANDS:
    check   Validate the owner-only 0600 config, file permissions, TLS
            materials, fencing executable and lease-state path; print a JSON
            plan. Performs NO network/aux calls and NO mutations.
    run     Run the supervisor loop (long-running). Handles SIGTERM/SIGINT
            safely by revoking the etcd lease if leader, fencing local pgrust
            if primary, writing standby/invalid lease state and exiting 0.
            --once performs one loop iteration then shuts down cleanly (test).

CONFIG:
    Owner-only (0600) non-symlink JSON file, schema
    pgrust-ha-supervisor-config-v1. See docs/production/etcd-ha-supervisor.md.
    Secrets are only referenced by file path (etcd auth password file 0600);
    TLS uses CA + client cert/key with peer and hostname/IP verification.
    Plaintext etcd HTTP is rejected unless allow_insecure_http is explicitly
    true (tests/development only). aux always requires HTTPS mTLS.

WATCHDOG:
    With watchdog_notify=true and NOTIFY_SOCKET set, sends READY=1 after
    startup, WATCHDOG=1 on each healthy loop iteration, STOPPING=1 on exit.
    This is a software liveness watchdog; it is NOT hardware/cloud fencing.
";

enum Cli {
    Help,
    Check { config: String },
    Run { config: String, once: bool },
}

fn parse_cli(args: &[String]) -> Result<Cli, String> {
    if args.is_empty() {
        return Err("missing command (try --help)".into());
    }
    if args.iter().any(|a| a == "--help" || a == "-h") {
        return Ok(Cli::Help);
    }
    let command = args[0].as_str();
    let mut config: Option<String> = None;
    let mut once = false;
    let mut idx = 1usize;
    while idx < args.len() {
        let arg = args[idx].as_str();
        if arg == "--config" {
            let Some(value) = args.get(idx + 1) else {
                return Err("--config requires a FILE argument".into());
            };
            if config.is_some() {
                return Err("--config specified more than once".into());
            }
            config = Some(value.clone());
            idx += 2;
        } else if let Some(value) = arg.strip_prefix("--config=") {
            if value.is_empty() {
                return Err("--config requires a non-empty FILE argument".into());
            }
            if config.is_some() {
                return Err("--config specified more than once".into());
            }
            config = Some(value.to_string());
            idx += 1;
        } else if arg == "--once" && command == "run" {
            once = true;
            idx += 1;
        } else {
            return Err(format!("unknown argument \"{arg}\""));
        }
    }
    let Some(config) = config else {
        return Err("--config FILE is required".into());
    };
    match command {
        "check" => {
            if once {
                return Err("--once is only valid with run".into());
            }
            Ok(Cli::Check { config })
        }
        "run" => Ok(Cli::Run { config, once }),
        other => Err(format!("unknown command \"{other}\" (try --help)")),
    }
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let cli = match parse_cli(&args) {
        Ok(cli) => cli,
        Err(e) => {
            eprintln!("pgrust-ha: {e}");
            return ExitCode::from(2);
        }
    };
    match cli {
        Cli::Help => {
            print!("{HELP}");
            ExitCode::from(0)
        }
        Cli::Check { config } => match run_check(&config) {
            Ok(report) => match serde_json::to_string_pretty(&report) {
                Ok(text) => {
                    println!("{text}");
                    ExitCode::from(0)
                }
                Err(e) => {
                    eprintln!("pgrust-ha check: could not render JSON report: {e}");
                    ExitCode::from(1)
                }
            },
            Err(e) => {
                let report = serde_json::json!({
                    "schema": pgrust_ha_supervisor::check::CHECK_SCHEMA,
                    "ok": false,
                    "error": e,
                    "network_calls_performed": false,
                    "mutations_performed": false,
                });
                if let Ok(text) = serde_json::to_string_pretty(&report) {
                    println!("{text}");
                }
                eprintln!("pgrust-ha check: {e}");
                ExitCode::from(1)
            }
        },
        Cli::Run { config, once } => {
            let cfg = match load_config(&config) {
                Ok(cfg) => cfg,
                Err(e) => {
                    eprintln!("pgrust-ha run: invalid config: {e}");
                    return ExitCode::from(1);
                }
            };
            if let Err(e) = validate_runtime_files(&cfg) {
                eprintln!("pgrust-ha run: config validation failed: {e}");
                return ExitCode::from(1);
            }
            if !libpq_pqsignal::install_stop_handler() {
                eprintln!("pgrust-ha run: could not install SIGTERM/SIGINT handler");
                return ExitCode::from(1);
            }
            let log = Logger::stderr(&cfg.cluster_id, &cfg.node_id);
            let mut engine = match Engine::new(&cfg, log.clone()) {
                Ok(engine) => engine,
                Err(e) => {
                    log.error("startup_failed", serde_json::json!({"error": e}));
                    return ExitCode::from(1);
                }
            };
            let stop = || libpq_pqsignal::stop_signal().is_some();
            let iterations = if once { Some(1) } else { None };
            match engine.run_iterations(iterations, &stop) {
                Ok(()) => ExitCode::from(0),
                Err(e) => {
                    log.error("run_failed", serde_json::json!({"error": e}));
                    ExitCode::from(1)
                }
            }
        }
    }
}
