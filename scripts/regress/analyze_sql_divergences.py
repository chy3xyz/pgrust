#!/usr/bin/env python3
"""Deterministic semantic classifier for the Linux SQL regression divergences.

This is an *evidence classifier*, not a replacement for the policy gate in
scripts/ci/linux-full-regress.sh. It never edits expected outputs or test SQL.
It reads the raw pg_regress artifacts produced by the W49 nine-batch selection:

  <artifacts>/sql/<batch>/regression.diffs
  <artifacts>/sql/<batch>/results/<test>.out
  <repo>/crates/postgres-18.6-reference/src/test/regress/expected/<test>.out

and classifies every changed pg_regress hunk. Known, narrow divergences are
accepted only when the actual result is semantically equivalent (or matches the
documented plan-dependent/architectural delta). Any value difference, missing
or extra row, unexpected ERROR/FATAL/PANIC, unknown failing test, or hunk that
cannot be mapped to a classified output block fails closed (exit 1).

Per-test statuses:
  result-equivalent            expected and actual outputs match exactly
  tie-order                    only tie-group / unordered row-order changes
  plan-shape                   EXPLAIN shape changes (+ verified unordered rows)
  plan-dependent-architectural explicit aggregates balk and/or sysviews
                               Caller tuples architectural delta; other results
                               verified identical
  mismatch                     real result mismatch or unclassified hunk

The script uses only the Python 3 standard library. Expected outputs and SQL
files are treated as read-only inputs.
"""

from __future__ import annotations

import argparse
import difflib
import hashlib
import json
import math
import os
import re
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Sequence, Tuple

KNOWN_DIVERGENCES: Tuple[str, ...] = (
    "inet",
    "geometry",
    "create_index",
    "updatable_views",
    "select_distinct",
    "select_distinct_on",
    "subselect",
    "union",
    "join",
    "aggregates",
    "portals",
    "btree_index",
    "sysviews",
)

TIE_UNORDERED_TESTS = frozenset(
    {"inet", "geometry", "create_index", "updatable_views"}
)
PLANNER_TESTS = frozenset(
    {
        "select_distinct",
        "select_distinct_on",
        "subselect",
        "union",
        "join",
        "portals",
        "btree_index",
    }
)

EXPECTED_SUBDIR = Path("crates/postgres-18.6-reference/src/test/regress/expected")

# Diff output labels (also used in the JSON hunk classifications).
LABEL_EXPLAIN = "explain-shape"
LABEL_TIE = "tie-order"
LABEL_UNORDERED = "unordered-order"
LABEL_BALK = "plan-dependent-balk"
LABEL_SYSVIEWS = "sysviews-caller-tuples"
LABEL_MISMATCH = "result-mismatch"
LABEL_UNCLASSIFIED = "unclassified"

STATUS_EQUIVALENT = "result-equivalent"
STATUS_TIE = "tie-order"
STATUS_PLAN = "plan-shape"
STATUS_ARCH = "plan-dependent-architectural"
STATUS_MISMATCH = "mismatch"

REGISTER_SCHEMA = "pgrust-sql-divergence-register/v1"
VALID_STATUSES = (
    STATUS_EQUIVALENT,
    STATUS_TIE,
    STATUS_PLAN,
    STATUS_ARCH,
    STATUS_MISMATCH,
)
VALID_ATOMIC_LABELS = frozenset(
    {LABEL_EXPLAIN, LABEL_TIE, LABEL_UNORDERED, LABEL_BALK, LABEL_SYSVIEWS}
)


class RegisterError(Exception):
    """Malformed or inconsistent SQL divergence register."""


def load_register(path: Path) -> dict:
    """Load and validate a pgrust-sql-divergence-register/v1 JSON file."""
    try:
        raw = path.read_text(encoding="utf-8")
    except OSError as exc:
        raise RegisterError(f"cannot read register {path}: {exc}") from exc
    try:
        doc = json.loads(raw)
    except ValueError as exc:
        raise RegisterError(f"register {path} is not valid JSON: {exc}") from exc
    if not isinstance(doc, dict) or doc.get("schema") != REGISTER_SCHEMA:
        raise RegisterError(
            f"register {path}: schema must be {REGISTER_SCHEMA!r}"
        )
    ratification = doc.get("ratification")
    if not isinstance(ratification, dict):
        raise RegisterError(f"register {path}: missing ratification object")
    for key in ("date", "owner", "basis"):
        if not isinstance(ratification.get(key), str) or not ratification[key].strip():
            raise RegisterError(f"register {path}: ratification.{key} must be a non-empty string")
    entries = doc.get("entries")
    if not isinstance(entries, list) or not entries:
        raise RegisterError(f"register {path}: entries must be a non-empty list")
    seen = set()
    for idx, entry in enumerate(entries):
        where = f"register {path}: entries[{idx}]"
        if not isinstance(entry, dict):
            raise RegisterError(f"{where} must be an object")
        for key in ("test", "category", "disposition", "expected_status", "scope", "reopen_trigger"):
            if not isinstance(entry.get(key), str) or not entry[key].strip():
                raise RegisterError(f"{where}.{key} must be a non-empty string")
        test = entry["test"]
        if not re.fullmatch(r"[a-z0-9_]+", test):
            raise RegisterError(f"{where}.test has invalid identifier {test!r}")
        if test in seen:
            raise RegisterError(f"{where}.test duplicate entry {test!r}")
        seen.add(test)
        if entry["expected_status"] not in VALID_STATUSES or entry["expected_status"] == STATUS_EQUIVALENT:
            raise RegisterError(
                f"{where}.expected_status must be a non-equivalent status, got {entry['expected_status']!r}"
            )
        labels = entry.get("allowed_labels")
        if not isinstance(labels, list) or not labels:
            raise RegisterError(f"{where}.allowed_labels must be a non-empty list")
        for label in labels:
            if not isinstance(label, str) or label not in VALID_ATOMIC_LABELS:
                raise RegisterError(f"{where}.allowed_labels has invalid label {label!r}")
        max_hunks = entry.get("max_hunks")
        if not isinstance(max_hunks, int) or isinstance(max_hunks, bool) or max_hunks < 1:
            raise RegisterError(f"{where}.max_hunks must be a positive integer")
    return doc

SEPARATOR_RE = re.compile(r"^[-+]+$")
ROW_COUNT_RE = re.compile(r"^\((\d+) rows?\)\s*$")
HUNK_RE = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@(.*)$")
DIAG_START_RE = re.compile(
    r"^(?:ERROR|FATAL|PANIC|WARNING|NOTICE|INFO|DETAIL|HINT|QUERY|CONTEXT|LINE \d+):"
)
CARET_RE = re.compile(r"^\s*\^\s*$")
ADDED_ERROR_RE = re.compile(
    r"(?:^|\s)(?:ERROR|FATAL|PANIC):|(?:^|\s)panic\b|leader_tls|gravity: refused"
)


