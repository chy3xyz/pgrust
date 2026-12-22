#!/usr/bin/env bash
# Run the online pgrust supply-chain baseline (cargo-deny + cargo-audit).
#
# The default mode reproduces the baseline documented in
# docs/release/supply-chain-baseline.md inside the pinned-ish
# rust:1.96-bookworm container with network access. The repository is mounted
# read-only; tool binaries and the cargo registry/advisory cache live in a
# temporary cache directory outside the repository. Use --local to run
# tools from PATH or CARGO_BIN_DIR on the host instead.
#
# Exit status is non-zero if any requested check fails (findings still fail
# closed; this script does not ignore or downgrade any advisory).
#
# CI parity (W54): .github/workflows/supply-chain.yml (weekly + manual
# dispatch) and the release.yml supply-chain job pin the same tool versions
# and run cargo-deny + cargo audit directly on ubuntu-24.04 without Docker.
# Keep the versions in this script and those workflows aligned; --deny-only
# and --audit-only mirror the two scheduled jobs.

set -uo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/release/supply_chain_audit.sh [OPTIONS]

Run pgrust's online dependency audit baseline (cargo-deny 0.22.3 and
cargo-audit 0.23.0 by default). Requires network access for the RustSec
advisory database and crates.io index.

Options:
  --docker              Run in Docker (default; image rust:1.96-bookworm).
  --local               Run cargo-deny/cargo-audit from PATH or CARGO_BIN_DIR.
  --deny-only           Run only cargo-deny checks.
  --audit-only          Run only cargo audit.
  --full                Also run the full `cargo deny check` (all checks).
  --cache-dir DIR       Docker cache for tools + CARGO_HOME
                        (default: ${TMPDIR:-/tmp}/pgrust-supply-chain-cache).
  --image IMAGE         Docker image (default: rust:1.96-bookworm).
  -h, --help            Show this help and exit.

Environment:
  PGRUST_SUPPLY_CHAIN_MODE=docker|local
  PGRUST_SUPPLY_CHAIN_CACHE_DIR
  PGRUST_SUPPLY_CHAIN_DOCKER_IMAGE
  CARGO_BIN_DIR         Directory prepended to PATH in --local mode.
  CARGO_DENY_VERSION    cargo-deny version to install in Docker (0.22.3).
  CARGO_AUDIT_VERSION   cargo-audit version to install in Docker (0.23.0).

Examples:
  scripts/release/supply_chain_audit.sh
  scripts/release/supply_chain_audit.sh --full
  CARGO_BIN_DIR="$HOME/.cargo/bin" scripts/release/supply_chain_audit.sh --local

Exact commands run (from the repository root):
  cargo deny check advisories bans licenses sources
  cargo audit
  cargo deny check                      # with --full
EOF
}

MODE="${PGRUST_SUPPLY_CHAIN_MODE:-docker}"
CACHE_DIR="${PGRUST_SUPPLY_CHAIN_CACHE_DIR:-${TMPDIR:-/tmp}/pgrust-supply-chain-cache}"
IMAGE="${PGRUST_SUPPLY_CHAIN_DOCKER_IMAGE:-rust:1.96-bookworm}"
CARGO_DENY_VERSION="${CARGO_DENY_VERSION:-0.22.3}"
CARGO_AUDIT_VERSION="${CARGO_AUDIT_VERSION:-0.23.0}"
RUN_DENY=1
RUN_AUDIT=1
RUN_FULL=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --docker) MODE=docker ;;
    --local) MODE=local ;;
    --deny-only) RUN_AUDIT=0 ;;
    --audit-only) RUN_DENY=0 ;;
    --full) RUN_FULL=1 ;;
    --cache-dir)
      [ "$#" -ge 2 ] || { echo "error: --cache-dir needs a value" >&2; exit 2; }
      CACHE_DIR="$2"
      shift
      ;;
    --image)
      [ "$#" -ge 2 ] || { echo "error: --image needs a value" >&2; exit 2; }
      IMAGE="$2"
      shift
      ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "error: unknown option '$1' (try --help)" >&2
      exit 2
      ;;
  esac
  shift
done

if [ "$RUN_DENY" -eq 0 ] && [ "$RUN_AUDIT" -eq 0 ]; then
  echo "error: --deny-only and --audit-only cannot be combined" >&2
  exit 2
fi
if [ "$RUN_DENY" -eq 0 ] && [ "$RUN_FULL" -eq 1 ]; then
  echo "error: --full requires cargo-deny (not --audit-only)" >&2
  exit 2
fi

case "$MODE" in
  docker|local) ;;
  *) echo "error: invalid PGRUST_SUPPLY_CHAIN_MODE '$MODE' (use docker or local)" >&2; exit 2 ;;
esac

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
if [ ! -f "$ROOT/Cargo.lock" ] || [ ! -f "$ROOT/deny.toml" ]; then
  echo "error: run from a pgrust checkout (missing Cargo.lock or deny.toml under $ROOT)" >&2
  exit 2
fi

