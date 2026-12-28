#!/usr/bin/env python3
"""pgwaldump_crossverify.py - compare live pg_waldump cross-verification evidence.

Reads evidence written by pgwaldump_crossverify_drill.sh /
pgwaldump_crossverify_scenario.sh and compares:

  * native: pgrust candidate pg_waldump vs official PostgreSQL 18 pg_waldump
    (and the bundled pgrust artifact pg_waldump) on native PostgreSQL WAL;
  * pgrust: pgrust candidate vs bundled pg_waldump (byte-exact), and both
    against official PostgreSQL 18 pg_waldump with only the declared pgrust
    extension differences (pgrc rmid 150 and Storage TABLE_DIR_GEN 0x80) plus
    pgrust -D/--pgdata and --stats-only option probes;
  * zero_tail: fresh-cluster all-zero WAL tail behavior, both bounded
    (--limit=1: all tools exit 0 with identical output) and unbounded
    (official exits 1 with the C invalid-record-length error while
    candidate/bundled exit 0 with empty stderr and byte-identical stdout).

The comparator is read-only unless --json-report (or the default report path)
is written in compare mode. --check validates paths/options and writes nothing.
Exit codes: 0 PASS / --check, 1 comparison or evidence failure, 2 usage error.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Sequence, Tuple

SCHEMA = "pgwaldump-crossverify-report/v1"
DEFAULT_EVIDENCE = "pgwaldump-crossverify-evidence"
PGRUST_OPCODE_HEX = {
    "DIR_CREATE": 0x00,
    "FILE_WRITE": 0x10,
    "PUBLISH": 0x20,
    "INSTALL": 0x30,
    "RECLAIM": 0x40,
    "TRUNCATE": 0x50,
    "ROW_DELETE": 0x60,
    "ROW_UPDATE": 0x70,
    "BULK_ROWS": 0x80,
    "FILE_CREATE": 0x90,
    "FILE_REF": 0xA0,
    "ROWID_RESERVE": 0xB0,
    "ROWID_EXTENTS": 0xC0,
    "ROWID_SET": 0xD0,
}
ZERO_TAIL_ERROR_RE = re.compile(
    r"invalid record length at [0-9A-Fa-f]+/[0-9A-Fa-f]+: "
    r"expected at least 24, got 0"
)

RECORD_RE = re.compile(
    r"^rmgr: (?P<rmgr>\S+)\s+len \(rec/tot\):\s*(?P<rec>\d+)/\s*"
    r"(?P<tot>\d+), tx:\s*(?P<tx>\d+), lsn: (?P<lsn>[0-9A-Fa-f]+/[0-9A-Fa-f]+), "
    r"prev (?P<prev>[0-9A-Fa-f]+/[0-9A-Fa-f]+), desc: (?P<desc>.*)$"
)
STATS_ROW_RE = re.compile(
    r"^(?P<label>.+?)\s+(?P<rest>\d+\s+\(\s*[\d.]+\)\s+\d+\s+\(\s*[\d.]+\)"
    r"\s+\d+\s+\(\s*[\d.]+\)\s+\d+\s+\(\s*[\d.]+\))\s*$"
)
OFFICIAL_CUSTOM_RE = re.compile(r"^UNKNOWN \((?P<hex>[0-9a-fA-F]+)\) rmid: 150$")
OFFICIAL_STORAGE_RE = re.compile(r"^UNKNOWN \(80\)\s*$")


class EvidenceError(Exception):
    """Evidence layout or content error."""


@dataclass
class ProbeSpec:
    name: str
    tools: List[str]
    kind: str
    equiv: str
    args: List[str]
    path: Path


def read_text(path: Path) -> str:
    return path.read_text(encoding="utf-8", errors="replace")


def parse_env_file(path: Path) -> Dict[str, str]:
    result: Dict[str, str] = {}
    if not path.is_file():
        return result
    for raw in read_text(path).splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        result[key.strip()] = value.strip()
    return result


def load_probes(scenario_dir: Path) -> List[ProbeSpec]:
    tsv = scenario_dir / "probes.tsv"
    if not tsv.is_file():
        raise EvidenceError(f"missing probes.tsv in {scenario_dir}")
    probes: List[ProbeSpec] = []
    seen = set()
    for lineno, raw in enumerate(read_text(tsv).splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        fields = line.split("\t")
        if len(fields) != 4:
            raise EvidenceError(
                f"{tsv}:{lineno}: expected 4 tab-separated fields "
                "name/tools/kind/equiv"
            )
        name, tools_raw, kind, equiv = fields
        if not name or name in seen:
            raise EvidenceError(f"{tsv}:{lineno}: invalid or duplicate probe {name!r}")
        seen.add(name)
        tools = [t.strip() for t in tools_raw.split(",") if t.strip()]
        if not tools or any(t not in ("official", "candidate", "bundled") for t in tools):
            raise EvidenceError(f"{tsv}:{lineno}: invalid tools {tools_raw!r}")
        if kind not in ("listing", "stats", "stats_record", "aux"):
            raise EvidenceError(f"{tsv}:{lineno}: unknown kind {kind!r}")
        if equiv == "-":
            equiv = ""
        probe_dir = scenario_dir / "probes" / name
        args_file = probe_dir / "args.txt"
        args = read_text(args_file).splitlines() if args_file.is_file() else []
        probes.append(ProbeSpec(name, tools, kind, equiv, args, probe_dir))
    if not probes:
        raise EvidenceError(f"no probes found in {tsv}")
    return probes


def read_tool_result(probe: ProbeSpec, tool: str) -> Dict[str, object]:
    base = probe.path
    out_path = base / f"{tool}.out"
    err_path = base / f"{tool}.err"
    rc_path = base / f"{tool}.rc"
    for p in (out_path, err_path, rc_path):
        if not p.is_file():
            raise EvidenceError(f"missing probe output {p}")
    rc_text = read_text(rc_path).strip()
    try:
        rc = int(rc_text)
    except ValueError as exc:
        raise EvidenceError(f"{rc_path}: invalid exit code {rc_text!r}") from exc
    return {
        "stdout": out_path.read_bytes(),
        "stderr": err_path.read_bytes(),
        "rc": rc,
        "stdout_bytes": out_path.stat().st_size,
        "stderr_bytes": err_path.stat().st_size,
    }


def decode_text(data: bytes) -> str:
    return data.decode("utf-8", errors="replace")


def first_line_diff(a: str, b: str, label_a: str, label_b: str, limit: int = 4) -> str:
    la = a.splitlines()
    lb = b.splitlines()
    for idx in range(max(len(la), len(lb))):
        va = la[idx] if idx < len(la) else "<missing>"
        vb = lb[idx] if idx < len(lb) else "<missing>"
        if va != vb:
            return (
                f"line {idx + 1}: {label_a}={va[:240]!r} "
                f"{label_b}={vb[:240]!r}"
            )
    return f"{label_a} and {label_b} differ after {limit} compared lines"


def parse_listing_blocks(text: str) -> List[Dict[str, object]]:
    blocks: List[Dict[str, object]] = []
    current: Optional[Dict[str, object]] = None
    for lineno, line in enumerate(text.splitlines(), 1):
        if line.startswith("rmgr: "):
            if current is not None:
                blocks.append(current)
            current = {"lineno": lineno, "raw_lines": [line]}
        elif current is None:
            raise EvidenceError(
                f"listing output has unexpected non-record line {lineno}: {line[:120]!r}"
            )
        else:
            assert isinstance(current["raw_lines"], list)
            current["raw_lines"].append(line)
    if current is not None:
        blocks.append(current)
    for block in blocks:
        raw_lines = block["raw_lines"]
        assert isinstance(raw_lines, list)
        first = raw_lines[0]
        assert isinstance(first, str)
        match = RECORD_RE.match(first)
        block["raw"] = "\n".join(str(x) for x in raw_lines)
        if not match:
            block["parse_error"] = f"unparsed record line: {first[:200]!r}"
            continue
        block.update(
            {
                "rmgr": match.group("rmgr"),
                "rec": int(match.group("rec")),
                "tot": int(match.group("tot")),
                "tx": int(match.group("tx")),
                "lsn": match.group("lsn"),
                "prev": match.group("prev"),
                "desc": match.group("desc"),
            }
        )
    return blocks


def parse_stats_lines(text: str) -> List[Dict[str, object]]:
    entries: List[Dict[str, object]] = []
    for line in text.splitlines():
        match = STATS_ROW_RE.match(line)
        if match:
            entries.append(
                {
                    "type": "row",
                    "label": match.group("label").rstrip(),
                    "rest": match.group("rest"),
                }
            )
        else:
            entries.append({"type": "raw", "line": line})
    return entries


def normalize_stats_label(label: str) -> Tuple[str, Optional[str]]:
    if label == "pgrc":
        return "custom150", "pgrc"
    if label == "Storage/TABLE_DIR_GEN":
        return "Storage/UNKNOWN (80)", "Storage/TABLE_DIR_GEN"
    if label.startswith("pgrc/"):
        op = label.split("/", 1)[1]
        if op in PGRUST_OPCODE_HEX:
            return (
                f"custom150/UNKNOWN ({PGRUST_OPCODE_HEX[op]:x})",
                f"pgrc/{op}",
            )
    return label, None


def classify_official_unknown(block: Dict[str, object]) -> Optional[str]:
    rmgr = str(block.get("rmgr", ""))
    desc = str(block.get("desc", ""))
    if rmgr.startswith("custom") or re.search(r"\bUNKNOWN\b.*rmid:", desc):
        return "official_unknown_rmgr"
    if rmgr == "Storage" and desc.startswith("UNKNOWN ("):
        return "official_unknown_storage"
    return None


def classify_extension_diff(
    official: Dict[str, object], candidate: Dict[str, object]
) -> Optional[Tuple[str, str]]:
    """Return (family, detail_name) when the only difference is a declared
    pgrust extension decode, else None."""
    if official.get("parse_error") or candidate.get("parse_error"):
        return None
    for key in ("rec", "tot", "tx", "lsn", "prev"):
        if official.get(key) != candidate.get(key):
            return None
    o_mgr = official.get("rmgr")
    c_mgr = candidate.get("rmgr")
    o_desc = str(official.get("desc", ""))
    c_desc = str(candidate.get("desc", ""))
    if o_mgr == "custom150" and c_mgr == "pgrc":
        match = OFFICIAL_CUSTOM_RE.match(o_desc)
        if not match:
            return None
        op = c_desc.split(None, 1)[0] if c_desc else ""
        if op not in PGRUST_OPCODE_HEX:
            return None
        official_hex = match.group("hex").lower()
        if official_hex != f"{PGRUST_OPCODE_HEX[op]:x}":
            return None
        o_lines = list(official["raw_lines"])
        c_lines = list(candidate["raw_lines"])
        if o_lines[1:] != c_lines[1:]:
            return None
        return "pgrc", op
    if (
        o_mgr == "Storage"
        and c_mgr == "Storage"
        and OFFICIAL_STORAGE_RE.match(o_desc)
        and c_desc.startswith("TABLE_DIR_GEN ")
    ):
        o_lines = list(official["raw_lines"])
        c_lines = list(candidate["raw_lines"])
        if o_lines[1:] != c_lines[1:]:
            return None
        return "storage_table_dir_gen", "TABLE_DIR_GEN"
    return None


def count_official_unknowns(blocks: Iterable[Dict[str, object]]) -> Dict[str, int]:
    counts: Dict[str, int] = {
        "official_unknown_rmgr": 0,
        "official_unknown_storage": 0,
    }
    for block in blocks:
        kind = classify_official_unknown(block)
        if kind:
            counts[kind] += 1
    counts["total"] = counts["official_unknown_rmgr"] + counts["official_unknown_storage"]
    return counts


def add_diff(diffs: List[Dict[str, object]], count_holder: List[int], detail: str) -> None:
    count_holder[0] += 1
    if len(diffs) < 20:
        diffs.append({"detail": detail})


def compare_exact_tools(
    probe: ProbeSpec,
    ref_tool: str,
    other_tools: Sequence[str],
    results: Dict[str, Dict[str, object]],
    diffs: List[Dict[str, object]],
    diff_count: List[int],
) -> None:
    ref = results[ref_tool]
    for tool in other_tools:
        other = results[tool]
        if ref["rc"] != other["rc"]:
            add_diff(
                diffs,
                diff_count,
                f"probe {probe.name}: {ref_tool}.rc={ref['rc']} "
                f"!= {tool}.rc={other['rc']}",
            )
        if ref["stdout"] != other["stdout"]:
            add_diff(
                diffs,
                diff_count,
                f"probe {probe.name}: {ref_tool} vs {tool} stdout differs: "
                + first_line_diff(
                    decode_text(ref["stdout"]),
                    decode_text(other["stdout"]),
                    ref_tool,
                    tool,
                ),
            )
        if ref["stderr"] != other["stderr"]:
            add_diff(
                diffs,
                diff_count,
                f"probe {probe.name}: {ref_tool} vs {tool} stderr differs: "
                + first_line_diff(
                    decode_text(ref["stderr"]),
                    decode_text(other["stderr"]),
                    ref_tool,
                    tool,
                ),
            )


def listing_probe_summary(blocks: List[Dict[str, object]]) -> Dict[str, object]:
    parse_errors = sum(1 for b in blocks if "parse_error" in b)
    return {
        "records": len(blocks),
        "parse_errors": parse_errors,
        "continuation_lines": sum(max(0, len(b["raw_lines"]) - 1) for b in blocks),
    }


def compare_listing_structural(
    probe: ProbeSpec,
    official: Dict[str, object],
    candidate: Dict[str, object],
    diffs: List[Dict[str, object]],
    diff_count: List[int],
) -> Tuple[Dict[str, object], Dict[str, object]]:
    extension_counts: Dict[str, int] = {}
    extension_ops: Dict[str, int] = {}
    try:
        official_blocks = parse_listing_blocks(decode_text(official["stdout"]))
    except EvidenceError as exc:
        add_diff(diffs, diff_count, f"probe {probe.name}: official listing: {exc}")
        return {"records": 0}, {}
    try:
        candidate_blocks = parse_listing_blocks(decode_text(candidate["stdout"]))
    except EvidenceError as exc:
        add_diff(diffs, diff_count, f"probe {probe.name}: candidate listing: {exc}")
        return {"records": len(official_blocks)}, {}
    for block in official_blocks:
        if "parse_error" in block:
            add_diff(
                diffs,
                diff_count,
                f"probe {probe.name}: {block['parse_error']}",
            )
    for block in candidate_blocks:
        if "parse_error" in block:
            add_diff(
                diffs,
                diff_count,
                f"probe {probe.name}: candidate {block['parse_error']}",
            )
    if len(official_blocks) != len(candidate_blocks):
        add_diff(
            diffs,
            diff_count,
            f"probe {probe.name}: record count official={len(official_blocks)} "
            f"candidate={len(candidate_blocks)}",
        )
    for idx, (o_block, c_block) in enumerate(zip(official_blocks, candidate_blocks)):
        if o_block["raw"] == c_block["raw"]:
            continue
        ext = classify_extension_diff(o_block, c_block)
        if ext:
            family, op = ext
            extension_counts[family] = extension_counts.get(family, 0) + 1
            label = family if family != "pgrc" else f"pgrc/{op}"
            extension_ops[label] = extension_ops.get(label, 0) + 1
            continue
        add_diff(
            diffs,
            diff_count,
            f"probe {probe.name}: record {idx + 1} differs beyond declared pgrust "
            f"extensions: official={o_block['raw'].splitlines()[0][:220]!r} "
            f"candidate={c_block['raw'].splitlines()[0][:220]!r}",
        )
    summary = listing_probe_summary(candidate_blocks)
    summary["official_unknown"] = count_official_unknowns(official_blocks)
    return summary, {"families": extension_counts, "details": extension_ops}


def compare_stats_structural(
    probe: ProbeSpec,
    official: Dict[str, object],
    candidate: Dict[str, object],
    diffs: List[Dict[str, object]],
    diff_count: List[int],
) -> Tuple[Dict[str, object], Dict[str, int]]:
    o_entries = parse_stats_lines(decode_text(official["stdout"]))
    c_entries = parse_stats_lines(decode_text(candidate["stdout"]))
    label_diffs: Dict[str, int] = {}
    if len(o_entries) != len(c_entries):
        add_diff(
            diffs,
            diff_count,
            f"probe {probe.name}: stats line count official={len(o_entries)} "
            f"candidate={len(c_entries)}",
        )
    rows = 0
    for idx, (o_entry, c_entry) in enumerate(zip(o_entries, c_entries)):
        if o_entry["type"] != c_entry["type"]:
            add_diff(
                diffs,
                diff_count,
                f"probe {probe.name}: stats line {idx + 1} kind differs: "
                f"official={o_entry!r} candidate={c_entry!r}",
            )
            continue
        if o_entry["type"] == "raw":
            if o_entry["line"] != c_entry["line"]:
                add_diff(
                    diffs,
                    diff_count,
                    f"probe {probe.name}: stats control line {idx + 1} differs: "
                    f"official={o_entry['line']!r} candidate={c_entry['line']!r}",
                )
            continue
        rows += 1
        c_label = str(c_entry["label"])
        o_label = str(o_entry["label"])
        normalized, ext_label = normalize_stats_label(c_label)
        if normalized != o_label:
            add_diff(
                diffs,
                diff_count,
                f"probe {probe.name}: stats row {idx + 1} label differs: "
                f"official={o_label!r} candidate={c_label!r}",
            )
        elif ext_label:
            label_diffs[ext_label] = label_diffs.get(ext_label, 0) + 1
        if o_entry["rest"] != c_entry["rest"]:
            add_diff(
                diffs,
                diff_count,
                f"probe {probe.name}: stats row {idx + 1} ({o_label}) values differ: "
                f"official={o_entry['rest']!r} candidate={c_entry['rest']!r}",
            )
    return {"rows": rows, "lines": len(c_entries)}, label_diffs


def compare_native_probes(
    scenario_dir: Path, probes: List[ProbeSpec]
) -> Dict[str, object]:
    diffs: List[Dict[str, object]] = []
    diff_count = [0]
    probe_reports: List[Dict[str, object]] = []
    workload_blocks: Optional[List[Dict[str, object]]] = None
    workload_records = 0
    workload_probe_name = ""

    for probe in probes:
        probe_diffs: List[Dict[str, object]] = []
        probe_diff_count = [0]
        results: Dict[str, Dict[str, object]] = {}
        missing: Optional[str] = None
        for tool in ("official", "candidate", "bundled"):
            if tool not in probe.tools:
                missing = f"probe {probe.name}: required tool {tool} was not run"
                break
            try:
                results[tool] = read_tool_result(probe, tool)
            except EvidenceError as exc:
                missing = str(exc)
                break
        probe_report: Dict[str, object] = {
            "name": probe.name,
            "kind": probe.kind,
            "tools": probe.tools,
            "args": probe.args,
            "status": "PASS",
        }
        if missing:
            add_diff(probe_diffs, probe_diff_count, missing)
            add_diff(diffs, diff_count, missing)
            probe_report["status"] = "FAIL"
            probe_report["diffs"] = probe_diffs
            probe_report["diff_count"] = probe_diff_count[0]
            probe_reports.append(probe_report)
            continue

        compare_exact_tools(
            probe,
            "official",
            ("candidate", "bundled"),
            results,
            probe_diffs,
            probe_diff_count,
        )
        probe_report["rc"] = {
            tool: results[tool]["rc"] for tool in ("official", "candidate", "bundled")
        }
        probe_report["stdout_bytes"] = {
            tool: results[tool]["stdout_bytes"]
            for tool in ("official", "candidate", "bundled")
        }
        if probe.kind in ("listing", "aux"):
            try:
                blocks = parse_listing_blocks(decode_text(results["candidate"]["stdout"]))
                summary = listing_probe_summary(blocks)
                probe_report["counts"] = summary
                if probe.name == "list" or workload_blocks is None:
                    if probe.name == "list" or probe.kind == "listing":
                        workload_blocks = blocks
                        workload_records = len(blocks)
                        workload_probe_name = probe.name
            except EvidenceError as exc:
                add_diff(probe_diffs, probe_diff_count, str(exc))
                add_diff(diffs, diff_count, str(exc))
        elif probe.kind in ("stats", "stats_record"):
            entries = parse_stats_lines(decode_text(results["candidate"]["stdout"]))
            probe_report["counts"] = {
                "lines": len(entries),
                "rows": sum(1 for e in entries if e["type"] == "row"),
            }
        for item in probe_diffs:
            add_diff(diffs, diff_count, str(item["detail"]))
        probe_report["diffs"] = probe_diffs
        probe_report["diff_count"] = probe_diff_count[0]
        if probe_diff_count[0]:
            probe_report["status"] = "FAIL"
        probe_reports.append(probe_report)

    official_unknown = (
        count_official_unknowns(workload_blocks) if workload_blocks is not None else {"total": 0}
    )
    status = "PASS" if diff_count[0] == 0 else "FAIL"
    return {
        "status": status,
        "probes": probe_reports,
        "probe_count": len(probe_reports),
        "passed_probes": sum(1 for p in probe_reports if p["status"] == "PASS"),
        "workload_probe": workload_probe_name,
        "workload_records": workload_records,
        "extension_diffs": {
            "total": 0,
            "breakdown": {},
            "stats_labels": {},
            "note": "native workload must be byte-identical across official/candidate/bundled",
        },
        "unsupported_records": official_unknown,
        "diff_count": diff_count[0],
        "diffs": diffs,
    }


def compare_pgrust_probes(
    scenario_dir: Path, probes: List[ProbeSpec]
) -> Dict[str, object]:
    diffs: List[Dict[str, object]] = []
    diff_count = [0]
    probe_reports: List[Dict[str, object]] = []
    results_by_name: Dict[str, Dict[str, Dict[str, object]]] = {}
    workload_extension_families: Dict[str, int] = {}
    workload_extension_details: Dict[str, int] = {}
    workload_unknown: Dict[str, int] = {"total": 0}
    workload_records = 0
    workload_probe_name = ""

    for probe in probes:
        probe_diffs: List[Dict[str, object]] = []
        probe_diff_count = [0]
        results: Dict[str, Dict[str, object]] = {}
        missing: Optional[str] = None
        for tool in probe.tools:
            try:
                results[tool] = read_tool_result(probe, tool)
            except EvidenceError as exc:
                missing = str(exc)
                break
        probe_report: Dict[str, object] = {
            "name": probe.name,
            "kind": probe.kind,
            "tools": probe.tools,
            "equiv": probe.equiv or None,
            "args": probe.args,
            "status": "PASS",
        }
        if missing:
            add_diff(probe_diffs, probe_diff_count, missing)
            add_diff(diffs, diff_count, missing)
            probe_report["status"] = "FAIL"
            probe_report["diffs"] = probe_diffs
            probe_report["diff_count"] = probe_diff_count[0]
            probe_reports.append(probe_report)
            continue
        if "candidate" not in results or "bundled" not in results:
            add_diff(
                probe_diffs,
                probe_diff_count,
                f"probe {probe.name}: candidate and bundled tools are required",
            )
        else:
            compare_exact_tools(
                probe,
                "candidate",
                ("bundled",),
                results,
                probe_diffs,
                probe_diff_count,
            )
        probe_report["rc"] = {tool: results[tool]["rc"] for tool in probe.tools}
        probe_report["stdout_bytes"] = {
            tool: results[tool]["stdout_bytes"] for tool in probe.tools
        }
        extension_summary: Dict[str, object] = {}
        stats_labels: Dict[str, int] = {}

        if "official" in results:
            if results["official"]["rc"] != results["candidate"]["rc"]:
                add_diff(
                    probe_diffs,
                    probe_diff_count,
                    f"probe {probe.name}: official.rc={results['official']['rc']} "
                    f"!= candidate.rc={results['candidate']['rc']}",
                )
            if results["official"]["stderr"] != results["candidate"]["stderr"]:
                add_diff(
                    probe_diffs,
                    probe_diff_count,
                    f"probe {probe.name}: official vs candidate stderr differs: "
                    + first_line_diff(
                        decode_text(results["official"]["stderr"]),
                        decode_text(results["candidate"]["stderr"]),
                        "official",
                        "candidate",
                    ),
                )
            if probe.kind in ("listing", "aux"):
                counts, ext_summary = compare_listing_structural(
                    probe,
                    results["official"],
                    results["candidate"],
                    probe_diffs,
                    probe_diff_count,
                )
                probe_report["counts"] = counts
                extension_summary = ext_summary
                if ext_summary:
                    probe_report["extension_diffs"] = ext_summary
                if probe.name == "list" or (not workload_probe_name and probe.kind == "listing"):
                    workload_records = int(counts.get("records", 0))
                    workload_probe_name = probe.name
                    families = ext_summary.get("families", {}) if ext_summary else {}
                    details = ext_summary.get("details", {}) if ext_summary else {}
                    workload_extension_families = dict(families)  # type: ignore[arg-type]
                    workload_extension_details = dict(details)  # type: ignore[arg-type]
                    workload_unknown = dict(counts.get("official_unknown", {}))  # type: ignore[arg-type]
            elif probe.kind in ("stats", "stats_record"):
                counts, stats_labels = compare_stats_structural(
                    probe,
                    results["official"],
                    results["candidate"],
                    probe_diffs,
                    probe_diff_count,
                )
                probe_report["counts"] = counts
                if stats_labels:
                    probe_report["stats_label_diffs"] = stats_labels
                    extension_summary = {"stats_labels": stats_labels}
        elif probe.equiv:
            target_results = results_by_name.get(probe.equiv)
            if target_results is None or "candidate" not in target_results:
                add_diff(
                    probe_diffs,
                    probe_diff_count,
                    f"probe {probe.name}: equivalence target {probe.equiv!r} missing",
                )
            else:
                ref = target_results["candidate"]
                cur = results["candidate"]
                if ref["rc"] != cur["rc"]:
                    add_diff(
                        probe_diffs,
                        probe_diff_count,
                        f"probe {probe.name}: equivalence target {probe.equiv} "
                        f"rc={ref['rc']} != {cur['rc']}",
                    )
                if ref["stdout"] != cur["stdout"]:
                    add_diff(
                        probe_diffs,
                        probe_diff_count,
                        f"probe {probe.name}: output differs from {probe.equiv}: "
                        + first_line_diff(
                            decode_text(ref["stdout"]),
                            decode_text(cur["stdout"]),
                            probe.equiv,
                            probe.name,
                        ),
                    )
                if ref["stderr"] != cur["stderr"]:
                    add_diff(
                        probe_diffs,
                        probe_diff_count,
                        f"probe {probe.name}: stderr differs from {probe.equiv}",
                    )
                else:
                    probe_report["equiv_status"] = "PASS"
        elif probe.kind in ("stats", "stats_record"):
            entries = parse_stats_lines(decode_text(results["candidate"]["stdout"]))
            probe_report["counts"] = {
                "lines": len(entries),
                "rows": sum(1 for e in entries if e["type"] == "row"),
            }

        results_by_name[probe.name] = results
        for item in probe_diffs:
            add_diff(diffs, diff_count, str(item["detail"]))
        if extension_summary:
            probe_report["extension_diffs"] = extension_summary
        probe_report["diffs"] = probe_diffs
        probe_report["diff_count"] = probe_diff_count[0]
        if probe_diff_count[0]:
            probe_report["status"] = "FAIL"
        probe_reports.append(probe_report)

    extension_total = sum(workload_extension_families.values())
    if "pgrc" in workload_extension_details or "pgrc" in workload_extension_families:
        pgrc_detail = {
            k.split("/", 1)[1]: v
            for k, v in workload_extension_details.items()
            if k.startswith("pgrc/")
        }
    else:
        pgrc_detail = {}
    expected_unknown = workload_unknown.get("total", 0)
    matched_unknown = extension_total
    status = "PASS" if diff_count[0] == 0 else "FAIL"
    return {
        "status": status,
        "probes": probe_reports,
        "probe_count": len(probe_reports),
        "passed_probes": sum(1 for p in probe_reports if p["status"] == "PASS"),
        "workload_probe": workload_probe_name,
        "workload_records": workload_records,
        "extension_diffs": {
            "total": extension_total,
            "family_counts": workload_extension_families,
            "pgrc_ops": pgrc_detail,
            "storage_table_dir_gen": workload_extension_families.get(
                "storage_table_dir_gen", 0
            ),
            "stats_labels": {
                p["name"]: p.get("stats_label_diffs", {})
                for p in probe_reports
                if p.get("stats_label_diffs")
            },
            "note": (
                "official PostgreSQL 18 pg_waldump reports pgrc rmid 150 as "
                "custom150 UNKNOWN and Storage TABLE_DIR_GEN 0x80 as "
                "Storage UNKNOWN (80); record headers/LSN/length/tx/prev and "
                "statistics values/totals still match candidate"
            ),
        },
        "unsupported_records": {
            **workload_unknown,
            "matched_declared_pgrust_extensions": matched_unknown,
            "unexpected": max(0, expected_unknown - matched_unknown),
            "note": (
                "official decoder marks pgrust extension records as UNKNOWN; "
                "all matched the declared pgrc/Storage TABLE_DIR_GEN decode "
                "differences" if expected_unknown == matched_unknown else
                "unexpected unknown records beyond declared pgrust extensions"
            ),
        },
        "diff_count": diff_count[0],
        "diffs": diffs,
    }


def compare_zero_tail(scenario_dir: Path) -> Dict[str, object]:
    zdir = scenario_dir / "zero_tail"
    diffs: List[Dict[str, object]] = []
    diff_count = [0]
    result: Dict[str, object] = {
        "status": "FAIL",
        "clean_tail_detected": False,
        "unbounded": {},
        "bounded_limit1": {},
        "diff_count": 0,
        "diffs": diffs,
    }
    try:
        probes = load_probes(zdir)
    except EvidenceError as exc:
        add_diff(diffs, diff_count, f"zero_tail: {exc}")
        result["diff_count"] = diff_count[0]
        return result
    by_name = {p.name: p for p in probes}
    probe_reports: List[Dict[str, object]] = []

    for name in ("unbounded", "limit1"):
        probe = by_name.get(name)
        if probe is None:
            add_diff(diffs, diff_count, f"zero_tail: missing probe {name}")
            continue
        label = "unbounded" if name == "unbounded" else "bounded_limit1"
        entry: Dict[str, object] = {"tools": {}}
        probe_diffs: List[Dict[str, object]] = []
        probe_diff_count = [0]
        try:
            off = read_tool_result(probe, "official")
            cand = read_tool_result(probe, "candidate")
            bund = read_tool_result(probe, "bundled")
        except EvidenceError as exc:
            add_diff(probe_diffs, probe_diff_count, str(exc))
            add_diff(diffs, diff_count, str(exc))
            entry["status"] = "FAIL"
            entry["diffs"] = probe_diffs
            result[label] = entry
            probe_reports.append({"name": name, "status": "FAIL", "diffs": probe_diffs})
            continue

        for tool_name, tool_result in (
            ("official", off),
            ("candidate", cand),
            ("bundled", bund),
        ):
            entry["tools"][tool_name] = {  # type: ignore[index]
                "rc": tool_result["rc"],
                "stdout_bytes": tool_result["stdout_bytes"],
                "stderr": decode_text(tool_result["stderr"]).strip(),
            }
        try:
            off_blocks = parse_listing_blocks(decode_text(off["stdout"]))
            cand_blocks = parse_listing_blocks(decode_text(cand["stdout"]))
            bund_blocks = parse_listing_blocks(decode_text(bund["stdout"]))
        except EvidenceError as exc:
            add_diff(probe_diffs, probe_diff_count, str(exc))
            add_diff(diffs, diff_count, str(exc))
            off_blocks = cand_blocks = bund_blocks = []
            parse_failed = True
        else:
            parse_failed = False

        entry["records"] = {
            "official": len(off_blocks),
            "candidate": len(cand_blocks),
            "bundled": len(bund_blocks),
        }

        if name == "unbounded":
            if off["rc"] != 1:
                add_diff(
                    probe_diffs,
                    probe_diff_count,
                    f"zero_tail unbounded: official rc={off['rc']}, expected 1 "
                    "(invalid record length ... got 0)",
                )
            off_err = decode_text(off["stderr"])
            if not ZERO_TAIL_ERROR_RE.search(off_err):
                add_diff(
                    probe_diffs,
                    probe_diff_count,
                    "zero_tail unbounded: official stderr lacks clean zero-tail "
                    f"invalid-record-length error: {off_err.strip()[:240]!r}",
                )
            if cand["rc"] != 0:
                add_diff(
                    probe_diffs,
                    probe_diff_count,
                    f"zero_tail unbounded: candidate rc={cand['rc']}, expected 0",
                )
            if cand["stderr"] != b"":
                add_diff(
                    probe_diffs,
                    probe_diff_count,
                    "zero_tail unbounded: candidate stderr expected empty, got "
                    f"{decode_text(cand['stderr']).strip()[:240]!r}",
                )
            if bund["rc"] != 0:
                add_diff(
                    probe_diffs,
                    probe_diff_count,
                    f"zero_tail unbounded: bundled rc={bund['rc']}, expected 0",
                )
            if bund["stderr"] != b"":
                add_diff(
                    probe_diffs,
                    probe_diff_count,
                    "zero_tail unbounded: bundled stderr expected empty",
                )
            if cand["stdout"] != off["stdout"]:
                add_diff(
                    probe_diffs,
                    probe_diff_count,
                    "zero_tail unbounded: candidate stdout differs from official "
                    "(only rc/stderr may differ on clean zero tail) "
                    + first_line_diff(
                        decode_text(off["stdout"]),
                        decode_text(cand["stdout"]),
                        "official",
                        "candidate",
                    ),
                )
            if bund["stdout"] != off["stdout"]:
                add_diff(
                    probe_diffs,
                    probe_diff_count,
                    "zero_tail unbounded: bundled stdout differs from official",
                )
            if not parse_failed:
                if not off_blocks:
                    add_diff(
                        probe_diffs,
                        probe_diff_count,
                        "zero_tail unbounded: no records parsed before clean tail",
                    )
                elif (
                    any("parse_error" in b for b in off_blocks)
                    or any("parse_error" in b for b in cand_blocks)
                ):
                    add_diff(
                        probe_diffs,
                        probe_diff_count,
                        "zero_tail unbounded: unparsed record line in stdout",
                    )
                else:
                    result["clean_tail_detected"] = bool(
                        ZERO_TAIL_ERROR_RE.search(off_err) and len(off_blocks) > 0
                    )
            entry["declared_pgrust_difference"] = True
            entry["stdout_identical_to_official"] = cand["stdout"] == off["stdout"]
        else:
            for tool_name, tool_result in (("official", off), ("candidate", cand)):
                if tool_result["rc"] != 0:
                    add_diff(
                        probe_diffs,
                        probe_diff_count,
                        f"zero_tail bounded_limit1: {tool_name} rc={tool_result['rc']}",
                    )
                if tool_result["stderr"] != b"":
                    add_diff(
                        probe_diffs,
                        probe_diff_count,
                        f"zero_tail bounded_limit1: {tool_name} stderr not empty",
                    )
            if bund["rc"] != 0:
                add_diff(
                    probe_diffs,
                    probe_diff_count,
                    f"zero_tail bounded_limit1: bundled rc={bund['rc']}",
                )
            if bund["stderr"] != b"":
                add_diff(
                    probe_diffs,
                    probe_diff_count,
                    "zero_tail bounded_limit1: bundled stderr not empty",
                )
            if not (cand["stdout"] == off["stdout"] == bund["stdout"]):
                add_diff(
                    probe_diffs,
                    probe_diff_count,
                    "zero_tail bounded_limit1: stdout differs among tools",
                )
            if not parse_failed:
                if len(off_blocks) != 1 or len(cand_blocks) != 1 or len(bund_blocks) != 1:
                    add_diff(
                        probe_diffs,
                        probe_diff_count,
                        "zero_tail bounded_limit1: expected exactly 1 record, got "
                        f"official={len(off_blocks)} candidate={len(cand_blocks)} "
                        f"bundled={len(bund_blocks)}",
                    )
            entry["all_identical"] = bool(
                cand["stdout"] == off["stdout"] == bund["stdout"]
                and off["rc"] == cand["rc"] == bund["rc"] == 0
                and off["stderr"] == cand["stderr"] == bund["stderr"] == b""
            )
        for item in probe_diffs:
            add_diff(diffs, diff_count, str(item["detail"]))
        entry["status"] = "PASS" if probe_diff_count[0] == 0 else "FAIL"
        entry["diff_count"] = probe_diff_count[0]
        entry["diffs"] = probe_diffs
        result[label] = entry
        probe_reports.append(
            {
                "name": name,
                "kind": probe.kind,
                "tools": probe.tools,
                "args": probe.args,
                "status": entry["status"],
                "diff_count": probe_diff_count[0],
            }
        )
        if name == "limit1":
            result["bounded_limit1"]["probes"] = probe_reports

    result["probe_count"] = len(probe_reports)
    result["diff_count"] = diff_count[0]
    result["status"] = "PASS" if diff_count[0] == 0 else "FAIL"
    return result


def compare_evidence_scenario(
    scenario_dir: Path, scenario_name: str
) -> Dict[str, object]:
    if not scenario_dir.is_dir():
        raise EvidenceError(f"missing scenario directory: {scenario_dir}")
    meta = parse_env_file(scenario_dir / "meta.env")
    try:
        probes = load_probes(scenario_dir)
    except EvidenceError as exc:
        zero_tail = compare_zero_tail(scenario_dir)
        return {
            "status": "FAIL",
            "meta": meta,
            "probes": [],
            "probe_count": 0,
            "passed_probes": 0,
            "diff_count": 1,
            "diffs": [{"detail": str(exc)}],
            "zero_tail": zero_tail,
        }
    if scenario_name == "native":
        result = compare_native_probes(scenario_dir, probes)
    else:
        result = compare_pgrust_probes(scenario_dir, probes)
    zero_tail = compare_zero_tail(scenario_dir)
    result["meta"] = meta
    result["zero_tail"] = zero_tail
    combined_diffs = list(result.get("diffs", []))  # type: ignore[arg-type]
    combined_count = int(result.get("diff_count", 0)) + int(zero_tail["diff_count"])
    for item in zero_tail.get("diffs", []):  # type: ignore[union-attr]
        if len(combined_diffs) < 40:
            combined_diffs.append(item)
    result["diff_count"] = combined_count
    result["diffs"] = combined_diffs
    result["status"] = (
        "PASS"
        if result.get("diff_count", 0) == 0 and zero_tail.get("status") == "PASS"
        else "FAIL"
    )
    return result


def build_limits(scenarios: Dict[str, object]) -> Dict[str, object]:
    return {
        "not_verified": [
            "WAL replay, crash recovery, or data/page restoration correctness",
            "semantic decoding of pgrust extension payloads by official PostgreSQL 18 "
            "pg_waldump (official reports custom150 UNKNOWN / Storage UNKNOWN (80); "
            "headers, LSN/prev, lengths, tx, and stats counts/bytes are compared)",
            "every PostgreSQL 18 resource manager/option or WAL shape beyond the "
            "drill workload and probe matrix",
            "other PostgreSQL minor versions, x86_64, hosted CI, or scale workloads",
        ],
        "declared_differences": [
            "pgrust pg_waldump decodes pgrc rmid 150 and Storage TABLE_DIR_GEN 0x80, "
            "which official PostgreSQL 18 pg_waldump labels custom150 UNKNOWN / "
            "Storage UNKNOWN (80)",
            "clean all-zero WAL tail unbounded scan: candidate/bundled exit 0 with "
            "empty stderr; official PostgreSQL 18 exits 1 with invalid record "
            "length ... got 0; record stdout is identical",
            "pg_waldump version strings differ: candidate/bundled 18.6 (pgrust) vs "
            "official PostgreSQL 18.7 (Debian package)",
            "pgrust -D/--pgdata and --stats-only options are pgrust extensions and "
            "are compared against -p/--path and --stats on candidate/bundled",
        ],
        "scenario_notes": {
            name: (
                "Main workload WAL may end in recycled nonzero bytes rather than a "
                "clean zero tail; clean zero-tail behavior is verified on separate "
                "fresh initdb clusters under zero_tail."
            )
            for name in scenarios
        },
    }


def validate_existing_or_creatable_dir(path: Path, label: str) -> None:
    if path.exists():
        if not path.is_dir():
            raise EvidenceError(f"{label} is not a directory: {path}")
        if not os.access(path, os.W_OK | os.X_OK):
            raise EvidenceError(f"{label} is not writable: {path}")
        return
    parent = path.parent if path.parent != Path("") else Path(".")
    if not parent.exists():
        raise EvidenceError(f"{label} parent is missing: {parent}")
    if not parent.is_dir():
        raise EvidenceError(f"{label} parent is not a directory: {parent}")
    if not os.access(parent, os.W_OK | os.X_OK):
        raise EvidenceError(f"{label} parent is not writable: {parent}")


def validate_report_path(path: Path) -> None:
    if path.exists():
        if path.is_dir():
            raise EvidenceError(f"json-report is a directory: {path}")
    parent = path.parent if path.parent != Path("") else Path(".")
    if not parent.exists():
        raise EvidenceError(f"json-report parent is missing or not writable: {parent}")
    if not parent.is_dir():
        raise EvidenceError(f"json-report parent is not a directory: {parent}")
    if not os.access(parent, os.W_OK | os.X_OK):
        raise EvidenceError(f"json-report parent is not writable: {parent}")


def print_help() -> None:
    print(
        """Usage: pgwaldump_crossverify.py [options]

