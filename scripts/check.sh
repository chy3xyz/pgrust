#!/usr/bin/env bash
# check.sh — conventional top-level entry point for local verification.
#
# Thin shim over scripts/ci/verify-all.sh; all lane definitions and execution
# live there (single source of truth, mirrored by .github/workflows/nightly.yml
# and documented in docs/production/verification-gaps.md).
#
# Usage:
#   scripts/check.sh --help
#   scripts/check.sh --list
#   scripts/check.sh --lane <name>
#
# With no arguments, prints this help plus the lane list and exits 0 without
# running any lane. Any other arguments are forwarded verbatim to
# scripts/ci/verify-all.sh (including its exit codes, e.g. 78 for a GAP).
#
# Compatible with macOS bash 3.2 and Linux bash.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERIFY_ALL="$ROOT/scripts/ci/verify-all.sh"

if [ ! -f "$VERIFY_ALL" ]; then
    echo "check.sh: missing delegate: $VERIFY_ALL" >&2
    exit 1
fi

usage() {
    cat <<'EOF'
usage:
  scripts/check.sh --help
  scripts/check.sh --list
  scripts/check.sh --lane <name>

Conventional top-level alias for scripts/ci/verify-all.sh (this script adds
no verification logic of its own).

  --help          show this help plus verify-all's lane/exit-code help
  --list          list verification lanes (delegates to verify-all --list)
  --lane <name>   run one lane (delegates to verify-all --lane <name>)
  no arguments    show this help plus the lane list; runs nothing, exits 0

Extra arguments after --lane are forwarded unchanged to verify-all.sh.
Delegated lanes may exit 0 (passed), 1 (failed), 2 (usage), or 78 (GAP:
missing tool or documented verification gap; never a pass). See
scripts/ci/verify-all.sh --help and docs/production/verification-gaps.md.
EOF
}

if [ "$#" -eq 0 ]; then
    usage
    echo
    exec bash "$VERIFY_ALL" --list
fi

case "$1" in
    -h|--help)
        usage
        echo
        exec bash "$VERIFY_ALL" --help
        ;;
    *)
        exec bash "$VERIFY_ALL" "$@"
        ;;
esac
