#!/usr/bin/env bash
# check_packaged_payload.sh — standalone audit of an extracted pgrust release
# tarball's operator payload (W264). Repo-only helper: scripts/release is not
# included in release tarballs.
#
# Runs readonly checks against an extracted release tree: packaged layout and
# payload counts, SHA256SUMS, HA unit Documentation=, relative markdown links
# under docs/runbooks and deploy, all packaged shell test suites, and the
# explicit repo-only SKIP behavior of source-dependent Python checks.
#
# Usage: scripts/release/check_packaged_payload.sh --root DIR [--skip-shell-suites] [--help]
# Exit status: 0 all checks passed, 1 check/audit failure, 2 usage error.

set -euo pipefail

export LC_ALL=C
export TZ=UTC

SCRIPT_NAME="$(basename "$0")"
PASS=0
FAIL=0

usage() {
    cat <<'USAGE_EOF'
usage: scripts/release/check_packaged_payload.sh --root DIR [--skip-shell-suites] [--help]

Audit an extracted pgrust release tarball root (the directory containing
BUILD_INFO.json and bin/postgres) for operator-payload standalone behavior:
layout/payload file counts, in-tarball SHA256SUMS, packaged HA unit
Documentation=, relative markdown links in docs/runbooks and deploy, all 29
packaged scripts/ops/test_*.sh shell test suites, and the explicit repo-only
SKIP results of the packaged Python contract tests. --skip-shell-suites skips
executing the 29 shell test suites (static checks and Python checks still run).

Requires bash, python3, find, and sha256sum or shasum. Read-only: no repository
or extracted-tree files are modified; temporary files go under TMPDIR.
Exit status: 0 pass, 1 audit failure, 2 usage error.
USAGE_EOF
}

ok() {
    PASS=$((PASS + 1))
    printf 'PASS: %s\n' "$1"
}

bad() {
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n' "$1" >&2
}

die_usage() {
    printf '%s: error: %s (try --help)\n' "$SCRIPT_NAME" "$1" >&2
    exit 2
}

ROOT=""
SKIP_SHELL_SUITES=0
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --root)
            [ $# -ge 2 ] || die_usage "--root requires a directory argument"
            ROOT="$2"
            shift 2
            ;;
        --root=*)
            ROOT="${1#--root=}"
            shift
            ;;
        --skip-shell-suites)
            SKIP_SHELL_SUITES=1
            shift
            ;;
        *)
            die_usage "unknown argument: $1"
            ;;
    esac
done

[ -n "$ROOT" ] || die_usage "missing required --root DIR"
[ -d "$ROOT" ] || die_usage "root directory not found: $ROOT"
ROOT="$(cd "$ROOT" && pwd -P)"

for tool in python3 find wc; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        printf '%s: error: required tool not found: %s\n' "$SCRIPT_NAME" "$tool" >&2
        exit 1
    fi
done
SHA_CMD=""
if command -v sha256sum >/dev/null 2>&1; then
    SHA_CMD="sha256sum"
elif command -v shasum >/dev/null 2>&1; then
    SHA_CMD="shasum"
else
    printf '%s: error: need sha256sum or shasum\n' "$SCRIPT_NAME" >&2
    exit 1
fi

if [ -f "$ROOT/BUILD_INFO.json" ] && [ -f "$ROOT/bin/postgres" ] && [ ! -f "$ROOT/Cargo.toml" ]; then
    ok "packaged layout (BUILD_INFO.json and bin/postgres present, no Cargo.toml)"
else
    bad "not a packaged layout root: $ROOT (need BUILD_INFO.json + bin/postgres, no Cargo.toml)"
    printf '%s: %d passed, %d failed\n' "$SCRIPT_NAME" "$PASS" "$FAIL" >&2
    exit 1
fi

if [ -f "$ROOT/SHA256SUMS" ]; then
    if [ "$SHA_CMD" = "sha256sum" ]; then
        if (cd "$ROOT" && sha256sum -c SHA256SUMS >/dev/null 2>&1); then
            ok "in-tarball SHA256SUMS verifies"
        else
            bad "in-tarball SHA256SUMS verification failed"
        fi
    else
        if (cd "$ROOT" && shasum -a 256 -c SHA256SUMS >/dev/null 2>&1); then
            ok "in-tarball SHA256SUMS verifies"
        else
            bad "in-tarball SHA256SUMS verification failed"
        fi
    fi
else
    bad "missing SHA256SUMS"
fi

for spec in "deploy:43" "docs/runbooks:7" "scripts/ops:74"; do
    rel="${spec%:*}"
    want="${spec#*:}"
    if [ -d "$ROOT/$rel" ]; then
        got="$(find "$ROOT/$rel" -type f | wc -l | tr -d ' ')"
        if [ "$got" = "$want" ]; then
            ok "payload file count: $rel ($got files)"
        else
            bad "payload file count: $rel expected $want, got $got"
        fi
    else
        bad "missing payload directory: $rel"
    fi
done

ha_unit="$ROOT/deploy/ha/pgrust-ha.service"
ha_docs="$(grep '^Documentation=' "$ha_unit" 2>/dev/null || true)"
if [ "$ha_docs" = "Documentation=file:/opt/pgrust/docs/runbooks/ha-production-deployment.md" ]; then
    ok "packaged HA unit Documentation= only references the packaged runbook"
else
    bad "packaged HA unit Documentation= mismatch: ${ha_docs:-<none>}"
fi

if python3 - "$ROOT" <<'PY'
import os
import re
import sys

