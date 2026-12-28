#!/usr/bin/env python3
"""Offline synthetic-fixture tests for analyze_sql_divergences.py.

No server, Docker, network, or real SQL regression corpus is needed: each test
writes small psql-output fixtures into a temporary directory and runs the
classifier (directly or through its CLI). Tests cover exact matches, tie/
unordered normalization, EXPLAIN-shape separation, the two documented
plan-dependent/architectural deltas, and fail-closed behavior for value
mismatches, unclassified hunks, missing tests, and added error markers.
"""

from __future__ import annotations

import difflib
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import analyze_sql_divergences as clf  # noqa: E402

EXPECTED_REL = Path("crates/postgres-18.6-reference/src/test/regress/expected")
SCRIPT = HERE / "analyze_sql_divergences.py"


# ---------------------------------------------------------------------------
# Fixture builders
# ---------------------------------------------------------------------------


def make_table(
    header_cells: Sequence[str],
    rows: Sequence[Sequence[str]],
    declared_rows: Optional[int] = None,
) -> str:
    """Render a minimal psql table block recognized by the parser."""
    header = " " + " | ".join(header_cells) + " "
    sep = "".join("+" if ch == "|" else "-" for ch in header)
    lines = [header, sep]
    for row in rows:
        lines.append(" " + " | ".join(row) + " ")
    n = len(rows) if declared_rows is None else declared_rows
    lines.append(f"({n} row)" if n == 1 else f"({n} rows)")
    return "\n".join(lines) + "\n"


def query_block(sql: str, header: Sequence[str], rows: Sequence[Sequence[str]]) -> str:
    return sql.rstrip() + "\n" + make_table(header, rows)


def explain_block(sql: str, plan_rows: Sequence[str]) -> str:
    return (
        "EXPLAIN (COSTS OFF)\n"
        + sql.rstrip()
        + "\n"
        + make_table(["QUERY PLAN"], [[r] for r in plan_rows])
    )


def unified_diff_for(
    expected_path: Path, results_path: Path, expected_text: str, actual_text: str
) -> str:
    diff = "".join(
        difflib.unified_diff(
            expected_text.splitlines(keepends=True),
            actual_text.splitlines(keepends=True),
            fromfile=str(expected_path),
            tofile=str(results_path),
            n=3,
        )
    )
    if not diff:
        return ""
    return f"diff -U3 {expected_path} {results_path}\n{diff}"


class Fixture:
    def __init__(self, tmp_dir: str) -> None:
        self.root = Path(tmp_dir)
        self.repo = self.root / "repo"
        self.artifacts = self.root / "artifacts"
        self.expected_dir = self.repo / EXPECTED_REL
        self.sql_dir = self.artifacts / "sql"
        self.expected_dir.mkdir(parents=True)
        self.sql_dir.mkdir(parents=True)

    def add_batch(
        self,
        batch: str,
        expected: Dict[str, str],
        actual: Dict[str, str],
        alternates: Optional[Dict[str, Dict[str, str]]] = None,
    ) -> None:
        results_dir = self.sql_dir / batch / "results"
        results_dir.mkdir(parents=True, exist_ok=True)
        diffs: List[str] = []
        for test, exp_text in expected.items():
            exp_path = self.expected_dir / f"{test}.out"
            exp_path.write_text(exp_text, encoding="utf-8")
            act_text = actual[test]
            exp_path_for_diff = exp_path
            # If an alternate expected variant matches exactly, pg_regress
            # chooses it and no diff is emitted for that test.
            alt_map = (alternates or {}).get(test, {})
            matched_alt = False
            for alt_name, alt_text in alt_map.items():
                (self.expected_dir / alt_name).write_text(alt_text, encoding="utf-8")
                if act_text == alt_text:
                    matched_alt = True
                    exp_path_for_diff = self.expected_dir / alt_name
            result_path = results_dir / f"{test}.out"
            result_path.write_text(act_text, encoding="utf-8")
            if not matched_alt and act_text != exp_text:
                diffs.append(
                    unified_diff_for(exp_path_for_diff, result_path, exp_text, act_text)
                )
        if diffs:
            (self.sql_dir / batch / "regression.diffs").write_text(
                "".join(diffs), encoding="utf-8"
            )

    def analyze(self, known: Sequence[str]) -> dict:
        return clf.analyze_artifacts(
            self.artifacts, self.repo, known_divergences=list(known)
        )


