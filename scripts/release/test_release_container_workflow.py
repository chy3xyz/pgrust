#!/usr/bin/env python3
"""Offline validation for the W213 release container workflow wiring.

Parses the GitHub Actions workflows (PyYAML when available, otherwise ruby)
and asserts the owner-gated release container path, strict action pinning,
supply-chain action-pin job, secret hygiene, and release-dry-run isolation.
No network, Docker, cosign, registry, or hosted Actions run is performed.
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW_DIR = ROOT / ".github" / "workflows"
PG_BASE_DIGEST = "postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579"
SYFT_DIGEST = "anchore/syft@sha256:1be4f32a53fdf0e20751603b88a26853044648089a017cc5cad7f5778a9fda03"
COSIGN_VERSION = "2.4.1"
COSIGN_AMD64_SHA256 = "8b24b946dd5809c6bd93de08033bcf6bc0ed7d336b7785787c080f574b89249b"
CHECKOUT_SHA = "11d5960a326750d5838078e36cf38b85af677262"

passed = 0
failed = 0


def check(condition: bool, label: str) -> None:
    global passed, failed
    if condition:
        passed += 1
        print(f"PASS: {label}")
    else:
        failed += 1
        print(f"FAIL: {label}", file=sys.stderr)


def load_workflow(path: Path) -> dict:
    try:
        import yaml  # type: ignore

        with path.open("r", encoding="utf-8") as handle:
            data = yaml.safe_load(handle)
    except ImportError:
        ruby = shutil.which("ruby")
        if not ruby:
            raise AssertionError("no YAML parser available (need ruby or python3+PyYAML)")
        proc = subprocess.run(
            [ruby, "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.load_file(ARGV[0]))", str(path)],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            raise AssertionError(f"ruby YAML parse failed for {path}: {proc.stderr.strip()}")
        data = json.loads(proc.stdout)
    if not isinstance(data, dict):
        raise AssertionError(f"{path} did not parse to a mapping")
    return data


def job_chunk(raw: str, job: str) -> str:
    match = re.search(
        rf"(?m)^  {re.escape(job)}:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)",
        raw,
        re.DOTALL,
    )
    if not match:
        raise AssertionError(f"job {job} not found as a top-level 2-space job")
    return match.group(1)


def step_run_texts(job: dict) -> list[str]:
    steps = job.get("steps") or []
    return [step.get("run", "") for step in steps if isinstance(step, dict) and step.get("run")]


def main() -> int:
    release_raw = (WORKFLOW_DIR / "release.yml").read_text(encoding="utf-8")
    supply_raw = (WORKFLOW_DIR / "supply-chain.yml").read_text(encoding="utf-8")
    dry_run_raw = (WORKFLOW_DIR / "release-dry-run.yml").read_text(encoding="utf-8")

    release = load_workflow(WORKFLOW_DIR / "release.yml")
    supply = load_workflow(WORKFLOW_DIR / "supply-chain.yml")
    dry_run = load_workflow(WORKFLOW_DIR / "release-dry-run.yml")
    jobs = release.get("jobs") or {}
    supply_jobs = supply.get("jobs") or {}
    dry_jobs = dry_run.get("jobs") or {}

    # --- release.yml container job structure --------------------------------
    for job_name in ("container-release-plan", "container-build", "container-release"):
        check(job_name in jobs, f"release.yml defines job {job_name}")

    plan = jobs.get("container-release-plan") or {}
    plan_raw = job_chunk(release_raw, "container-release-plan")
    check("preflight" in (plan.get("needs") or []), "container-release-plan needs preflight")
    check(
        {"enabled", "registry", "repository", "sign_mode"}.issubset(
            set((plan.get("outputs") or {}).keys())
        ),
        "container-release-plan exposes enabled/registry/repository/sign_mode outputs",
    )
    plan_runs = "\n".join(step_run_texts(plan))
    check("vars.ENABLE_CONTAINER_RELEASE" in plan_raw, "plan reads vars.ENABLE_CONTAINER_RELEASE")
    check(
        all(
            token in plan_raw
            for token in (
                "vars.CONTAINER_REGISTRY",
                "vars.CONTAINER_REPOSITORY",
                "vars.CONTAINER_SIGN_MODE",
                "secrets.CONTAINER_REGISTRY_USERNAME",
                "secrets.CONTAINER_REGISTRY_TOKEN",
                "secrets.CONTAINER_COSIGN_PRIVATE_KEY_BASE64",
                "secrets.CONTAINER_COSIGN_PUBLIC_KEY_BASE64",
            )
        ),
        "plan maps required registry/sign-mode vars and registry/cosign secrets",
    )
    check(
        "enabled=false" in plan_runs
        and "vars.ENABLE_CONTAINER_RELEASE is not 'true'" in plan_runs,
        "plan skips container path cleanly when ENABLE_CONTAINER_RELEASE is not true",
    )
    for expected in (
        "vars.CONTAINER_REGISTRY is required",
        "vars.CONTAINER_REPOSITORY is required",
        "vars.CONTAINER_SIGN_MODE must be 'keyless' or 'key'",
        "secrets.CONTAINER_REGISTRY_USERNAME is required",
        "secrets.CONTAINER_REGISTRY_TOKEN is required",
        "secrets.CONTAINER_COSIGN_PRIVATE_KEY_BASE64 is required",
        "secrets.CONTAINER_COSIGN_PUBLIC_KEY_BASE64 is required",
        "required tool '$tool' not found",
        "docker buildx is required",
    ):
        check(expected in plan_runs, f"plan fails closed on missing config/tool: {expected}")

    build = jobs.get("container-build") or {}
    build_raw = job_chunk(release_raw, "container-build")
    build_if = str(build.get("if", ""))
    check(
        "vars.ENABLE_CONTAINER_RELEASE == 'true'" in build_if
        and "needs.container-release-plan.outputs.enabled == 'true'" in build_if,
        "container-build is gated by vars.ENABLE_CONTAINER_RELEASE and plan output",
    )
    build_needs = set(build.get("needs") or [])
    check(
        {"preflight", "supply-chain", "build-linux", "container-release-plan"}.issubset(
            build_needs
        ),
        "container-build needs preflight/supply-chain/build-linux/plan",
    )
    matrix = ((build.get("strategy") or {}).get("matrix") or {}).get("include") or []
    platforms = {entry.get("platform") for entry in matrix if isinstance(entry, dict)}
    archs = {entry.get("arch") for entry in matrix if isinstance(entry, dict)}
    check(platforms == {"linux-x86_64", "linux-aarch64"}, "container-build matrix covers Linux x86_64+aarch64")
    check(archs == {"amd64", "arm64"}, "container-build matrix maps amd64+arm64")
    check("release-${{ matrix.platform }}" in build_raw, "container-build downloads release-<platform> artifact")
    check("source-sbom" in build_raw, "container-build downloads source-sbom artifact")
    check(
        "scripts/release/build_container_image.sh" in build_raw
        and "--output-oci" in build_raw
        and "--metadata-out" in build_raw
        and "--base-image \"$CONTAINER_BASE_IMAGE\"" in build_raw
        and "--source-date-epoch" in build_raw
        and "--version \"$VERSION\"" in build_raw
        and "--commit \"$COMMIT\"" in build_raw,
        "container-build invokes build_container_image.sh with OCI/metadata/base/version inputs",
    )
    check(
        f"CONTAINER_BASE_IMAGE: {PG_BASE_DIGEST}" in build_raw,
        "container-build pins digest-pinned PostgreSQL runtime base",
    )
    check(
        "scripts/release/generate_container_sbom.sh" in build_raw
        and "--archive-format oci" in build_raw
        and "--source-sbom" in build_raw
        and "--syft-image \"$CONTAINER_SYFT_IMAGE\"" in build_raw,
        "container-build invokes generate_container_sbom.sh with OCI/source SBOM/pinned syft",
    )
    check(
        f"CONTAINER_SYFT_IMAGE: {SYFT_DIGEST}" in build_raw,
        "container-build pins digest-pinned syft 1.58.0 image",
    )
    check(
        "container-image-${{ matrix.platform }}" in build_raw
        and "actions/upload-artifact@" in build_raw,
        "container-build uploads container-image-<platform> artifact",
    )
    check(
        "secrets." not in build_raw and "docker push" not in build_raw and "cosign" not in build_raw.lower(),
        "container-build has no secrets, registry push, or signing calls",
    )

    publish = jobs.get("container-release") or {}
    publish_raw = job_chunk(release_raw, "container-release")
    publish_if = str(publish.get("if", ""))
    check(
        "vars.ENABLE_CONTAINER_RELEASE == 'true'" in publish_if
        and "needs.container-release-plan.outputs.enabled == 'true'" in publish_if,
        "container-release is gated by vars.ENABLE_CONTAINER_RELEASE and plan output",
    )
    check(
        {"preflight", "container-release-plan", "container-build"}.issubset(
            set(publish.get("needs") or [])
        ),
        "container-release needs preflight/plan/container-build",
    )
    perms = publish.get("permissions") or {}
    check(
        perms.get("contents") == "read"
        and perms.get("id-token") == "write"
        and perms.get("packages") == "write"
        and "attestations" not in perms,
        "container-release permissions are contents:read/id-token:write/packages:write only",
    )
    publish_runs = "\n".join(step_run_texts(publish))
    check(
        '"${ENABLE_CONTAINER_RELEASE:-}" = "true"' in publish_runs,
        "publish step re-checks explicit ENABLE_CONTAINER_RELEASE gate",
    )
    check(
        "secrets.CONTAINER_REGISTRY_USERNAME" in publish_raw
        and "secrets.CONTAINER_REGISTRY_TOKEN" in publish_raw
        and "secrets.CONTAINER_COSIGN_PRIVATE_KEY_BASE64" in publish_raw
        and "secrets.CONTAINER_COSIGN_PUBLIC_KEY_BASE64" in publish_raw
        and "secrets.CONTAINER_COSIGN_PASSWORD" in publish_raw,
        "container-release maps all registry and cosign secrets",
    )
    check(
        f'CONTAINER_COSIGN_VERSION: "{COSIGN_VERSION}"' in publish_raw
        and f"CONTAINER_COSIGN_LINUX_AMD64_SHA256: {COSIGN_AMD64_SHA256}" in publish_raw
        and "sha256sum" in publish_runs
        and 'if [ "$actual" != "$CONTAINER_COSIGN_LINUX_AMD64_SHA256" ]' in publish_runs,
        "container-release installs checksum-verified pinned cosign 2.4.1",
    )
    check(
        "--password-stdin" in publish_raw
        and re.search(r"--password(?![-\w])", release_raw) is None,
        "registry login uses --password-stdin and no --password argv form exists",
    )
    check(
        "docker push" in publish_runs
        and "docker manifest inspect" in publish_runs
        and "destination tag already exists" in publish_runs
        and "docker load -i" in publish_runs
        and "grep -oE 'digest: sha256:[0-9a-f]{64}'" in publish_runs
        and 'digest_ref="${image_repo}@${digest}"' in publish_runs
        and "RepoDigests" in publish_runs,
        "publish path pushes immutable tags, parses/records digest, refuses tag overwrite",
    )
    check(
        re.search(r"[:/]latest\b", publish_raw, re.IGNORECASE) is None
        and "latest` was not moved" in publish_runs,
        "publish path never pushes or moves latest",
    )
    check(
        "scripts/release/sign_container_image.sh" in publish_runs
        and "--mode \"$CONTAINER_SIGN_MODE\"" in publish_runs
        and "--expected-version \"$CONTAINER_COSIGN_VERSION\"" in publish_runs
        and "--sbom \"$sbom\"" in publish_runs
        and "--image \"$digest_ref\"" in publish_runs
        and "--annotation \"org.pgrust.release=${TAG}\"" in publish_runs,
        "container-release signs digest-pinned image and attests SBOM via sign script",
    )
    check(
        "scripts/release/verify_container_image_signature.sh" in publish_runs
        and "--mode \"$CONTAINER_SIGN_MODE\"" in publish_runs
        and "--certificate-identity" in publish_runs
        and "/.github/workflows/release.yml@refs/tags/${TAG}" in publish_runs
        and '--certificate-oidc-issuer "https://token.actions.githubusercontent.com"' in publish_runs,
        "container-release verifies signature+SBOM attestation with keyless identity/issuer",
    )
    check(
        'base64 --decode > "${work}/cosign.key"' in publish_runs
        and 'base64 --decode > "${work}/cosign.pub"' in publish_runs
        and 'chmod 0600 "${work}/cosign.key" "${work}/cosign.pub"' in publish_runs
        and 'export COSIGN_PASSWORD="${CONTAINER_COSIGN_PASSWORD}"' in publish_runs,
        "key mode decodes keys to 0600 temp files and passes COSIGN_PASSWORD via env",
    )
    check(
        "trap cleanup EXIT" in publish_runs
        and 'docker logout "${CONTAINER_REGISTRY}"' in publish_runs,
        "publish step cleans up temp key files and logs out of registry",
    )
    check(
        "container-release-report.json" in publish_raw
        and '"signed": True' in publish_runs
        and '"sbom_attested": True' in publish_runs
        and '"verified": True' in publish_runs
        and '"container_sbom_sha256"' in publish_runs
        and '"digest_ref"' in publish_runs
        and "container-release-evidence" in publish_raw,
        "container-release records digest/SBOM/metadata report and uploads evidence artifact",
    )
    check(
        "|\"$GITHUB_STEP_SUMMARY\"" in publish_runs or ">> \"$GITHUB_STEP_SUMMARY\"" in publish_runs,
        "container-release writes step summary",
    )
    check(
        not re.search(
            r"(?m)^\s*echo\b[^\n]*\$(?:CONTAINER_REGISTRY_TOKEN|CONTAINER_COSIGN_PRIVATE_KEY_BASE64|CONTAINER_COSIGN_PUBLIC_KEY_BASE64|CONTAINER_COSIGN_PASSWORD)\b",
            release_raw,
        ),
        "no echo statement prints registry token or cosign key/password values",
    )
    check(
        "----BEGIN" not in release_raw
        and "PRIVATE KEY-----" not in release_raw
        and "set -x" not in release_raw,
        "no literal key material, BEGIN markers, or shell tracing in release.yml",
    )

    # --- supply-chain.yml action-pin job ------------------------------------
    check("action-pins" in supply_jobs, "supply-chain.yml defines action-pins job")
    pins_job = supply_jobs.get("action-pins") or {}
    pins_raw = job_chunk(supply_raw, "action-pins")
    pins_runs = "\n".join(step_run_texts(pins_job))
    check(
        "scripts/release/check_action_pins.sh --strict --check" in pins_runs,
        "supply-chain action-pins runs check_action_pins.sh --strict --check",
    )
    check(
        f"actions/checkout@{CHECKOUT_SHA}" in pins_raw and "secrets." not in pins_raw,
        "supply-chain action-pins checkout is SHA-pinned and job uses no secrets",
    )
    check(
        "cargo-deny" in supply_jobs and "cargo-audit" in supply_jobs,
        "supply-chain.yml keeps cargo-deny and cargo-audit jobs",
    )

    # --- release-dry-run.yml isolation --------------------------------------
    check(
        {"preflight", "supply-chain", "build-linux", "build-macos", "dry-run-bundle"}.issubset(
            set(dry_jobs.keys())
        ),
        "release-dry-run.yml keeps its dry-run job structure",
    )
    check(
        "secrets." not in dry_run_raw
        and "build_container_image.sh" not in dry_run_raw
        and "container-release" not in dry_run_raw
        and "generate_container_sbom.sh" not in dry_run_raw,
        "release-dry-run.yml remains free of secrets and container release wiring",
    )

    # --- strict pin audit over real workflows -------------------------------
    proc = subprocess.run(
        ["bash", str(ROOT / "scripts/release/check_action_pins.sh"), "--strict", "--check"],
        capture_output=True,
        text=True,
        check=False,
    )
    check(
        proc.returncode == 0 and "unpinned=0" in proc.stdout,
        "real workflows pass check_action_pins.sh --strict --check (unpinned=0)",
    )

    # --- actionlint when locally available ----------------------------------
    actionlint = shutil.which("actionlint")
    if actionlint:
        paths = [str(p) for p in sorted(WORKFLOW_DIR.glob("*.yml"))]
        proc = subprocess.run([actionlint, *paths], capture_output=True, text=True, check=False)
        check(proc.returncode == 0, "actionlint passes all workflows (local binary)")
    else:
        print("SKIP: actionlint not installed locally; YAML parse and static checks still enforced")

    print(f"test_release_container_workflow.py: {passed} passed, {failed} failed")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
