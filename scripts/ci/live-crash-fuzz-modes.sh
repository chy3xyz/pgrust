#!/usr/bin/env bash
# live-crash-fuzz-modes.sh — offline wiring scaffold for crash-simulator/fuzzgen
# live modes. Live modes are intentionally NOT wired and fail closed (exit 78)
# rather than pretending to run:
#   - crash-simulator live campaign needs a running pgrust DUT (simharness
#     run/campaign/replay); no live orchestration script exists in this tree.
#   - fuzzgen sitediff live needs two live servers and the absent cell
#     provisioner scripts/sitediff-cell.sh; only smoke --dry-run is offline.
#
# Offline gates remain scripts/ci/verify-all.sh --lane crash-simulator and
# --lane fuzzgen (wired in .github/workflows/nightly.yml).
#
# Bash 3.2+ compatible.
# Exit codes: 0 --plan/--dry-run/--check/--list, 1 check failure, 2 usage,
#             78 explicit live-mode GAP.

set -euo pipefail
umask 022

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
ROOT=$(cd "$SCRIPT_DIR/../.." && pwd -P)

EX_GAP=78

MODE=""
LIVE_MODE=""

usage() {
    cat <<'EOF'
Usage: live-crash-fuzz-modes.sh [options]

Options:
  --plan, --dry-run   Print the offline crash-simulator/fuzzgen lanes and the
                      explicit live-mode GAP lines; runs no cargo/server.
  --check             Offline check that offline assets, verify-all lanes,
                      nightly workflow wiring, and documented gap text exist;
                      live provisioner scripts must be absent (explicit GAP).
  --live MODE         Fail closed (exit 78) for live mode: crash-simulator or
                      fuzzgen. Never fakes a live run.
  --list              List offline lanes and live-mode gaps.
  -h, --help          Show this help and exit 0.

Offline lanes (wired in verify-all.sh and nightly.yml):
  crash-simulator     cd crash-simulator && cargo test --locked;
                      simharness validate-profile profiles/default.json
  fuzzgen             cargo test -p fuzzgen --locked;
                      sitediff smoke --dry-run (offline fixture)

Explicit live-mode GAPs:
  crash-simulator live campaign (needs DUT; no live orchestration script)
  fuzzgen sitediff live cell (needs scripts/sitediff-cell.sh + two servers)
EOF
}

gap() {
    echo "GAP: $*" >&2
    exit "$EX_GAP"
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf "Try '%s --help'.\n" "$SCRIPT_NAME" >&2
    exit 2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --plan|--dry-run)
            MODE="plan"
            shift
            ;;
        --check)
            MODE="check"
            shift
            ;;
        --list)
            MODE="list"
            shift
            ;;
        --live)
            [ "$#" -ge 2 ] || usage_error "--live requires crash-simulator or fuzzgen"
            MODE="live"
            LIVE_MODE="$2"
            shift 2
            ;;
        *)
            usage_error "unknown or unexpected argument '$1'"
            ;;
    esac
done

[ -n "$MODE" ] || { usage >&2; exit 2; }

print_plan() {
    cat <<'EOF'
crash/fuzz offline plan (no cargo/server run):
  offline lane: scripts/ci/verify-all.sh --lane crash-simulator
  offline lane: scripts/ci/verify-all.sh --lane fuzzgen
  live GAP: crash-simulator live campaign requires a DUT and has no live orchestration script (exit 78)
  live GAP: fuzzgen sitediff live requires scripts/sitediff-cell.sh (absent) and two live servers (exit 78)
  note: hosted Actions are disabled (HTTP 422); offline lanes are wired in .github/workflows/nightly.yml, no hosted run claimed
EOF
}

case "$MODE" in
    list)
        cat <<'EOF'
crash-simulator [offline gate]: cargo test --locked + simharness validate-profile profiles/default.json
fuzzgen         [offline gate]: cargo test -p fuzzgen --locked + sitediff smoke --dry-run
crash-simulator-live [GAP, exit 78]: needs DUT; no live orchestration script
fuzzgen-live         [GAP, exit 78]: needs scripts/sitediff-cell.sh + two live servers
EOF
        exit 0
        ;;
    plan)
        print_plan
        exit 0
        ;;
    check)
        missing=0
        for f in \
            crash-simulator/Cargo.toml \
            crash-simulator/profiles/default.json \
            crates/bin/fuzzgen/Cargo.toml \
            crates/bin/fuzzgen/src/bin/sitediff.rs \
            scripts/ci/verify-all.sh \
            .github/workflows/nightly.yml \
            docs/production/verification-gaps.md; do
            if [ ! -f "$ROOT/$f" ]; then
                echo "FAIL: missing required offline/live-gap asset: $f" >&2
                missing=1
            fi
        done
        [ "$missing" -eq 0 ] || exit 1

        if [ -e "$ROOT/scripts/sitediff-cell.sh" ]; then
            echo "FAIL: scripts/sitediff-cell.sh now exists; live fuzzgen wiring scaffold must be revisited (no fake live claim)" >&2
            exit 1
        fi
        if ! grep -q '^  crash-simulator:' "$ROOT/.github/workflows/nightly.yml" ||
           ! grep -q '^  fuzzgen:' "$ROOT/.github/workflows/nightly.yml"; then
            echo "FAIL: nightly.yml missing crash-simulator/fuzzgen offline jobs" >&2
            exit 1
        fi
        if ! grep -Fq -- '--lane crash-simulator' "$ROOT/.github/workflows/nightly.yml" ||
           ! grep -Fq -- '--lane fuzzgen' "$ROOT/.github/workflows/nightly.yml"; then
            echo "FAIL: nightly.yml does not invoke verify-all offline crash-simulator/fuzzgen lanes" >&2
            exit 1
        fi
        for token in \
            'crash-simulator/fuzzgen live' \
            'sitediff-cell.sh' \
            'live-server'; do
            if ! grep -Fq -- "$token" "$ROOT/docs/production/verification-gaps.md"; then
                echo "FAIL: verification-gaps.md missing documented crash/fuzz live-gap token: $token" >&2
                exit 1
            fi
        done
        echo "live-crash-fuzz-modes: check OK (offline assets + nightly offline lanes + documented live GAP; not a live run)"
        exit 0
        ;;
    live)
        case "$LIVE_MODE" in
            crash-simulator)
                gap "crash-simulator live campaign is not wired: simharness run/campaign requires a live pgrust DUT and no live orchestration script exists; use offline lane scripts/ci/verify-all.sh --lane crash-simulator"
                ;;
            fuzzgen)
                gap "fuzzgen sitediff live is not wired: needs scripts/sitediff-cell.sh (absent) and two live servers; use offline lane scripts/ci/verify-all.sh --lane fuzzgen (tests + sitediff smoke --dry-run)"
                ;;
            *)
                usage_error "--live mode must be crash-simulator or fuzzgen (got '$LIVE_MODE')"
                ;;
        esac
        ;;
esac