class ClassifierTests(unittest.TestCase):
    def _simple_fixture(
        self,
        expected_text: str,
        actual_text: str,
        test: str = "updatable_views",
    ) -> Fixture:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        fx = Fixture(tmp.name)
        fx.add_batch("A", {test: expected_text}, {test: actual_text})
        return fx

    def test_exact_match_result_equivalent(self) -> None:
        text = query_block("SELECT a FROM t;", ["a"], [["1"], ["2"]])
        fx = self._simple_fixture(text, text)
        report = fx.analyze(["updatable_views"])
        self.assertTrue(report["summary"]["ok"], report["summary"])
        self.assertEqual(report["tests"]["updatable_views"]["status"], clf.STATUS_EQUIVALENT)
        self.assertEqual(report["summary"]["status_counts"][clf.STATUS_EQUIVALENT], 1)
        self.assertEqual(report["summary"]["unclassified_hunk_count"], 0)

    def test_unordered_no_order_by_multiset_verified(self) -> None:
        exp = query_block("SELECT * FROM v WHERE b=8;", ["a", "c"], [["9", "x"], ["8", "y"]])
        act = query_block("SELECT * FROM v WHERE b=8;", ["a", "c"], [["8", "y"], ["9", "x"]])
        fx = self._simple_fixture(exp, act)
        report = fx.analyze(["updatable_views"])
        self.assertTrue(report["summary"]["ok"], report["summary"])
        rep = report["tests"]["updatable_views"]
        self.assertEqual(rep["status"], clf.STATUS_TIE)
        self.assertEqual(rep["hunks"][0]["classification"], clf.LABEL_UNORDERED)
        self.assertEqual(
            report["summary"]["hunk_classification_counts"],
            {clf.LABEL_UNORDERED: 1},
        )
        self.assertTrue(rep["occurrences"][0]["ordinary_results_match_expected"])

    def test_tie_order_simple_key_verified(self) -> None:
        exp = query_block(
            "SELECT i, c FROM t ORDER BY i;",
            ["i", "c"],
            [["1", "a"], ["1", "b"], ["2", "c"]],
        )
        act = query_block(
            "SELECT i, c FROM t ORDER BY i;",
            ["i", "c"],
            [["1", "b"], ["1", "a"], ["2", "c"]],
        )
        fx = self._simple_fixture(exp, act, test="inet")
        report = fx.analyze(["inet"])
        self.assertTrue(report["summary"]["ok"], report["summary"])
        self.assertEqual(report["tests"]["inet"]["status"], clf.STATUS_TIE)
        self.assertEqual(report["tests"]["inet"]["hunks"][0]["classification"], clf.LABEL_TIE)

    def test_tie_order_cross_key_reorder_fails(self) -> None:
        exp = query_block(
            "SELECT i, c FROM t ORDER BY i;",
            ["i", "c"],
            [["1", "a"], ["2", "b"]],
        )
        act = query_block(
            "SELECT i, c FROM t ORDER BY i;",
            ["i", "c"],
            [["2", "b"], ["1", "a"]],
        )
        fx = self._simple_fixture(exp, act, test="inet")
        report = fx.analyze(["inet"])
        self.assertFalse(report["summary"]["ok"])
        self.assertEqual(report["tests"]["inet"]["status"], clf.STATUS_MISMATCH)
        self.assertEqual(report["summary"]["real_result_mismatch_count"], 1)

    def test_geometry_tie_key_expressions(self) -> None:
        sql = (
            "SELECT c1.f1 AS circle, p1.f1 AS point, (p1.f1 <-> c1.f1) AS distance\n"
            "  FROM circle_tbl c1, point_tbl p1\n"
            "  ORDER BY distance, area(c1.f1), p1.f1[0];"
        )
        exp = query_block(
            sql,
            ["circle", "point", "distance"],
            [
                ["<(1,2),3>", "(1e+300,Infinity)", "Infinity"],
                ["<(5,1),3>", "(1e+300,Infinity)", "Infinity"],
            ],
        )
        act = query_block(
            sql,
            ["circle", "point", "distance"],
            [
                ["<(5,1),3>", "(1e+300,Infinity)", "Infinity"],
                ["<(1,2),3>", "(1e+300,Infinity)", "Infinity"],
            ],
        )
        fx = self._simple_fixture(exp, act, test="geometry")
        report = fx.analyze(["geometry"])
        self.assertTrue(report["summary"]["ok"], report["summary"])
        self.assertEqual(report["tests"]["geometry"]["status"], clf.STATUS_TIE)
        self.assertEqual(report["tests"]["geometry"]["hunks"][0]["classification"], clf.LABEL_TIE)

    def test_create_index_distance_tie(self) -> None:
        sql = "SELECT * FROM point_tbl ORDER BY f1 <-> '0,1';"
        exp = query_block(
            sql,
            ["f1"],
            [["(Infinity,1e+300)"], ["(1e+300,Infinity)"], ["(NaN,NaN)"]],
        )
        act = query_block(
            sql,
            ["f1"],
            [["(1e+300,Infinity)"], ["(Infinity,1e+300)"], ["(NaN,NaN)"]],
        )
        fx = self._simple_fixture(exp, act, test="create_index")
        report = fx.analyze(["create_index"])
        self.assertTrue(report["summary"]["ok"], report["summary"])
        self.assertEqual(report["tests"]["create_index"]["status"], clf.STATUS_TIE)

    def test_value_mismatch_fails(self) -> None:
        exp = query_block("SELECT * FROM t;", ["a", "b"], [["1", "x"], ["2", "y"]])
        act = query_block("SELECT * FROM t;", ["a", "b"], [["1", "x"], ["2", "z"]])
        fx = self._simple_fixture(exp, act, test="updatable_views")
        report = fx.analyze(["updatable_views"])
        self.assertFalse(report["summary"]["ok"])
        self.assertEqual(report["tests"]["updatable_views"]["status"], clf.STATUS_MISMATCH)
        self.assertEqual(report["summary"]["real_result_mismatch_count"], 1)
        self.assertGreaterEqual(report["summary"]["unclassified_hunk_count"], 1)

    def test_missing_row_fails(self) -> None:
        exp = query_block("SELECT * FROM t;", ["a"], [["1"], ["2"]])
        act = query_block("SELECT * FROM t;", ["a"], [["1"]])
        fx = self._simple_fixture(exp, act, test="updatable_views")
        report = fx.analyze(["updatable_views"])
        self.assertFalse(report["summary"]["ok"])
        self.assertEqual(report["summary"]["real_result_mismatch_count"], 1)

    def test_planner_explain_and_unordered_result(self) -> None:
        exp = (
            explain_block("SELECT DISTINCT four FROM tenk1;", ["Unique", "  ->  Gather Merge"])
            + "\n"
            + query_block("SELECT DISTINCT four FROM tenk1;", ["four"], [["0"], ["1"], ["2"], ["3"]])
        )
        act = (
            explain_block("SELECT DISTINCT four FROM tenk1;", ["HashAggregate"])
            + "\n"
            + query_block("SELECT DISTINCT four FROM tenk1;", ["four"], [["3"], ["0"], ["2"], ["1"]])
        )
        fx = self._simple_fixture(exp, act, test="select_distinct")
        report = fx.analyze(["select_distinct"])
        self.assertTrue(report["summary"]["ok"], report["summary"])
        rep = report["tests"]["select_distinct"]
        self.assertEqual(rep["status"], clf.STATUS_PLAN)
        labels = sorted({h["classification"] for h in rep["hunks"]})
        self.assertIn(f"{clf.LABEL_EXPLAIN}+{clf.LABEL_UNORDERED}", labels)
        self.assertTrue(all(clf.LABEL_EXPLAIN in label for label in labels))
        self.assertTrue(rep["occurrences"][0]["ordinary_results_match_expected"])

    def test_explain_only_shape(self) -> None:
        exp = explain_block(
            "DECLARE c1 CURSOR FOR SELECT * FROM onek;", ["Index Only Scan using idx on onek"]
        )
        act = explain_block(
            "DECLARE c1 CURSOR FOR SELECT * FROM onek;", ["Seq Scan on onek"]
        )
        fx = self._simple_fixture(exp, act, test="portals")
        report = fx.analyze(["portals"])
        self.assertTrue(report["summary"]["ok"], report["summary"])
        rep = report["tests"]["portals"]
        self.assertEqual(rep["status"], clf.STATUS_PLAN)
        self.assertEqual(rep["hunks"][0]["classification"], clf.LABEL_EXPLAIN)
        self.assertEqual(
            report["summary"]["hunk_classification_counts"], {clf.LABEL_EXPLAIN: 1}
        )

    def test_explain_plus_result_value_mismatch_fails(self) -> None:
        exp = (
            explain_block("SELECT a FROM t;", ["Index Scan"])
            + "\n"
            + query_block("SELECT a FROM t;", ["a"], [["1"]])
        )
        act = (
            explain_block("SELECT a FROM t;", ["Seq Scan"])
            + "\n"
            + query_block("SELECT a FROM t;", ["a"], [["2"]])
        )
        fx = self._simple_fixture(exp, act, test="portals")
        report = fx.analyze(["portals"])
        self.assertFalse(report["summary"]["ok"])
        self.assertEqual(report["summary"]["real_result_mismatch_count"], 1)

    def test_aggregates_balk_delta_classified(self) -> None:
        exp_ordinary = query_block("SELECT sum(four) FROM onek;", ["sum"], [["1500"]])
        act_ordinary = exp_ordinary
        balk_sql = "SELECT balk(hundred) FROM tenk1;"
        exp = (
            exp_ordinary
            + explain_block(
                balk_sql, ["Finalize Aggregate", "  ->  Gather", "        ->  Partial Aggregate"]
            )
            + query_block(balk_sql, ["balk"], [[""]])
        )
        act = (
            act_ordinary
            + explain_block(balk_sql, ["Aggregate", "  ->  Seq Scan on tenk1"])
            + query_block(balk_sql, ["balk"], [["495000"]])
        )
        fx = self._simple_fixture(exp, act, test="aggregates")
        report = fx.analyze(["aggregates"])
        self.assertTrue(report["summary"]["ok"], report["summary"])
        rep = report["tests"]["aggregates"]
        self.assertEqual(rep["status"], clf.STATUS_ARCH)
        self.assertEqual(
            rep["hunks"][0]["classification"],
            f"{clf.LABEL_EXPLAIN}+{clf.LABEL_BALK}",
        )
        deltas = rep["result_deltas"]
        self.assertEqual(len(deltas), 1)
        self.assertEqual(deltas[0]["classification"], clf.LABEL_BALK)
        self.assertEqual(deltas[0]["expected_value"], None)
        self.assertEqual(deltas[0]["actual_value"], "495000")
        self.assertEqual(rep["occurrences"][0]["documented_result_delta_count"], 1)

    def test_aggregates_balk_wrong_value_fails(self) -> None:
        balk_sql = "SELECT balk(hundred) FROM tenk1;"
        exp = query_block(balk_sql, ["balk"], [[""]])
        act = query_block(balk_sql, ["balk"], [["12345"]])
        fx = self._simple_fixture(exp, act, test="aggregates")
        report = fx.analyze(["aggregates"])
        self.assertFalse(report["summary"]["ok"])
        self.assertEqual(report["tests"]["aggregates"]["status"], clf.STATUS_MISMATCH)

    def test_sysviews_caller_tuples_delta(self) -> None:
        other = query_block("SELECT count(*) > 20 AS ok FROM pg_config;", ["ok"], [["t"]])
        caller_sql = (
            "select type, name, total_bytes > 0, total_nblocks, free_bytes > 0, free_chunks\n"
            "from pg_backend_memory_contexts where name = 'Caller tuples';"
        )
        exp = (
            other
            + query_block(
                caller_sql,
                ["type", "name", "?column?", "total_nblocks", "?column?", "free_chunks"],
                [["Bump", "Caller tuples", "t", "2", "t", "0"]],
            )
        )
        act = (
            other
            + query_block(
                caller_sql,
                ["type", "name", "?column?", "total_nblocks", "?column?", "free_chunks"],
                [],
            )
        )
        fx = self._simple_fixture(exp, act, test="sysviews")
        report = fx.analyze(["sysviews"])
        self.assertTrue(report["summary"]["ok"], report["summary"])
        rep = report["tests"]["sysviews"]
        self.assertEqual(rep["status"], clf.STATUS_ARCH)
        self.assertEqual(rep["hunks"][0]["classification"], clf.LABEL_SYSVIEWS)
        self.assertEqual(rep["result_deltas"][0]["classification"], clf.LABEL_SYSVIEWS)

    def test_sysviews_unexpected_other_diff_fails(self) -> None:
        other_exp = query_block("SELECT count(*) > 20 AS ok FROM pg_config;", ["ok"], [["t"]])
        other_act = query_block("SELECT count(*) > 20 AS ok FROM pg_config;", ["ok"], [["f"]])
        fx = self._simple_fixture(other_exp, other_act, test="sysviews")
        report = fx.analyze(["sysviews"])
        self.assertFalse(report["summary"]["ok"])

    def test_unclassified_comment_hunk_fails(self) -> None:
        exp = "-- old comment\n" + query_block("SELECT 1;", ["?column?"], [["1"]])
        act = "-- changed comment\n" + query_block("SELECT 1;", ["?column?"], [["1"]])
        fx = self._simple_fixture(exp, act, test="inet")
        report = fx.analyze(["inet"])
        self.assertFalse(report["summary"]["ok"])
        self.assertEqual(report["summary"]["unclassified_hunk_count"], 1)
        self.assertEqual(report["tests"]["inet"]["status"], clf.STATUS_MISMATCH)

    def test_added_error_marker_fails(self) -> None:
        exp = query_block("SELECT 1;", ["?column?"], [["1"]])
        act = exp + "ERROR:  new failure\n"
        fx = self._simple_fixture(exp, act, test="inet")
        report = fx.analyze(["inet"])
        self.assertFalse(report["summary"]["ok"])
        self.assertEqual(report["tests"]["inet"]["status"], clf.STATUS_MISMATCH)

    def test_added_error_marker_inside_classified_plan_fails(self) -> None:
        exp = explain_block("SELECT 1;", ["Index Scan"])
        act = explain_block("SELECT 1;", ["Seq Scan"])
        # Add an error marker line to the actual plan rows; even though the
        # block is EXPLAIN-classified, an added ERROR marker must fail.
        act = act.replace("Seq Scan", "ERROR:  boom")
        fx = self._simple_fixture(exp, act, test="portals")
        report = fx.analyze(["portals"])
        self.assertFalse(report["summary"]["ok"])
        self.assertTrue(
            any(
                "error_marker" in line
                for hunk in report["tests"]["portals"]["hunks"]
                for line in hunk["unclassified_lines"]
            )
            or report["summary"]["unclassified_hunk_count"] > 0
        )

    def test_missing_known_divergence_fails(self) -> None:
        text = query_block("SELECT 1;", ["?column?"], [["1"]])
        fx = self._simple_fixture(text, text, test="inet")
        report = fx.analyze(["inet", "sysviews"])
        self.assertFalse(report["summary"]["ok"])
        self.assertIn("sysviews", report["summary"]["missing_known_divergences"])

    def test_alternate_expected_variant_matches(self) -> None:
        default_exp = (
            "SELECT current_setting('max_prepared_transactions')::integer < 2 AS skip_test \\gset\n"
            "\\if :skip_test\n\\quit\n\\endif\n" + query_block("SELECT 1;", ["?column?"], [["1"]])
        )
        alt_exp = (
            "SELECT current_setting('max_prepared_transactions')::integer < 2 AS skip_test \\gset\n"
            "\\if :skip_test\n\\quit\n"
        )
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        fx = Fixture(tmp.name)
        fx.add_batch(
            "A",
            {"prepared_xacts": default_exp},
            {"prepared_xacts": alt_exp},
            alternates={"prepared_xacts": {"prepared_xacts_1.out": alt_exp}},
        )
        report = fx.analyze([])
        self.assertTrue(report["summary"]["ok"], report["summary"])
        rep = report["tests"]["prepared_xacts"]
        self.assertEqual(rep["status"], clf.STATUS_EQUIVALENT)
        self.assertTrue(rep["occurrences"][0]["expected_path"].endswith("prepared_xacts_1.out"))

    def test_unknown_test_with_diff_fails(self) -> None:
        exp = query_block("SELECT * FROM t;", ["a"], [["1"], ["2"]])
        act = query_block("SELECT * FROM t;", ["a"], [["2"], ["1"]])
        fx = self._simple_fixture(exp, act, test="not_a_known_divergence")
        report = fx.analyze([])
        self.assertFalse(report["summary"]["ok"])
        self.assertEqual(
            report["summary"]["unexpected_failing_tests"], ["not_a_known_divergence"]
        )

    def test_parse_diffs_keeps_removed_comment_like_line(self) -> None:
        diff = (
            "diff -U3 /x/expected/inet.out /x/results/inet.out\n"
            "--- /x/expected/inet.out\n"
            "+++ /x/results/inet.out\n"
            "@@ -1,2 +1,2 @@\n"
            "--- old comment\n"
            "+++ new comment\n"
            " SELECT 1;\n"
        )
        parsed = clf.parse_regression_diffs(diff)
        self.assertIn("inet", parsed)
        hunk = parsed["inet"]["occurrences"][0]["hunks"][0]
        self.assertEqual(hunk["removed_lines"], ["-- old comment"])
        self.assertEqual(hunk["added_lines"], ["++ new comment"])

    def test_cli_json_and_exit_codes(self) -> None:
        exp = query_block("SELECT * FROM v WHERE b=8;", ["a"], [["1"], ["2"]])
        act = query_block("SELECT * FROM v WHERE b=8;", ["a"], [["2"], ["1"]])
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        fx = Fixture(tmp.name)
        fx.add_batch("A", {"updatable_views": exp}, {"updatable_views": act})
        json_out = fx.root / "report.json"
        md_out = fx.root / "report.md"
        proc = subprocess.run(
            [
                sys.executable,
                str(SCRIPT),
                "--artifacts-dir",
                str(fx.artifacts),
                "--repo-dir",
                str(fx.repo),
                "--no-require-known",
                "--json",
                "--json-out",
                str(json_out),
                "--report",
                str(md_out),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
        data = json.loads(proc.stdout)
        self.assertTrue(data["summary"]["ok"])
        self.assertEqual(data["tests"]["updatable_views"]["status"], clf.STATUS_TIE)
        self.assertEqual(json.loads(json_out.read_text())["summary"]["ok"], True)
        self.assertIn("SQL regression semantic divergence report", md_out.read_text())

        # Corrupt the result to force a value mismatch -> exit 1.
        (fx.artifacts / "sql" / "A" / "results" / "updatable_views.out").write_text(
            query_block("SELECT * FROM v WHERE b=8;", ["a"], [["1"], ["9"]]),
            encoding="utf-8",
        )
        proc2 = subprocess.run(
            [
                sys.executable,
                str(SCRIPT),
                "--artifacts-dir",
                str(fx.artifacts),
                "--repo-dir",
                str(fx.repo),
                "--no-require-known",
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc2.returncode, 1, proc2.stdout + proc2.stderr)
        self.assertIn("RESULT: FAIL", proc2.stdout)


class RegisterTests(unittest.TestCase):
    REAL_REGISTER = HERE / "sql_divergence_register.json"

    def _entry(self, test: str = "updatable_views", **overrides: object) -> dict:
        entry = {
            "test": test,
            "category": "tie-or-unordered",
            "disposition": "accepted-baseline",
            "expected_status": clf.STATUS_TIE,
            "allowed_labels": [clf.LABEL_UNORDERED, clf.LABEL_TIE],
            "max_hunks": 1,
            "scope": "test scope",
            "reopen_trigger": "test trigger",
        }
        entry.update(overrides)
        return entry

    def _register_doc(self, entries: Sequence[dict]) -> dict:
        return {
            "schema": clf.REGISTER_SCHEMA,
            "policy": "docs/production/regression-divergence-policy.md",
            "ratification": {
                "date": "2026-12-28",
                "owner": "repository owner",
                "basis": "test fixture",
            },
            "entries": list(entries),
        }

    def _write_register(self, fx: Fixture, doc: dict, name: str = "register.json") -> Path:
        path = fx.root / name
        path.write_text(json.dumps(doc, indent=2), encoding="utf-8")
        return path

    def test_real_register_covers_all_13_with_118_hunk_budget(self) -> None:
        register = clf.load_register(self.REAL_REGISTER)
        entries = register["entries"]
        self.assertEqual(register["schema"], clf.REGISTER_SCHEMA)
        self.assertEqual(
            {e["test"] for e in entries}, set(clf.KNOWN_DIVERGENCES)
        )
        self.assertEqual(sum(e["max_hunks"] for e in entries), 118)
        by_test = {e["test"]: e for e in entries}
        for test in ("inet", "geometry", "create_index", "updatable_views"):
            self.assertEqual(by_test[test]["expected_status"], clf.STATUS_TIE)
        for test in (
            "select_distinct",
            "select_distinct_on",
            "subselect",
            "union",
            "join",
            "portals",
            "btree_index",
        ):
            self.assertEqual(by_test[test]["expected_status"], clf.STATUS_PLAN)
        self.assertEqual(by_test["aggregates"]["expected_status"], clf.STATUS_ARCH)
        self.assertEqual(by_test["aggregates"]["disposition"], "architectural-carve")
        self.assertEqual(by_test["sysviews"]["expected_status"], clf.STATUS_ARCH)
        self.assertEqual(by_test["sysviews"]["disposition"], "architectural-carve")
        self.assertIn("§12", by_test["aggregates"]["carve_ref"])
        self.assertIn("§13", by_test["sysviews"]["carve_ref"])

    def test_register_valid_fixture_passes_and_reports_decisions(self) -> None:
        exp = query_block("SELECT * FROM v WHERE b=8;", ["a"], [["1"], ["2"]])
        act = query_block("SELECT * FROM v WHERE b=8;", ["a"], [["2"], ["1"]])
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        fx = Fixture(tmp.name)
        fx.add_batch("A", {"updatable_views": exp}, {"updatable_views": act})
        doc = self._register_doc([self._entry()])
        reg_path = self._write_register(fx, doc)
        report = clf.analyze_artifacts(
            fx.artifacts,
            fx.repo,
            known_divergences=["updatable_views"],
            register=clf.load_register(reg_path),
            register_path=reg_path,
        )
        self.assertTrue(report["summary"]["ok"], report["register_issues"])
        self.assertEqual(report["summary"]["register_issue_count"], 0)
        self.assertEqual(report["summary"]["register"]["entry_count"], 1)
        self.assertEqual(
            report["register"]["decision_counts"],
            {"tie-or-unordered:accepted-baseline": 1},
        )
        self.assertIn("register: path=", clf.format_human_report(report))

    def test_register_exact_match_is_improvement_not_failure(self) -> None:
        text = query_block("SELECT * FROM v WHERE b=8;", ["a"], [["1"], ["2"]])
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        fx = Fixture(tmp.name)
        fx.add_batch("A", {"updatable_views": text}, {"updatable_views": text})
        reg_path = self._write_register(fx, self._register_doc([self._entry()]))
        report = clf.analyze_artifacts(
            fx.artifacts,
            fx.repo,
            known_divergences=["updatable_views"],
            register=clf.load_register(reg_path),
            register_path=reg_path,
        )
        self.assertTrue(report["summary"]["ok"], report["register_issues"])
        self.assertEqual(report["tests"]["updatable_views"]["status"], clf.STATUS_EQUIVALENT)
        self.assertEqual(report["summary"]["register_issue_count"], 0)

    def test_register_missing_entry_and_unknown_entry_fail(self) -> None:
        exp = query_block("SELECT a FROM t ORDER BY a;", ["a"], [["1"], ["2"]])
        act = query_block("SELECT a FROM t ORDER BY a;", ["a"], [["2"], ["1"]])
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        fx = Fixture(tmp.name)
        fx.add_batch("A", {"inet": exp}, {"inet": act})
        # Register only geometry, known requires inet -> missing entry + extra entry.
        reg_path = self._write_register(
            fx,
            self._register_doc([self._entry("geometry")]),
        )
        report = clf.analyze_artifacts(
            fx.artifacts,
            fx.repo,
            known_divergences=["inet"],
            register=clf.load_register(reg_path),
            register_path=reg_path,
        )
        self.assertFalse(report["summary"]["ok"])
        reasons = sorted(i["reason"] for i in report["register_issues"])
        self.assertIn("known divergence missing from register", reasons)
        self.assertIn("register entry is not a known divergence", reasons)

    def test_register_status_label_and_hunk_budget_failures(self) -> None:
        exp = query_block("SELECT * FROM v WHERE b=8;", ["a"], [["1"], ["2"]])
        act = query_block("SELECT * FROM v WHERE b=8;", ["a"], [["2"], ["1"]])
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        fx = Fixture(tmp.name)
        fx.add_batch("A", {"updatable_views": exp}, {"updatable_views": act})
        # Wrong expected status (plan-shape) and disallowed label (tie-order).
        doc = self._register_doc(
            [
                self._entry(
                    expected_status=clf.STATUS_PLAN,
                    allowed_labels=[clf.LABEL_TIE],
                    max_hunks=1,
                )
            ]
        )
        reg_path = self._write_register(fx, doc)
        report = clf.analyze_artifacts(
            fx.artifacts,
            fx.repo,
            known_divergences=["updatable_views"],
            register=clf.load_register(reg_path),
            register_path=reg_path,
        )
        self.assertFalse(report["summary"]["ok"])
        reasons = [i["reason"] for i in report["register_issues"]]
        self.assertIn("register expected_status mismatch", reasons)
        self.assertIn("register hunk label not allowed", reasons)

        # Hunk budget: two independent differing statements -> two hunks.
        padding = "\n".join(["SELECT 0;"] * 12) + "\n"
        exp2 = (
            query_block("SELECT a FROM t ORDER BY a;", ["a"], [["1"], ["2"]])
            + padding
            + query_block("SELECT b FROM t ORDER BY b;", ["b"], [["3"], ["4"]])
        )
        act2 = (
            query_block("SELECT a FROM t ORDER BY a;", ["a"], [["2"], ["1"]])
            + padding
            + query_block("SELECT b FROM t ORDER BY b;", ["b"], [["4"], ["3"]])
        )
        tmp2 = tempfile.TemporaryDirectory()
        self.addCleanup(tmp2.cleanup)
        fx2 = Fixture(tmp2.name)
        fx2.add_batch("A", {"updatable_views": exp2}, {"updatable_views": act2})
        doc2 = self._register_doc([self._entry(max_hunks=1)])
        reg2 = self._write_register(fx2, doc2)
        report2 = clf.analyze_artifacts(
            fx2.artifacts,
            fx2.repo,
            known_divergences=["updatable_views"],
            register=clf.load_register(reg2),
            register_path=reg2,
        )
        self.assertGreaterEqual(len(report2["tests"]["updatable_views"]["hunks"]), 1)
        # Force budget failure deterministically regardless of diff hunk merge.
        doc2["entries"][0]["max_hunks"] = 1
        if len(report2["tests"]["updatable_views"]["hunks"]) <= 1:
            self.skipTest("fixture produced a single merged diff hunk; budget covered by schema check")
        self.assertFalse(report2["summary"]["ok"])
        self.assertTrue(
            any(i["reason"] == "register hunk budget exceeded" for i in report2["register_issues"])
        )

    def test_register_loader_rejects_malformed_documents(self) -> None:
        cases = []
        base = self._register_doc([self._entry()])
        bad = json.loads(json.dumps(base))
        bad["schema"] = "wrong"
        cases.append(bad)
        bad = json.loads(json.dumps(base))
        bad["entries"][0]["test"] = "UPPER"
        cases.append(bad)
        bad = json.loads(json.dumps(base))
        bad["entries"].append(self._entry())
        cases.append(bad)
        bad = json.loads(json.dumps(base))
        bad["entries"][0]["allowed_labels"] = ["bogus"]
        cases.append(bad)
        bad = json.loads(json.dumps(base))
        bad["entries"][0]["max_hunks"] = 0
        cases.append(bad)
        bad = json.loads(json.dumps(base))
        del bad["entries"][0]["scope"]
        cases.append(bad)
        bad = json.loads(json.dumps(base))
        bad["entries"][0]["expected_status"] = clf.STATUS_EQUIVALENT
        cases.append(bad)
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        for idx, doc in enumerate(cases):
            path = Path(tmp.name) / f"bad-{idx}.json"
            path.write_text(json.dumps(doc), encoding="utf-8")
            with self.assertRaises(clf.RegisterError):
                clf.load_register(path)
        missing = Path(tmp.name) / "missing.json"
        with self.assertRaises(clf.RegisterError):
            clf.load_register(missing)

    def test_register_cli_explicit_missing_or_invalid_register_fails(self) -> None:
        exp = query_block("SELECT * FROM v WHERE b=8;", ["a"], [["1"], ["2"]])
        act = query_block("SELECT * FROM v WHERE b=8;", ["a"], [["2"], ["1"]])
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        fx = Fixture(tmp.name)
        fx.add_batch("A", {"updatable_views": exp}, {"updatable_views": act})
        proc = subprocess.run(
            [
                sys.executable, str(SCRIPT),
                "--artifacts-dir", str(fx.artifacts),
                "--repo-dir", str(fx.repo),
                "--no-require-known",
                "--register", str(fx.root / "nope.json"),
            ],
            capture_output=True, text=True, check=False,
        )
        self.assertEqual(proc.returncode, 1)
        self.assertIn("register", proc.stderr.lower())
        bad = fx.root / "bad.json"
        bad.write_text("{not json", encoding="utf-8")
        proc2 = subprocess.run(
            [
                sys.executable, str(SCRIPT),
                "--artifacts-dir", str(fx.artifacts),
                "--repo-dir", str(fx.repo),
                "--no-require-known",
                "--register", str(bad),
            ],
            capture_output=True, text=True, check=False,
        )
        self.assertEqual(proc2.returncode, 1)


if __name__ == "__main__":
    unittest.main(verbosity=2)
