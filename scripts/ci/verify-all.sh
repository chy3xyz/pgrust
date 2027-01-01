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
  proofs-ledger       python3 proofs/check-ledger-completeness.py
  proofs-smoke        one documented per-commit Kani harness (needs Kani 0.67)
  crash-simulator     crash-simulator/ standalone workspace tests + profile CLI
  fuzzgen             fuzzgen tests + offline sitediff smoke --dry-run
  workspace-hygiene   cargo xtask check workspace-deps + test-registry
  workspace-tests     ci.yml's 8-crate core lib test subset
  workspace-tests-full sharded full-workspace cargo check (fuzzgen excluded;
                      offline metadata enumeration; not part of script-dry-runs)
  sanitizers          sanitizer/Miri matrix wrapper (ASan/TSan/pagepool TSan;
                      Miri via pinned nightly; UBSan explicit GAP)
  isolation-overlay   data-only offline lane; exits 78 (EX_GAP); live runner is scripts/regress/run-isolation-overlay.sh wired in linux-regress.yml
  gaps                checks the gap inventory doc and prints tracked gaps
  script-lint         bash -n all *.sh; shellcheck on operational scripts and
                      deploy/**; workflow YAML parse + actionlint; workflow
                      drift/guard tests; py_compile
  script-dry-runs     --help/--dry-run/--plan/--check smoke checks for ops,
                      replication, soak, bench, release, healthcheck, supervisor,
                      plus offline self-tests for pitr_drill.sh (79 cases),
                      replication drills (97), soak_long/linux_container_soak,
                      host_wake_guard.sh (preflight/watch/verify-log fixtures),
                      soak_report.py, soak_ci_report.py, WALGEN fault shim
                      (SKIP when /proc/self/fd or cc is unavailable), WALGEN
                      fault/repair drill (23 cases), native_pg_migrate.sh
                      and logical_upgrade non-UTF8 guard offline tests (26
                      cases), container image build/SBOM/smoke offline tests
                      (W168), SQL divergence classifier synthetic fixtures
                      (23 cases, W175), backup cadence cadence-verification
                      offline tests (49 cases, W182), benchmark gate
                      check/dry-run + offline fixtures/stubs self-tests (W189),
                      and W204 self-tests for workspace-tests-full (43),
                      sanitizers (60), live-drill-matrix (59),
                      crash/fuzz live-gap wiring (56), W259/W265 single-node
                      preflight offline tests (317 cases), W265 single-node
                      systemd live-drill offline tests (74 cases), and
                      W260/W264 release payload packaging/assembly/
                      standalone-audit offline tests
  security-ratchet    static unsafe/panic token ratchet vs committed baseline
                      scripts/ci/security-baseline.json (Python 3)
  doc-paths           markdown repo-relative path-citation gate vs
                      scripts/ci/doc_path_allowlist.txt (Python 3)
  concurrency-models  scripts/ci/concurrency-quality-gates.sh self-test +
                      loom/shuttle lanes (41 + 5 tests; no Miri/Docker)

Exit 78 means GAP (not a pass), including when a required tool for a lane
(shellcheck, python3, a YAML parser, cargo, Kani, ...) is missing. See
docs/production/verification-gaps.md.
EOF
}

list_lanes() {
    cat <<'EOF'
Lanes in scripts/ci/verify-all.sh (mirrored by .github/workflows/nightly.yml,
plus the local-only concurrency-models lane):

  proofs-manifest    [gate]           python3 proofs/lint-suite-rows.py
  proofs-ledger      [gate]           python3 proofs/check-ledger-completeness.py
                                      currently exits 1: duplicate/unexplained oids
  proofs-smoke       [gate, Kani]     proofs/utf8 islegal_len1 (Kani 0.67.0);
                                      exits 78 if cargo-kani / C compiler absent
  crash-simulator    [gate]           cd crash-simulator && cargo test --locked;
                                      plus simharness validate-profile smoke (profile CLI)
  fuzzgen            [gate]           cargo test -p fuzzgen --locked;
                                      plus sitediff smoke --dry-run (offline fixture)
  workspace-hygiene  [gate]           cargo xtask check workspace-deps --enforce;
                                      cargo xtask check test-registry
  workspace-tests    [gate]           cargo test for the 8-crate ci.yml subset, --lib
  workspace-tests-full [gate]         scripts/ci/workspace-tests-full.sh --check then
                                      sharded full-workspace cargo check --all-targets
                                      --locked with deterministic offline metadata
                                      enumeration, fuzzgen excluded, timeout; env:
                                      PGRUST_WORKSPACE_FULL_KIND (check|test),
                                      PGRUST_WORKSPACE_FULL_SHARD (N/M),
                                      PGRUST_WORKSPACE_FULL_TIMEOUT. Executes cargo;
                                      NOT part of quick script-dry-runs. Offline
                                      self-test: scripts/ci/test_workspace_tests_full.sh
  sanitizers         [gate]           scripts/ci/sanitizers.sh --check then selected
                                      lanes (env PGRUST_SANITIZER_LANES default
                                      asan,tsan,pagepool-tsan; Docker required,
                                      digest-pinned rust image). Miri via pinned
                                      nightly; UBSan explicit GAP (exit 78).
                                      Offline self-test: scripts/ci/test_sanitizers.sh
  isolation-overlay  [GAP, exits 78]  444 specs / 407 expected / schedule.extra are
                                      present; offline lane is data-only; live runner
                                      is scripts/regress/run-isolation-overlay.sh
  gaps               [report only]    validates docs/production/verification-gaps.md
                                      and prints known gaps (NOT a verification pass)
  script-lint        [gate]           bash -n on all tracked *.sh; shellcheck on
                                      scripts/{ci,ops,replication,soak,bench,release}
                                      and deploy/**; YAML parse of .github/workflows
                                      (ruby or python3+PyYAML) + actionlint (local
                                      binary or docker rhysd/actionlint:latest);
                                      python3 scripts/ci/test_workflow_matrix.py
                                      workflow drift/guard checks (toolchains,
                                      digest images, required jobs/lanes/gaps);
                                      python3 -m py_compile on all tracked *.py
  script-dry-runs    [gate]           --help on scripts/ops/*.sh and
                                      scripts/replication/*.sh; offline self-tests
                                      scripts/ha/test_ha_systemd_units.sh
                                      (HA systemd unit/config/GUC hardening),
                                      scripts/ha/test_fence_providers.sh
                                      (external fencing provider contract/adapters),
                                      scripts/ops/test_pitr_drill.sh (79 cases),
                                      scripts/replication/test_replication_drills.sh
                                      (114 cases), scripts/replication/
                                      test_ha_quorum_report.py (13 cases),
                                      scripts/replication/
                                      test_netns_partition_report.py (10 cases),
                                      scripts/replication/
                                      test_ha_auto_failover_report.py (17 cases),
                                      scripts/replication/
                                      test_ha_multicontainer_report.py (17 cases),
                                      scripts/ops/test_preflight_upgrade.sh
                                      (PGRUST_FORMAT/CRC/v0.3 scan/legacy-current),
                                      scripts/ops/test_single_node_preflight.sh
                                      (317 cases; W259 single-node artifact/
                                      deploy/backup-env/PGDATA metadata checks
                                      + W265 --online read-only checks),
                                      scripts/ci/test_single_node_systemd_drill.sh
                                      (74 cases; W265 single-node systemd live
                                      drill usage/plan/fail-closed offline tests),
                                      scripts/ops/test_walgen_fault_repair_drill.sh
                                      (23 cases), scripts/ops/test_walgen_fault_shim.sh
                                      (PASS on Linux with cc+/proc; explicit SKIP on
                                      macOS where /proc/self/fd is unavailable),
                                      scripts/ops/test_filesystem_fault_drill.sh
                                      (23 cases; loop/dm/ext4 live drill is
                                      privileged-Docker experimental only),
                                      scripts/ops/test_native_pg_migrate.sh
                                      (68 cases; native_pg_migrate.sh +
                                      logical_upgrade non-UTF8 refusal,
                                      --globals/--metadata, W191
                                      tablespace-map and slot/subscription
                                      manifest guards),
                                      scripts/ops/test_backup_encryption.sh
                                      (39 cases; encrypted streaming backup,
                                      offsite replication/retention, encrypted
                                      restore validation and negatives),
                                      scripts/ops/test_supervisor_live_drill.sh
                                      (20 stub cases; supervisor PID guard,
                                      signals, SIGKILL backoff/artifacts,
                                      timeout descendant/timer cleanup),
                                      scripts/ops/test_backup_cadence.sh
                                      (49 cases; backup cadence verification,
                                      offsite/manifest/retention/RPO/checksum/
                                      metadata negatives, recorded restore RTO,
                                      JSON/Markdown/JSONL history, secret
                                      redaction),
                                      scripts/soak/test_soak_long.sh
                                      (dry-run/status/collect/interrupt/report),
                                      scripts/soak/test_host_wake_guard.sh
                                      (preflight/watch/verify-log fixtures),
                                      scripts/soak/soak_report.py --self-test,
                                      and scripts/soak/soak_ci_report.py --self-test;
                                      --dry-run on soak (connection_soak, soak_long,
                                      linux_container_soak); --plan on bench;
                                      bench_gate --check/--dry-run + offline
                                      benchmark gate self-tests (W189);
                                      W204 self-tests test_workspace_tests_full.sh
                                      (43), test_sanitizers.sh (60),
                                      test_live_drill_matrix.sh (59),
                                      test_live_crash_fuzz_wiring.sh (56);
                                      --help on release/healthcheck/supervisor and
                                      container smoke/SBOM scripts;
                                      scripts/release/test_build_container_image.sh
                                      offline container packaging tests;
                                      scripts/release/test_build_release.sh
                                      (W260 operator payload layout/permissions/
                                      checksums/preflight + fail-closed negatives);
                                      scripts/release/test_check_packaged_payload.sh
                                      (W264 standalone payload audit CLI usage/
                                      fail-closed negative checks);
                                      scripts/release/test_assemble_release_assets.sh
                                      (deterministic assembly + W260 payload_dirs/
                                      layout negatives);
                                      scripts/regress/
                                      test_analyze_sql_divergences.py synthetic
                                      SQL divergence classifier/register fixtures
                                      (30 cases, W175/W208) and
                                      test_extended_sql_regression.sh (88 cases,
                                      W212);
                                      supervisor temp --check (no server or
                                      PostgreSQL client needed)
  security-ratchet   [gate]           python3 scripts/ci/security_ratchet.py
                                      --self-test and --check against
                                      scripts/ci/security-baseline.json
                                      (fails if any crate/metric count increases)
  doc-paths          [gate]           python3 scripts/ci/check_doc_paths.py --root .
                                      checks repo-relative markdown path citations
                                      (backticks/links) exist; documented-absent
                                      paths are listed in doc_path_allowlist.txt
  concurrency-models [gate]           bash scripts/ci/concurrency-quality-gates.sh
                                      --self-test, then --lanes loom,shuttle
                                      (41 loom + 5 shuttle tests; Miri/sanitizer
                                      lanes live in the script and
                                      .github/workflows/quality-gates.yml, not
                                      in this nightly lane)

Exit codes: 0 lane passed, 1 lane failed, 2 usage error, 78 (EX_GAP) missing
required tool or documented verification gap (never a pass).

Not wired here (see docs/production/verification-gaps.md):
  - full proofs/run-suite.sh tiers (serial 6 GiB protocol; per-commit > 4.3h known)
  - proofs/check-suite-names.py (runs `cargo kani list` across 75 families)
  - live-server crash-simulator / fuzzgen modes (DUT or two PostgreSQL servers)
  - live operational drills (ops backup/restore/PITR/upgrade, replication
    logical/physical drills, soak/bench run modes, healthcheck run,
    scripts/ops/supervisor_live_drill.sh live run);
    experimental gated pgrust self-PITR / replication / HA drills run only in
    .github/workflows/experimental-live-drills.yml (postgres:18 + built artifact)
  - full 943-member workspace test/sanitizer execution is wired as the
    `workspace-tests-full` and `sanitizers` lanes (scripts/ci/*) plus nightly
    jobs, but not executed by quick script-dry-runs and not executed on hosted
    Actions (Actions disabled HTTP 422; local dry-run/check only)
  - Miri/sanitizer lanes (available via scripts/ci/sanitizers.sh and
    .github/workflows/quality-gates.yml; Miri requires pinned nightly)
  - x86_64+arm64 live drill matrix execution for upgrade/backup/soak modes and
    crash-simulator/fuzzgen live modes are explicit fail-closed GAPs
    (scripts/ci/live-drill-matrix.sh, scripts/ci/live-crash-fuzz-modes.sh)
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
    # Ledger completeness gate (duplicates / unexplained catalog extras).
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
            --solver kissat --harness proofs::islegal_len1 --exact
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

lane_workspace_tests_full() {
    require_cmd cargo workspace-tests-full
    require_cmd python3 workspace-tests-full
    [ -f scripts/ci/workspace-tests-full.sh ] || gap "scripts/ci/workspace-tests-full.sh is missing"
    local kind shard timeout
    kind="${PGRUST_WORKSPACE_FULL_KIND:-check}"
    shard="${PGRUST_WORKSPACE_FULL_SHARD:-1/1}"
    timeout="${PGRUST_WORKSPACE_FULL_TIMEOUT:-7200}"
    bash scripts/ci/workspace-tests-full.sh --check --kind "$kind" --shard "$shard" --timeout "$timeout"
    bash scripts/ci/workspace-tests-full.sh --kind "$kind" --shard "$shard" --timeout "$timeout"
}

lane_sanitizers() {
    require_cmd bash sanitizers
    [ -f scripts/ci/sanitizers.sh ] || gap "scripts/ci/sanitizers.sh is missing"
    local lanes
    lanes="${PGRUST_SANITIZER_LANES:-asan,tsan,pagepool-tsan}"
    bash scripts/ci/sanitizers.sh --check --lanes "$lanes"
    bash scripts/ci/sanitizers.sh --lanes "$lanes"
}

lane_script_lint() {
    require_cmd bash script-lint
    require_cmd shellcheck script-lint
    require_cmd python3 script-lint

    # 1. bash -n on every tracked shell script (all trees, including
    #    vendored/proof/wasm helpers; syntax-only, no execution).
    local sh_files
    sh_files=()
    if command -v git >/dev/null 2>&1; then
        while IFS= read -r f; do
            [ -n "$f" ] && sh_files+=("$f")
        done < <(git ls-files '*.sh')
    fi
    if [ "${#sh_files[@]}" -eq 0 ]; then
        while IFS= read -r f; do
            [ -n "$f" ] && sh_files+=("$f")
        done < <(find . -path ./.git -prune -o -name '*.sh' -type f -print)
    fi
    [ "${#sh_files[@]}" -gt 0 ] || gap "no shell scripts found for bash -n"
    local f
    for f in "${sh_files[@]}"; do
        bash -n "$f"
    done
    echo "script-lint: bash -n OK (${#sh_files[@]} scripts)"

    # 2. shellcheck on the new operational scripts plus deploy/**. Legacy
    #    scripts outside these directories (scripts/pg-reference.sh,
    #    scripts/termux-dev-env.sh) are intentionally out of scope.
    local sc_files
    sc_files=()
    local dir
    for dir in scripts/ci scripts/ops scripts/replication scripts/soak scripts/bench scripts/release deploy; do
        [ -d "$dir" ] || continue
        while IFS= read -r f; do
            [ -n "$f" ] && sc_files+=("$f")
        done < <(find "$dir" -type f -name '*.sh' | sort)
    done
    [ "${#sc_files[@]}" -gt 0 ] || gap "no scoped shell scripts found for shellcheck"
    # ShellCheck < 0.10 lacks SC2329 (unused function reported for scripts
    # invoked via traps/hooks) and reports those bodies as informational
    # SC2317/SC2030/SC2031/SC2016 findings. Keep warnings and errors enforced
    # on older runners (Ubuntu 24.04 ships 0.9.0); use full severity on newer.
    local sc_version sc_major sc_minor
    sc_version=$(shellcheck --version | awk '/^version:/ {print $2}')
    sc_major=${sc_version%%.*}
    sc_minor=${sc_version#*.}
    sc_minor=${sc_minor%%.*}
    if [ "${sc_major:-0}" -lt 1 ] && [ "${sc_minor:-0}" -lt 10 ]; then
        shellcheck -S warning "${sc_files[@]}"
    else
        shellcheck "${sc_files[@]}"
    fi
    echo "script-lint: shellcheck OK (${#sc_files[@]} scripts; scripts/{ci,ops,replication,soak,bench,release} + deploy)"

    # 3. Workflow YAML parse + actionlint (if available).
    local yml_files
    yml_files=()
    if [ -d .github/workflows ]; then
        while IFS= read -r f; do
            [ -n "$f" ] && yml_files+=("$f")
        done < <(find .github/workflows -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' \) | sort)
    fi
    [ "${#yml_files[@]}" -gt 0 ] || gap ".github/workflows has no YAML files"
    if command -v ruby >/dev/null 2>&1; then
        ruby -ryaml -e 'ARGV.each { |path| YAML.load_file(path) }' "${yml_files[@]}"
        echo "script-lint: workflow YAML parse OK via ruby (${#yml_files[@]} files)"
    elif python3 -c 'import yaml' >/dev/null 2>&1; then
        python3 -c 'import sys, yaml
for path in sys.argv[1:]:
    with open(path, "r", encoding="utf-8") as handle:
        yaml.safe_load(handle)
' "${yml_files[@]}"
        echo "script-lint: workflow YAML parse OK via python3 PyYAML (${#yml_files[@]} files)"
    else
        gap "no YAML parser available (need ruby or python3 with PyYAML)"
    fi
    if command -v actionlint >/dev/null 2>&1; then
        actionlint "${yml_files[@]}"
        echo "script-lint: actionlint OK (local binary)"
    elif command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        docker run --rm -v "$ROOT:/repo" -w /repo rhysd/actionlint:latest "${yml_files[@]}"
        echo "script-lint: actionlint OK (docker image rhysd/actionlint:latest)"
    else
        echo "script-lint: SKIP actionlint (no local binary and no usable docker daemon; workflow YAML parse still enforced)"
    fi

    # 3b. Workflow drift/guard tests (YAML structure, pinned toolchains/images,
    #     required jobs/lanes/gaps; actionlint inside test skips explicitly if
    #     unavailable).
    [ -f scripts/ci/test_workflow_matrix.py ] || gap "scripts/ci/test_workflow_matrix.py is missing"
    if ! out="$(python3 scripts/ci/test_workflow_matrix.py 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ci/test_workflow_matrix.py failed" >&2
        exit 1
    fi
    printf '%s\n' "$out"
    echo "script-lint: workflow drift/guard tests OK (test_workflow_matrix.py)"

    # 3c. Supply-chain action pinning: every workflow `uses:` reference must be
    #     pinned to a full 40-hex commit SHA (or digest/local path).
    if ! out="$(bash scripts/release/check_action_pins.sh --strict --check 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: unpinned GitHub Actions reference (run scripts/release/check_action_pins.sh for details)" >&2
        exit 1
    fi
    printf '%s\n' "$out"
    echo "script-lint: workflow action pinning OK (strict SHA/digest gate)"

    # 4. Compile every tracked Python script to bytecode (cache redirected to
    #    a temp prefix so the worktree stays clean).
    local py_files
    py_files=()
    if command -v git >/dev/null 2>&1; then
        while IFS= read -r f; do
            [ -n "$f" ] && py_files+=("$f")
        done < <(git ls-files '*.py')
    fi
    if [ "${#py_files[@]}" -eq 0 ]; then
        while IFS= read -r f; do
            [ -n "$f" ] && py_files+=("$f")
        done < <(find . -path ./.git -prune -o -name '*.py' -type f -print)
    fi
    [ "${#py_files[@]}" -gt 0 ] || gap "no Python scripts found to compile"
    local pycache
    pycache="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-pycache.XXXXXX")"
    if ! PYTHONPYCACHEPREFIX="$pycache" python3 -m py_compile "${py_files[@]}"; then
        rm -rf "$pycache"
        echo "FAIL: python3 -m py_compile failed" >&2
        exit 1
    fi
    rm -rf "$pycache"
    echo "script-lint: py_compile OK (${#py_files[@]} Python files)"
}

lane_script_dry_runs() {
    require_cmd bash script-dry-runs
    require_cmd python3 script-dry-runs

    local f out
    for f in scripts/ops/*.sh scripts/replication/*.sh; do
        [ -f "$f" ] || gap "expected smoke-test script is missing: $f"
        bash "$f" --help >/dev/null
    done
    echo "script-dry-runs: --help OK (scripts/ops/*.sh, scripts/replication/*.sh)"

    # Cheap offline self-tests (stub binaries, temp dirs only; no server,
    # connection, or Docker image required). They are also run inside
    # postgres:18 by the experimental live-drill workflow.
    if ! out="$(bash scripts/ops/test_pitr_drill.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_pitr_drill.sh failed" >&2
        exit 1
    fi
    if ! grep -q '^test_pitr_drill.sh: all pitr_drill tests passed (' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_pitr_drill.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_pitr_drill.sh offline tests OK"

    if ! out="$(bash scripts/ops/test_native_pg_migrate.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_native_pg_migrate.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_native_pg_migrate.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_native_pg_migrate.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_native_pg_migrate.sh offline tests OK"
    if ! out="$(bash scripts/ops/test_apply_replication_plan.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_apply_replication_plan.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_apply_replication_plan.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_apply_replication_plan.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_apply_replication_plan.sh offline tests OK"
    if ! out="$(bash scripts/ops/test_cleanup_replication_plan.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_cleanup_replication_plan.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_cleanup_replication_plan.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_cleanup_replication_plan.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_cleanup_replication_plan.sh offline tests OK"
    if ! out="$(bash scripts/ops/test_cutover_drill.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_cutover_drill.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_cutover_drill.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_cutover_drill.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_cutover_drill.sh offline tests OK"

    if ! out="$(bash scripts/ops/test_backup_encryption.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_backup_encryption.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_backup_encryption.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_backup_encryption.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_backup_encryption.sh offline tests OK"
    if ! out="$(bash scripts/ops/test_backup_immutable_kms.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_backup_immutable_kms.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_backup_immutable_kms.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_backup_immutable_kms.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_backup_immutable_kms.sh offline tests OK"
    if ! out="$(bash scripts/ops/test_wal_archive_crypt.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_wal_archive_crypt.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_wal_archive_crypt.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_wal_archive_crypt.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_wal_archive_crypt.sh offline tests OK"
    if ! out="$(bash scripts/ops/test_basebackup_crypt.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_basebackup_crypt.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_basebackup_crypt.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_basebackup_crypt.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_basebackup_crypt.sh offline tests OK"
    if ! out="$(bash scripts/ops/test_pitr_encrypted_cadence.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_pitr_encrypted_cadence.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^SUMMARY: passed=[0-9]+ failed=0 total=[0-9]+$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_pitr_encrypted_cadence.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_pitr_encrypted_cadence.sh offline tests OK"

    if ! out="$(bash scripts/ops/test_backup_cadence.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_backup_cadence.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_backup_cadence.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_backup_cadence.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_backup_cadence.sh offline tests OK"
    if ! out="$(bash scripts/ops/test_prune_backup_stores.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_prune_backup_stores.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_prune_backup_stores.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_prune_backup_stores.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_prune_backup_stores.sh offline tests OK"
    if ! out="$(bash scripts/ops/test_prune_backup_systemd_units.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_prune_backup_systemd_units.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_prune_backup_systemd_units.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_prune_backup_systemd_units.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_prune_backup_systemd_units.sh offline tests OK"
    if ! out="$(bash scripts/ha/test_ha_systemd_units.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ha/test_ha_systemd_units.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_ha_systemd_units.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ha/test_ha_systemd_units.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ha/test_ha_systemd_units.sh offline tests OK"
    if ! out="$(bash scripts/ha/test_fence_providers.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ha/test_fence_providers.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_fence_providers.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ha/test_fence_providers.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ha/test_fence_providers.sh offline tests OK"
    if ! out="$(bash scripts/ops/test_offsite_worm_s3_provider.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_offsite_worm_s3_provider.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_offsite_worm_s3_provider.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_offsite_worm_s3_provider.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_offsite_worm_s3_provider.sh offline tests OK"
    if ! out="$(bash scripts/ops/test_offsite_worm.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_offsite_worm.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_offsite_worm.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_offsite_worm.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_offsite_worm.sh offline tests OK"
    if ! out="$(bash scripts/ops/test_backup_keyring.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_backup_keyring.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_backup_keyring.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_backup_keyring.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_backup_keyring.sh offline tests OK"

    if ! out="$(bash scripts/ops/test_pitr_cadence.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_pitr_cadence.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_pitr_cadence.sh: [0-9]+ passed, [0-9]+ failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_pitr_cadence.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_pitr_cadence.sh offline tests OK"

    if ! out="$(bash scripts/ops/test_preflight_upgrade.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_preflight_upgrade.sh failed" >&2
        exit 1
    fi
    if ! grep -q '^test_preflight_upgrade.sh: all preflight ' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_preflight_upgrade.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_preflight_upgrade.sh offline tests OK"

    if ! out="$(bash scripts/ops/test_single_node_preflight.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_single_node_preflight.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_single_node_preflight.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_single_node_preflight.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_single_node_preflight.sh offline tests OK"

    if ! out="$(bash scripts/ci/test_single_node_systemd_drill.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ci/test_single_node_systemd_drill.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_single_node_systemd_drill.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ci/test_single_node_systemd_drill.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ci/test_single_node_systemd_drill.sh offline tests OK"

    if ! out="$(bash scripts/replication/test_replication_drills.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/replication/test_replication_drills.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_replication_drills.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/replication/test_replication_drills.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/replication/test_replication_drills.sh offline tests OK"

    if ! out="$(python3 scripts/replication/test_ha_quorum_report.py 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/replication/test_ha_quorum_report.py failed" >&2
        exit 1
    fi
    if ! grep -Eq '^Ran [0-9]+ tests? in ' <<< "$out" || ! grep -q '^OK$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/replication/test_ha_quorum_report.py did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/replication/test_ha_quorum_report.py tests OK"

    if ! out="$(python3 scripts/regress/test_analyze_sql_divergences.py 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/regress/test_analyze_sql_divergences.py failed" >&2
        exit 1
    fi
    if ! grep -Eq '^Ran [0-9]+ tests? in ' <<< "$out" || ! grep -q '^OK$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/regress/test_analyze_sql_divergences.py did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/regress/test_analyze_sql_divergences.py tests OK"
    if ! out="$(bash scripts/regress/test_extended_sql_regression.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/regress/test_extended_sql_regression.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_extended_sql_regression.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/regress/test_extended_sql_regression.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/regress/test_extended_sql_regression.sh offline tests OK"

    if ! out="$(python3 scripts/replication/test_netns_partition_report.py 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/replication/test_netns_partition_report.py failed" >&2
        exit 1
    fi
    if ! grep -Eq '^Ran [0-9]+ tests? in ' <<< "$out" || ! grep -q '^OK$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/replication/test_netns_partition_report.py did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/replication/test_netns_partition_report.py tests OK"

    if ! out="$(python3 scripts/replication/test_ha_auto_failover_report.py 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/replication/test_ha_auto_failover_report.py failed" >&2
        exit 1
    fi
    if ! grep -Eq '^Ran [0-9]+ tests? in ' <<< "$out" || ! grep -q '^OK$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/replication/test_ha_auto_failover_report.py did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/replication/test_ha_auto_failover_report.py tests OK"

    if ! out="$(python3 scripts/replication/test_ha_multicontainer_report.py 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/replication/test_ha_multicontainer_report.py failed" >&2
        exit 1
    fi
    if ! grep -Eq '^Ran [0-9]+ tests? in ' <<< "$out" || ! grep -q '^OK$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/replication/test_ha_multicontainer_report.py did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/replication/test_ha_multicontainer_report.py tests OK"

    if ! out="$(bash scripts/ops/test_walgen_fault_repair_drill.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_walgen_fault_repair_drill.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_walgen_fault_repair_drill.sh: 23 passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_walgen_fault_repair_drill.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_walgen_fault_repair_drill.sh offline tests OK"

    if ! out="$(bash scripts/ops/test_filesystem_fault_drill.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_filesystem_fault_drill.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_filesystem_fault_drill.sh: 23 passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_filesystem_fault_drill.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_filesystem_fault_drill.sh offline tests OK"

    if ! out="$(bash scripts/ops/test_powerloss_nbd_drill.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_powerloss_nbd_drill.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^powerloss-nbd offline test: [0-9]+ PASS, 0 FAIL$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_powerloss_nbd_drill.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_powerloss_nbd_drill.sh offline tests OK"

    if ! out="$(bash scripts/ops/test_standby_pgchecksums_drill.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_standby_pgchecksums_drill.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^standby-pgchecksums offline test: [0-9]+ PASS, 0 FAIL$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_standby_pgchecksums_drill.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_standby_pgchecksums_drill.sh offline tests OK"
    if ! out="$(bash scripts/ops/test_pgwaldump_crossverify.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_pgwaldump_crossverify.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^pgwaldump-crossverify offline test: [0-9]+ PASS, 0 FAIL$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_pgwaldump_crossverify.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_pgwaldump_crossverify.sh offline tests OK"

    # The LD_PRELOAD shim self-test needs a C compiler and Linux /proc/self/fd
    # for fd-path matching; on macOS it prints an explicit SKIP line. Accept
    # only the documented PASS or SKIP shapes so failures cannot look green.
    if ! out="$(bash scripts/ops/test_walgen_fault_shim.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_walgen_fault_shim.sh failed" >&2
        exit 1
    fi
    case "$out" in
        PASS:*walgen_fault_shim*)
            echo "script-dry-runs: scripts/ops/test_walgen_fault_shim.sh self-test PASS"
            ;;
        SKIP:*)
            printf '%s\n' "$out"
            echo "script-dry-runs: scripts/ops/test_walgen_fault_shim.sh SKIP (Linux /proc/self/fd or C compiler unavailable; covered in Linux CI)"
            ;;
        *)
            printf '%s\n' "$out" >&2
            echo "FAIL: scripts/ops/test_walgen_fault_shim.sh did not print PASS: or SKIP:" >&2
            exit 1
            ;;
    esac

    out="$(bash scripts/soak/connection_soak.sh --dry-run)"
    if ! grep -q 'connection_soak.sh plan (dry-run' <<< "$out"; then
        echo "FAIL: connection_soak.sh --dry-run did not print the expected plan header" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/soak/connection_soak.sh --dry-run OK"

    out="$(bash scripts/soak/soak_long.sh --dry-run \
        --duration 24h --idle-conns 5000 --active-conns 0 \
        --ramp-steps 5 --ramp-interval 15 --sample-interval 30 \
        --checkpoint-interval 300 \
        --output-dir "${TMPDIR:-/tmp}/pgrust-soak-long-dry-run-plan")"
    if ! grep -q 'soak_long.sh plan (dry-run: no files written, no server contacted' <<< "$out" ||
        ! grep -q 'connection_soak.sh plan (dry-run' <<< "$out"; then
        echo "FAIL: soak_long.sh --dry-run did not print the expected plan/child dry-run" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/soak/soak_long.sh --dry-run OK"

    local soak_tmp
    soak_tmp="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-container-soak-dry.XXXXXX")"
    if ! out="$(bash scripts/soak/linux_container_soak.sh --dry-run \
        --run-dir "$soak_tmp/run" --artifact-dir "$soak_tmp/artifacts" --repo-dir "$ROOT" \
        --duration 24h --idle-conns 5000 --active-conns 0 \
        --ramp-steps 5 --ramp-interval 15 --sample-interval 30 \
        --checkpoint-interval 300 2>&1)"; then
        printf '%s\n' "$out" >&2
        rm -rf "$soak_tmp"
        echo "FAIL: linux_container_soak.sh --dry-run failed" >&2
        exit 1
    fi
    if ! grep -q 'linux_container_soak.sh plan (dry-run: no initdb, no server started, no files written' <<< "$out" ||
        ! grep -q 'soak_long.sh plan (dry-run: no files written, no server contacted' <<< "$out"; then
        printf '%s\n' "$out" >&2
        rm -rf "$soak_tmp"
        echo "FAIL: linux_container_soak.sh --dry-run did not print the expected plan" >&2
        exit 1
    fi
    if [ -e "$soak_tmp/run" ] || [ -e "$soak_tmp/artifacts" ]; then
        ls -la "$soak_tmp" >&2 || true
        rm -rf "$soak_tmp"
        echo "FAIL: linux_container_soak.sh --dry-run created run/artifact directories" >&2
        exit 1
    fi
    rm -rf "$soak_tmp"
    echo "script-dry-runs: scripts/soak/linux_container_soak.sh --dry-run OK"

    if ! out="$(python3 scripts/soak/soak_report.py --self-test 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/soak/soak_report.py --self-test failed" >&2
        exit 1
    fi
    if ! grep -q '^self-test OK: 10 cases passed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/soak/soak_report.py --self-test did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/soak/soak_report.py --self-test OK"

    if ! out="$(python3 scripts/soak/soak_ci_report.py --self-test 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/soak/soak_ci_report.py --self-test failed" >&2
        exit 1
    fi
    if ! grep -Eq '^self-test OK: [0-9]+ cases passed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/soak/soak_ci_report.py --self-test did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/soak/soak_ci_report.py --self-test OK"

    if ! out="$(bash scripts/soak/test_soak_long.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/soak/test_soak_long.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_soak_long.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/soak/test_soak_long.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/soak/test_soak_long.sh offline tests OK"

    if ! out="$(bash scripts/soak/test_host_wake_guard.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/soak/test_host_wake_guard.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_host_wake_guard.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/soak/test_host_wake_guard.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/soak/test_host_wake_guard.sh offline tests OK"

    if ! out="$(bash scripts/ci/test_linux_full_regress.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ci/test_linux_full_regress.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_linux_full_regress\.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ci/test_linux_full_regress.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ci/test_linux_full_regress.sh offline tests OK"

    if ! out="$(bash scripts/ci/test_workspace_tests_full.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ci/test_workspace_tests_full.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_workspace_tests_full\.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ci/test_workspace_tests_full.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ci/test_workspace_tests_full.sh offline tests OK"

    if ! out="$(bash scripts/ci/test_sanitizers.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ci/test_sanitizers.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_sanitizers\.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ci/test_sanitizers.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ci/test_sanitizers.sh offline tests OK"

    if ! out="$(bash scripts/ci/test_live_drill_matrix.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ci/test_live_drill_matrix.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_live_drill_matrix\.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ci/test_live_drill_matrix.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ci/test_live_drill_matrix.sh offline tests OK"

    if ! out="$(bash scripts/ci/test_live_crash_fuzz_wiring.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ci/test_live_crash_fuzz_wiring.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_live_crash_fuzz_wiring\.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ci/test_live_crash_fuzz_wiring.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ci/test_live_crash_fuzz_wiring.sh offline tests OK"

    out="$(bash scripts/bench/reproducible_bench.sh --plan --database bench_test --schema w11_bench)"
    if ! grep -q 'no server contacted and no files written' <<< "$out"; then
        echo "FAIL: reproducible_bench.sh --plan did not report offline plan mode" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/bench/reproducible_bench.sh --plan OK"

    out="$(bash scripts/bench/bench_gate.sh --check)"
    if ! grep -q 'check OK (offline' <<< "$out"; then
        echo "FAIL: bench_gate.sh --check did not report offline check OK" >&2
        exit 1
    fi
    out="$(bash scripts/bench/bench_gate.sh --dry-run)"
    if ! grep -q 'no files written, no server started, no Docker run' <<< "$out" ||
        ! grep -q -- '--network none' <<< "$out" ||
        ! grep -q -- '--user postgres' <<< "$out"; then
        echo "FAIL: bench_gate.sh --dry-run did not report bounded Docker plan" >&2
        exit 1
    fi
    if ! out="$(bash scripts/bench/test_bench_gate.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/bench/test_bench_gate.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_bench_gate.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/bench/test_bench_gate.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/bench/bench_gate.sh --check/--dry-run + test_bench_gate.sh offline tests OK"

    bash scripts/release/build_release.sh --help >/dev/null
    echo "script-dry-runs: scripts/release/build_release.sh --help OK"

    if ! out="$(bash scripts/release/test_build_release.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/release/test_build_release.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_build_release\.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/release/test_build_release.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/release/test_build_release.sh offline tests OK"

    bash scripts/release/check_packaged_payload.sh --help >/dev/null
    if ! out="$(bash scripts/release/test_check_packaged_payload.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/release/test_check_packaged_payload.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_check_packaged_payload\.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/release/test_check_packaged_payload.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/release/check_packaged_payload.sh CLI + offline negative tests OK"

    if ! out="$(bash scripts/release/test_assemble_release_assets.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/release/test_assemble_release_assets.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_assemble_release_assets(\.sh)?: OK$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/release/test_assemble_release_assets.sh did not print OK" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/release/test_assemble_release_assets.sh offline tests OK"

    bash scripts/release/smoke_container_image.sh --help >/dev/null
    bash scripts/release/generate_container_sbom.sh --help >/dev/null
    echo "script-dry-runs: container image smoke/SBOM scripts --help OK"

    if ! out="$(bash scripts/release/test_build_container_image.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/release/test_build_container_image.sh failed" >&2
        exit 1
    fi
    if ! grep -q '^test_build_container_image.sh: OK$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/release/test_build_container_image.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/release/test_build_container_image.sh offline tests OK"
    if ! out="$(bash scripts/release/test_container_signing.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/release/test_container_signing.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_container_signing.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/release/test_container_signing.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/release/test_container_signing.sh offline tests OK"

    bash deploy/monitoring/healthcheck.sh --help >/dev/null
    echo "script-dry-runs: deploy/monitoring/healthcheck.sh --help OK"

    if ! out="$(python3 -m unittest discover -s deploy/monitoring/tests -p 'test_*.py' 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: deploy/monitoring/tests unittest failed" >&2
        exit 1
    fi
    if ! grep -q '^OK$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: deploy/monitoring/tests unittest did not print OK" >&2
        exit 1
    fi
    echo "script-dry-runs: deploy/monitoring/tests unittest OK"
    if ! out="$(python3 scripts/ops/test_monitoring_dashboards.py --self-test 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_monitoring_dashboards.py --self-test failed" >&2
        exit 1
    fi
    if ! grep -Eq '^monitoring dashboards self-test: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_monitoring_dashboards.py did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: monitoring dashboard validator self-test OK"
    if ! out="$(python3 scripts/ops/test_memory_views.py 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_memory_views.py failed" >&2
        exit 1
    fi
    if ! grep -q '^memory-views contract: OK' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_memory_views.py did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: memory-broker SQL/Rust contract tests OK"

    if ! out="$(bash scripts/ops/test_observability_live_drill.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_observability_live_drill.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_observability_live_drill.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_observability_live_drill.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_observability_live_drill.sh offline tests OK"

    if ! out="$(bash scripts/ops/test_supervisor_live_drill.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_supervisor_live_drill.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_supervisor_live_drill.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_supervisor_live_drill.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_supervisor_live_drill.sh offline tests OK"

    if ! out="$(bash scripts/ops/test_oom_coredump_drill.sh 2>&1)"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_oom_coredump_drill.sh failed" >&2
        exit 1
    fi
    if ! grep -Eq '^test_oom_coredump_drill.sh: [0-9]+ passed, 0 failed$' <<< "$out"; then
        printf '%s\n' "$out" >&2
        echo "FAIL: scripts/ops/test_oom_coredump_drill.sh did not print its pass summary" >&2
        exit 1
    fi
    echo "script-dry-runs: scripts/ops/test_oom_coredump_drill.sh offline tests OK"

    bash deploy/supervisor/pgrust-supervisor.sh --help >/dev/null
    local tmp
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-supervisor-check.XXXXXX")"
    : > "$tmp/postgres"
    chmod +x "$tmp/postgres"
    mkdir -p "$tmp/data" "$tmp/log" "$tmp/socket" "$tmp/run"
    if ! PGRUST_SKIP_DATA_CHECK=1 PGRUST_ALLOW_LOW_STACK=1 \
        bash deploy/supervisor/pgrust-supervisor.sh --check \
        --bin "$tmp/postgres" --data-dir "$tmp/data" \
        --socket-dir "$tmp/socket" --log-dir "$tmp/log" \
        --artifact-dir "$tmp/log/crash" --pid-file "$tmp/run/supervisor.pid" \
        >"$tmp/check.out" 2>"$tmp/check.err"; then
        cat "$tmp/check.err" >&2
        rm -rf "$tmp"
        echo "FAIL: deploy/supervisor/pgrust-supervisor.sh --check failed" >&2
        exit 1
    fi
    if ! grep -q '^check: OK$' "$tmp/check.out"; then
        cat "$tmp/check.out" >&2
        rm -rf "$tmp"
        echo "FAIL: deploy/supervisor/pgrust-supervisor.sh --check did not print 'check: OK'" >&2
        exit 1
    fi
    rm -rf "$tmp"
    echo "script-dry-runs: deploy/supervisor/pgrust-supervisor.sh --help + --check OK"
}

lane_security_ratchet() {
    require_cmd python3 security-ratchet
    [ -f scripts/ci/security_ratchet.py ] || gap "scripts/ci/security_ratchet.py is missing"
    python3 scripts/ci/security_ratchet.py --self-test
    python3 scripts/ci/security_ratchet.py --check
}

lane_doc_paths() {
    require_cmd python3 doc-paths
    [ -f scripts/ci/check_doc_paths.py ] || gap "scripts/ci/check_doc_paths.py is missing"
    [ -f scripts/ci/doc_path_allowlist.txt ] || gap "scripts/ci/doc_path_allowlist.txt is missing"
    python3 scripts/ci/check_doc_paths.py --root "$ROOT"
}

lane_concurrency_models() {
    require_cmd cargo concurrency-models
    require_cmd bash concurrency-models
    [ -f scripts/ci/concurrency-quality-gates.sh ] || gap "scripts/ci/concurrency-quality-gates.sh is missing"
    bash scripts/ci/concurrency-quality-gates.sh --self-test
    bash scripts/ci/concurrency-quality-gates.sh --lanes loom,shuttle
}

lane_isolation_overlay() {
    [ -d regress/isolation-overlay/specs ] || gap "regress/isolation-overlay/specs is missing"
    [ -d regress/isolation-overlay/expected ] || gap "regress/isolation-overlay/expected is missing"
    [ -f regress/isolation-overlay/schedule.extra ] || gap "regress/isolation-overlay/schedule.extra is missing"
    specs="$(find regress/isolation-overlay/specs -maxdepth 1 -type f -name '*.spec' | wc -l | tr -d '[:space:]')"
    outs="$(find regress/isolation-overlay/expected -maxdepth 1 -type f -name '*.out' | wc -l | tr -d '[:space:]')"
    echo "GAP: regress/isolation-overlay offline lane is data-only (${specs} specs, ${outs} expected outputs, schedule.extra present)." >&2
    echo "GAP: live runner scripts/regress/run-isolation-overlay.sh exists and is wired into .github/workflows/linux-regress.yml, but it needs PG18 headers/tools and a built pgrust artifact." >&2
    echo "GAP: scripts/pg-regress-fast.sh referenced by scripts/pg-reference/README.md is absent; this offline lane is NOT verified." >&2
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
        "crates/README.md" \
        "script-lint" \
        "script-dry-runs" \
        "doc-paths" \
        "live pgrust drills" \
        "workspace-tests-full" \
        "sanitizers.sh" \
        "live-drill-matrix.sh" \
        "crash-simulator/fuzzgen live"; do
        if ! grep -Fq -- "$token" "$doc"; then
            echo "FAIL: $doc does not mention required gap token: $token" >&2
            missing=1
        fi
    done
    [ "$missing" -eq 0 ] || exit 1
    cat <<'EOF'
NOT A PASS — tracked verification gaps (docs/production/verification-gaps.md):
  - regress/isolation-overlay: offline lane data-only (444 specs / 407 expected); live runner wired in linux-regress.yml -> --lane isolation-overlay exits 78
  - proofs ledger completeness: repaired (0 duplicates / 0 unexplained extras); gate via --lane proofs-ledger
  - proofs full suite: serial 6 GiB protocol; per-commit rows alone have 15,695.7s (~4.36h) documented known time + 95 "?" rows
  - proofs harness-name check: needs `cargo kani list` across 75 families (compiles every family)
  - crash-simulator/fuzzgen live-server modes: need a DUT or two servers; nightly runs only offline tests, profile CLI, and sitediff dry-run; explicit live GAP job scripts/ci/live-crash-fuzz-modes.sh exits 78
  - W204 workspace-tests-full + sanitizers lanes/nightly shard+matrix jobs are locally dry-run/actionlint-validated only; hosted Actions disabled (HTTP 422), and x86_64+arm64 live drill matrix upgrade/backup/soak execution remains explicit GAP
  - live pgrust drills: ops/replication/soak/bench/healthcheck/supervisor scripts are linted and dry-run smoke-tested in nightly (plus offline test_pitr_drill.sh/test_replication_drills.sh/test_ha_quorum_report.py/test_netns_partition_report.py/test_ha_auto_failover_report.py/test_walgen_fault_shim.sh/test_walgen_fault_repair_drill.sh/test_filesystem_fault_drill.sh); nightly native-pg18-drills runs native PG18 reference paths only; experimental gated self-PITR/replication/HA/WALGEN fault+repair drills are wired in weekly experimental-live-drills.yml (not a production/PR gate; hosted run pending); the W161 privileged loop/dm/ext4 filesystem fault drill is locally validated in privileged Docker, its offline tests are wired here and in the experimental walgen job, and its live privileged-Docker job is not wired
  - missing referenced docs/scripts: scripts/pg-regress-fast.sh, docs/verification/, notes/, crates/context/, proofs/TRIAGE.md, etc.; doc-path drift is gated by `doc-paths` with intentional documented-absent entries in scripts/ci/doc_path_allowlist.txt
  - scripts/check.sh is present as a shim over scripts/ci/verify-all.sh (no duplicate lane logic)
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
            workspace-tests-full) lane_workspace_tests_full ;;
            sanitizers)        lane_sanitizers ;;
            isolation-overlay) lane_isolation_overlay ;;
            gaps)              lane_gaps ;;
            script-lint)       lane_script_lint ;;
            script-dry-runs)   lane_script_dry_runs ;;
            security-ratchet)  lane_security_ratchet ;;
            doc-paths)         lane_doc_paths ;;
            concurrency-models) lane_concurrency_models ;;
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