# ---------------------------------------------------------------------------
# Small utilities
# ---------------------------------------------------------------------------


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def sha256_text(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def strip_sql_comments(text: str) -> str:
    """Remove -- line comments and /* */ block comments outside literals."""
    out: List[str] = []
    i = 0
    n = len(text)
    while i < n:
        c = text[i]
        if c == "'":
            j = i + 1
            while j < n:
                if text[j] == "'":
                    if j + 1 < n and text[j + 1] == "'":
                        j += 2
                        continue
                    j += 1
                    break
                if text[j] == "\\":
                    j += 2
                    continue
                j += 1
            out.append(text[i:j])
            i = j
            continue
        if c == '"':
            j = i + 1
            while j < n:
                if text[j] == '"':
                    if j + 1 < n and text[j + 1] == '"':
                        j += 2
                        continue
                    j += 1
                    break
                j += 1
            out.append(text[i:j])
            i = j
            continue
        if text.startswith("--", i):
            j = text.find("\n", i)
            if j == -1:
                break
            out.append("\n")
            i = j + 1
            continue
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            i = n if j == -1 else j + 2
            continue
        out.append(c)
        i += 1
    return "".join(out)


def normalize_sql(text: str) -> str:
    text = strip_sql_comments(text)
    return " ".join(text.split())


def _dollar_tag_at(text: str, i: int) -> Optional[str]:
    if text[i] != "$":
        return None
    m = re.match(r"\$[A-Za-z_][A-Za-z0-9_]*\$|\$\$", text[i:])
    return m.group(0) if m else None


def split_sql_statements(text: str) -> List[str]:
    """Split psql-echoed SQL into semicolon-terminated statements.

    Handles quotes, dollar quotes and comments. Remainder after the last
    semicolon is returned as a final chunk (useful for psql meta-commands).
    """
    chunks: List[str] = []
    start = 0
    i = 0
    n = len(text)
    while i < n:
        c = text[i]
        if c == "'":
            i += 1
            while i < n:
                if text[i] == "'":
                    if i + 1 < n and text[i + 1] == "'":
                        i += 2
                        continue
                    i += 1
                    break
                if text[i] == "\\":
                    i += 2
                    continue
                i += 1
            continue
        if c == '"':
            i += 1
            while i < n:
                if text[i] == '"':
                    if i + 1 < n and text[i + 1] == '"':
                        i += 2
                        continue
                    i += 1
                    break
                i += 1
            continue
        if text.startswith("--", i):
            j = text.find("\n", i)
            i = n if j == -1 else j + 1
            continue
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            i = n if j == -1 else j + 2
            continue
        tag = _dollar_tag_at(text, i)
        if tag is not None:
            j = text.find(tag, i + len(tag))
            i = n if j == -1 else j + len(tag)
            continue
        if c == ";":
            chunks.append(text[start : i + 1])
            start = i + 1
            i += 1
            continue
        i += 1
    if start < n:
        chunks.append(text[start:])
    return chunks


def extract_last_statement(lines: Sequence[str]) -> str:
    """Extract the last echoed SQL statement / meta-command from pending lines."""
    text = "\n".join(lines)
    chunks = split_sql_statements(text)
    # Prefer the last chunk that has non-comment SQL content. If the remainder
    # is a psql meta-command (starts with backslash), use that line.
    for chunk in reversed(chunks):
        stripped = strip_sql_comments(chunk)
        if not stripped.strip():
            continue
        meta_lines = [ln.strip() for ln in chunk.splitlines() if ln.strip().startswith("\\")]
        if meta_lines:
            return meta_lines[-1]
        # A trailing psql \d table title line can follow a meta-command; keep
        # only the meta-command line in that case.
        return stripped.strip()
    return ""


# ---------------------------------------------------------------------------
# psql output parser
# ---------------------------------------------------------------------------


@dataclass
class TableBlock:
    header: List[str]
    rows: List[List[str]]
    is_explain: bool
    raw_header: str
    raw_separator: str
    terminator: str
    declared_rows: int
    start_line: int  # 1-based, inclusive
    end_line: int  # 1-based, inclusive


@dataclass
class Unit:
    kind: str  # "table" | "diagnostic"
    statement: str
    start_line: int
    end_line: int
    table: Optional[TableBlock] = None
    diagnostic_lines: List[str] = field(default_factory=list)
    classification: str = LABEL_MISMATCH
    detail: Optional[dict] = None


def _split_cells(line: str) -> List[str]:
    return [cell.strip() for cell in line.split("|")]


def _is_table_start(lines: Sequence[str], i: int) -> bool:
    if i + 1 >= len(lines):
        return False
    header = lines[i]
    sep = lines[i + 1]
    if not sep or len(sep) < 3 or len(sep) != len(header):
        return False
    if not SEPARATOR_RE.match(sep):
        return False
    if not header.strip():
        return False
    # A psql table header/separator pair must be followed by a row count
    # terminator. Requiring the terminator avoids mistaking SQL comment lines
    # or echoed text for tables.
    j = i + 2
    limit = len(lines)
    while j < limit:
        if ROW_COUNT_RE.match(lines[j].strip()):
            return True
        # A subsequent header/separator pair or SQL statement before a
        # terminator means this was not a table.
        if j + 1 < limit and _looks_like_sep(lines[j + 1]) and lines[j].strip():
            return False
        if lines[j].lstrip().lower().startswith(("explain ", "select ", "create ", "set ")):
            return False
        j += 1
        if j - i > 20000:
            return False
    return False


def _looks_like_sep(line: str) -> bool:
    return bool(line) and len(line) >= 3 and bool(SEPARATOR_RE.match(line))


def _parse_table(lines: Sequence[str], i: int) -> Tuple[TableBlock, int]:
    header_line = lines[i]
    sep_line = lines[i + 1]
    j = i + 2
    raw_rows: List[str] = []
    terminator = ""
    count = 0
    while j < len(lines):
        m = ROW_COUNT_RE.match(lines[j].strip())
        if m:
            terminator = lines[j]
            count = int(m.group(1))
            j += 1
            break
        raw_rows.append(lines[j])
        j += 1
    header = _split_cells(header_line)
    positions = [k for k, ch in enumerate(sep_line) if ch == "+"]

    def parse_physical(raw: str) -> List[str]:
        cells = _split_cells(raw)
        if len(cells) != len(header):
            # Fall back to fixed column slicing using the separator layout.
            if positions and len(header) > 1:
                parts: List[str] = []
                last = 0
                for pos in positions:
                    parts.append(raw[last:pos].strip())
                    last = pos + 1
                parts.append(raw[last:].strip())
                if len(parts) == len(header):
                    cells = parts
        if len(cells) < len(header):
            cells.extend([""] * (len(header) - len(cells)))
        return cells[: len(header)]

    rows: List[List[str]] = []
    # psql marks a multi-line cell with '+' at the cell's right boundary.
    # Compute the column boundary marker positions from the separator/header
    # length so a legitimate trailing '+' value (e.g. to_char output) is not
    # mistaken for a continuation marker.
    sep_length = len(sep_line)
    plus_positions = [k for k, ch in enumerate(sep_line) if ch == "+"]
    marker_indexes: List[int] = []
    for col in range(len(header)):
        if col < len(plus_positions):
            marker_indexes.append(plus_positions[col] - 1)
        else:
            marker_indexes.append(sep_length - 1)

    def continuation_markers(raw: str) -> set:
        return {
            col
            for col, pos in enumerate(marker_indexes)
            if 0 <= pos < len(raw) and raw[pos] == "+"
        }

    r = 0
    while r < len(raw_rows):
        raw = raw_rows[r]
        cells = parse_physical(raw)
        markers = continuation_markers(raw)
        while markers and r + 1 < len(raw_rows):
            for k in markers:
                if k < len(cells) and cells[k].endswith("+"):
                    cells[k] = cells[k][:-1].rstrip()
            r += 1
            raw = raw_rows[r]
            cont = parse_physical(raw)
            for k in markers:
                extra = cont[k] if k < len(cont) else ""
                cells[k] = cells[k] + "\n" + extra.strip()
            markers = continuation_markers(raw)
        rows.append(cells)
        r += 1
    is_explain = bool(header and header[0] == "QUERY PLAN")
    block = TableBlock(
        header=header,
        rows=rows,
        is_explain=is_explain,
        raw_header=header_line,
        raw_separator=sep_line,
        terminator=terminator,
        declared_rows=count,
        start_line=i + 1,
        end_line=j,
    )
    return block, j


def _collect_diagnostic(lines: Sequence[str], i: int) -> Tuple[List[str], int]:
    out: List[str] = []
    j = i
    n = len(lines)
    while j < n:
        line = lines[j]
        if DIAG_START_RE.match(line):
            out.append(line)
            j += 1
            if line.startswith("LINE "):
                # psql prints the offending source line and a caret line.
                if j < n and not DIAG_START_RE.match(lines[j]) and not CARET_RE.match(lines[j]):
                    out.append(lines[j])
                    j += 1
                while j < n and CARET_RE.match(lines[j]):
                    out.append(lines[j])
                    j += 1
            continue
        if CARET_RE.match(line) and out:
            out.append(line)
            j += 1
            continue
        break
    return out, j


def parse_psql_output(text: str) -> List[Unit]:
    lines = text.splitlines()
    units: List[Unit] = []
    pending: List[str] = []
    i = 0
    n = len(lines)
    while i < n:
        if _is_table_start(lines, i):
            block, end = _parse_table(lines, i)
            stmt = extract_last_statement(pending)
            if is_explain_statement(stmt):
                block.is_explain = True
            units.append(
                Unit(
                    kind="table",
                    statement=stmt,
                    start_line=i + 1,
                    end_line=end,
                    table=block,
                )
            )
            pending = []
            i = end
            continue
        if DIAG_START_RE.match(lines[i]):
            diag, end = _collect_diagnostic(lines, i)
            stmt = extract_last_statement(pending)
            units.append(
                Unit(
                    kind="diagnostic",
                    statement=stmt,
                    start_line=i + 1,
                    end_line=end,
                    diagnostic_lines=diag,
                )
            )
            # Keep pending echo lines: a statement can emit a NOTICE and then
            # a result table (or a previous statement's diagnostics precede the
            # next query echo); extract_last_statement picks the latest one.
            i = end
            continue
        pending.append(lines[i])
        i += 1
    return units


def is_explain_statement(stmt: str) -> bool:
    cleaned = strip_sql_comments(stmt).strip()
    return bool(re.match(r"^explain\b", cleaned, re.IGNORECASE))


# ---------------------------------------------------------------------------
# SQL ORDER BY and tie-key evaluation
# ---------------------------------------------------------------------------


def _top_level_tokens(sql: str) -> List[Tuple[str, str, int, int]]:
    """Tokenize SQL into (kind, value, start, end) tracking paren depth.

    kind is "word", "punct", "other". Tokens inside quotes/comments are
    skipped; words are lower-cased.
    """
    tokens: List[Tuple[str, str, int, int]] = []
    i = 0
    n = len(sql)
    depth = 0
    while i < n:
        c = sql[i]
        if c.isspace():
            i += 1
            continue
        if sql.startswith("--", i):
            j = sql.find("\n", i)
            i = n if j == -1 else j + 1
            continue
        if sql.startswith("/*", i):
            j = sql.find("*/", i + 2)
            i = n if j == -1 else j + 2
            continue
        if c == "'":
            j = i + 1
            while j < n:
                if sql[j] == "'":
                    if j + 1 < n and sql[j + 1] == "'":
                        j += 2
                        continue
                    j += 1
                    break
                if sql[j] == "\\":
                    j += 2
                    continue
                j += 1
            tokens.append(("other", sql[i:j], i, j))
            i = j
            continue
        if c == '"':
            j = i + 1
            while j < n:
                if sql[j] == '"':
                    if j + 1 < n and sql[j + 1] == '"':
                        j += 2
                        continue
                    j += 1
                    break
                j += 1
            tokens.append(("word", sql[i:j].strip('"').lower(), i, j))
            i = j
            continue
        tag = _dollar_tag_at(sql, i)
        if tag is not None:
            j = sql.find(tag, i + len(tag))
            j = n if j == -1 else j + len(tag)
            tokens.append(("other", sql[i:j], i, j))
            i = j
            continue
        if c == "(":
            tokens.append(("punct", "(", i, i + 1))
            depth += 1
            i += 1
            continue
        if c == ")":
            tokens.append(("punct", ")", i, i + 1))
            depth = max(0, depth - 1)
            i += 1
            continue
        if c.isalpha() or c == "_":
            m = re.match(r"[A-Za-z_][A-Za-z0-9_$]*", sql[i:])
            assert m is not None
            val = m.group(0)
            tokens.append(("word", val.lower(), i, i + len(val)))
            i += len(val)
            continue
        if c == ";":
            tokens.append(("punct", ";", i, i + 1))
            i += 1
            continue
        tokens.append(("punct", c, i, i + 1))
        i += 1
    return tokens


def _split_top_level(text: str, delimiter: str = ",") -> List[str]:
    parts: List[str] = []
    start = 0
    depth = 0
    i = 0
    n = len(text)
    while i < n:
        c = text[i]
        if c == "'":
            i += 1
            while i < n:
                if text[i] == "'":
                    if i + 1 < n and text[i + 1] == "'":
                        i += 2
                        continue
                    i += 1
                    break
                if text[i] == "\\":
                    i += 2
                    continue
                i += 1
            continue
        if c == '"':
            i += 1
            while i < n:
                if text[i] == '"':
                    if i + 1 < n and text[i + 1] == '"':
                        i += 2
                        continue
                    i += 1
                    break
                i += 1
            continue
        if text.startswith("--", i):
            j = text.find("\n", i)
            i = n if j == -1 else j + 1
            continue
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            i = n if j == -1 else j + 2
            continue
        if c == "(":
            depth += 1
        elif c == ")":
            depth = max(0, depth - 1)
        elif c == delimiter and depth == 0:
            parts.append(text[start:i])
            start = i + 1
        i += 1
    parts.append(text[start:])
    return parts


def extract_order_by(sql: str) -> Optional[List[str]]:
    """Return top-level ORDER BY key expressions, or None if absent."""
    sql = sql.strip().rstrip(";")
    tokens = _top_level_tokens(sql)
    depth = 0
    order_pos: Optional[Tuple[int, int]] = None
    for idx, tok in enumerate(tokens):
        if tok[0] == "punct":
            if tok[1] == "(":
                depth += 1
            elif tok[1] == ")":
                depth = max(0, depth - 1)
            continue
        if depth != 0:
            continue
        if tok[0] == "word" and tok[1] == "order":
            if idx + 1 < len(tokens) and tokens[idx + 1][0] == "word" and tokens[idx + 1][1] == "by":
                order_pos = (idx, idx + 1)
    if order_pos is None:
        return None
    by_end = tokens[order_pos[1]][3]
    tail = sql[by_end:]
    # Stop at top-level LIMIT/OFFSET/FETCH/FOR/UNION/INTERSECT/EXCEPT.
    stop_positions: List[int] = []
    depth = 0
    for tok in _top_level_tokens(tail):
        if tok[0] == "punct":
            if tok[1] == "(":
                depth += 1
            elif tok[1] == ")":
                depth = max(0, depth - 1)
            continue
        if depth == 0 and tok[0] == "word" and tok[1] in {
            "limit",
            "offset",
            "fetch",
            "for",
            "union",
            "intersect",
            "except",
        }:
            stop_positions.append(tok[2])
    if stop_positions:
        tail = tail[: min(stop_positions)]
    items: List[str] = []
    for raw_item in _split_top_level(tail):
        item = raw_item.strip()
        if not item:
            continue
        # Strip ASC/DESC/NULLS FIRST|LAST/USING operator.
        item = re.sub(r"\s+using\s+\S+\s*$", "", item, flags=re.IGNORECASE)
        item = re.sub(r"\s+nulls\s+(?:first|last)\s*$", "", item, flags=re.IGNORECASE)
        item = re.sub(r"\s+(?:asc|desc)\s*$", "", item, flags=re.IGNORECASE)
        item = item.strip()
        if item:
            items.append(item)
    return items or None


def _parse_number(token: str) -> object:
    t = token.strip()
    if re.match(r"^[+-]?(?:infinity|inf)$", t, re.IGNORECASE):
        return "inf" if not t.startswith("-") else "-inf"
    if re.match(r"^[+-]?nan$", t, re.IGNORECASE):
        return "nan"
    try:
        return float(t)
    except ValueError:
        return t


def _parse_point(cell: str) -> Optional[Tuple[object, object]]:
    s = cell.strip()
    m = re.match(r"^\(([^,]+),([^)]+)\)$", s)
    if not m:
        return None
    return _parse_number(m.group(1)), _parse_number(m.group(2))


def _parse_circle_radius(cell: str) -> Optional[object]:
    s = cell.strip()
    m = re.match(r"^<\(.*\),\s*([^>]+)>$", s)
    if not m:
        return None
    return _parse_number(m.group(1))


def _point_distance(p1: Tuple[object, object], p2: Tuple[object, object]) -> object:
    vals = [p1[0], p1[1], p2[0], p2[1]]
    for v in vals:
        if v == "nan":
            return "nan"
    if any(v in ("inf", "-inf") for v in vals):
        return "inf"
    try:
        x1, y1, x2, y2 = (float(v) for v in vals)
        d = math.hypot(x1 - x2, y1 - y2)
        if math.isinf(d):
            return "inf"
        if math.isnan(d):
            return "nan"
        return d
    except (TypeError, ValueError):
        return "unparseable"


def _canonical_value(v: object) -> object:
    if isinstance(v, float):
        if math.isnan(v):
            return "nan"
        if math.isinf(v):
            return "inf" if v > 0 else "-inf"
        return v
    return v


def _select_alias_map(sql: str, header: Sequence[str]) -> Dict[str, int]:
    """Map select-list expressions/aliases to result column indexes."""
    aliases: Dict[str, int] = {}
    clean = strip_sql_comments(sql).strip().rstrip(";")
    # Find top-level SELECT and FROM.
    tokens = _top_level_tokens(clean)
    depth = 0
    select_start = None
    from_start = None
    for tok in tokens:
        if tok[0] == "punct":
            if tok[1] == "(":
                depth += 1
            elif tok[1] == ")":
                depth = max(0, depth - 1)
            continue
        if depth != 0 or tok[0] != "word":
            continue
        if select_start is None and tok[1] == "select":
            select_start = tok[3]
            continue
        if select_start is not None and tok[1] == "from":
            from_start = tok[2]
            break
    if select_start is None:
        return aliases
    select_list = clean[select_start : from_start if from_start is not None else len(clean)]
    items = _split_top_level(select_list)
    if len(items) != len(header):
        # Could be wildcard or expression list mismatch; still map aliases by
        # position only when counts line up.
        pass
    for idx, item in enumerate(items):
        item = item.strip()
        if not item or item == "*":
            continue
        m = re.match(r"^(.*?)\s+as\s+([A-Za-z_][A-Za-z0-9_]*)$", item, re.IGNORECASE | re.DOTALL)
        if m:
            expr = m.group(1).strip()
            alias = m.group(2).strip().lower()
            if idx < len(header):
                aliases[alias] = idx
                aliases[expr.lower()] = idx
        elif idx < len(header):
            aliases[item.lower()] = idx
            # Unqualified tail of a qualified column reference.
            tail = item.split(".")[-1].strip().lower()
            aliases.setdefault(tail, idx)
    return aliases


def _resolve_column(
    name: str, header: Sequence[str], aliases: Dict[str, int]
) -> Optional[int]:
    key = name.strip().lower()
    for idx, col in enumerate(header):
        if col.strip().lower() == key:
            return idx
    if key in aliases:
        return aliases[key]
    # Qualified column reference: match unqualified header name or alias.
    if "." in key:
        tail = key.split(".")[-1]
        for idx, col in enumerate(header):
            if col.strip().lower() == tail:
                return idx
        if key in aliases:
            return aliases[key]
        if tail in aliases:
            return aliases[tail]
    return None


def _key_evaluator(
    expr: str, sql: str, header: Sequence[str]
) -> Optional[object]:
    """Build a row->key callable for a supported ORDER BY expression."""
    e = expr.strip()
    aliases = _select_alias_map(sql, header)

    # Direct column / alias reference.
    if re.match(r"^[A-Za-z_][A-Za-z0-9_$]*(?:\.[A-Za-z_][A-Za-z0-9_$]*)?$", e):
        idx = _resolve_column(e, header, aliases)
        if idx is not None:
            return lambda row, idx=idx: _canonical_value(row[idx] if idx < len(row) else "")

    # Array subscript of a point column, e.g. p1.f1[0].
    m = re.match(
        r"^([A-Za-z_][A-Za-z0-9_$]*(?:\.[A-Za-z_][A-Za-z0-9_$]*)?)\[(\d+)\]$", e
    )
    if m:
        idx = _resolve_column(m.group(1), header, aliases)
        coord = int(m.group(2))
        if idx is not None:
            def eval_sub(row: Sequence[str], idx: int = idx, coord: int = coord) -> object:
                pt = _parse_point(row[idx] if idx < len(row) else "")
                if pt is None:
                    return ("unparsed", row[idx] if idx < len(row) else "")
                return _canonical_value(pt[coord] if coord < 2 else None)
            return eval_sub

    # area(circle) -- compare squared radius (monotonic for non-negative radius).
    m = re.match(r"^area\s*\((.*)\)$", e, re.IGNORECASE)
    if m:
        arg = m.group(1).strip()
        idx = _resolve_column(arg, header, aliases)
        if idx is not None:
            def eval_area(row: Sequence[str], idx: int = idx) -> object:
                cell = row[idx] if idx < len(row) else ""
                radius = _parse_circle_radius(cell)
                if radius is None:
                    return ("unparsed", cell)
                if radius in ("nan", "inf", "-inf"):
                    return radius
                return radius * radius
            return eval_area

    # Point distance operator: <col> <-> '<point>' (or point '<point>').
    m = re.match(r"^(.+?)\s*<->\s*(.+)$", e, re.DOTALL)
    if m:
        left = m.group(1).strip()
        right = m.group(2).strip()
        idx = _resolve_column(left, header, aliases)
        const_cell = None
        pm = re.search(r"['\"]\(?\s*([^,'\"]+)\s*,\s*([^'\"]+?)\s*\)?['\"]", right)
        if pm:
            const_cell = f"({pm.group(1)},{pm.group(2)})"
        else:
            pm2 = re.search(r"point\s*\(?\s*\(?\s*([^,()]+)\s*,\s*([^()]+?)\s*\)?\s*\)?", right, re.IGNORECASE)
            if pm2:
                const_cell = f"({pm2.group(1)},{pm2.group(2)})"
        const_point = _parse_point(const_cell) if const_cell else None
        if idx is not None and const_point is not None:
            def eval_dist(
                row: Sequence[str], idx: int = idx, const_point: Tuple[object, object] = const_point
            ) -> object:
                cell = row[idx] if idx < len(row) else ""
                pt = _parse_point(cell)
                if pt is None:
                    return ("unparsed", cell)
                return _canonical_value(_point_distance(pt, const_point))
            return eval_dist

    return None


def compute_order_keys(
    sql: str, header: Sequence[str], rows: Sequence[Sequence[str]]
) -> Optional[List[Tuple[object, ...]]]:
    order_exprs = extract_order_by(sql)
    if not order_exprs:
        return None
    evaluators = []
    for expr in order_exprs:
        ev = _key_evaluator(expr, sql, header)
        if ev is None:
            return None
        evaluators.append(ev)
    keys: List[Tuple[object, ...]] = []
    for row in rows:
        try:
            keys.append(tuple(_canonical_value(ev(row)) for ev in evaluators))
        except Exception:
            return None
    return keys


# ---------------------------------------------------------------------------
# Table/unit comparison and classification
# ---------------------------------------------------------------------------


def _same_header(a: Sequence[str], b: Sequence[str]) -> bool:
    return [x.strip() for x in a] == [x.strip() for x in b]


def _rows_equal(a: Sequence[Sequence[str]], b: Sequence[Sequence[str]]) -> bool:
    return [list(r) for r in a] == [list(r) for r in b]


def _rows_multiset_equal(a: Sequence[Sequence[str]], b: Sequence[Sequence[str]]) -> bool:
    return sorted(tuple(r) for r in a) == sorted(tuple(r) for r in b)


def _row_delta_summary(
    exp_rows: Sequence[Sequence[str]], act_rows: Sequence[Sequence[str]]
) -> dict:
    exp_counter: Dict[Tuple[str, ...], int] = {}
    act_counter: Dict[Tuple[str, ...], int] = {}
    for r in exp_rows:
        exp_counter[tuple(r)] = exp_counter.get(tuple(r), 0) + 1
    for r in act_rows:
        act_counter[tuple(r)] = act_counter.get(tuple(r), 0) + 1
    missing = []
    extra = []
    for row, n in exp_counter.items():
        if act_counter.get(row, 0) < n:
            missing.append({"row": list(row), "count": n - act_counter.get(row, 0)})
    for row, n in act_counter.items():
        if exp_counter.get(row, 0) < n:
            extra.append({"row": list(row), "count": n - exp_counter.get(row, 0)})
    return {"missing_rows": missing[:20], "extra_rows": extra[:20]}


def _is_balk_query(sql: str) -> bool:
    norm = normalize_sql(sql).lower()
    return "select balk(hundred) from tenk1" in norm


def _is_caller_tuples_query(sql: str) -> bool:
    norm = normalize_sql(sql).lower()
    return (
        "from pg_backend_memory_contexts" in norm
        and "name = 'caller tuples'" in norm
    )


def classify_table_pair(
    test: str, unit: Unit, exp: TableBlock, act: TableBlock
) -> Tuple[str, Optional[dict], bool]:
    """Classify a changed table pair.

    Returns (label, detail, ordinary_result_ok). ordinary_result_ok is True
    when the non-EXPLAIN query result is semantically equivalent (including
    verified unordered/tie order), False when there is a real value mismatch
    or an explicit architectural/plan-dependent delta.
    """
    if len(exp.rows) != exp.declared_rows or len(act.rows) != act.declared_rows:
        return (
            LABEL_MISMATCH,
            {
                "reason": "table row count terminator disagrees with parsed rows",
                "expected_declared_rows": exp.declared_rows,
                "expected_parsed_rows": len(exp.rows),
                "actual_declared_rows": act.declared_rows,
                "actual_parsed_rows": len(act.rows),
            },
            False,
        )
    if _same_header(exp.header, act.header) and _rows_equal(exp.rows, act.rows):
        return "identical", None, True

    # EXPLAIN plan-shape differences are kept separate from query results.
    if exp.is_explain or act.is_explain:
        if exp.is_explain and act.is_explain:
            return (
                LABEL_EXPLAIN,
                {
                    "expected_plan_rows": len(exp.rows),
                    "actual_plan_rows": len(act.rows),
                },
                True,
            )
        return (
            LABEL_MISMATCH,
            {
                "reason": "explain/non-explain output shape mismatch",
                "expected_is_explain": exp.is_explain,
                "actual_is_explain": act.is_explain,
            },
            False,
        )

    # Explicit, narrow architectural delta: aggregates balk under serial plan.
    if test == "aggregates" and _is_balk_query(unit.statement):
        if (
            _same_header(exp.header, act.header)
            and len(exp.rows) == 1
            and len(act.rows) == 1
            and exp.rows[0][0] == ""
            and act.rows[0][0] == "495000"
        ):
            return (
                LABEL_BALK,
                {
                    "query": normalize_sql(unit.statement),
                    "expected_value": None,
                    "actual_value": "495000",
                    "note": "PG parallel combine returns NULL; pgrust serial aggregate returns 495000",
                },
                False,
            )
        return (
            LABEL_MISMATCH,
            {
                "reason": "unexpected balk result delta",
                "expected_rows": exp.rows,
                "actual_rows": act.rows,
            },
            False,
        )

    # Explicit, narrow architectural delta: sysviews Caller tuples memory row.
    if test == "sysviews" and _is_caller_tuples_query(unit.statement):
        exp_ok = (
            len(exp.rows) == 1
            and exp.rows[0][0:2] == ["Bump", "Caller tuples"]
            and len(exp.header) == len(act.header)
        )
        act_ok = len(act.rows) == 0 and _same_header(exp.header, act.header)
        if exp_ok and act_ok:
            return (
                LABEL_SYSVIEWS,
                {
                    "query": normalize_sql(unit.statement),
                    "expected_rows": exp.rows,
                    "actual_rows": [],
                    "note": "pg_backend_memory_contexts Caller tuples row absent (named cursor sort path)",
                },
                False,
            )
        return (
            LABEL_MISMATCH,
            {
                "reason": "unexpected Caller tuples delta shape",
                "expected_rows": exp.rows,
                "actual_rows": act.rows,
            },
            False,
        )

    # Generic non-EXPLAIN result comparison.
    if not _same_header(exp.header, act.header):
        return (
            LABEL_MISMATCH,
            {
                "reason": "result header mismatch",
                "expected_header": exp.header,
                "actual_header": act.header,
            },
            False,
        )
    if not _rows_multiset_equal(exp.rows, act.rows):
        detail = _row_delta_summary(exp.rows, act.rows)
        detail["reason"] = "result row multiset mismatch"
        return LABEL_MISMATCH, detail, False

    # Rows are the same multiset but order changed. Verify ORDER BY key groups
    # (or absence of ORDER BY).
    order_exprs = extract_order_by(unit.statement)
    if order_exprs is None:
        return (
            LABEL_UNORDERED,
            {
                "query": normalize_sql(unit.statement),
                "order_by": None,
                "row_count": len(exp.rows),
                "note": "rows without ORDER BY verified as equal multisets",
            },
            True,
        )
    exp_keys = compute_order_keys(unit.statement, exp.header, exp.rows)
    act_keys = compute_order_keys(unit.statement, act.header, act.rows)
    if exp_keys is None or act_keys is None:
        return (
            LABEL_MISMATCH,
            {
                "reason": "row order changed under ORDER BY with unsupported/unresolved key expression",
                "query": normalize_sql(unit.statement),
                "order_by": order_exprs,
            },
            False,
        )
    if exp_keys != act_keys:
        return (
            LABEL_MISMATCH,
            {
                "reason": "row order changed across different ORDER BY key groups",
                "query": normalize_sql(unit.statement),
                "order_by": order_exprs,
                "expected_keys": [list(k) for k in exp_keys],
                "actual_keys": [list(k) for k in act_keys],
            },
            False,
        )
    return (
        LABEL_TIE,
        {
            "query": normalize_sql(unit.statement),
            "order_by": order_exprs,
            "row_count": len(exp.rows),
            "note": "rows verified as multiset-equal with identical ORDER BY key sequence (within-tie permutation)",
        },
        True,
    )


def compare_units(
    test: str, exp_units: Sequence[Unit], act_units: Sequence[Unit]
) -> Tuple[str, List[Unit], List[Unit], List[dict], List[dict]]:
    """Compare parsed expected/actual units and classify every changed unit.

    Returns (unit_status, exp_units_with_labels, act_units_with_labels,
             result_deltas, issues).
    """
    issues: List[dict] = []
    result_deltas: List[dict] = []
    if len(exp_units) != len(act_units):
        issues.append(
            {
                "reason": "output unit count mismatch",
                "expected_units": len(exp_units),
                "actual_units": len(act_units),
            }
        )
        # Best-effort label for all units; no diff hunk can be safely mapped.
        for u in exp_units:
            u.classification = LABEL_MISMATCH
        for u in act_units:
            u.classification = LABEL_MISMATCH
        return STATUS_MISMATCH, list(exp_units), list(act_units), result_deltas, issues

    has_explain = False
    has_tie = False
    has_unordered = False
    has_arch = False
    has_mismatch = False

    for idx, (eu, au) in enumerate(zip(exp_units, act_units)):
        if eu.kind != au.kind:
            has_mismatch = True
            eu.classification = LABEL_MISMATCH
            au.classification = LABEL_MISMATCH
            issues.append(
                {
                    "unit": idx,
                    "reason": "output kind mismatch",
                    "expected_kind": eu.kind,
                    "actual_kind": au.kind,
                }
            )
            continue
        if normalize_sql(eu.statement) != normalize_sql(au.statement):
            has_mismatch = True
            eu.classification = LABEL_MISMATCH
            au.classification = LABEL_MISMATCH
            issues.append(
                {
                    "unit": idx,
                    "reason": "echoed SQL statement mismatch",
                    "expected_statement": normalize_sql(eu.statement),
                    "actual_statement": normalize_sql(au.statement),
                }
            )
            continue

        if eu.kind == "diagnostic":
            if eu.diagnostic_lines != au.diagnostic_lines:
                has_mismatch = True
                eu.classification = LABEL_MISMATCH
                au.classification = LABEL_MISMATCH
                issues.append(
                    {
                        "unit": idx,
                        "reason": "diagnostic output mismatch",
                        "expected": eu.diagnostic_lines,
                        "actual": au.diagnostic_lines,
                    }
                )
            else:
                eu.classification = "identical"
                au.classification = "identical"
            continue

        assert eu.table is not None and au.table is not None
        label, detail, ordinary_ok = classify_table_pair(test, eu, eu.table, au.table)
        eu.classification = label
        au.classification = label
        eu.detail = detail
        au.detail = detail
        if label == "identical":
            continue
        if label == LABEL_EXPLAIN:
            has_explain = True
        elif label == LABEL_TIE:
            has_tie = True
        elif label == LABEL_UNORDERED:
            has_tie = True
            has_unordered = True
            result_deltas.append(
                {
                    "classification": LABEL_UNORDERED,
                    "unit": idx,
                    **(detail or {}),
                }
            )
        elif label in (LABEL_BALK, LABEL_SYSVIEWS):
            has_arch = True
            result_deltas.append(
                {
                    "classification": label,
                    "unit": idx,
                    **(detail or {}),
                }
            )
        else:
            has_mismatch = True
            issues.append(
                {
                    "unit": idx,
                    "reason": "result mismatch",
                    "classification": label,
                    "statement": normalize_sql(eu.statement),
                    **(detail or {}),
                }
            )
        if not ordinary_ok and label not in (LABEL_BALK, LABEL_SYSVIEWS):
            has_mismatch = True

    if has_mismatch or issues:
        status = STATUS_MISMATCH
    elif has_arch:
        status = STATUS_ARCH
    elif has_explain:
        status = STATUS_PLAN
    elif has_tie:
        status = STATUS_TIE
    else:
        status = STATUS_EQUIVALENT

    # Enforce the narrow per-test classification policy. Planner tests may have
    # EXPLAIN + unordered/tie result changes; tie tests may only have tie/
    # unordered changes; aggregates/sysviews may only have EXPLAIN + their
    # documented architectural delta.
    if status != STATUS_MISMATCH:
        for u in exp_units:
            if u.classification == "identical":
                continue
            if test in TIE_UNORDERED_TESTS and u.classification not in (
                LABEL_TIE,
                LABEL_UNORDERED,
            ):
                has_mismatch = True
                issues.append(
                    {
                        "reason": "disallowed classification for tie/unordered test",
                        "test": test,
                        "classification": u.classification,
                    }
                )
            elif test in PLANNER_TESTS and u.classification not in (
                LABEL_EXPLAIN,
                LABEL_TIE,
                LABEL_UNORDERED,
            ):
                has_mismatch = True
                issues.append(
                    {
                        "reason": "disallowed classification for planner test",
                        "test": test,
                        "classification": u.classification,
                    }
                )
            elif test == "aggregates" and u.classification not in (
                LABEL_EXPLAIN,
                LABEL_BALK,
            ):
                has_mismatch = True
                issues.append(
                    {
                        "reason": "disallowed classification for aggregates test",
                        "test": test,
                        "classification": u.classification,
                    }
                )
            elif test == "sysviews" and u.classification not in (
                LABEL_SYSVIEWS,
            ):
                has_mismatch = True
                issues.append(
                    {
                        "reason": "disallowed classification for sysviews test",
                        "test": test,
                        "classification": u.classification,
                    }
                )
            elif test not in TIE_UNORDERED_TESTS and test not in PLANNER_TESTS and test not in (
                "aggregates",
                "sysviews",
            ):
                has_mismatch = True
                issues.append(
                    {
                        "reason": "changed output for non-divergence test",
                        "test": test,
                        "classification": u.classification,
                    }
                )
        if has_mismatch:
            status = STATUS_MISMATCH
    return status, list(exp_units), list(act_units), result_deltas, issues


# ---------------------------------------------------------------------------
# regression.diffs parsing and hunk classification
# ---------------------------------------------------------------------------


def parse_regression_diffs(diff_text: str) -> Dict[str, dict]:
    """Parse pg_regress regression.diffs into per-test sections/hunks."""
    sections: Dict[str, dict] = {}
    lines = diff_text.splitlines()
    i = 0
    n = len(lines)
    current: Optional[dict] = None
    while i < n:
        line = lines[i]
        if line.startswith("diff -U3 "):
            parts = line.split()
            # diff -U3 <expected> <results>
            expected_path = parts[2] if len(parts) >= 4 else ""
            results_path = parts[3] if len(parts) >= 4 else ""
            # Name the test from the results filename (pg_regress may have
            # selected an alternate expected/<test>_N.out variant).
            if results_path:
                test = Path(results_path).stem
            else:
                m = re.search(r"/expected/([^/]+)\.out$", expected_path)
                test = m.group(1) if m else Path(expected_path).stem
            current = {
                "test": test,
                "expected_path": expected_path,
                "results_path": results_path,
                "hunks": [],
            }
            sections.setdefault(test, {"occurrences": []})
            sections[test]["occurrences"].append(current)
            i += 1
            continue
        if line.startswith("@@") and current is not None:
            m = HUNK_RE.match(line)
            if not m:
                i += 1
                continue
            old_start = int(m.group(1))
            old_count = int(m.group(2)) if m.group(2) is not None else 1
            new_start = int(m.group(3))
            new_count = int(m.group(4)) if m.group(4) is not None else 1
            hunk = {
                "header": line,
                "old_start": old_start,
                "old_count": old_count,
                "new_start": new_start,
                "new_count": new_count,
                "old_lines": [],
                "new_lines": [],
                "context_lines": [],
                "added_lines": [],
                "removed_lines": [],
                "classifications": [],
                "classification": LABEL_UNCLASSIFIED,
                "unclassified_lines": [],
            }
            old_ln = old_start
            new_ln = new_start
            i += 1
            while i < n:
                bl = lines[i]
                if bl.startswith("diff -U3 ") or bl.startswith("@@"):
                    break
                if bl.startswith("\\ No newline"):
                    i += 1
                    continue
                if bl.startswith("-"):
                    hunk["old_lines"].append(old_ln)
                    hunk["removed_lines"].append(bl[1:])
                    old_ln += 1
                elif bl.startswith("+"):
                    hunk["new_lines"].append(new_ln)
                    hunk["added_lines"].append(bl[1:])
                    new_ln += 1
                elif bl.startswith(" "):
                    hunk["context_lines"].append(bl[1:])
                    old_ln += 1
                    new_ln += 1
                elif bl == "":
                    # Empty context line sometimes appears without a leading
                    # space in hand-written fixtures.
                    hunk["context_lines"].append("")
                    old_ln += 1
                    new_ln += 1
                else:
                    break
                i += 1
            current["hunks"].append(hunk)
            continue
        i += 1
    return sections


def _label_at_line(units: Sequence[Unit], line_no: int) -> Optional[str]:
    for u in units:
        if u.start_line <= line_no <= u.end_line:
            return u.classification
    return None


def classify_hunks(
    test: str,
    occurrence: dict,
    exp_units: Sequence[Unit],
    act_units: Sequence[Unit],
    issues: List[dict],
) -> List[dict]:
    """Classify every hunk in an occurrence and fail on unclassified hunks."""
    out: List[dict] = []
    for idx, hunk in enumerate(occurrence.get("hunks", [])):
        labels: List[str] = []
        unclassified: List[dict] = []
        for side, units, line_nos in (
            ("expected", exp_units, hunk["old_lines"]),
            ("actual", act_units, hunk["new_lines"]),
        ):
            for ln in line_nos:
                label = _label_at_line(units, ln)
                if label in (None, LABEL_MISMATCH, "identical", LABEL_UNCLASSIFIED):
                    unclassified.append({"side": side, "line": ln, "classification": label})
                elif label not in labels:
                    labels.append(label)
        # Added error markers are never acceptable, even inside a classified
        # output block (e.g. a plan block must not hide a crash/refusal).
        for added in hunk.get("added_lines", []):
            if ADDED_ERROR_RE.search(added):
                unclassified.append({"side": "actual", "error_marker": added})
        if unclassified:
            classification = LABEL_UNCLASSIFIED
            issues.append(
                {
                    "reason": "unclassified or disallowed diff hunk",
                    "test": test,
                    "hunk_index": idx,
                    "header": hunk["header"],
                    "unclassified_lines": unclassified[:20],
                }
            )
        else:
            # Stable order, with result categories after explain for readability.
            order = [
                LABEL_EXPLAIN,
                LABEL_TIE,
                LABEL_UNORDERED,
                LABEL_BALK,
                LABEL_SYSVIEWS,
            ]
            labels.sort(key=lambda x: order.index(x) if x in order else len(order))
            classification = "+".join(labels) if labels else LABEL_UNCLASSIFIED
            if classification == LABEL_UNCLASSIFIED:
                issues.append(
                    {
                        "reason": "hunk contains no classified changed lines",
                        "test": test,
                        "hunk_index": idx,
                        "header": hunk["header"],
                    }
                )
        entry = {
            "index": idx,
            "header": hunk["header"],
            "old_range": {"start": hunk["old_start"], "count": hunk["old_count"]},
            "new_range": {"start": hunk["new_start"], "count": hunk["new_count"]},
            "classification": classification,
            "labels": labels,
            "removed_lines": len(hunk["removed_lines"]),
            "added_lines": len(hunk["added_lines"]),
            "unclassified_lines": unclassified[:20],
        }
        out.append(entry)
    return out


# ---------------------------------------------------------------------------
# Artifact discovery and top-level analysis
# ---------------------------------------------------------------------------


def discover_occurrences(artifacts_dir: Path) -> List[dict]:
    sql_dir = artifacts_dir / "sql"
    occurrences: List[dict] = []
    if not sql_dir.is_dir():
        return occurrences
    for batch_dir in sorted(sql_dir.iterdir(), key=lambda p: p.name):
        if not batch_dir.is_dir():
            continue
        results_dir = batch_dir / "results"
        if not results_dir.is_dir():
            continue
        for result_file in sorted(results_dir.glob("*.out")):
            occurrences.append(
                {
                    "batch": batch_dir.name,
                    "test": result_file.stem,
                    "results_path": result_file,
                    "batch_dir": batch_dir,
                }
            )
    return occurrences


def analyze_artifacts(
    artifacts_dir: Path,
    repo_dir: Path,
    known_divergences: Sequence[str] = KNOWN_DIVERGENCES,
    expected_total: Optional[int] = None,
    register: Optional[dict] = None,
    register_path: Optional[Path] = None,
) -> dict:
    artifacts_dir = artifacts_dir.resolve()
    repo_dir = repo_dir.resolve()
    expected_dir = repo_dir / EXPECTED_SUBDIR

    occurrences = discover_occurrences(artifacts_dir)
    by_test: Dict[str, List[dict]] = {}
    for occ in occurrences:
        by_test.setdefault(occ["test"], []).append(occ)

    # Parse each batch's regression.diffs once.
    batch_diffs: Dict[str, dict] = {}
    batch_diff_paths: Dict[str, Path] = {}
    batch_diff_hashes: Dict[str, str] = {}
    for occ in occurrences:
        batch = occ["batch"]
        if batch in batch_diffs:
            continue
        diff_path = occ["batch_dir"] / "regression.diffs"
        batch_diff_paths[batch] = diff_path
        if diff_path.is_file():
            text = diff_path.read_text(encoding="utf-8", errors="replace")
            batch_diff_hashes[batch] = sha256_file(diff_path)
            batch_diffs[batch] = parse_regression_diffs(text)
        else:
            batch_diff_hashes[batch] = ""
            batch_diffs[batch] = {}

    test_reports: Dict[str, dict] = {}
    counts = {
        STATUS_EQUIVALENT: 0,
        STATUS_TIE: 0,
        STATUS_PLAN: 0,
        STATUS_ARCH: 0,
        STATUS_MISMATCH: 0,
    }
    hunk_counts: Dict[str, int] = {}
    all_issues: List[dict] = []
    real_result_mismatches: List[dict] = []

    for test in sorted(by_test):
        occ_list = by_test[test]
        default_expected_path = expected_dir / f"{test}.out"
        test_status = STATUS_EQUIVALENT
        test_hunks: List[dict] = []
        test_occurrences: List[dict] = []
        test_issues: List[dict] = []
        test_result_deltas: List[dict] = []
        diff_hashes: Dict[str, str] = {}

        # pg_regress supports alternate expected files (<test>_1.out, ...)
        # for environment-dependent tests (e.g. prepared_xacts skip mode). If
        # the actual output exactly matches the default or any alternate
        # expected file, that is an exact result-equivalent match.
        candidates: List[Path] = []
        if default_expected_path.is_file():
            candidates.append(default_expected_path)
        if expected_dir.is_dir():
            for alt in sorted(expected_dir.glob(f"{test}_*.out")):
                if re.match(rf"^{re.escape(test)}_\d+\.out$", alt.name) and alt not in candidates:
                    candidates.append(alt)

        if not candidates:
            test_status = STATUS_MISMATCH
            test_issues.append(
                {
                    "reason": "expected output file missing",
                    "expected_path": str(default_expected_path),
                }
            )
        else:
            expected_path = candidates[0]
            expected_text = ""
            exp_sha = ""
            # If every occurrence exactly matches some expected variant, use
            # that variant (default preferred) and avoid false mismatches.
            all_texts = [
                occ["results_path"].read_text(encoding="utf-8", errors="replace")
                for occ in occ_list
            ]
            matched_exact: Optional[Path] = None
            for cand in candidates:
                cand_text = cand.read_text(encoding="utf-8", errors="replace")
                if all(t == cand_text for t in all_texts):
                    matched_exact = cand
                    break
            if matched_exact is not None:
                expected_path = matched_exact
                expected_text = expected_path.read_text(
                    encoding="utf-8", errors="replace"
                )
                exp_sha = sha256_file(expected_path)
            else:
                expected_path = candidates[0]
                expected_text = expected_path.read_text(
                    encoding="utf-8", errors="replace"
                )
                exp_sha = sha256_file(expected_path)
            for occ in occ_list:
                batch = occ["batch"]
                results_path: Path = occ["results_path"]
                actual_text = results_path.read_text(encoding="utf-8", errors="replace")
                act_sha = sha256_file(results_path)
                diff_hash = batch_diff_hashes.get(batch, "")
                diff_hashes[batch] = diff_hash

                # Use the exact matching expected variant for this occurrence
                # when available (e.g. prepared_xacts_1.out skip mode).
                occurrence_expected = expected_path
                occurrence_expected_text = expected_text
                occurrence_exp_sha = exp_sha
                if matched_exact is None:
                    for cand in candidates:
                        cand_text = cand.read_text(encoding="utf-8", errors="replace")
                        if actual_text == cand_text:
                            occurrence_expected = cand
                            occurrence_expected_text = cand_text
                            occurrence_exp_sha = sha256_file(cand)
                            break

                exp_units = parse_psql_output(occurrence_expected_text)
                act_units = parse_psql_output(actual_text)
                unit_status, exp_labeled, act_labeled, deltas, issues = compare_units(
                    test, exp_units, act_units
                )
                # Locate this test's regression.diffs section.
                diff_sections = batch_diffs.get(batch, {})
                diff_section = diff_sections.get(test)
                raw_hunks: List[dict] = []
                if diff_section is not None:
                    # Use the occurrence matching results path when a batch
                    # contains repeated test names (not expected in W49, but
                    # handle safely).
                    for sec_occ in diff_section["occurrences"]:
                        if Path(sec_occ["results_path"]).name == results_path.name or len(
                            diff_section["occurrences"]
                        ) == 1:
                            raw_hunks = sec_occ["hunks"]
                            break
                if actual_text != occurrence_expected_text and diff_section is None:
                    issues.append(
                        {
                            "reason": "result differs but no regression.diffs section found",
                            "test": test,
                            "batch": batch,
                        }
                    )
                    unit_status = STATUS_MISMATCH
                if diff_section is not None:
                    classified_hunks = classify_hunks(
                        test,
                        {"hunks": raw_hunks},
                        exp_labeled,
                        act_labeled,
                        issues,
                    )
                    # If any hunk is unclassified, the test is a mismatch.
                    if any(
                        h["classification"] == LABEL_UNCLASSIFIED
                        for h in classified_hunks
                    ):
                        unit_status = STATUS_MISMATCH
                    for h in classified_hunks:
                        h["batch"] = batch
                        hunk_counts[h["classification"]] = (
                            hunk_counts.get(h["classification"], 0) + 1
                        )
                    test_hunks.extend(classified_hunks)
                else:
                    classified_hunks = []
                if unit_status == STATUS_MISMATCH and test_status != STATUS_MISMATCH:
                    test_status = STATUS_MISMATCH
                elif test_status != STATUS_MISMATCH:
                    priority = {
                        STATUS_EQUIVALENT: 0,
                        STATUS_TIE: 1,
                        STATUS_PLAN: 2,
                        STATUS_ARCH: 3,
                    }
                    if priority.get(unit_status, 9) > priority.get(test_status, 0):
                        test_status = unit_status
                test_result_deltas.extend(
                    {**d, "batch": batch} for d in deltas
                )
                test_issues.extend({**i, "batch": batch} for i in issues)
                # Non-EXPLAIN results are verified semantically (identical,
                # unordered/tie multiset equivalent, or an explicit documented
                # balk/Caller-tuples delta).  Documented deltas are reported
                # separately; a mismatch is never considered verified.
                ordinary_ok = unit_status != STATUS_MISMATCH
                test_occurrences.append(
                    {
                        "batch": batch,
                        "expected_path": str(occurrence_expected),
                        "results_path": str(results_path),
                        "expected_sha256": occurrence_exp_sha,
                        "results_sha256": act_sha,
                        "regression_diffs_path": (
                            str(batch_diff_paths.get(batch, ""))
                            if batch_diff_paths.get(batch)
                            else ""
                        ),
                        "regression_diffs_sha256": diff_hash,
                        "status": unit_status,
                        "ordinary_results_match_expected": ordinary_ok,
                        "documented_result_delta_count": sum(
                            1
                            for d in deltas
                            if d.get("classification") in (LABEL_BALK, LABEL_SYSVIEWS)
                        ),
                        "hunks": classified_hunks,
                        "result_deltas": deltas,
                        "issues": issues,
                    }
                )

        if test_status == STATUS_MISMATCH:
            real_result_mismatches.append(
                {
                    "test": test,
                    "issues": test_issues,
                }
            )
        counts[test_status] = counts.get(test_status, 0) + 1
        test_reports[test] = {
            "test": test,
            "known_divergence": test in known_divergences,
            "status": test_status,
            "occurrences": test_occurrences,
            "hunks": test_hunks,
            "diff_hashes": diff_hashes,
            "result_deltas": test_result_deltas,
            "issues": test_issues,
        }
        all_issues.extend(test_issues)

    # Every regression.diffs section must correspond to an analyzed result file;
    # otherwise a diff hunk could escape classification.
    seen_batch_tests = {(occ["batch"], occ["test"]) for occ in occurrences}
    for batch, sections in batch_diffs.items():
        for test_name in sections:
            if (batch, test_name) not in seen_batch_tests:
                all_issues.append(
                    {
                        "reason": "regression.diffs section has no result output to analyze",
                        "batch": batch,
                        "test": test_name,
                    }
                )

    # Required known divergences must all be present and classified.
    missing_known = [t for t in known_divergences if t not in by_test]
    for t in missing_known:
        all_issues.append({"reason": "known divergence test missing from run", "test": t})
    if expected_total is not None and len(by_test) != expected_total:
        all_issues.append(
            {
                "reason": "unique test count mismatch",
                "expected_total": expected_total,
                "actual_total": len(by_test),
            }
        )

    register_issues: List[dict] = []
    register_info: Optional[dict] = None
    if register is not None:
        entries = register["entries"]
        entry_by_test = {e["test"]: e for e in entries}
        reg_sha = (
            sha256_file(register_path)
            if register_path is not None and register_path.is_file()
            else sha256_text(json.dumps(register, sort_keys=True))
        )
        # Register coverage: every declared known divergence must have an entry,
        # and every register entry must be one of the declared divergences when
        # a known-divergence set is being required.
        for test in known_divergences:
            if test not in entry_by_test:
                register_issues.append(
                    {
                        "reason": "known divergence missing from register",
                        "test": test,
                    }
                )
        if known_divergences:
            for test in entry_by_test:
                if test not in known_divergences:
                    register_issues.append(
                        {
                            "reason": "register entry is not a known divergence",
                            "test": test,
                        }
                    )
        for test, entry in sorted(entry_by_test.items()):
            rep = test_reports.get(test)
            if rep is None:
                continue
            if rep["status"] == STATUS_EQUIVALENT:
                # An exact match is an improvement; never an error.
                continue
            if rep["status"] != entry["expected_status"]:
                register_issues.append(
                    {
                        "reason": "register expected_status mismatch",
                        "test": test,
                        "expected_status": entry["expected_status"],
                        "actual_status": rep["status"],
                    }
                )
            allowed = set(entry["allowed_labels"])
            bad_labels = sorted(
                {
                    atomic
                    for h in rep["hunks"]
                    for atomic in h["classification"].split("+")
                    if atomic not in allowed
                }
            )
            if bad_labels:
                register_issues.append(
                    {
                        "reason": "register hunk label not allowed",
                        "test": test,
                        "allowed_labels": sorted(allowed),
                        "actual_labels": bad_labels,
                    }
                )
            if len(rep["hunks"]) > entry["max_hunks"]:
                register_issues.append(
                    {
                        "reason": "register hunk budget exceeded",
                        "test": test,
                        "max_hunks": entry["max_hunks"],
                        "actual_hunks": len(rep["hunks"]),
                    }
                )
        decision_counts: Dict[str, int] = {}
        for entry in entries:
            key = f"{entry['category']}:{entry['disposition']}"
            decision_counts[key] = decision_counts.get(key, 0) + 1
        register_info = {
            "path": str(register_path) if register_path is not None else "",
            "sha256": reg_sha,
            "schema": register["schema"],
            "ratification": register["ratification"],
            "entry_count": len(entries),
            "decision_counts": decision_counts,
            "issues": register_issues,
        }

    unexpected_failing = [
        t
        for t, rep in test_reports.items()
        if rep["status"] == STATUS_MISMATCH and not rep["known_divergence"]
    ]
    unclassified_hunks = [
        h
        for rep in test_reports.values()
        for h in rep["hunks"]
        if h["classification"] == LABEL_UNCLASSIFIED
    ]
    passed = (
        not all_issues
        and not real_result_mismatches
        and not missing_known
        and not unexpected_failing
        and not unclassified_hunks
        and not register_issues
        and all(
            test_reports[t]["status"]
            in (
                STATUS_EQUIVALENT,
                STATUS_TIE,
                STATUS_PLAN,
                STATUS_ARCH,
            )
            for t in test_reports
            if t in known_divergences
        )
    )
    summary = {
        "artifacts_dir": str(artifacts_dir),
        "repo_dir": str(repo_dir),
        "expected_subdir": str(expected_dir),
        "total_tests": len(test_reports),
        "expected_total": expected_total,
        "known_divergences": list(known_divergences),
        "missing_known_divergences": missing_known,
        "status_counts": counts,
        "hunk_classification_counts": dict(sorted(hunk_counts.items())),
        "unexpected_failing_tests": unexpected_failing,
        "unclassified_hunk_count": len(unclassified_hunks),
        "real_result_mismatch_count": len(real_result_mismatches),
        "all_known_divergences_classified": not missing_known
        and all(
            test_reports[t]["status"] != STATUS_MISMATCH
            for t in test_reports
            if t in known_divergences
        ),
        "register": {
            "path": register_info["path"] if register_info else None,
            "sha256": register_info["sha256"] if register_info else None,
            "entry_count": register_info["entry_count"] if register_info else 0,
            "issue_count": len(register_issues),
        },
        "register_issue_count": len(register_issues),
        "ok": passed,
    }
    return {
        "summary": summary,
        "tests": test_reports,
        "issues": all_issues,
        "real_result_mismatches": real_result_mismatches,
        "unclassified_hunks": unclassified_hunks,
        "register": register_info,
        "register_issues": register_issues,
    }


# ---------------------------------------------------------------------------
# Reporting
# ---------------------------------------------------------------------------


def format_human_report(report: dict, verbose: bool = False) -> str:
    s = report["summary"]
    lines: List[str] = []
    lines.append("SQL regression semantic divergence report")
    lines.append(f"artifacts_dir: {s['artifacts_dir']}")
    lines.append(f"repo_dir: {s['repo_dir']}")
    lines.append(f"total_tests: {s['total_tests']} (expected_total={s['expected_total']})")
    sc = s["status_counts"]
    lines.append(
        "status_counts: "
        + ", ".join(f"{k}={sc.get(k, 0)}" for k in (
            STATUS_EQUIVALENT,
            STATUS_TIE,
            STATUS_PLAN,
            STATUS_ARCH,
            STATUS_MISMATCH,
        ))
    )
    lines.append(
        "hunk_classifications: "
        + (", ".join(f"{k}={v}" for k, v in s["hunk_classification_counts"].items()) or "none")
    )
    lines.append(
        "unclassified_hunks: %d; real_result_mismatches: %d; unexpected_failing_tests: %d"
        % (
            s["unclassified_hunk_count"],
            s["real_result_mismatch_count"],
            len(s["unexpected_failing_tests"]),
        )
    )
    reg = report.get("register")
    if reg is not None:
        lines.append(
            "register: path=%s sha256=%s entries=%d issues=%d"
            % (
                reg.get("path") or "(inline)",
                reg["sha256"],
                reg["entry_count"],
                len(reg.get("issues", [])),
            )
        )
        rat = reg.get("ratification", {})
        lines.append(
            "register_ratification: date=%s owner=%s basis=%s"
            % (rat.get("date"), rat.get("owner"), rat.get("basis"))
        )
        for issue in reg.get("issues", []):
            lines.append("    REGISTER ISSUE: " + json.dumps(issue, sort_keys=True))
    else:
        lines.append("register: none (evidence classifier mode only)")
    if s["missing_known_divergences"]:
        lines.append(
            "missing_known_divergences: " + ", ".join(s["missing_known_divergences"])
        )
    lines.append("")
    for test, rep in sorted(report["tests"].items()):
        if not rep["known_divergence"] and rep["status"] == STATUS_EQUIVALENT and not verbose:
            continue
        hunks = rep["hunks"]
        labels = sorted({h["classification"] for h in hunks})
        lines.append(
            f"- {test}: {rep['status']} (known={rep['known_divergence']}, "
            f"occurrences={len(rep['occurrences'])}, hunks={len(hunks)}"
            + (f", labels={','.join(labels)}" if labels else "")
            + ")"
        )
        for delta in rep["result_deltas"]:
            cls = delta.get("classification")
            if cls == LABEL_BALK:
                lines.append(
                    "    plan-dependent balk delta: expected NULL, actual %s (query: %s)"
                    % (delta.get("actual_value"), delta.get("query", ""))
                )
            elif cls == LABEL_SYSVIEWS:
                lines.append(
                    "    sysviews Caller tuples architectural delta: expected 1 row, actual 0 rows"
                )
            elif cls == LABEL_UNORDERED:
                lines.append(
                    "    unordered result verified as row multiset (no ORDER BY): %s"
                    % delta.get("query", "")
                )
            else:
                lines.append(f"    result delta: {cls}: {delta}")
        for issue in rep["issues"]:
            lines.append(f"    ISSUE: {json.dumps(issue, sort_keys=True)}")
        for occ in rep["occurrences"]:
            lines.append(
                "    batch %s: results=%s sha256=%s diffs=%s sha256=%s"
                % (
                    occ["batch"],
                    occ["results_path"],
                    occ["results_sha256"][:16],
                    occ["regression_diffs_path"] or "(none)",
                    occ["regression_diffs_sha256"][:16] or "(none)",
                )
            )
        if verbose:
            for h in hunks:
                lines.append(
                    "    hunk[%s] %s %s (+%d/-%d) %s"
                    % (
                        h.get("batch", "?"),
                        h["index"],
                        h["header"],
                        h["added_lines"],
                        h["removed_lines"],
                        h["classification"],
                    )
                )
    lines.append("")
    lines.append(
        "RESULT: %s" % ("OK (all known divergences classified; no real mismatch)" if s["ok"] else "FAIL")
    )
    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------


def build_arg_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        description=(
            "Classify pg_regress SQL regression divergences semantically without "
            "modifying expected outputs or SQL."
        )
    )
    p.add_argument(
        "--artifacts-dir",
        required=True,
        help="Artifacts directory containing sql/<batch>/results/*.out and regression.diffs",
    )
    p.add_argument(
        "--repo-dir",
        default=str(Path(__file__).resolve().parents[2]),
        help="Repository checkout containing the vendored expected outputs",
    )
    p.add_argument(
        "--json",
        action="store_true",
        help="Print the JSON report to stdout instead of the human report",
    )
    p.add_argument("--json-out", metavar="FILE", help="Write JSON report to FILE")
    p.add_argument("--report", metavar="FILE", help="Write human report to FILE")
    p.add_argument(
        "--verbose",
        action="store_true",
        help="Include every passing test and per-hunk details in the human report",
    )
    p.add_argument(
        "--expected-total",
        type=int,
        default=None,
        help="Require this many unique tests in the run (optional)",
    )
    p.add_argument(
        "--register",
        metavar="FILE",
        help=(
            "Ratified SQL divergence register JSON (default: "
            "<repo-dir>/scripts/regress/sql_divergence_register.json when present); "
            "validates status/labels/hunk budget per test"
        ),
    )
    p.add_argument(
        "--no-require-known",
        action="store_true",
        help=(
            "Do not require all 13 known-divergence tests to be present "
            "(for offline fixtures/subsets only)"
        ),
    )
    return p


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = build_arg_parser().parse_args(argv)
    artifacts_dir = Path(args.artifacts_dir)
    repo_dir = Path(args.repo_dir)
    register_path: Optional[Path]
    if args.register:
        register_path = Path(args.register)
    else:
        candidate = repo_dir / "scripts/regress/sql_divergence_register.json"
        register_path = candidate if candidate.is_file() else None
    register: Optional[dict] = None
    if register_path is not None:
        try:
            register = load_register(register_path)
        except RegisterError as exc:
            print(f"analyze_sql_divergences.py: error: {exc}", file=sys.stderr)
            return 1
    known = () if args.no_require_known else KNOWN_DIVERGENCES
    report = analyze_artifacts(
        artifacts_dir,
        repo_dir,
        known_divergences=known,
        expected_total=args.expected_total,
        register=register,
        register_path=register_path,
    )
    human = format_human_report(report, verbose=args.verbose)
    json_text = json.dumps(report, indent=2, sort_keys=True) + "\n"
    if args.json_out:
        out = Path(args.json_out)
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(json_text, encoding="utf-8")
    if args.report:
        out = Path(args.report)
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(human, encoding="utf-8")
    if args.json:
        sys.stdout.write(json_text)
    else:
        sys.stdout.write(human)
    return 0 if report["summary"]["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
