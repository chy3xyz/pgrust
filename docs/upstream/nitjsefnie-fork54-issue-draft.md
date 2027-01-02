<!--
W267 draft; not submitted. Delete this comment before posting.
Suggested title: Host-side backup and PITR shell tooling needs a scope and gate decision
-->

## Description

`Nitjsefnie/pgrust` `v0.4-beta-fork.54` ships the server and a Docker image but
has no host-side backup/PITR automation, deployment units, or runbook:
`deploy/backup`, `scripts/ops`, `docs/runbooks`, and `docs/production` do not
exist in the baseline tree. The fork `chy3xyz/pgrust` carries a host-side
backup/PITR bundle (46 files, 52,248 lines: `deploy/backup` units and env
example, 17 production shell scripts, 14 shell test suites, 3 Perl helpers,
and a runbook).

A trial copy of that bundle onto `v0.4-beta-fork.54` (local branch, not pushed)
passes all 13 standalone offline test suites (2,334 assertions, 0 failures),
`bash -n`, `shellcheck`, and `perl -c` without source changes, but it cannot be
opened as-is:

- `size-ratchet` rejects 28 of 31 added `.sh` files for exceeding the
  500-line ceiling (14 production, 14 test; the three under-limit files also
  fail the comment gate below).
- `comment-ratchet` fails measurement on 17 of 31 `.sh` files with
  `[[ =~ ]] regex operand refuses`; of the 14 measurable files,
  `mac_key_lib.sh` is 19.69% comments, above the 15% target for a new file.
- The systemd units and runbook assume a host install at `/opt/pgrust`,
  `/etc/pgrust/backup.env`, and `/var/lib/pgrust-backup`, whereas this
  repository is Docker-first with pgrust under `/usr/local/pgrust/bin` and
  official PostgreSQL 18.7 tools under `/usr/lib/postgresql/18/bin`; the
  runtime image does not install `python3`, `perl`, or the `openssl` CLI.
- The gated `--mode pgrust` self-PITR path expects fork-specific WALGEN/`.pgrc`
  archive behavior and a pgrust `pg_checksums` binary; it has not been
  validated against this fork, while native major-18 paths accept 18.7.
- There is no shell test job in the hosted CI; only
  `.githooks`, `<nit>/.github/scripts`, and
  `<nit>/benchmarks/instructions/budget` are passed to `shellcheck` in
  `<nit>/.github/workflows/actionlint.yml`.

This is a scope and policy question, not a runtime bug with reproduction steps.

## Expected Behavior

A maintainer decision on whether host-side backup/PITR automation belongs in
this repository, and if so which gate route is preferred: splitting and
rewriting shell files to satisfy the existing size/comment gates, or an
explicit gate policy for this directory. It would also help to state whether a
host-tool contract (Python/Perl/OpenSSL) and a shell-test CI lane are
acceptable, and whether `--mode pgrust` self-PITR should stay experimental or
be excluded from an initial port.

## Environment / Context

- Baseline: annotated tag `v0.4-beta-fork.54`, commit
  `ae3eb7594dda2d200f0f367acd129c5cd1435a92`; `PG_VERSION_NUM=180007`,
  `PG_COMPAT_VERSION="18.7"`.
- Trial branch: local only, `w267/g1-deploy-backup-port` at
  `785e4f4f72a133b125df39c1370f2eda73a6210a`, 46 copied files, not pushed.
- Gate action versions on main: `size-ratchet` v5.0.0 and `comment-ratchet`
  v3.2.0. `size-baseline.json` has one baseline `.sh` record; there are no
  `scripts/ops` records. No shell tests run in `tests.yml`.
- Offline tests used host bash 3.2.57, OpenSSL 4.1.1, Perl 5.34.1, Python
  3.9.6; no server, Docker, or network was used, matching the suite's stub-only
  design.

## Discovered During

W267 portability assessment of `chy3xyz/pgrust` against
`Nitjsefnie/pgrust` `v0.4-beta-fork.54` (2027-01-02), local trial branch only;
no Nit issue or PR was opened by that work.

## Suggested Fix

Unverified proposal for discussion: if the scope is accepted, start with a
small first PR on current main containing the deployment templates and Perl
helpers adapted to the agreed host/container layout, after rewriting the small
shared shell libraries to avoid `[[ =~ ]]` and stay within 500 lines and 15%
comments. Follow with separate PRs that split production scripts and test
suites into ≤500-line modules with ≤15% comments (or the maintainer-approved
gate policy), documenting host tool requirements and keeping native PostgreSQL
18.7 as the supported path while `--mode pgrust` stays gated/experimental until
validated on a Nit-built server. If splitting is not wanted, an explicit
maintainer decision on gate exclusions/ceilings would avoid an unmergeable
branch.
