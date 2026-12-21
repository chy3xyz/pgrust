#!/usr/bin/env python3
"""check_doc_paths.py — gate repo-relative path citations in markdown docs.

Scans markdown files (by default: top-level *.md, docs/**/*.md,
proofs/README.md, crates/README.md, benchmarks/README.md,
deploy/**/*.md, scripts/**/*.md) for repo-relative file/dir path
citations in inline backticks and relative markdown links, and verifies
that each cited path exists in the checkout.

This is a deterministic, stdlib-only drift gate. It intentionally ignores
URLs/URI schemes, absolute paths, shell variables/globs/placeholders
(`$`, `*`, `<...>`, `...`, `{...}`), anchors/fragments, and code inside
fenced code blocks or HTML comments. Trailing line references
(`path.rs:12-34`, `path.md:1,4`) and Rust symbol suffixes (`path.rs::sym`)
are stripped before checking the underlying path.

Bare (slash-less) citations are only checked for markdown documents
(`*.md`); they resolve against the repo root, the citing file's
directory, or any tracked/non-ignored markdown basename in the tree.
Paths containing `/` are only treated as repo-relative when their first
component is a top-level repo entry (plus historical documented-absent
roots such as `notes/`).

Intentionally documented-absent citations are listed in
`scripts/ci/doc_path_allowlist.txt` as `path<TAB>reason` lines. An
allowlist entry ending in `/` covers that directory and its children.
Blank lines and `#` comments are ignored.

Exit codes:
  0  every non-allowlisted citation exists (or --help)
  1  one or more non-allowlisted citations are missing
  2  usage/config error (e.g. unreadable input or malformed allowlist)
"""

from __future__ import annotations

import argparse
import glob
import json
import os
import re
import sys
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple
from urllib.parse import unquote

DEFAULT_ALLOWLIST = "scripts/ci/doc_path_allowlist.txt"

# Default markdown scan set (repository-root relative).
DEFAULT_GLOBS = (
    "*.md",
    "docs/**/*.md",
    "proofs/README.md",
    "crates/README.md",
    "benchmarks/README.md",
    "deploy/**/*.md",
    "scripts/**/*.md",
)

# Generated/VCS directories never treated as repo-root path prefixes and
# skipped when building the markdown basename index.
EXCLUDED_ROOT_NAMES = {".git", "target", "node_modules", ".venv", "__pycache__"}

# Historical top-level roots referenced by docs but absent in this checkout;
# they are scanned so the allowlist can account for them explicitly.
EXTRA_REPO_ROOTS = {"notes"}

# Inline code span on a single line.
CODE_SPAN_RE = re.compile(r"`([^`\n]+)`")
# Inline markdown link/image: ![alt](target) or [text](target).
LINK_RE = re.compile(r"!?\[[^\]]*\]\(([^)\n]*)\)")
# Trailing `:12`, `:12-34`, `:1,4-5,9` (and optional extra :col) line refs.
LINE_REF_RE = re.compile(r":\d+(?:[-,:]\d+)*$")
# Rust `::symbol` suffix.
SYMBOL_RE = re.compile(r"::[A-Za-z0-9_]+$")
# Allowed characters in a repo-relative path token.
PATH_CHARS_RE = re.compile(r"^[A-Za-z0-9_./-]+$")
# Characters/markers that indicate a placeholder, glob, variable, or URL.
PLACEHOLDER_CHARS = set("<>*$@{}[]?\\")
URI_SCHEME_RE = re.compile(r"^[A-Za-z][A-Za-z0-9+.-]*:")


class ConfigError(Exception):
    """Invalid CLI input, path list, or allowlist configuration."""


def eprint(*args: object) -> None:
    print(*args, file=sys.stderr)


def mask_illustrative_blocks(text: str) -> str:
    """Blank fenced code blocks and HTML comments, preserving newlines/length."""
    out = list(text)
    fence: Optional[str] = None
    offset = 0
    for line in text.splitlines(keepends=True):
        stripped = line.lstrip()
        if fence is None:
            if stripped.startswith("```") or stripped.startswith("~~~"):
                fence = "```" if stripped.startswith("```") else "~~~"
                for j, ch in enumerate(line):
                    if ch != "\n":
                        out[offset + j] = " "
        else:
            for j, ch in enumerate(line):
                if ch != "\n":
                    out[offset + j] = " "
            if stripped.startswith(fence):
                fence = None
        offset += len(line)
    masked = "".join(out)
    # Mask HTML comments.
    result = list(masked)
    for match in re.finditer(r"<!--.*?-->", masked, flags=re.DOTALL):
        for j, ch in enumerate(match.group(0)):
            if ch != "\n":
                result[match.start() + j] = " "
    return "".join(result)


