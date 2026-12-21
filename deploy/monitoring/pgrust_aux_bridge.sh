#!/usr/bin/env bash
# Thin launcher for deploy/monitoring/pgrust_aux_bridge.py.
# Keeps the mTLS instance_aux /v1/status bridge available as
# pgrust_aux_bridge.sh while the Python 3 stdlib implementation lives beside it.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PY_SCRIPT="${SCRIPT_DIR}/pgrust_aux_bridge.py"

if ! command -v python3 >/dev/null 2>&1; then
  printf '%s: error: python3 not found in PATH\n' "${0##*/}" >&2
  exit 127
fi

if [[ ! -r "$PY_SCRIPT" ]]; then
  printf '%s: error: missing %s\n' "${0##*/}" "$PY_SCRIPT" >&2
  exit 1
fi

exec python3 "$PY_SCRIPT" "$@"
