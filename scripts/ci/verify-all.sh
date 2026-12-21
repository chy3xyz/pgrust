#!/usr/bin/env bash
# verify-all.sh — one local entry point for the nightly verification lanes.
#
# Mirrors .github/workflows/nightly.yml. Every lane runs a command that exists
# in this checkout; assets without an executable runner return EX_GAP (78)
# with an explicit "GAP:" message instead of passing silently. Known gaps are
# inventoried in docs/production/verification-gaps.md.
#
# Usage:
#   scripts/ci/verify-all.sh --list
#   scripts/ci/verify-all.sh --lane <name>
#
# Exit codes: 0 lane passed, 1 lane failed, 2 usage error,
#             78 (EX_GAP) asset has no runnable entry point here.
#
# Compatible with macOS bash 3.2 and Linux bash (no associative arrays).

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

EX_GAP=78

usage() {
    cat <<'EOF'
usage:
  scripts/ci/verify-all.sh --list
  scripts/ci/verify-all.sh --lane <name>
  scripts/ci/verify-all.sh --help

Lanes:
  proofs-manifest     offline structural lint of proofs/SUITE.tsv (Python 3)
  proofs-ledger       proofs/check-ledger-completeness.py (KNOWN FAILING here)
  proofs-smoke        one documented per-commit Kani harness (needs Kani 0.67)
  crash-simulator     crash-simulator/ standalone workspace tests + profile CLI
  fuzzgen             fuzzgen tests + offline sitediff smoke --dry-run
  workspace-hygiene   cargo xtask check workspace-deps + test-registry
  workspace-tests     ci.yml's 8-crate core lib test subset
  isolation-overlay   data-only asset; exits 78 (EX_GAP), no runner in checkout
  gaps                checks the gap inventory doc and prints tracked gaps

Exit 78 means GAP (not a pass). See docs/production/verification-gaps.md.
EOF
}

list_lanes() {
    cat <<'EOF'
Lanes in scripts/ci/verify-all.sh (mirrored by .github/workflows/nightly.yml):

  proofs-manifest    [gate]           python3 proofs/lint-suite-rows.py
  proofs-ledger      [KNOWN FAILING]  python3 proofs/check-ledger-completeness.py
                                      currently exits 1: duplicate/unexplained oids
  proofs-smoke       [gate, Kani]     proofs/utf8 islegal_len1 (Kani 0.67.0);
                                      exits 78 if cargo-kani / C compiler absent
  crash-simulator    [gate]           cd crash-simulator && cargo test --locked;
                                      plus simharness validate-profile smoke
  fuzzgen            [gate]           cargo test -p fuzzgen --locked;
                                      plus sitediff smoke --dry-run (offline fixture)
  workspace-hygiene  [gate]           cargo xtask check workspace-deps --enforce;
                                      cargo xtask check test-registry
  workspace-tests    [gate]           cargo test for the 8-crate ci.yml subset, --lib
  isolation-overlay  [GAP, exits 78]  444 specs / 407 expected / schedule.extra are
                                      present; no executable runner exists here
  gaps               [report only]    validates docs/production/verification-gaps.md
                                      and prints known gaps (NOT a verification pass)

Not wired here (see docs/production/verification-gaps.md):
  - full proofs/run-suite.sh tiers (serial 6 GiB protocol; per-commit > 4.3h known)
  - proofs/check-suite-names.py (runs `cargo kani list` across 75 families)
  - live-server crash-simulator / fuzzgen modes (DUT or two PostgreSQL servers)
  - full 943-member workspace test suite and sanitizer runs
EOF
}

require_cmd() {
    if ! command -v "$1" >/dev/null 2>&1; then
        gap "required tool '$1' is not installed; lane '$2' cannot run here."
    fi
}

gap() {
    echo "GAP: $*" >&2
    exit "$EX_GAP"
}

