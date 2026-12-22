#!/usr/bin/env python3
"""security_ratchet.py — static security/panic ratchet for pgrust.

Counts a small set of memory-safety and panic-risk tokens in non-test Rust
source under crates/ and compares the per-crate totals against a committed
baseline (scripts/ci/security-baseline.json). The baseline may only shrink
without an explicit `--update`; any crate/metric increase fails `--check`.

This is a deliberately shallow, deterministic, stdlib-only text ratchet. It
does NOT judge reachability, soundness of unsafe blocks, or whether a panic is
safe in context. See docs/security/ratchet.md for the methodology, exclusions,
policy, and limitations.

Usage:
  python3 scripts/ci/security_ratchet.py --check [--json] [--root DIR]
  python3 scripts/ci/security_ratchet.py --update [--json] [--root DIR]
  python3 scripts/ci/security_ratchet.py --self-test
  python3 scripts/ci/security_ratchet.py --help

Exit codes:
  0  check/update/self-test succeeded (or --help)
  1  ratchet violation, missing/invalid baseline, or self-test failure
  2  usage error
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

SCHEMA_VERSION = 1
BASELINE_REL = "scripts/ci/security-baseline.json"
EXCLUDED_REFERENCE = "crates/postgres-18.6-reference"
LEDGER_DATA_PREFIXES = (
    "crates/gravity/lint/THREAD-STATE/",
    "crates/gravity/lint/SCOPE-DEBT/",
)

# Ordered metrics; this order is also used in JSON/text output.
METRICS = (
    "unsafe_count",
    "unwrap_expect",
    "panic",
    "unimplemented_todo",
)
METRIC_HELP = {
    "unsafe_count": "unsafe blocks + unsafe fn/impl/trait/extern items",
    "unwrap_expect": ".unwrap() and .expect( calls",
    "panic": "panic!( macro calls",
    "unimplemented_todo": "unimplemented!( / todo!( macro calls",
}

# Tokens are counted on source after comments/string/char literals and whole
# `#[cfg(test)]` items have been masked out (newlines preserved).
PATTERNS = (
    ("unsafe_count", re.compile(
        r"\bunsafe\b\s*(?:\{|(?:fn|impl|trait|extern)\b|auto\s+trait\b)"
    )),
    ("unwrap_expect", re.compile(
        r"\.\s*(?:unwrap\s*\(\s*\)|expect\s*\()"
    )),
    ("panic", re.compile(r"\bpanic!\s*\(")),
    ("unimplemented_todo", re.compile(r"\b(?:unimplemented|todo)!\s*\(")),
)

# Lexical masking: comments, strings, raw strings and char literals.
TOKEN_RE = re.compile(r'//|/\*|(?<![A-Za-z0-9_])(?:b|c)?r(#*)"|"|\'')
NON_NL_RE = re.compile(r"[^\n]")

# Attribute start and cfg predicate tokens. `#[cfg(test)]` and predicates that
# are only active under test (e.g. `#[cfg(all(test, feature = "x"))]`) are
# recognized; `cfg_attr(...)`, `not(test)`, and `any(...)` with non-test arms
# are intentionally not treated as test-only. See mask_cfg_test_items.
CFG_ATTR_RE = re.compile(r"#\s*\[")
CFG_TOKENS_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*|[(),=]")
IDENT_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
ITEM_KEYWORDS = {
    "mod", "fn", "impl", "struct", "enum", "union", "trait", "extern",
    "macro_rules", "macro", "static", "const", "type", "use", "pub",
    "unsafe", "async", "default", "auto",
}


def mask_non_code(text):
    """Mask comments, string literals, raw strings, and char literals.

    Replaces every masked character except newlines with a space, preserving
    both byte/character offsets and line numbers for robust later matching.
    """
    out = []
    n = len(text)
    pos = 0
    while pos < n:
        match = TOKEN_RE.search(text, pos)
        if match is None:
            out.append(text[pos:])
            break
        start = match.start()
        if start > pos:
            out.append(text[pos:start])
        token = match.group(0)
        if token == "//":
            end = text.find("\n", match.end())
            if end == -1:
                end = n
            out.append(NON_NL_RE.sub(" ", text[start:end]))
            pos = end
        elif token == "/*":
            i = match.end()
            depth = 1
            while i < n and depth:
                if text.startswith("/*", i):
                    depth += 1
                    i += 2
                elif text.startswith("*/", i):
                    depth -= 1
                    i += 2
                else:
                    i += 1
            out.append(NON_NL_RE.sub(" ", text[start:i]))
            pos = i
        elif token.endswith('"') and token != '"':
            # Raw string: r"...", r#"..."#, br#"..."#, cr#"..."#.
            hashes = match.group(1) or ""
            closing = '"' + hashes
            idx = text.find(closing, match.end())
            end = n if idx == -1 else idx + len(closing)
            out.append(NON_NL_RE.sub(" ", text[start:end]))
            pos = end
        elif token == '"':
            # Normal / byte / C string with backslash escapes.
            i = match.end()
            while i < n:
                ch = text[i]
                if ch == "\\":
                    i += 2
                elif ch == '"':
                    i += 1
                    break
                else:
                    i += 1
            if i > n:
                i = n
            out.append(NON_NL_RE.sub(" ", text[start:i]))
            pos = i
        else:
            # Single quote: char literal or lifetime. Only mask something that
            # looks like a complete char literal; lifetimes stay as code.
            end = _char_literal_end(text, start)
            if end is None:
                out.append(text[start:match.end()])
                pos = match.end()
            else:
                out.append(NON_NL_RE.sub(" ", text[start:end]))
                pos = end
    return "".join(out)


def _char_literal_end(text, start):
    """Return end offset if text[start] starts a Rust char literal, else None."""
    n = len(text)
    i = start + 1
    if i >= n or text[i] == "\n":
        return None
    if text[i] == "\\":
        # Escape: scan a short bounded window for the closing quote.
        k = i
        limit = min(n, i + 16)
        while k < limit:
            ch = text[k]
            if ch == "\n":
                return None
            if ch == "\\":
                k += 2
                continue
            if ch == "'":
                return k + 1
            k += 1
        return None
    if i + 1 < n and text[i + 1] == "'" and text[i] != "'":
        return i + 2
    return None


def _skip_attributes(code, j):
    """Skip whitespace and any further #[...] / #![...] attributes."""
    n = len(code)
    while True:
        while j < n and code[j].isspace():
            j += 1
        if j >= n or code[j] != "#":
            return j
        k = j + 1
        if k < n and code[k] == "!":
            k += 1
        if k >= n or code[k] != "[":
            return j
        depth = 0
        while k < n:
            ch = code[k]
            if ch == "[":
                depth += 1
            elif ch == "]":
                depth -= 1
                if depth == 0:
                    k += 1
                    break
            k += 1
        if depth != 0:
            return n
        j = k