def default_markdown_paths(root: Path) -> List[str]:
    found = set()
    for pattern in DEFAULT_GLOBS:
        for path in glob.glob(str(root / pattern), recursive=True):
            if os.path.isfile(path):
                found.add(Path(path).resolve().relative_to(root.resolve()).as_posix())
    return sorted(found)


def expand_paths(root: Path, requested: Optional[Sequence[str]]) -> List[str]:
    if not requested:
        return default_markdown_paths(root)
    found = set()
    for item in requested:
        raw = Path(item)
        if raw.is_absolute():
            matches = [raw] if raw.is_file() else []
            for match in matches:
                try:
                    found.add(match.resolve().relative_to(root.resolve()).as_posix())
                except ValueError:
                    raise ConfigError(f"path is outside root: {item}")
            if not matches:
                raise ConfigError(f"path not found: {item}")
            continue
        candidate = root / item
        if candidate.is_file():
            try:
                found.add(candidate.resolve().relative_to(root.resolve()).as_posix())
            except ValueError:
                raise ConfigError(f"path is outside root: {item}")
            continue
        matches = [p for p in glob.glob(str(candidate), recursive=True) if os.path.isfile(p)]
        if not matches:
            raise ConfigError(f"path/glob matched no files: {item}")
        for match in matches:
            found.add(Path(match).resolve().relative_to(root.resolve()).as_posix())
    return sorted(found)


class RepoFS:
    """Exact-case path existence checks rooted at the repository checkout."""

    def __init__(self, root: Path) -> None:
        self.root = root.resolve()
        self._dir_cache: Dict[Path, set] = {}
        self._md_basenames: Optional[set] = None

    def _entries(self, directory: Path) -> set:
        cached = self._dir_cache.get(directory)
        if cached is None:
            try:
                cached = set(os.listdir(directory))
            except OSError:
                cached = set()
            self._dir_cache[directory] = cached
        return cached

    def exists_rel(self, rel_posix: str) -> bool:
        rel = rel_posix.replace("\\", "/")
        if not rel or rel in (".", "./"):
            return False
        # Normalize `a/./b` and `a//b` without touching the filesystem.
        parts = [p for p in rel.split("/") if p not in ("", ".")]
        if not parts:
            return False
        cur = self.root
        for part in parts:
            if part == "..":
                if cur == self.root or self.root not in cur.parents:
                    return False
                cur = cur.parent
                continue
            if part not in self._entries(cur):
                return False
            cur = cur / part
        return cur.exists() or cur.is_symlink()

    def resolve_rel(self, base_dir_rel: str, target: str) -> Optional[str]:
        """Resolve target against base_dir_rel inside root; return root rel or None."""
        base = (self.root / base_dir_rel) if base_dir_rel else self.root
        combined = os.path.normpath(os.path.join(str(base), target))
        root_str = str(self.root)
        if combined != root_str and not combined.startswith(root_str + os.sep):
            return None
        return os.path.relpath(combined, root_str).replace(os.sep, "/")

    def md_basenames(self) -> set:
        if self._md_basenames is None:
            names = set()
            for dirpath, dirnames, filenames in os.walk(self.root):
                dirnames[:] = [d for d in dirnames if d not in EXCLUDED_ROOT_NAMES]
                for filename in filenames:
                    if filename.lower().endswith(".md"):
                        names.add(filename)
            self._md_basenames = names
        return self._md_basenames


def top_level_roots(root: Path) -> set:
    roots = set(EXTRA_REPO_ROOTS)
    try:
        for name in os.listdir(root):
            if name not in EXCLUDED_ROOT_NAMES:
                roots.add(name)
    except OSError:
        pass
    return roots


def tokenize_atom(word: str) -> Optional[str]:
    """Clean one whitespace-separated word from an inline code span."""
    word = word.strip().strip("()[]'\"`,;:")
    if not word:
        return None
    # Handle --option=path and VAR=path.
    if "=" in word:
        word = word.rsplit("=", 1)[1].strip().strip("()[]'\"`,;:")
    if not word:
        return None
    if "..." in word:
        return None
    if any(ch in PLACEHOLDER_CHARS for ch in word):
        return None
    if word.startswith(("-", "/", "~", "$")):
        return None
    if "://" in word or word.startswith(("www.", "mailto:", "git@")):
        return None
    # Strip anchor/fragment, Rust ::symbol, and trailing line refs.
    word = word.split("#", 1)[0]
    word = LINE_REF_RE.sub("", word)
    word = SYMBOL_RE.sub("", word)
    word = LINE_REF_RE.sub("", word)
    word = word.rstrip(".")
    if not word:
        return None
    if word.startswith("."):
        # Keep .cargo/.../.github/...; reject lone dots.
        if word in (".", "..", "./", "../"):
            return None
    if ":" in word or "//" in word:
        return None
    if not PATH_CHARS_RE.match(word):
        return None
    return word