Compare pg_waldump live cross-verification evidence and emit a JSON report.

Options:
  --evidence-dir DIR   Evidence root (contains native/ and pgrust/ scenario dirs;
                       default: %s)
  --json-report PATH   Write JSON report here (default: EVIDENCE/report.json;
                       not created by --check)
  --scenario NAME      Compare all (default), native, or pgrust
  --check, --dry-run   Validate options/paths and print check OK; write nothing
  -h, --help           Show this help

Exit codes: 0 PASS (or --check), 1 comparison/evidence failure, 2 usage error.
"""
        % DEFAULT_EVIDENCE
    )


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--evidence-dir")
    parser.add_argument("--json-report")
    parser.add_argument("--scenario", default="all")
    parser.add_argument("--check", "--dry-run", dest="check", action="store_true")
    parser.add_argument("-h", "--help", action="store_true")
    try:
        args, unknown = parser.parse_known_args(argv)
    except SystemExit:
        return 2
    if unknown:
        print(f"pgwaldump_crossverify.py: error: unknown option: {unknown[0]}", file=sys.stderr)
        return 2
    if args.help:
        print_help()
        return 0
    if args.scenario not in ("all", "native", "pgrust"):
        print(
            "pgwaldump_crossverify.py: error: --scenario must be all, native, or pgrust",
            file=sys.stderr,
        )
        return 2
    evidence = Path(args.evidence_dir or DEFAULT_EVIDENCE)
    report_path = Path(args.json_report) if args.json_report else evidence / "report.json"

    if args.check:
        try:
            validate_existing_or_creatable_dir(evidence, "evidence-dir")
            # A default report path inside a not-yet-created evidence dir is
            # creatable once the evidence dir is made; only validate its
            # parent when it differs from the evidence root or already exists.
            if report_path.parent == evidence and not evidence.exists():
                if report_path.exists() and report_path.is_dir():
                    raise EvidenceError(f"json-report is a directory: {report_path}")
            else:
                validate_report_path(report_path)
        except EvidenceError as exc:
            print(f"pgwaldump_crossverify.py: error: {exc}", file=sys.stderr)
            return 1
        print(
            f"check OK: evidence_dir={evidence} json_report={report_path} "
            f"scenario={args.scenario}"
        )
        return 0

    try:
        if not evidence.is_dir():
            raise EvidenceError(f"evidence-dir does not exist or is not a directory: {evidence}")
        validate_report_path(report_path)
    except EvidenceError as exc:
        print(f"pgwaldump_crossverify.py: error: {exc}", file=sys.stderr)
        return 1

    names = ["native", "pgrust"] if args.scenario == "all" else [args.scenario]
    scenarios: Dict[str, object] = {}
    for name in names:
        try:
            scenarios[name] = compare_evidence_scenario(evidence / name, name)
        except EvidenceError as exc:
            print(f"pgwaldump_crossverify.py: error: {exc}", file=sys.stderr)
            return 1

    run_meta = parse_env_file(evidence / "run.env")
    overall_pass = all(
        isinstance(sc, dict) and sc.get("status") == "PASS" for sc in scenarios.values()
    )
    native = scenarios.get("native") if isinstance(scenarios.get("native"), dict) else None
    pgrust = scenarios.get("pgrust") if isinstance(scenarios.get("pgrust"), dict) else None
    zero_tail_statuses = {
        name: (
            bool(sc.get("zero_tail", {}).get("status") == "PASS")  # type: ignore[union-attr]
            if isinstance(sc, dict)
            else False
        )
        for name, sc in scenarios.items()
    }

    native_cert = bool(
        isinstance(native, dict)
        and native.get("status") == "PASS"
        and native.get("zero_tail", {}).get("status") == "PASS"  # type: ignore[union-attr]
    )
    pgrust_cert = bool(
        isinstance(pgrust, dict)
        and pgrust.get("status") == "PASS"
        and pgrust.get("zero_tail", {}).get("status") == "PASS"  # type: ignore[union-attr]
    )
    report: Dict[str, object] = {
        "schema": SCHEMA,
        "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "status": "PASS" if overall_pass else "FAIL",
        "scenario_selection": args.scenario,
        "cross_verified": {
            "native_pg18_wal_official_vs_candidate": native_cert,
            "native_pg18_wal_candidate_vs_bundled": native_cert,
            "pgrust_wal_candidate_vs_bundled": pgrust_cert,
            "pgrust_wal_official_structural_with_declared_extension_diffs": pgrust_cert,
            "clean_zero_tail_bounded_and_unbounded": bool(
                zero_tail_statuses and all(zero_tail_statuses.values())
            ),
            "pgrust_extension_payload_semantics_verified_by_official": False,
            "wal_replay_or_data_recovery_verified": False,
        },
        "environment": {
            "image": run_meta.get("image"),
            "candidate_path_host": run_meta.get("candidate_path"),
            "candidate_sha256": run_meta.get("candidate_sha256"),
            "artifact_path_host": run_meta.get("artifact_path"),
            "drill_script_sha256": run_meta.get("drill_script_sha256"),
            "native_meta": (
                native.get("meta") if isinstance(native, dict) else None
            ),
            "pgrust_meta": (
                pgrust.get("meta") if isinstance(pgrust, dict) else None
            ),
        },
        "scenarios": scenarios,
        "limits": build_limits(scenarios),
    }

    report_path.write_text(json.dumps(report, indent=2, sort_keys=False) + "\n", encoding="utf-8")
    if overall_pass:
        parts = []
        if isinstance(native, dict):
            parts.append(
                f"native={native.get('passed_probes')}/{native.get('probe_count')} probes "
                f"records={native.get('workload_records')}"
            )
        if isinstance(pgrust, dict):
            ext = pgrust.get("extension_diffs", {})
            parts.append(
                f"pgrust={pgrust.get('passed_probes')}/{pgrust.get('probe_count')} probes "
                f"records={pgrust.get('workload_records')} "
                f"extension_diffs={ext.get('total') if isinstance(ext, dict) else '?'}"
            )
        for name, sc in scenarios.items():
            if isinstance(sc, dict):
                zt = sc.get("zero_tail", {})
                if isinstance(zt, dict):
                    parts.append(f"{name}_zero_tail={zt.get('status')}")
        print("PASS pgwaldump cross-verify: " + ", ".join(parts))
        print(f"report: {report_path}")
        return 0

    print("FAIL pgwaldump cross-verify:", file=sys.stderr)
    for name, sc in scenarios.items():
        if isinstance(sc, dict) and sc.get("status") != "PASS":
            print(
                f"  scenario {name}: status={sc.get('status')} "
                f"diff_count={sc.get('diff_count')}",
                file=sys.stderr,
            )
            for item in list(sc.get("diffs", []))[:5]:  # type: ignore[arg-type]
                print(f"    - {item.get('detail')}", file=sys.stderr)
    print(f"report: {report_path}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