def _attr_bracket_end(code, start):
    """Return offset just past the `]` matching code[start] == `[`."""
    depth = 0
    i = start
    n = len(code)
    while i < n:
        ch = code[i]
        if ch == "[":
            depth += 1
        elif ch == "]":
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    return None


def _parse_cfg_pred(tokens, i):
    """Parse one cfg predicate from token list; returns ((kind, children), i)."""
    if i >= len(tokens) or IDENT_RE.fullmatch(tokens[i]) is None:
        return None, i
    name = tokens[i]
    i += 1
    if i < len(tokens) and tokens[i] == "(":
        i += 1
        children = []
        if i < len(tokens) and tokens[i] == ")":
            i += 1
        else:
            while True:
                child, i = _parse_cfg_pred(tokens, i)
                if child is None:
                    return None, i
                children.append(child)
                if i < len(tokens) and tokens[i] == ",":
                    i += 1
                    continue
                if i < len(tokens) and tokens[i] == ")":
                    i += 1
                    break
                return None, i
        if name in ("all", "any", "not"):
            return (name, children), i
        return ("other", children), i
    if name == "test":
        return ("test", []), i
    if i < len(tokens) and tokens[i] == "=":
        # Masked string/key values carry no tokens; skip to the list separator.
        i += 1
        while i < len(tokens) and tokens[i] not in (",", ")"):
            i += 1
    return ("other", []), i


def _pred_is_test_only(node):
    """True if this cfg predicate can only be active under cfg(test)."""
    kind, children = node
    if kind == "test":
        return True
    if kind == "all":
        # all(test, feature = "x") is still test-only; any test-only conjunct
        # makes the whole conjunction test-only.
        return bool(children) and any(_pred_is_test_only(c) for c in children)
    if kind == "any":
        # any(test, feature = "x") is active outside tests too; every arm must
        # be test-only.
        return bool(children) and all(_pred_is_test_only(c) for c in children)
    # not(...) and unknown predicates are left counted conservatively.
    return False


def _is_cfg_test_attribute(body):
    """Return True for `cfg(test)` and test-only `all(...)` predicates."""
    tokens = CFG_TOKENS_RE.findall(body)
    if len(tokens) < 3 or tokens[0] != "cfg" or tokens[1] != "(":
        return False
    node, idx = _parse_cfg_pred(tokens, 2)
    if node is None or idx != len(tokens) - 1 or tokens[idx] != ")":
        return False
    return _pred_is_test_only(node)


def _matching_delimiter_end(code, start):
    """Return offset just past the delimiter matching an opener at start."""
    pairs = {")": "(", "]": "[", "}": "{"}
    stack = []
    i = start
    n = len(code)
    while i < n:
        ch = code[i]
        if ch in "([{":
            stack.append(ch)
        elif ch in ")]}":
            if not stack or stack[-1] != pairs[ch]:
                return None
            stack.pop()
            if not stack:
                return i + 1
        i += 1
    return None