lane_proofs_manifest() {
    require_cmd python3 proofs-manifest
    python3 proofs/lint-suite-rows.py
}

lane_proofs_ledger() {
    require_cmd python3 proofs-ledger
    # Runnable, but known to exit nonzero at this commit. Propagate the real
    # status so callers cannot mistake it for a green gate.
    python3 proofs/check-ledger-completeness.py
}

lane_proofs_smoke() {
    require_cmd cargo proofs-smoke
    [ -f proofs/utf8/Cargo.toml ] || gap "proofs/utf8/Cargo.toml is missing"
    [ -f proofs/utf8/c/pg_wchar.c ] || gap "proofs/utf8/c/pg_wchar.c is missing"
    [ -f proofs/utf8/c/pg_wchar_kernels.c ] || gap "proofs/utf8/c/pg_wchar_kernels.c is missing"
    if ! command -v cc >/dev/null 2>&1 && ! command -v gcc >/dev/null 2>&1; then
        gap "no C compiler (cc/gcc) found; proofs-smoke needs a C toolchain for Kani C-FFI"
    fi
    if ! command -v cargo-kani >/dev/null 2>&1 && ! cargo kani --version >/dev/null 2>&1; then
        gap "cargo-kani (Kani 0.67.0) is not installed; install with: cargo install --locked kani-verifier --version 0.67.0 && cargo kani setup"
    fi
    # Documented single-harness recipe from proofs/README.md (SUITE.tsv row 1450).
    # This is a smoke gate only; the full tiers are not nightly-feasible.
    (
        cd proofs/utf8
        cargo kani -Z c-ffi --c-lib c/pg_wchar.c --c-lib c/pg_wchar_kernels.c \
            --solver kissat --harness islegal_len1 --exact
    )
}

lane_crash_simulator() {
    require_cmd cargo crash-simulator
    [ -f crash-simulator/Cargo.toml ] || gap "crash-simulator/Cargo.toml is missing"
    [ -f crash-simulator/profiles/default.json ] || gap "crash-simulator/profiles/default.json is missing"
    (
        cd crash-simulator
        cargo test --locked
        cargo run --locked --quiet --bin simharness -- validate-profile profiles/default.json
    )
}

lane_fuzzgen() {
    require_cmd cargo fuzzgen
    [ -f crates/bin/fuzzgen/Cargo.toml ] || gap "crates/bin/fuzzgen/Cargo.toml is missing"
    cargo test -p fuzzgen --locked

    # Offline dry-run: fixture Observer replays contracts fixtures, so no
    # live servers or cell provisioner (scripts/sitediff-cell.sh) are needed.
    tmp_out="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-sitediff.XXXXXX")"
    if ! cargo run -p fuzzgen --locked --quiet --bin sitediff -- \
        smoke --dry-run --out "$tmp_out"; then
        rm -rf "$tmp_out"
        exit 1
    fi
    if [ ! -f "$tmp_out/summary.json" ] || ! grep -q '"steps"' "$tmp_out/summary.json"; then
        echo "FAIL: sitediff smoke --dry-run did not write a valid summary.json" >&2
        rm -rf "$tmp_out"
        exit 1
    fi
    echo "sitediff smoke --dry-run: wrote summary.json in $tmp_out"
    rm -rf "$tmp_out"
}

lane_workspace_hygiene() {
    require_cmd cargo workspace-hygiene
    cargo xtask check workspace-deps --enforce
    cargo xtask check test-registry
}

lane_workspace_tests() {
    require_cmd cargo workspace-tests
    # Same crate subset as .github/workflows/ci.yml's `tests` job.
    cargo test -p types_error -p types_error_ext -p gravity_lowerv4_kinds \
        -p gravity_lowerv4_memo -p gravity_lowerv4_vocab -p adt_int -p datum \
        -p mcx --lib --locked
}

