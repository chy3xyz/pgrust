#!/usr/bin/env bash
# Thin launcher for deploy/monitoring/pgrust_metrics_watcher.py.
# Keeps the daemon/one-shot interface available as pgrust_metrics_watcher.sh
# while the Python 3 stdlib implementation lives beside it.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PY_SCRIPT="${SCRIPT_DIR}/pgrust_metrics_watcher.py"

if ! command -v python3 >/dev/null 2>&1; then
  printf '%s: error: python3 not found in PATH\n' "${0##*/}" >&2
  exit 127
fi

if [[ ! -r "$PY_SCRIPT" ]]; then
  printf '%s: error: missing %s\n' "${0##*/}" "$PY_SCRIPT" >&2
  exit 1
fi

exec python3 "$PY_SCRIPT" "$@"