def _find_macro_end(code, bang_pos):
    """Find end of a macro invocation starting at `!` position."""
    n = len(code)
    j = bang_pos + 1
    while j < n and code[j].isspace():
        j += 1
    # `macro_rules! name { ... }` has the macro name between `!` and the body.
    if j < n and code[j] not in "([{":
        ident = IDENT_RE.match(code, j)
        if ident is None:
            return None
        j = ident.end()
        while j < n and code[j].isspace():
            j += 1
    if j >= n or code[j] not in "([{":
        return None
    end = _matching_delimiter_end(code, j)
    if end is None:
        return None
    k = end
    while k < n and code[k].isspace():
        k += 1
    if k < n and code[k] == ";":
        end = k + 1
    return end


def _find_item_end(code, start):
    """Find the end offset of the item following a cfg attribute."""
    n = len(code)
    j = _skip_attributes(code, start)
    if j >= n:
        return None
    ident = IDENT_RE.match(code, j)
    if ident is None:
        return None
    keyword = ident.group(0)
    # Macro item such as `thread_local! { ... }`.
    k = ident.end()
    while k < n and code[k].isspace():
        k += 1
    if k < n and code[k] == "!":
        return _find_macro_end(code, k)
    if keyword not in ITEM_KEYWORDS:
        # Path-qualified macro item such as `foo::bar! { ... }`.
        m = k
        while m < n and code.startswith("::", m):
            m += 2
            part = IDENT_RE.match(code, m)
            if part is None:
                break
            m = part.end()
            while m < n and code[m].isspace():
                m += 1
        if m != k and m < n and code[m] == "!":
            return _find_macro_end(code, m)
        # Statement/expression-level cfg attrs are left counted (conservative).
        return None

    # Track all delimiter kinds uniformly: braces inside call parentheses,
    # closure blocks, arrays, attributes, and const expressions must not
    # terminate the item early (the W74 `pg_qsort` failure).
    pairs = {")": "(", "]": "[", "}": "{"}
    stack = []
    i = j
    while i < n:
        ch = code[i]
        if ch in "([{":
            stack.append(ch)
        elif ch in ")]}":
            if not stack or stack[-1] != pairs[ch]:
                return None
            stack.pop()
            # Only a top-level `}` closes a braced item; balanced `()`/`[]`
            # earlier in the item (fn parameters, `pub(crate)`, arrays, const
            # expressions) are interior delimiters.
            if not stack and ch == "}":
                end = i + 1
                m = end
                while m < n and code[m].isspace():
                    m += 1
                if m < n and code[m] == ";":
                    end = m + 1
                return end
        elif ch == ";" and not stack:
            return i + 1
        i += 1
    return None


def mask_cfg_test_items(code):
    """Mask whole test-only `#[cfg(...)]` items with balanced delimiters."""
    out = []
    cursor = 0
    pos = 0
    n = len(code)
    while pos < n:
        match = CFG_ATTR_RE.search(code, pos)
        if match is None:
            break
        bracket = code.find("[", match.start())
        attr_end = _attr_bracket_end(code, bracket)
        if attr_end is None:
            break
        body = code[bracket + 1:attr_end - 1]
        if not _is_cfg_test_attribute(body):
            pos = attr_end
            continue
        end = _find_item_end(code, attr_end)
        if end is None or end <= match.start():
            pos = attr_end
            continue
        out.append(code[cursor:match.start()])
        out.append(NON_NL_RE.sub(" ", code[match.start():end]))
        cursor = end
        pos = end
    out.append(code[cursor:])
    return "".join(out)


def is_excluded_path(rel):
    """Path-only exclusion heuristic. Documented in docs/security/ratchet.md."""
    if rel == EXCLUDED_REFERENCE or rel.startswith(EXCLUDED_REFERENCE + "/"):
        return True
    for prefix in LEDGER_DATA_PREFIXES:
        if rel.startswith(prefix):
            return True
    parts = rel.split("/")
    if any(part in ("tests", "testdata") for part in parts[:-1]):
        return True
    base = parts[-1]
    if base == "tests.rs" or base.endswith("_tests.rs"):
        return True
    return False


def iter_rust_files(root):
    """Return sorted repo-relative paths of scanned .rs files."""
    crates_dir = os.path.join(root, "crates")
    if not os.path.isdir(crates_dir):
        return []
    result = []
    reference_abs = os.path.join(root, EXCLUDED_REFERENCE)
    ledger_abs = tuple(os.path.join(root, prefix.rstrip("/"))
                       for prefix in LEDGER_DATA_PREFIXES)
    for dirpath, dirnames, filenames in os.walk(crates_dir):
        dirnames[:] = sorted(
            d for d in dirnames
            if d not in (".git", "target", "tests", "testdata")
        )
        # Prune the reference snapshot and lint ledger data directories.
        pruned = []
        for d in dirnames:
            full = os.path.join(dirpath, d)
            if full == reference_abs or full in ledger_abs:
                continue
            if any(full.startswith(prefix) for prefix in ledger_abs):
                continue
            pruned.append(d)
        dirnames[:] = pruned
        for fn in sorted(filenames):
            if not fn.endswith(".rs"):
                continue
            full = os.path.join(dirpath, fn)
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            if is_excluded_path(rel):
                continue
            result.append(rel)
    return sorted(result)