if [ "$MODE" = "docker" ]; then
  if ! command -v docker >/dev/null 2>&1; then
    echo "error: docker not found; use --local or install Docker" >&2
    exit 2
  fi
  mkdir -p "$CACHE_DIR"
  echo "== supply-chain audit: docker image $IMAGE (repo mounted read-only) =="
  docker run --rm -i \
    -v "$ROOT:/work:ro" \
    -v "$CACHE_DIR:/cache" \
    -w /work \
    -e CARGO_HOME=/cache/cargo-home \
    -e CARGO_TARGET_DIR=/tmp/target \
    -e CARGO_DENY_VERSION="$CARGO_DENY_VERSION" \
    -e CARGO_AUDIT_VERSION="$CARGO_AUDIT_VERSION" \
    -e RUN_DENY="$RUN_DENY" \
    -e RUN_AUDIT="$RUN_AUDIT" \
    -e RUN_FULL="$RUN_FULL" \
    -e PATH=/cache/install/bin:/usr/local/cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    "$IMAGE" bash -s <<'INSIDE_DOCKER'
set -uo pipefail
# Keep the image's installed toolchain instead of letting rust-toolchain.toml
# trigger a toolchain download just to read Cargo.lock metadata.
if command -v rustup >/dev/null 2>&1; then
  TOOLCHAIN="$(rustup toolchain list 2>/dev/null | awk 'NR==1 {print $1}')"
  if [ -n "$TOOLCHAIN" ]; then
    export RUSTUP_TOOLCHAIN="$TOOLCHAIN"
  fi
fi

install_tool() {
  local crate="$1" version="$2" bin="/cache/install/bin/$1"
  if [ -x "$bin" ] && "$bin" --version 2>/dev/null | grep -qx "$crate $version"; then
    return 0
  fi
  echo "== installing $crate $version into /cache/install ==" >&2
  cargo install --locked "$crate" --version "$version" --root /cache/install
}

if [ "$RUN_DENY" -eq 1 ]; then
  install_tool cargo-deny "$CARGO_DENY_VERSION" || exit 2
fi
if [ "$RUN_AUDIT" -eq 1 ]; then
  install_tool cargo-audit "$CARGO_AUDIT_VERSION" || exit 2
fi

STATUS=0
run_check() {
  local label="$1"
  shift
  echo "=== $label ==="
  "$@"
  local rc=$?
  echo "EXIT: $rc"
  if [ "$rc" -ne 0 ]; then
    STATUS=1
  fi
}

echo "== tool versions =="
if [ "$RUN_DENY" -eq 1 ]; then
  cargo deny --version || exit 2
fi
if [ "$RUN_AUDIT" -eq 1 ]; then
  cargo audit --version || exit 2
fi
rustc --version || true
cargo --version || true

if [ "$RUN_DENY" -eq 1 ]; then
  run_check "cargo deny check advisories bans licenses sources" \
    cargo deny check advisories bans licenses sources
  if [ "$RUN_FULL" -eq 1 ]; then
    run_check "cargo deny check" cargo deny check
  fi
fi
if [ "$RUN_AUDIT" -eq 1 ]; then
  run_check "cargo audit" cargo audit
fi
echo "== supply-chain audit finished (status=$STATUS) =="
exit "$STATUS"
INSIDE_DOCKER
  exit $?
fi

# --local mode: use PATH / CARGO_BIN_DIR; never installs anything on the host.
if [ -n "${CARGO_BIN_DIR:-}" ]; then
  export PATH="$CARGO_BIN_DIR:$PATH"
fi
if [ "$RUN_DENY" -eq 1 ] && ! command -v cargo-deny >/dev/null 2>&1; then
  echo "error: cargo-deny not found in PATH${CARGO_BIN_DIR:+ or $CARGO_BIN_DIR}; install cargo-deny $CARGO_DENY_VERSION or use --docker" >&2
  exit 2
fi
if [ "$RUN_AUDIT" -eq 1 ] && ! command -v cargo-audit >/dev/null 2>&1; then
  echo "error: cargo-audit not found in PATH${CARGO_BIN_DIR:+ or $CARGO_BIN_DIR}; install cargo-audit $CARGO_AUDIT_VERSION or use --docker" >&2
  exit 2
fi

cd "$ROOT" || exit 2
STATUS=0
run_check() {
  local label="$1"
  shift
  echo "=== $label ==="
  "$@"
  local rc=$?
  echo "EXIT: $rc"
  if [ "$rc" -ne 0 ]; then
    STATUS=1
  fi
}

echo "== tool versions =="
if [ "$RUN_DENY" -eq 1 ]; then
  cargo deny --version || exit 2
fi
if [ "$RUN_AUDIT" -eq 1 ]; then
  cargo audit --version || exit 2
fi
rustc --version || true
cargo --version || true

if [ "$RUN_DENY" -eq 1 ]; then
  run_check "cargo deny check advisories bans licenses sources" \
    cargo deny check advisories bans licenses sources
  if [ "$RUN_FULL" -eq 1 ]; then
    run_check "cargo deny check" cargo deny check
  fi
fi
if [ "$RUN_AUDIT" -eq 1 ]; then
  run_check "cargo audit" cargo audit
fi
echo "== supply-chain audit finished (status=$STATUS) =="
exit "$STATUS"
