#!/usr/bin/env bash
# check_action_pins.sh — audit GitHub Actions `uses:` references for full
# commit-SHA pinning (supply-chain hardening gate/report).
#
# By default report-only (prints unpinned references); --strict exits 1 if any
# non-local `uses:` reference is not pinned to a 40-hex commit SHA. Local
# `./path` actions and reusable workflows are allowed; `docker://` refs are
# reported as unpinned unless digest-pinned by @sha256. Never modifies files.
#
# Exit status: 0 clean/report-only, 1 --strict violation or error, 2 usage.
set -euo pipefail

export LC_ALL=C
SCRIPT_NAME="$(basename "$0")"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
STRICT=0
CHECK_ONLY=0
JSON=0

usage() {
    cat <<'EOF'
usage: scripts/release/check_action_pins.sh [options]

Options:
  --root DIR    Repository root (default: auto from script path)
  --strict      Exit 1 if any non-local uses: reference is not SHA/digest pinned
  --check       Print a summary only (no per-line report); implies exit 0 unless
                --strict is also given
  --json        Print a JSON report ({"unpinned":[...],"pinned":N})
  -h, --help    Show help

Consider local `./path` references always allowed. A pinned reference is
`owner/repo@<40 hex>` (case-insensitive) or a `docker://...@sha256:<64 hex>`.
EOF
}

die() { printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 1; }
usage_error() { printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 2; }

while [ $# -gt 0 ]; do
    case "$1" in
        --root) [ $# -ge 2 ] || usage_error "--root needs a value"; ROOT=$2; shift 2 ;;
        --root=*) ROOT=${1#*=}; shift ;;
        --strict) STRICT=1; shift ;;
        --check) CHECK_ONLY=1; shift ;;
        --json) JSON=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage_error "unknown option '$1' (try --help)" ;;
    esac
done
[ -d "$ROOT/.github/workflows" ] || die "workflows directory not found: $ROOT/.github/workflows"
ROOT=$(cd "$ROOT" && pwd -P)

unpinned=()
pinned=0
local_refs=0
total=0

files=()
while IFS= read -r f; do
    [ -n "$f" ] && files+=("$f")
done < <(find "$ROOT/.github/workflows" -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' \) | LC_ALL=C sort)
[ "${#files[@]}" -gt 0 ] || die "no workflow files found under $ROOT/.github/workflows"

for file in "${files[@]}"; do
    rel=${file#"$ROOT"/}
    lineno=0
    while IFS= read -r line || [ -n "$line" ]; do
        lineno=$((lineno + 1))
        # Match `- uses:` or `uses:` lines, stripping surrounding whitespace.
        stripped=${line#"${line%%[![:space:]]*}"}
        stripped=${stripped#- }
        stripped=${stripped#"${stripped%%[![:space:]]*}"}
        case "$stripped" in
            uses:*) ;;
            *) continue ;;
        esac
        ref=${stripped#uses:}
        ref=${ref#"${ref%%[![:space:]]*}"}
        ref=${ref%%#*}
        # strip trailing whitespace and optional quotes
        ref=${ref%"${ref##*[![:space:]]}"}
        ref=${ref#\"}; ref=${ref%\"}
        ref=${ref#\'}; ref=${ref%\'}
        [ -n "$ref" ] || continue
        total=$((total + 1))
        case "$ref" in
            ./*)
                local_refs=$((local_refs + 1))
                continue
                ;;
            docker://*)
                if grep -Eq '@sha256:[0-9a-fA-F]{64}$' <<< "$ref"; then
                    pinned=$((pinned + 1))
                else
                    unpinned+=("$rel:$lineno: $ref")
                fi
                ;;
            *@*)
                if grep -Eq '@[0-9a-fA-F]{40}$' <<< "$ref"; then
                    pinned=$((pinned + 1))
                else
                    unpinned+=("$rel:$lineno: $ref")
                fi
                ;;
            *)
                unpinned+=("$rel:$lineno: $ref")
                ;;
        esac
    done < "$file"
done

if [ "$JSON" -eq 1 ]; then
    {
        printf '{"total":%d,"pinned":%d,"local":%d,"unpinned":[' "$total" "$pinned" "$local_refs"
        first=1
        for u in "${unpinned[@]}"; do
            if [ "$first" -eq 1 ]; then first=0; else printf ','; fi
            esc=${u//\\/\\\\}; esc=${esc//\"/\\\"}
            printf '"%s"' "$esc"
        done
        printf ']}\n'
    }
elif [ "$CHECK_ONLY" -eq 1 ]; then
    printf '%s: total=%d pinned=%d local=%d unpinned=%d\n' "$SCRIPT_NAME" "$total" "$pinned" "$local_refs" "${#unpinned[@]}"
else
    printf '%s: total=%d pinned=%d local=%d unpinned=%d\n' "$SCRIPT_NAME" "$total" "$pinned" "$local_refs" "${#unpinned[@]}"
    for u in "${unpinned[@]}"; do
        printf 'UNPINNED %s\n' "$u"
    done
fi

if [ "$STRICT" -eq 1 ] && [ "${#unpinned[@]}" -gt 0 ]; then
    printf '%s: error: %d unpinned action reference(s) found (use --json for details)\n' "$SCRIPT_NAME" "${#unpinned[@]}" >&2
    exit 1
fi
exit 0