def crate_for_file(rel, root, cache):
    """Nearest ancestor directory with Cargo.toml (else crates/<top>)."""
    d = os.path.dirname(rel)
    if d in cache:
        return cache[d]
    orig = d
    chain = []
    result = None
    while True:
        if d in cache:
            result = cache[d]
            break
        if os.path.isfile(os.path.join(root, d, "Cargo.toml")):
            result = d
            break
        if d in ("", ".", "crates"):
            break
        chain.append(d)
        parent = os.path.dirname(d)
        if parent == d:
            break
        d = parent
    if result is None:
        parts = orig.split("/")
        result = "crates/" + parts[1] if len(parts) > 1 and parts[0] == "crates" else "crates"
    for item in chain:
        cache[item] = result
    cache[orig] = result
    return result


def count_code(code):
    """Return (counts, first up-to-3 match line numbers per metric)."""
    counts = {}
    lines = {}
    for name, pattern in PATTERNS:
        count = 0
        sample_lines = []
        for match in pattern.finditer(code):
            count += 1
            if len(sample_lines) < 3:
                pos = match.start()
                sample_lines.append(code.count("\n", 0, pos) + 1)
        counts[name] = count
        if sample_lines:
            lines[name] = sample_lines
    return counts, lines


def scan(root):
    """Scan root/crates and return aggregate + per-file/per-crate detail."""
    cache = {}
    crates = {}
    files = {}
    file_crates = {}
    file_lines = {}
    totals = {"files": 0, "crates": 0}
    for metric in METRICS:
        totals[metric] = 0
    for rel in iter_rust_files(root):
        full = os.path.join(root, rel)
        with open(full, "r", encoding="utf-8", errors="replace") as handle:
            text = handle.read()
        clean = mask_non_code(text)
        clean = mask_cfg_test_items(clean)
        counts, lines = count_code(clean)
        crate = crate_for_file(rel, root, cache)
        entry = crates.setdefault(crate, {"files": 0})
        for metric in METRICS:
            entry.setdefault(metric, 0)
        entry["files"] += 1
        files[rel] = dict(counts)
        file_crates[rel] = crate
        if lines:
            file_lines[rel] = lines
        totals["files"] += 1
        for metric in METRICS:
            value = counts[metric]
            entry[metric] += value
            totals[metric] += value
    totals["crates"] = len(crates)
    return {
        "root": os.path.abspath(root),
        "crates": {key: crates[key] for key in sorted(crates)},
        "files": files,
        "file_crates": file_crates,
        "file_lines": file_lines,
        "totals": totals,
    }


def baseline_path(root):
    return os.path.join(root, BASELINE_REL)


def load_baseline(root):
    path = baseline_path(root)
    if not os.path.isfile(path):
        raise FileNotFoundError(path)
    with open(path, "r", encoding="utf-8") as handle:
        data = json.load(handle)
    if not isinstance(data, dict):
        raise ValueError("baseline root is not a JSON object")
    if data.get("schema") != SCHEMA_VERSION:
        raise ValueError(
            "unsupported baseline schema %r (expected %d)"
            % (data.get("schema"), SCHEMA_VERSION)
        )
    crates = data.get("crates")
    if not isinstance(crates, dict):
        raise ValueError("baseline lacks a 'crates' object")
    return data


def compute_deltas(baseline, current):
    """Compare per-crate metric counts; returns (violations, reductions)."""
    base_crates = baseline.get("crates", {})
    cur_crates = current["crates"]
    violations = []
    reductions = []
    for crate in sorted(set(base_crates) | set(cur_crates)):
        base = base_crates.get(crate, {})
        cur = cur_crates.get(crate, {})
        for metric in METRICS:
            b = int(base.get(metric, 0))
            c = int(cur.get(metric, 0))
            if c > b:
                violations.append({
                    "crate": crate,
                    "metric": metric,
                    "baseline": b,
                    "current": c,
                    "delta": c - b,
                })
            elif c < b:
                reductions.append({
                    "crate": crate,
                    "metric": metric,
                    "baseline": b,
                    "current": c,
                    "delta": c - b,
                })
    return violations, reductions


def _top_offenders(current, limit=5):
    """Per metric, top crates by current count."""
    result = {}
    for metric in METRICS:
        crates = []
        for crate, data in current["crates"].items():
            count = int(data.get(metric, 0))
            if count <= 0:
                continue
            crates.append((count, crate))
        crates.sort(key=lambda item: (-item[0], item[1]))
        result[metric] = [{"crate": c, "count": n} for n, c in crates[:limit]]
    return result