def normalize_code_path(token: str, top_roots: set) -> Optional[str]:
    """Return a checkable citation key or None if not repo-relative."""
    if "/" not in token:
        # Only bare markdown doc citations are checked.
        if not token.lower().endswith(".md"):
            return None
        return token
    first = token.split("/", 1)[0]
    if first in (".", ".."):
        return token
    if first not in top_roots:
        return None
    return token


def parse_code_citations(text: str, top_roots: set) -> List[Tuple[int, str, str]]:
    """Return (line, token, kind) for inline-code path citations."""
    results = []
    for match in CODE_SPAN_RE.finditer(text):
        line = text.count("\n", 0, match.start()) + 1
        for word in match.group(1).split():
            token = tokenize_atom(word)
            if token is None:
                continue
            key = normalize_code_path(token, top_roots)
            if key is not None:
                results.append((line, key, "code"))
    return results


def parse_link_target(raw: str) -> Optional[str]:
    """Extract a relative local link target from the (...) destination."""
    raw = raw.strip()
    if not raw:
        return None
    if raw.startswith("<"):
        end = raw.find(">")
        if end == -1:
            return None
        raw = raw[1:end]
    else:
        # Drop optional markdown title: (path "title").
        parts = raw.split()
        if not parts:
            return None
        raw = parts[0]
    raw = raw.strip()
    if not raw or raw.startswith(("#", "/", "//", "~", "$")):
        return None
    if URI_SCHEME_RE.match(raw):
        return None
    if any(ch in raw for ch in "<>"):
        return None
    raw = raw.split("#", 1)[0].split("?", 1)[0]
    raw = unquote(raw)
    if not raw or "..." in raw or any(ch in raw for ch in "*$"):
        return None
    return raw


def parse_link_citations(
    text: str, file_rel: str, fs: RepoFS
) -> List[Tuple[int, str, str]]:
    """Return (line, root-relative target key, kind) for local markdown links."""
    results = []
    base_dir = os.path.dirname(file_rel)
    for match in LINK_RE.finditer(text):
        target = parse_link_target(match.group(1))
        if target is None:
            continue
        resolved = fs.resolve_rel(base_dir, target)
        if resolved is None:
            continue
        line = text.count("\n", 0, match.start()) + 1
        results.append((line, resolved, "link"))
    return results