lane_isolation_overlay() {
    [ -d regress/isolation-overlay/specs ] || gap "regress/isolation-overlay/specs is missing"
    [ -d regress/isolation-overlay/expected ] || gap "regress/isolation-overlay/expected is missing"
    [ -f regress/isolation-overlay/schedule.extra ] || gap "regress/isolation-overlay/schedule.extra is missing"
    specs="$(find regress/isolation-overlay/specs -maxdepth 1 -type f -name '*.spec' | wc -l | tr -d '[:space:]')"
    outs="$(find regress/isolation-overlay/expected -maxdepth 1 -type f -name '*.out' | wc -l | tr -d '[:space:]')"
    echo "GAP: regress/isolation-overlay is data-only in this checkout (${specs} specs, ${outs} expected outputs, schedule.extra present)." >&2
    echo "GAP: no executable driver exists here; scripts/pg-regress-fast.sh referenced by scripts/pg-reference/README.md is absent." >&2
    echo "GAP: see docs/production/verification-gaps.md; this asset is NOT verified." >&2
    exit "$EX_GAP"
}

lane_gaps() {
    doc="docs/production/verification-gaps.md"
    [ -f "$doc" ] || { echo "FAIL: $doc is missing" >&2; exit 1; }
    missing=0
    for token in \
        "regress/isolation-overlay" \
        "proofs/check-ledger-completeness.py" \
        "proofs/run-suite.sh" \
        "scripts/check.sh" \
        "docs/verification/" \
        "notes/" \
        "crates/context/" \
        "proofs/README.md" \
        "crates/README.md"; do
        if ! grep -Fq -- "$token" "$doc"; then
            echo "FAIL: $doc does not mention required gap token: $token" >&2
            missing=1
        fi
    done
    [ "$missing" -eq 0 ] || exit 1
    cat <<'EOF'
NOT A PASS — tracked verification gaps (docs/production/verification-gaps.md):
  - regress/isolation-overlay: data-only (444 specs / 407 expected); no runner -> --lane isolation-overlay exits 78
  - proofs ledger completeness: check-ledger-completeness.py fails at this commit -> --lane proofs-ledger exits nonzero
  - proofs full suite: serial 6 GiB protocol; per-commit rows alone have 15,695.7s (~4.36h) documented known time + 95 "?" rows
  - proofs harness-name check: needs `cargo kani list` across 75 families (compiles every family)
  - crash-simulator/fuzzgen live-server modes: need a DUT or two servers; nightly runs only offline tests, profile CLI, and sitediff dry-run
  - missing referenced docs/scripts: scripts/check.sh, scripts/pg-regress-fast.sh, docs/verification/, notes/, crates/context/, proofs/TRIAGE.md, etc.
  - stale docs: proofs/README.md headline stats (corrected minimally); crates/README.md context/ refs; PG 18.3 vs locked 18.6 proof-target drift
EOF
}

if [ "$#" -eq 0 ]; then
    usage >&2
    exit 2
fi

case "$1" in
    --list)
        [ "$#" -eq 1 ] || { usage >&2; exit 2; }
        list_lanes
        ;;
    --help|-h)
        usage
        ;;
    --lane)
        [ "$#" -eq 2 ] || { usage >&2; exit 2; }
        case "$2" in
            proofs-manifest)   lane_proofs_manifest ;;
            proofs-ledger)     lane_proofs_ledger ;;
            proofs-smoke)      lane_proofs_smoke ;;
            crash-simulator)   lane_crash_simulator ;;
            fuzzgen)           lane_fuzzgen ;;
            workspace-hygiene) lane_workspace_hygiene ;;
            workspace-tests)   lane_workspace_tests ;;
            isolation-overlay) lane_isolation_overlay ;;
            gaps)              lane_gaps ;;
            *)
                echo "verify-all: unknown lane '$2'" >&2
                usage >&2
                exit 2
                ;;
        esac
        ;;
    *)
        echo "verify-all: unknown argument '$1'" >&2
        usage >&2
        exit 2
        ;;
esac