def _top_metric_files(current, metric, crates=None, limit=5):
    rows = []
    file_crates = current.get("file_crates", {})
    for rel, counts in current["files"].items():
        count = int(counts.get(metric, 0))
        if count <= 0:
            continue
        crate = file_crates.get(rel)
        if crates is not None and crate not in crates:
            continue
        rows.append((count, rel))
    rows.sort(key=lambda item: (-item[0], item[1]))
    out = []
    lines = current.get("file_lines", {})
    for count, rel in rows[:limit]:
        out.append({
            "path": rel,
            "count": count,
            "lines": lines.get(rel, {}).get(metric, []),
        })
    return out


def build_baseline(current):
    return {
        "schema": SCHEMA_VERSION,
        "description": (
            "Static security/panic ratchet baseline. Per-crate counts of "
            "unsafe_count, unwrap_expect, panic, and unimplemented_todo in "
            "non-test Rust source under crates/. Only decreases are allowed "
            "without --update; see docs/security/ratchet.md."
        ),
        "methodology": "docs/security/ratchet.md",
        "generated_by": "python3 scripts/ci/security_ratchet.py --update",
        "metrics": list(METRICS),
        "totals": current["totals"],
        "crates": current["crates"],
    }


def dump_json(obj):
    return json.dumps(obj, indent=2, sort_keys=True) + "\n"


def print_totals(totals):
    print(
        "security-ratchet: %d files in %d crates | unsafe_count=%d "
        "unwrap_expect=%d panic=%d unimplemented_todo=%d"
        % (
            totals.get("files", 0),
            totals.get("crates", 0),
            totals.get("unsafe_count", 0),
            totals.get("unwrap_expect", 0),
            totals.get("panic", 0),
            totals.get("unimplemented_todo", 0),
        )
    )


def cmd_update(root, as_json):
    current = scan(root)
    baseline = build_baseline(current)
    path = baseline_path(root)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(dump_json(baseline))
    if as_json:
        print(dump_json({
            "mode": "update",
            "ok": True,
            "baseline": BASELINE_REL,
            "totals": current["totals"],
            "crates": len(current["crates"]),
        }))
    else:
        print_totals(current["totals"])
        print("security-ratchet: wrote %s" % BASELINE_REL)
    return 0


def cmd_check(root, as_json):
    try:
        baseline = load_baseline(root)
    except FileNotFoundError:
        message = (
            "baseline missing: %s does not exist; run "
            "'python3 scripts/ci/security_ratchet.py --update' and review the "
            "diff" % BASELINE_REL
        )
        if as_json:
            print(dump_json({"mode": "check", "ok": False,
                             "error": "baseline_missing", "message": message}))
        print("FAIL: " + message, file=sys.stderr)
        return 1
    except (ValueError, OSError) as exc:
        message = "invalid baseline %s: %s" % (BASELINE_REL, exc)
        if as_json:
            print(dump_json({"mode": "check", "ok": False,
                             "error": "baseline_invalid", "message": message}))
        print("FAIL: " + message, file=sys.stderr)
        return 1

    current = scan(root)
    violations, reductions = compute_deltas(baseline, current)
    baseline_totals = baseline.get("totals", {})
    if not as_json:
        print_totals(current["totals"])

    if violations:
        # Attach per-file detail for the failing crate/metric pairs.
        file_crates = current.get("file_crates", {})
        top = _top_offenders(current)
        if as_json:
            enriched = []
            for violation in violations:
                crate = violation["crate"]
                metric = violation["metric"]
                rows = []
                for rel, counts in current["files"].items():
                    count = int(counts.get(metric, 0))
                    if count <= 0 or file_crates.get(rel) != crate:
                        continue
                    rows.append({
                        "path": rel,
                        "count": count,
                        "lines": current.get("file_lines", {}).get(rel, {}).get(metric, []),
                    })
                rows.sort(key=lambda r: (-r["count"], r["path"]))
                item = dict(violation)
                item["top_files"] = rows[:5]
                enriched.append(item)
            print(dump_json({
                "mode": "check",
                "ok": False,
                "baseline": BASELINE_REL,
                "totals": current["totals"],
                "baseline_totals": baseline_totals,
                "violations": enriched,
                "reductions": reductions,
                "top_offenders": top,
            }))
        else:
            print("FAIL: security ratchet exceeded by %d crate/metric pair(s):"
                  % len(violations))
            for violation in violations:
                print(
                    "  %s: %s baseline=%d current=%d delta=+%d"
                    % (violation["crate"], violation["metric"],
                       violation["baseline"], violation["current"],
                       violation["delta"])
                )
                for row in _top_metric_files(current, violation["metric"],
                                             {violation["crate"]}, limit=3):
                    loc = ""
                    if row["lines"]:
                        loc = " (first line %d)" % row["lines"][0]
                    print("    %s: %d%s" % (row["path"], row["count"], loc))
            print("Top offending crates in current tree:")
            for metric in METRICS:
                rows = top[metric]
                if not rows:
                    continue
                summary = ", ".join(
                    "%s=%d" % (row["crate"], row["count"]) for row in rows
                )
                print("  %s: %s" % (metric, summary))
            if reductions:
                print(
                    "note: %d crate/metric decrease(s) present; run --update "
                    "after review to lock in the lower baseline." % len(reductions)
                )
        return 1

    if as_json:
        print(dump_json({
            "mode": "check",
            "ok": True,
            "baseline": BASELINE_REL,
            "totals": current["totals"],
            "baseline_totals": baseline_totals,
            "violations": [],
            "reductions": reductions,
        }))
    else:
        print("security-ratchet: OK (no crate/metric exceeds baseline)")
        if reductions:
            print(
                "note: %d crate/metric decrease(s) available to ratchet down; "
                "run --update after review." % len(reductions)
            )
    return 0