root = os.path.realpath(sys.argv[1])
broken = []
for sub in ("docs/runbooks", "deploy"):
    subdir = os.path.join(root, sub)
    if not os.path.isdir(subdir):
        continue
    for base, dirs, files in os.walk(subdir):
        dirs.sort()
        for fn in sorted(files):
            if not fn.endswith(".md"):
                continue
            path = os.path.join(base, fn)
            try:
                text = open(path, encoding="utf-8").read()
            except OSError as exc:
                broken.append((os.path.relpath(path, root), "unreadable: %s" % exc))
                continue
            for match in re.finditer(r"!?\[[^\]]*\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)", text):
                target = match.group(1).strip()
                if target.startswith(("http://", "https://", "#", "mailto:")):
                    continue
                rel = target.split("#", 1)[0].split("?", 1)[0]
                if not rel:
                    continue
                dest = os.path.realpath(os.path.normpath(os.path.join(base, rel)))
                try:
                    inside = os.path.commonpath([root, dest]) == root
                except ValueError:
                    inside = False
                if not inside or not os.path.exists(dest):
                    broken.append((os.path.relpath(path, root), target))
for doc, target in broken[:20]:
    print("broken packaged markdown link: %s -> %s" % (doc, target), file=sys.stderr)
if broken:
    print("total broken packaged markdown links: %d" % len(broken), file=sys.stderr)
    sys.exit(1)
sys.exit(0)
PY
then
    ok "packaged docs/runbooks and deploy markdown relative links resolve inside tarball"
else
    bad "packaged docs/runbooks and deploy markdown links are broken or escape the tarball"
fi

TMP_AUDIT="$(mktemp -d "${TMPDIR:-/tmp}/check-packaged-payload.XXXXXX")"
# shellcheck disable=SC2329
# Invoked indirectly via trap below.
cleanup() {
    rm -rf "$TMP_AUDIT"
}
trap cleanup EXIT INT TERM

shell_total=0
for f in "$ROOT"/scripts/ops/test_*.sh; do
    [ -f "$f" ] || continue
    base="${f##*/}"
    [ "$base" = "test_offsite_worm_fixture_provider.sh" ] && continue
    shell_total=$((shell_total + 1))
done
if [ "$shell_total" -eq 29 ]; then
    ok "packaged scripts/ops shell test suite count is 29"
else
    bad "packaged scripts/ops shell test suite count expected 29, got $shell_total"
fi

if [ "$SKIP_SHELL_SUITES" -eq 1 ]; then
    printf 'NOTE: packaged shell test suites skipped (--skip-shell-suites)\n'
else
    for f in "$ROOT"/scripts/ops/test_*.sh; do
        [ -f "$f" ] || continue
        base="${f##*/}"
        [ "$base" = "test_offsite_worm_fixture_provider.sh" ] && continue
        rc=0
        (cd "$ROOT" && bash "$f") >"$TMP_AUDIT/shell.out" 2>&1 || rc=$?
        if [ "$rc" -eq 0 ]; then
            ok "packaged shell test suite $base"
        else
            bad "packaged shell test suite $base (exit $rc)"
            tail -30 "$TMP_AUDIT/shell.out" >&2 || true
        fi
    done
fi

rc=0
mem_out="$(cd "$ROOT" && python3 scripts/ops/test_memory_views.py 2>&1)" || rc=$?
if [ "$rc" -eq 77 ] && grep -q '^memory-views contract: SKIP (repo-only source inputs absent from packaged tarball:' <<<"$mem_out"; then
    ok "packaged test_memory_views.py emits repo-only SKIP (exit 77)"
else
    bad "packaged test_memory_views.py expected repo-only SKIP exit 77, got exit $rc: $mem_out"
fi

rc=0
dash_out="$(cd "$ROOT" && python3 scripts/ops/test_monitoring_dashboards.py --json 2>&1)" || rc=$?
if [ "$rc" -eq 77 ] && printf '%s\n' "$dash_out" | python3 -c '
import json
import sys

try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
missing = data.get("missing")
ok = (
    data.get("status") == "SKIP"
    and data.get("reason") == "repo-only native metric source absent from packaged tarball"
    and isinstance(missing, list)
    and "crates/backend/postmaster/instaux/src/metrics.rs" in missing
)
sys.exit(0 if ok else 1)
'; then
    ok "packaged test_monitoring_dashboards.py --json reports repo-only SKIP (exit 77)"
else
    bad "packaged test_monitoring_dashboards.py --json expected SKIP exit 77, got exit $rc: $dash_out"
fi

rc=0
self_out="$(cd "$ROOT" && python3 scripts/ops/test_monitoring_dashboards.py --self-test 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] && grep -Eq '^monitoring dashboards self-test: [0-9]+ passed, 0 failed$' <<<"$self_out"; then
    ok "packaged test_monitoring_dashboards.py --self-test passes"
else
    bad "packaged test_monitoring_dashboards.py --self-test failed (exit $rc): $self_out"
fi

rc=0
(cd "$ROOT" && python3 -m unittest discover -s deploy/monitoring/tests -p 'test_*.py' -v) >"$TMP_AUDIT/unittest.out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && grep -q '^OK (skipped=1)$' "$TMP_AUDIT/unittest.out"; then
    ok "packaged deploy/monitoring unittest suite passes with repo-only skip (skipped=1)"
else
    bad "packaged deploy/monitoring unittest suite failed or skip count changed (exit $rc)"
    tail -30 "$TMP_AUDIT/unittest.out" >&2 || true
fi

if [ "$FAIL" -eq 0 ]; then
    printf '%s: %d passed, 0 failed\n' "$SCRIPT_NAME" "$PASS"
    exit 0
fi
printf '%s: %d passed, %d failed\n' "$SCRIPT_NAME" "$PASS" "$FAIL" >&2
exit 1
