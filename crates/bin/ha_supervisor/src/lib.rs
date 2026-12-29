//! pgrust-ha: etcd v3 lease-backed HA supervisor for pgrust.
//!
//! Integrates with pgrust's `pgrust.instance_aux` mTLS control API
//! (`/v1/status`, `/v1/role`, `/v1/fence`, `/v1/promote`) and publishes the
//! `pgrust-ha-lease-v1` lease state file consumed by pgrust's lease gate.

pub mod aux;
pub mod check;
pub mod config;
pub mod engine;
pub mod etcd;
pub mod fence;
pub mod http;
pub mod lease;
pub mod log;
pub mod watchdog;