def _write(path, content):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(content)


def self_test():
    """Hermetic fixture test of counting, exclusions, ratchet behavior, JSON."""
    script = os.path.abspath(__file__)
    tmp = tempfile.mkdtemp(prefix="pgrust-ratchet-self-test-")
    checks = 0

    def run(args, expect_rc=None):
        proc = subprocess.run(
            [sys.executable, script] + args,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            universal_newlines=True,
        )
        if expect_rc is not None and proc.returncode != expect_rc:
            raise AssertionError(
                "command %r exited %d (expected %d)\nstdout:\n%s\nstderr:\n%s"
                % (args, proc.returncode, expect_rc, proc.stdout, proc.stderr)
            )
        return proc

    try:
        root = os.path.join(tmp, "repo")
        _write(os.path.join(root, "crates/alpha/Cargo.toml"),
               "[package]\nname = \"alpha\"\n")
        _write(os.path.join(root, "crates/beta/Cargo.toml"),
               "[package]\nname = \"beta\"\n")
        alpha_src = '''\
// comment: unsafe { .unwrap() panic!("ignored")
/* block unsafe { .unwrap() } /* nested panic!("ignored") */ */
pub unsafe fn one(x: *const u8) -> u8 {
    unsafe { *x }
}
unsafe impl Send for Marker {}
unsafe trait MarkerTrait {}
let _s = "unsafe { .unwrap() panic!(\\"ignored\\") }";
let _r = r#"unsafe { .unwrap() }"#;
fn chars() { let _ = '{'; let _ = '\\''; let _lt: &'static str = "x"; }
fn calls(o: Option<u8>) {
    let _ = o.unwrap();
    let _ = o.expect("boom");
    panic!("boom");
    todo!();
    unimplemented!();
}
#[cfg(test)]
mod tests {
    #[test]
    fn t() {
        let _ = Some(1u8).unwrap();
        panic!("test-only");
        unsafe {}
    }
}
'''
        _write(os.path.join(root, "crates/alpha/src/lib.rs"), alpha_src)
        # W74 regression: whole #[cfg(test)] items must be masked even with
        # closures/blocks inside call parentheses, nested delimiters, extra
        # attributes, impl/fn/const/static/mod/macro items, and cfg(all(test)).
        # Items that are not test-only remain conservatively counted.
        _write(os.path.join(root, "crates/masked/Cargo.toml"),
               "[package]\nname = \"masked\"\n")
        masked_src = '''\
// Production code that must stay counted: one unsafe and one unwrap/panic.
fn prod(o: Option<u8>) {
    let _ = o.unwrap();
    panic!("prod");
    unsafe { }
}
#[cfg(test)]
mod tests {
    fn closure_in_call() {
        foo(|| {
            let _ = Some(1u8).unwrap();
        });
    }
    fn after_closure(o: Option<u8>) {
        let _ = o.unwrap();
        panic!("test-only-after-closure");
        unsafe {}
    }
    fn nested_delims() {
        let _ = (vec![1u8]).iter().map(|v| {
            v.expect("test")
        }).collect::<Vec<_>>();
        let _ = (vec![Some(1u8)]).into_iter().flatten()
            .map(|v| { v.unwrap() }).count();
    }
    #[allow(dead_code)]
    #[test]
    fn strings_and_comments() {
        let _s = "} .unwrap() panic!(\\"x\\") {";
        let _r = r#"}{ unsafe {} .expect("x")"#;
        /* } unsafe { .unwrap() } */
        let _c = '}';
        assert_eq!(_c, '}');
    }
}
fn kept_after_mod(o: Option<u8>) {
    let _ = o.unwrap();
}
#[cfg(test)]
impl Widget {
    fn helper(&self) {
        self.run(|| { self.inner.expect("test-only"); });
        panic!("test-only-impl");
    }
}
#[cfg(test)]
fn cfg_fn(o: Option<u8>) {
    o.unwrap();
}
fn kept_after_cfg_fn() {
    panic!("kept-after-fn");
}
#[cfg(test)]
const _TEST: Option<u8> = None;
#[cfg(test)]
static _TEST_STATIC: u8 = 1;
#[cfg(test)]
mod decl_tests;
#[cfg(test)]
thread_local! {
    static TEST_LOCAL: std::cell::Cell<u8> =
        const { std::cell::Cell::new(0) };
}
#[cfg(test)]
macro_rules! test_macro {
    () => {{
        let _ = Some(1u8).unwrap();
    }};
}
fn kept_after_macro(o: Option<u8>) {
    let _ = o.expect("kept-after-macro");
}
#[cfg(test)]
outer_macro! {
    fn macro_body(o: Option<u8>) {
        { let _ = o.unwrap(); }
    }
}
#[cfg(test)]
#[allow(dead_code)]
pub(crate) mod attr_tests {
    fn f(o: Option<u8>) {
        foo(|| { o.unwrap(); });
        o.expect("test-only-after-closure");
    }
}
#[cfg(all(test, feature = "extra"))]
mod all_test_tests {
    fn cfg_all(o: Option<u8>) {
        foo(|| { o.expect("all-test-only"); });
    }
}
// Not test-only (conservatively counted):
#[cfg(not(test))]
fn not_test(o: Option<u8>) {
    let _ = o.unwrap();
}
#[cfg(any(test, feature = "extra"))]
fn any_test() {
    panic!("any-test-is-not-test-only");
}
#[cfg_attr(test, allow(dead_code))]
fn cfg_attr_only(o: Option<u8>) {
    let _ = o.expect("cfg-attr-is-not-test-only");
}
fn stmt_level(o: Option<u8>) {
    #[cfg(test)]
    let _ = o.unwrap();
}
'''
        _write(os.path.join(root, "crates/masked/src/lib.rs"), masked_src)
        # Direct masker check: newlines (line numbers) are preserved.
        masked_once = mask_cfg_test_items(mask_non_code(masked_src))
        assert masked_once.count("\n") == masked_src.count("\n")
        checks += 1
        # Excluded paths that must contribute nothing.
        excluded = {
            "crates/alpha/tests/integration.rs": "fn f(){ unsafe {} panic!(\"x\"); }\n",
            "crates/alpha/src/foo_tests.rs": "fn f(){ unsafe {} panic!(\"x\"); }\n",
            "crates/alpha/src/tests.rs": "fn f(){ unsafe {} panic!(\"x\"); }\n",
            "crates/alpha/testdata/fixture.rs": "fn f(){ unsafe {} panic!(\"x\"); }\n",
            "crates/postgres-18.6-reference/contrib/x.rs": "fn f(){ unsafe {} panic!(\"x\"); }\n",
            "crates/gravity/lint/THREAD-STATE/foo.src.lib.rs": "prose .unwrap() unsafe { }\n",
            "crates/gravity/lint/SCOPE-DEBT/foo.src.lib.rs": "prose .unwrap() unsafe { }\n",
        }
        for rel, content in excluded.items():
            _write(os.path.join(root, rel), content)
        # beta has a nested crate; files map to nearest Cargo.toml.
        _write(os.path.join(root, "crates/beta/src/lib.rs"),
               "fn b(o: Option<u8>) { let _ = o.unwrap(); }\n")
        _write(os.path.join(root, "crates/beta/inner/Cargo.toml"),
               "[package]\nname = \"inner\"\n")
        _write(os.path.join(root, "crates/beta/inner/src/lib.rs"),
               "fn c(o: Option<u8>) { let _ = o.expect(\"x\"); }\n")

        # Update baseline and verify exact fixture counts.
        run(["--root", root, "--update"], expect_rc=0)
        baseline_file = os.path.join(root, BASELINE_REL)
        with open(baseline_file, "r", encoding="utf-8") as handle:
            baseline = json.load(handle)
        alpha = baseline["crates"]["crates/alpha"]
        assert alpha["unsafe_count"] == 4, alpha
        assert alpha["unwrap_expect"] == 2, alpha
        assert alpha["panic"] == 1, alpha
        assert alpha["unimplemented_todo"] == 2, alpha
        assert baseline["crates"]["crates/beta"]["unwrap_expect"] == 1
        assert baseline["crates"]["crates/beta/inner"]["unwrap_expect"] == 1
        masked = baseline["crates"]["crates/masked"]
        assert masked["unsafe_count"] == 1, masked
        assert masked["unwrap_expect"] == 6, masked
        assert masked["panic"] == 3, masked
        assert masked["unimplemented_todo"] == 0, masked
        assert baseline["totals"]["files"] == 4, baseline["totals"]
        assert baseline["totals"]["crates"] == 4, baseline["totals"]
        checks += 13

        # Deterministic update output.
        with open(baseline_file, "rb") as handle:
            first = handle.read()
        run(["--root", root, "--update"], expect_rc=0)
        with open(baseline_file, "rb") as handle:
            second = handle.read()
        assert first == second, "baseline update is not deterministic"
        checks += 1

        # Clean check passes.
        proc = run(["--root", root, "--check"], expect_rc=0)
        assert "OK" in proc.stdout
        checks += 1

        # Regression fails with per-crate delta and file/line detail.
        beta_file = os.path.join(root, "crates/beta/src/lib.rs")
        _write(beta_file, "fn b(o: Option<u8>) {\n    let _ = o.unwrap();\n    unsafe {}\n}\n")
        proc = run(["--root", root, "--check"], expect_rc=1)
        assert "crates/beta: unsafe_count baseline=0 current=1 delta=+1" in proc.stdout, proc.stdout
        assert "crates/beta/src/lib.rs" in proc.stdout, proc.stdout
        proc = run(["--root", root, "--check", "--json"], expect_rc=1)
        data = json.loads(proc.stdout)
        assert data["ok"] is False
        assert any(v["crate"] == "crates/beta" and v["metric"] == "unsafe_count"
                   and v["delta"] == 1 for v in data["violations"])
        assert data["violations"][0]["top_files"][0]["path"] == "crates/beta/src/lib.rs"
        assert data["violations"][0]["top_files"][0]["lines"] == [3]
        checks += 4

        # New crate with a metric also trips the ratchet.
        _write(os.path.join(root, "crates/gamma/Cargo.toml"),
               "[package]\nname = \"gamma\"\n")
        _write(os.path.join(root, "crates/gamma/src/lib.rs"),
               "fn g() { panic!(\"new\"); }\n")
        proc = run(["--root", root, "--check"], expect_rc=1)
        assert "crates/gamma: panic baseline=0 current=1 delta=+1" in proc.stdout
        checks += 1

        # A reduction alone passes without rewriting the baseline.
        _write(beta_file, "fn b() {}\n")
        _write(os.path.join(root, "crates/gamma/src/lib.rs"), "fn g() {}\n")
        proc = run(["--root", root, "--check"], expect_rc=0)
        assert "OK" in proc.stdout
        proc = run(["--root", root, "--check", "--json"], expect_rc=0)
        data = json.loads(proc.stdout)
        assert data["ok"] is True
        assert any(r["crate"] == "crates/beta" and r["metric"] == "unwrap_expect"
                   and r["delta"] == -1 for r in data["reductions"]), data["reductions"]
        checks += 2

        # Missing baseline gives a clear failure.
        os.remove(baseline_file)
        proc = run(["--root", root, "--check"], expect_rc=1)
        assert "baseline missing" in proc.stderr.lower()
        proc = run(["--root", root, "--check", "--json"], expect_rc=1)
        assert json.loads(proc.stdout)["error"] == "baseline_missing"
        checks += 2

        # --help works.
        proc = run(["--help"], expect_rc=0)
        assert "--check" in proc.stdout and "--update" in proc.stdout
        checks += 1

        print("security-ratchet self-test: OK (%d checks)" % checks)
        return 0
    except AssertionError as exc:
        import traceback
        traceback.print_exc()
        print("security-ratchet self-test: FAIL: %s" % exc, file=sys.stderr)
        return 1
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="security_ratchet.py",
        description=(
            "Static ratchet for unsafe/panic-risk tokens under crates/ "
            "(see docs/security/ratchet.md)."
        ),
    )
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true",
                      help="compare current counts to baseline; fail on increase")
    mode.add_argument("--update", action="store_true",
                      help="regenerate scripts/ci/security-baseline.json")
    mode.add_argument("--self-test", action="store_true",
                      help="run hermetic fixture self-test")
    parser.add_argument("--json", action="store_true",
                        help="emit machine-readable JSON")
    parser.add_argument("--root", default=None,
                        help="repository root (default: script's repo)")
    args = parser.parse_args(argv)
    if args.self_test:
        if args.json or args.root:
            parser.error("--self-test does not accept --json or --root")
        return self_test()
    if not args.check and not args.update:
        parser.error("one of --check, --update, or --self-test is required")
    root = args.root
    if root is None:
        root = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
    root = os.path.abspath(root)
    if not os.path.isdir(os.path.join(root, "crates")):
        message = "root has no crates/ directory: %s" % root
        if args.json:
            print(dump_json({"mode": "check" if args.check else "update",
                             "ok": False, "error": "missing_crates_dir",
                             "message": message}))
        print("FAIL: " + message, file=sys.stderr)
        return 1
    if args.update:
        return cmd_update(root, args.json)
    return cmd_check(root, args.json)


if __name__ == "__main__":
    sys.exit(main())
