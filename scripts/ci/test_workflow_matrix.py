#!/usr/bin/env python3
"""Workflow drift/guard tests for the W204 CI matrix additions.

Statically parses every .github/workflows/*.yml (via PyYAML or ruby YAML),
checks pinned Rust toolchains/images, required jobs/lanes/gaps, and runs
actionlint when a local binary is available (otherwise skips explicitly).
Runs no GitHub Actions and makes no hosted-run claim.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW_DIR = ROOT / ".github" / "workflows"
RUST_DIGEST = "rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663"
PG_DIGEST = "postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579"


def workflow_paths() -> list[Path]:
    return sorted(WORKFLOW_DIR.glob("*.yml"))


def load_workflows() -> tuple[dict[str, dict], str]:
    paths = workflow_paths()
    try:
        import yaml  # type: ignore
        data = {}
        for path in paths:
            with path.open("r", encoding="utf-8") as handle:
                data[path.name] = yaml.safe_load(handle)
        return data, "python3+PyYAML"
    except ImportError:
        ruby = shutil.which("ruby")
        if not ruby:
            raise AssertionError("no YAML parser available (need ruby or python3+PyYAML)")
        script = (
            "require 'yaml'; require 'json'; out = {}; "
            "ARGV.each { |p| out[File.basename(p)] = YAML.load_file(p) }; "
            "puts JSON.generate(out)"
        )
        proc = subprocess.run(
            [ruby, "-e", script, *[str(p) for p in paths]],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            raise AssertionError(f"ruby YAML parse failed: {proc.stderr.strip()}")
        return json.loads(proc.stdout), "ruby"


def job_names(workflow: dict) -> set[str]:
    jobs = workflow.get("jobs") if isinstance(workflow, dict) else None
    return set(jobs.keys()) if isinstance(jobs, dict) else set()


def read(rel: str) -> str:
    return (ROOT / rel).read_text(encoding="utf-8")


class WorkflowMatrixTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.workflows, cls.parser = load_workflows()
        cls.raw = {path.name: path.read_text(encoding="utf-8") for path in workflow_paths()}

    def test_workflows_parse_and_have_jobs(self) -> None:
        expected = {
            "ci.yml",
            "experimental-live-drills.yml",
            "linux-regress.yml",
            "live-smoke.yml",
            "macos.yml",
            "nightly.yml",
            "performance-bench.yml",
            "quality-gates.yml",
            "release-dry-run.yml",
            "release.yml",
            "soak-ci.yml",
            "supply-chain.yml",
            "wasm.yml",
        }
        self.assertTrue(expected.issubset(set(self.workflows)), f"missing workflows; parser={self.parser}")
        for name, workflow in self.workflows.items():
            self.assertIsInstance(workflow, dict, name)
            self.assertTrue(job_names(workflow), f"{name} has no jobs mapping")

    def test_pinned_toolchains(self) -> None:
        toolchain = read("rust-toolchain.toml")
        self.assertIn('channel = "1.96.0"', toolchain)
        self.assertNotIn('channel = "stable"', toolchain)
        for path in workflow_paths():
            text = path.read_text(encoding="utf-8")
            for match in re.finditer(r"dtolnay/rust-toolchain@([^\s]+)", text):
                ref = match.group(1)
                if path.name == "wasm.yml" and ref in (
                    "master",
                    "d915a31d3cb64096b97269d1c7dd6373c82e7d31",
                ):
                    self.assertIn("toolchain: nightly-2026-07-17", text)
                else:
                    self.assertEqual(
                        ref,
                        "9681addb66443584de5037dd6593c03758c0f8d0",
                        f"{path.name}: dtolnay/rust-toolchain must be SHA-pinned to 1.96.0 (got @{ref})",
                    )
            if "PGRUST_MIRI_TOOLCHAIN" in text:
                self.assertIn("nightly-2026-12-21", text)
            # No floating toolchain installs inside workflow steps.
            self.assertNotRegex(
                text,
                r"rustup\s+(?:toolchain\s+install|run)\s+(?:stable|beta|nightly)(?:\s|$)",
                f"{path.name}: floating rustup toolchain",
            )

    def test_digest_pinned_images(self) -> None:
        lf = read("scripts/ci/linux-full-regress.sh")
        self.assertIn(RUST_DIGEST, lf)
        self.assertIn(PG_DIGEST, lf)
        san = read("scripts/ci/sanitizers.sh")
        self.assertIn(RUST_DIGEST, san)
        self.assertIn("digest-pinned", san)
        bench = read("scripts/bench/bench_gate.sh")
        self.assertIn(PG_DIGEST, bench)
        # New W204 jobs must use digest env values, never floating tags.
        n_raw = self.raw["nightly.yml"]
        self.assertIn(f"PGRUST_SANITIZER_DOCKER_IMAGE: {RUST_DIGEST}", n_raw)
        q_raw = self.raw["quality-gates.yml"]
        self.assertIn(f"PGRUST_SANITIZER_DOCKER_IMAGE: {RUST_DIGEST}", q_raw)
        e_raw = self.raw["experimental-live-drills.yml"]
        self.assertIn(f"PGRUST_LINUX_BUILD_IMAGE: {RUST_DIGEST}", e_raw)
        self.assertIn(f"PGRUST_LINUX_POSTGRES_IMAGE: {PG_DIGEST}", e_raw)
        for name, chunk in (
            ("nightly.yml:workspace-tests-full", n_raw.split("\n  workspace-tests-full:\n", 1)[1].split("\n  sanitizers:\n", 1)[0]),
            ("nightly.yml:sanitizers", n_raw.split("\n  sanitizers:\n", 1)[1].split("\n  crash-simulator:\n", 1)[0]),
            ("quality-gates.yml:sanitizers", q_raw.split("\n  sanitizers:\n", 1)[1]),
            ("experimental-live-drills.yml:full-matrix", e_raw.split("\n  full-matrix:\n", 1)[1]),
        ):
            self.assertNotRegex(chunk, r"postgres:18(?!@)", f"{name} has unpinned postgres:18")
            self.assertNotRegex(chunk, r"rust:1\.96-bookworm(?!@)", f"{name} has unpinned rust:1.96-bookworm")

        # Track legacy bare postgres:18 occurrences explicitly; a new workflow
        # outside the allowlist fails the drift guard.
        allowed_legacy = {
            "experimental-live-drills.yml",
            "linux-regress.yml",
            "live-smoke.yml",
            "nightly.yml",
            "performance-bench.yml",
            "soak-ci.yml",
        }
        files_with_bare = {
            path.name for path in workflow_paths()
            if re.search(r"(?<![@\w.-])postgres:18(?![\w@.-])", path.read_text(encoding="utf-8"))
        }
        self.assertTrue(
            files_with_bare.issubset(allowed_legacy),
            f"unpinned postgres:18 added outside legacy allowlist: {sorted(files_with_bare - allowed_legacy)}",
        )

    def test_nightly_required_jobs_and_shards(self) -> None:
        jobs = job_names(self.workflows["nightly.yml"])
        required = {
            "static-gates",
            "script-gates",
            "native-pg18-drills",
            "workspace-hygiene",
            "workspace-tests",
            "workspace-tests-full",
            "sanitizers",
            "crash-simulator",
            "fuzzgen",
            "crash-fuzz-live-gap",
            "live-drill-matrix-plan",
            "proofs-smoke",
        }
        self.assertTrue(required.issubset(jobs), f"nightly missing jobs: {sorted(required - jobs)}")
        job = self.workflows["nightly.yml"]["jobs"]["workspace-tests-full"]
        shards = job["strategy"]["matrix"]["shard"]
        self.assertEqual(shards, list(range(1, 9)))
        self.assertIs(job["strategy"]["fail-fast"], False)
        self.assertGreaterEqual(int(job["timeout-minutes"]), 120)
        n_raw = self.raw["nightly.yml"]
        self.assertIn("scripts/ci/workspace-tests-full.sh --kind check --shard", n_raw)
        self.assertIn("${{ matrix.shard }}/8", n_raw)
        self.assertIn("scripts/ci/workspace-tests-full.sh --check", n_raw)
        self.assertIn("scripts/ci/sanitizers.sh --check", n_raw)
        self.assertIn("scripts/ci/sanitizers.sh --lanes asan,tsan,pagepool-tsan", n_raw)
        self.assertIn("PGRUST_PAGEPOOL_TSAN_TIMEOUT", n_raw)
        self.assertIn("--live crash-simulator", n_raw)
        self.assertIn("--live fuzzgen", n_raw)
        self.assertIn("live-drill-matrix.sh --check", n_raw)
        self.assertIn("live-drill-matrix.sh --plan", n_raw)
        self.assertIn("live-drill-matrix.sh --dry-run --platform linux/amd64", n_raw)
        self.assertIn("live-drill-matrix.sh --dry-run --platform linux/arm64", n_raw)
        self.assertIn("verify-all.sh --lane crash-simulator", n_raw)
        self.assertIn("verify-all.sh --lane fuzzgen", n_raw)

    def test_quality_gates_required_jobs(self) -> None:
        jobs = job_names(self.workflows["quality-gates.yml"])
        self.assertTrue({"models", "miri", "sanitizers"}.issubset(jobs))
        raw = self.raw["quality-gates.yml"]
        self.assertIn("PGRUST_MIRI_TOOLCHAIN: nightly-2026-12-21", raw)
        self.assertIn("scripts/ci/sanitizers.sh --lanes miri", raw)
        self.assertIn("scripts/ci/sanitizers.sh --lanes asan,tsan,pagepool-tsan", raw)
        self.assertIn("scripts/ci/sanitizers.sh --check --lanes miri", raw)
        self.assertIn("scripts/ci/sanitizers.sh --check --lanes asan,tsan,pagepool-tsan", raw)
        self.assertIn("timeout-minutes: 45", raw)
        self.assertIn("timeout-minutes: 60", raw)

    def test_experimental_full_matrix_jobs(self) -> None:
        jobs = job_names(self.workflows["experimental-live-drills.yml"])
        self.assertTrue({"full-matrix-plan", "full-matrix"}.issubset(jobs))
        raw = self.raw["experimental-live-drills.yml"]
        self.assertIn("full_matrix:", raw)
        self.assertIn("platform: [linux/amd64, linux/arm64]", raw)
        self.assertIn("scripts/ci/live-drill-matrix.sh --check", raw)
        self.assertIn("scripts/ci/live-drill-matrix.sh --plan", raw)
        self.assertIn("scripts/ci/live-drill-matrix.sh --platform", raw)
        self.assertIn("bash scripts/ci/test_live_drill_matrix.sh", raw)
        self.assertIn("scripts/ci/live-drill-matrix.sh --dry-run --platform linux/amd64", raw)
        self.assertIn("scripts/ci/live-drill-matrix.sh --dry-run --platform linux/arm64", raw)
        self.assertIn("inputs.full_matrix", raw)

    def test_required_lanes_scripts_and_gaps(self) -> None:
        for rel in (
            "scripts/ci/workspace-tests-full.sh",
            "scripts/ci/sanitizers.sh",
            "scripts/ci/live-drill-matrix.sh",
            "scripts/ci/live-crash-fuzz-modes.sh",
            "scripts/ci/test_workspace_tests_full.sh",
            "scripts/ci/test_sanitizers.sh",
            "scripts/ci/test_live_drill_matrix.sh",
            "scripts/ci/test_live_crash_fuzz_wiring.sh",
        ):
            self.assertTrue((ROOT / rel).is_file(), f"missing {rel}")
            self.assertTrue(os.access(ROOT / rel, os.X_OK), f"not executable: {rel}")

        proc = subprocess.run(
            ["bash", str(ROOT / "scripts/ci/verify-all.sh"), "--list"],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        for token in (
            "workspace-tests-full",
            "sanitizers",
            "crash-simulator",
            "fuzzgen",
            "sitediff smoke --dry-run",
            "live-server crash-simulator / fuzzgen modes",
            "live-drill-matrix",
            "test_workspace_tests_full.sh",
        ):
            self.assertIn(token, proc.stdout, f"verify-all --list missing {token}")

        gaps = read("docs/production/verification-gaps.md")
        for token in (
            "W204",
            "workspace-tests-full",
            "sanitizers.sh",
            "live-drill-matrix.sh",
            "crash-simulator/fuzzgen live",
            "Actions disabled",
        ):
            self.assertIn(token, gaps, f"verification-gaps.md missing {token}")

        matrix_doc = ROOT / "docs" / "ci-matrix.md"
        self.assertTrue(matrix_doc.is_file(), "docs/ci-matrix.md is missing")
        mtext = matrix_doc.read_text(encoding="utf-8")
        for token in (
            "workspace-tests-full",
            "sanitizers.sh",
            "live-drill-matrix.sh",
            "crash-simulator",
            "fuzzgen",
            "GAP",
            "hosted",
        ):
            self.assertIn(token, mtext, f"docs/ci-matrix.md missing {token}")
        for rel in ("README.md", "docs/production/GOALS.md", "docs/production/README.md"):
            self.assertIn("W204", read(rel), f"{rel} missing W204 mention")

    def test_actionlint_if_available(self) -> None:
        binary = shutil.which("actionlint")
        if not binary:
            self.skipTest("actionlint not installed locally; YAML parse still enforced")
        proc = subprocess.run(
            [binary, *[str(p) for p in workflow_paths()]],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