def load_allowlist(path: Path) -> List[Tuple[str, str]]:
    entries: List[Tuple[str, str]] = []
    seen = set()
    try:
        content = path.read_text(encoding="utf-8")
    except OSError as exc:
        raise ConfigError(f"cannot read allowlist {path}: {exc}")
    for lineno, raw in enumerate(content.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if "\t" not in raw:
            raise ConfigError(
                f"malformed allowlist line {path}:{lineno}: "
                "expected 'path<TAB>reason'"
            )
        cited, reason = raw.split("\t", 1)
        cited = cited.strip()
        reason = reason.strip()
        if not cited or not reason:
            raise ConfigError(
                f"malformed allowlist line {path}:{lineno}: "
                "empty path or reason"
            )
        if cited in seen:
            raise ConfigError(
                f"duplicate allowlist entry {path}:{lineno}: {cited}"
            )
        seen.add(cited)
        entries.append((cited, reason))
    return entries


def match_allowlist(candidate: str, entries: Sequence[Tuple[str, str]]) -> Optional[str]:
    """Return matching allowlist entry path if candidate is allowlisted."""
    cand = candidate.rstrip("/")
    for entry, _reason in entries:
        stripped = entry.rstrip("/")
        if entry.endswith("/"):
            if candidate == entry or candidate == stripped or candidate.startswith(entry):
                return entry
        elif candidate == entry or cand == stripped:
            return entry
    return None


def exists_for_code(token: str, source_rel: str, fs: RepoFS) -> bool:
    if "/" not in token:
        if fs.exists_rel(token):
            return True
        source_dir = os.path.dirname(source_rel)
        if source_dir and fs.exists_rel(f"{source_dir}/{token}"):
            return True
        return token in fs.md_basenames()
    if fs.exists_rel(token):
        return True
    source_dir = os.path.dirname(source_rel)
    if source_dir:
        resolved = fs.resolve_rel(source_dir, token)
        if resolved is not None and fs.exists_rel(resolved):
            return True
    return False


def cmd_check(args: argparse.Namespace) -> int:
    root = Path(args.root).resolve()
    if not root.is_dir():
        eprint(f"check_doc_paths: root is not a directory: {root}")
        return 2
    try:
        files = expand_paths(root, args.paths)
    except ConfigError as exc:
        eprint(f"check_doc_paths: {exc}")
        return 2
    if not files:
        eprint("check_doc_paths: no markdown files matched the scan set")
        return 2

    allowlist_path = Path(args.allowlist)
    if not allowlist_path.is_absolute():
        allowlist_path = root / allowlist_path
    try:
        allowlist = load_allowlist(allowlist_path)
    except ConfigError as exc:
        eprint(f"check_doc_paths: {exc}")
        return 2

    fs = RepoFS(root)
    top_roots = top_level_roots(root)

    total = 0
    existing = 0
    allowlisted = 0
    used_entries = set()
    missing: Dict[str, List[Dict[str, object]]] = {}

    for file_rel in files:
        try:
            raw_text = (root / file_rel).read_text(encoding="utf-8")
        except OSError as exc:
            eprint(f"check_doc_paths: cannot read {file_rel}: {exc}")
            return 2
        text = mask_illustrative_blocks(raw_text)
        citations = parse_code_citations(text, top_roots)
        citations.extend(parse_link_citations(text, file_rel, fs))
        # Stable order by source line then key.
        citations.sort(key=lambda item: (item[0], item[1]))
        for line, key, kind in citations:
            total += 1
            if kind == "code":
                ok = exists_for_code(key, file_rel, fs)
            else:
                ok = fs.exists_rel(key)
            if ok:
                existing += 1
                continue
            entry = match_allowlist(key, allowlist)
            if entry is not None:
                allowlisted += 1
                used_entries.add(entry)
                continue
            missing.setdefault(key, []).append(
                {"file": file_rel, "line": line, "kind": kind}
            )

    missing_occurrences = sum(len(v) for v in missing.values())
    unused_entries = [entry for entry, _reason in allowlist if entry not in used_entries]
    payload = {
        "root": str(root),
        "files_scanned": len(files),
        "citations_checked": total,
        "citations_existing": existing,
        "citations_allowlisted": allowlisted,
        "allowlist_entries": len(allowlist),
        "allowlist_entries_used": len(used_entries),
        "allowlist_unused": unused_entries,
        "missing_paths": len(missing),
        "missing_citations": missing_occurrences,
        "missing": [
            {"path": path, "occurrences": occurrences}
            for path, occurrences in sorted(missing.items())
        ],
    }

    if args.json:
        print(json.dumps(payload, indent=2, sort_keys=True))
        return 1 if missing else 0

    print(
        "doc-paths: {files} files, {total} citations checked: "
        "{existing} exist, {allowed} allowlisted, {missing} missing".format(
            files=len(files),
            total=total,
            existing=existing,
            allowed=allowlisted,
            missing=missing_occurrences,
        )
    )
    if not args.paths and unused_entries:
        print(
            "doc-paths: note: {count} allowlist entr{y} matched nothing: {items}".format(
                count=len(unused_entries),
                y="y" if len(unused_entries) == 1 else "ies",
                items=", ".join(unused_entries),
            )
        )
    if missing:
        print("")
        print("FAIL: missing repo-relative path citations not in allowlist:", file=sys.stderr)
        for path, occurrences in sorted(missing.items()):
            print(f"  {path} ({len(occurrences)} citation(s))", file=sys.stderr)
            for occ in occurrences:
                print(
                    "    {file}:{line} [{kind}]".format(
                        file=occ["file"], line=occ["line"], kind=occ["kind"]
                    ),
                    file=sys.stderr,
                )
        print(
            "Update the docs to fix the citation, or add a justified "
            "'<path><TAB>reason' line to {allowlist}.".format(
                allowlist=args.allowlist
            ),
            file=sys.stderr,
        )
        return 1
    return 0


def build_parser() -> argparse.ArgumentParser:
    epilog = """\
Default scan set: *.md, docs/**/*.md, proofs/README.md, crates/README.md,
benchmarks/README.md, deploy/**/*.md, scripts/**/*.md.

Allowlist: scripts/ci/doc_path_allowlist.txt, one 'path<TAB>reason' per
line; entries ending in '/' cover that directory and its children.

Exit codes: 0 all non-allowlisted citations exist; 1 missing citations;
2 usage/config error.
"""
    parser = argparse.ArgumentParser(
        prog="check_doc_paths.py",
        description=(
            "Check repo-relative file/dir path citations in markdown docs "
            "(inline backticks and relative markdown links) against the checkout."
        ),
        epilog=epilog,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument(
        "--root",
        default=str(Path(__file__).resolve().parents[2]),
        help="repository root to scan (default: repository containing this script)",
    )
    parser.add_argument(
        "--paths",
        nargs="+",
        action="extend",
        metavar="PATH",
        help="explicit markdown files or globs (relative to --root) instead of the default scan set",
    )
    parser.add_argument(
        "--allowlist",
        default=DEFAULT_ALLOWLIST,
        metavar="PATH",
        help="allowlist file (default: %(default)s relative to --root)",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="emit machine-readable JSON instead of text",
    )
    return parser


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    return cmd_check(args)


if __name__ == "__main__":
    sys.exit(main())
