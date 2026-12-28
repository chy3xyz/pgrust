#!/usr/bin/env bash
# test_container_signing.sh — offline tests for container image cosign
# signing/verification scripts and the action-pin audit script.
# No Docker, no registry, no real cosign/keys: a command shim records argv and
# simulates cosign success/failure.
set -uo pipefail
umask 077

here=$(cd "$(dirname "$0")" && pwd -P)
sign="$here/sign_container_image.sh"
verify="$here/verify_container_image_signature.sh"
pins="$here/check_action_pins.sh"
pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'PASS: %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL: %s\n' "$1" >&2; }

for f in "$sign" "$verify" "$pins"; do
    [ -x "$f" ] || { printf 'FAIL: missing/non-executable %s\n' "$f" >&2; exit 1; }
done

tmp=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-cosign-test.XXXXXX")
cleanup() { rm -rf -- "$tmp"; }
trap cleanup EXIT

expect_rc() {
    local want=$1 label=$2; shift 2
    local out rc
    out=$("$@" 2>&1)
    rc=$?
    if [ "$rc" -eq "$want" ]; then ok "$label (rc=$rc)"; else bad "$label (want rc=$want got rc=$rc): $out"; fi
}

cat > "$tmp/sbom.json" <<'EOF'
{"bomFormat":"CycloneDX","specVersion":"1.6","version":1,"components":[{"type":"library","name":"pgrust"}]}
EOF
printf '{"not":"cyclonedx"}\n' > "$tmp/bad-sbom.json"
printf 'SECRET-PRIVATE-KEY-MATERIAL\n' > "$tmp/cosign.key"
printf 'PUBLIC-KEY-MATERIAL\n' > "$tmp/cosign.pub"
IMG="ghcr.io/chy3xyz/pgrust@sha256:$(printf 'a%.0s' $(seq 1 64))"

stubbin="$tmp/bin"
mkdir -p "$stubbin"
log="$tmp/cosign.log"
: > "$log"
cat > "$stubbin/cosign" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ -n "${STUB_LOG:-}" ]; then
    { printf 'cosign'; for a in "$@"; do printf ' %s' "$a"; done; printf '\n'; } >> "$STUB_LOG"
fi
sub="${1:-}"
if [ "$sub" = "version" ]; then
    echo "cosign version 2.4.1 (stub)"
    exit 0
fi
if [ -n "${STUB_COSIGN_FAIL:-}" ] && [ "$sub" = "${STUB_COSIGN_FAIL:-}" ]; then
    echo "simulated cosign $sub failure" >&2
    exit 1
fi
if [ "$sub" = "verify-attestation" ]; then
    echo '{"payload":"eyJwcmVkaWNhdGVUeXBlIjoiQ3ljbG9uZURYLzEuNiIsInNoYTI1NiI6ImFiYyJ9"}'
fi
exit 0
STUB
chmod +x "$stubbin/cosign"

# --- sign_container_image.sh ------------------------------------------------
expect_rc 0 "sign --help" bash "$sign" --help
expect_rc 2 "sign missing --image refused" bash "$sign" --sbom "$tmp/sbom.json"
expect_rc 2 "sign tag-only image refused" bash "$sign" --image "ghcr.io/x/pgrust:latest" --sbom "$tmp/sbom.json"
expect_rc 1 "sign missing sbom refused" bash "$sign" --image "$IMG" --sbom "$tmp/nope.json" --key "$tmp/cosign.key" --cosign "$stubbin/cosign"
expect_rc 1 "sign non-CycloneDX sbom refused" bash "$sign" --image "$IMG" --sbom "$tmp/bad-sbom.json" --key "$tmp/cosign.key" --cosign "$stubbin/cosign"
expect_rc 1 "sign key mode missing key refused" bash "$sign" --image "$IMG" --sbom "$tmp/sbom.json" --mode key --cosign "$stubbin/cosign"
expect_rc 2 "sign key not allowed in keyless mode" bash "$sign" --image "$IMG" --sbom "$tmp/sbom.json" --mode keyless --key "$tmp/cosign.key" --cosign "$stubbin/cosign"
expect_rc 1 "sign secret-like annotation refused" bash "$sign" --image "$IMG" --sbom "$tmp/sbom.json" --key "$tmp/cosign.key" --annotation "x=PRIVATE KEY" --cosign "$stubbin/cosign"

out=$(STUB_LOG="$log" PATH="$stubbin:$PATH" bash "$sign" --image "$IMG" --sbom "$tmp/sbom.json" --key "$tmp/cosign.key" --annotation "org.example.release=v0.4-beta" --cosign "$stubbin/cosign" --dry-run 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && grep -q 'PLAN mode=key' <<< "$out" && grep -q 'cosign sign --yes --key' <<< "$out" \
   && grep -q 'cosign attest --yes --predicate' <<< "$out" && grep -q 'org.example.release=v0.4-beta' <<< "$out" \
   && ! grep -q 'SECRET-PRIVATE-KEY-MATERIAL' <<< "$out" && [ ! -s "$log" ]; then
    ok "sign dry-run plans sign+attest and does not invoke cosign or print key contents"
else
    bad "sign dry-run: rc=$rc out=$out log=$(cat "$log")"
fi

out=$(bash "$sign" --image "$IMG" --sbom "$tmp/sbom.json" --key "$tmp/cosign.key" --cosign "$stubbin/cosign" --check --expected-version 2.4.1 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && grep -q 'check OK' <<< "$out" && grep -q 'sbom_sha256=' <<< "$out"; then
    ok "sign --check validates digest/sbom/key/cosign version"
else
    bad "sign --check rc=$rc: $out"
fi
expect_rc 1 "sign version mismatch refused" bash "$sign" --image "$IMG" --sbom "$tmp/sbom.json" --key "$tmp/cosign.key" --cosign "$stubbin/cosign" --check --expected-version 9.9.9

: > "$log"
out=$(STUB_LOG="$log" bash "$sign" --image "$IMG" --sbom "$tmp/sbom.json" --key "$tmp/cosign.key" --cosign "$stubbin/cosign" 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && [ "$(grep -c '^cosign ' "$log")" -eq 2 ] \
   && [ "$(sed -n '1p' "$log")" != "" ] && grep -q '^cosign sign --yes --key' "$log" \
   && grep -q '^cosign attest --yes --predicate .* --type cyclonedx --key' "$log" \
   && ! grep -q 'SECRET-PRIVATE-KEY-MATERIAL' <<< "$out"; then
    ok "sign live invokes stub cosign sign then attest"
else
    bad "sign live rc=$rc out=$out log=$(cat "$log")"
fi
out=$(STUB_LOG="$log" STUB_COSIGN_FAIL=sign bash "$sign" --image "$IMG" --sbom "$tmp/sbom.json" --key "$tmp/cosign.key" --cosign "$stubbin/cosign" 2>&1)
rc=$?
if [ "$rc" -eq 1 ] && grep -q 'cosign sign failed' <<< "$out"; then ok "sign propagates sign failure"; else bad "sign failure rc=$rc: $out"; fi

out=$(bash "$sign" --image "$IMG" --sbom "$tmp/sbom.json" --mode keyless --cosign "$stubbin/cosign" --dry-run 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && grep -q 'PLAN mode=keyless' <<< "$out" && ! grep -q -- '--key' <<< "$out"; then
    ok "sign keyless dry-run omits --key"
else
    bad "sign keyless dry-run rc=$rc: $out"
fi

# --- verify_container_image_signature.sh ------------------------------------
expect_rc 0 "verify --help" bash "$verify" --help
expect_rc 2 "verify missing --image refused" bash "$verify" --key "$tmp/cosign.pub"
expect_rc 2 "verify tag-only image refused" bash "$verify" --image "ghcr.io/x/pgrust:latest" --key "$tmp/cosign.pub"
expect_rc 1 "verify key mode missing key refused" bash "$verify" --image "$IMG" --mode key --cosign "$stubbin/cosign"
expect_rc 1 "verify keyless missing identity refused" bash "$verify" --image "$IMG" --mode keyless --certificate-oidc-issuer "https://token.actions.githubusercontent.com" --cosign "$stubbin/cosign"
expect_rc 1 "verify keyless missing issuer refused" bash "$verify" --image "$IMG" --mode keyless --certificate-identity "https://github.com/x/y/.github/workflows/r.yml@refs/tags/v1" --cosign "$stubbin/cosign"
expect_rc 2 "verify keyless both identity and regexp refused" bash "$verify" --image "$IMG" --mode keyless --certificate-identity a --certificate-identity-regexp b --certificate-oidc-issuer "https://issuer" --cosign "$stubbin/cosign"

: > "$log"
out=$(STUB_LOG="$log" bash "$verify" --image "$IMG" --key "$tmp/cosign.pub" --sbom "$tmp/sbom.json" --cosign "$stubbin/cosign" 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && [ "$(grep -c '^cosign ' "$log")" -eq 2 ] \
   && grep -q '^cosign verify --key' "$log" \
   && grep -q '^cosign verify-attestation --type cyclonedx --key' "$log"; then
    ok "verify key mode verifies signature and SBOM attestation"
else
    bad "verify key live rc=$rc out=$out log=$(cat "$log")"
fi
out=$(STUB_LOG="$log" STUB_COSIGN_FAIL=verify bash "$verify" --image "$IMG" --key "$tmp/cosign.pub" --cosign "$stubbin/cosign" 2>&1)
rc=$?
if [ "$rc" -eq 1 ] && grep -q 'cosign verify failed' <<< "$out"; then ok "verify propagates signature failure"; else bad "verify failure rc=$rc: $out"; fi
: > "$log"
out=$(STUB_LOG="$log" bash "$verify" --image "$IMG" --mode keyless \
    --certificate-identity "https://github.com/org/repo/.github/workflows/release.yml@refs/tags/v1" \
    --certificate-oidc-issuer "https://token.actions.githubusercontent.com" \
    --cosign "$stubbin/cosign" --dry-run 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && grep -q -- '--certificate-identity' <<< "$out" && grep -q -- '--certificate-oidc-issuer' <<< "$out" && [ ! -s "$log" ]; then
    ok "verify keyless dry-run includes identity and issuer"
else
    bad "verify keyless dry-run rc=$rc: $out"
fi

# --- check_action_pins.sh ---------------------------------------------------
pins_ok="$tmp/pins-ok"
mkdir -p "$pins_ok/.github/workflows"
cat > "$pins_ok/.github/workflows/a.yml" <<'EOF'
jobs:
  x:
    steps:
      - uses: actions/checkout@0123456789abcdef0123456789abcdef01234567
      - uses: ./local/action
      - uses: docker://alpine@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
EOF
out=$(bash "$pins" --root "$pins_ok" --strict --check 2>&1); rc=$?
if [ "$rc" -eq 0 ] && grep -q 'pinned=2 local=1 unpinned=0' <<< "$out"; then ok "pins all-pinned fixture passes strict"; else bad "pins ok rc=$rc: $out"; fi
pins_bad="$tmp/pins-bad"
mkdir -p "$pins_bad/.github/workflows"
cat > "$pins_bad/.github/workflows/b.yml" <<'EOF'
jobs:
  x:
    steps:
      - uses: actions/checkout@v4
      - uses: dtolnay/rust-toolchain@stable # comment
      - uses: actions/upload-artifact@0123456789abcdef0123456789abcdef01234567
EOF
out=$(bash "$pins" --root "$pins_bad" --strict --check 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -q 'unpinned=2' <<< "$out"; then ok "pins strict fails on unpinned refs (summary)"; else bad "pins strict rc=$rc: $out"; fi
out=$(bash "$pins" --root "$pins_bad" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && grep -q 'UNPINNED .*actions/checkout@v4' <<< "$out" && grep -q 'UNPINNED .*dtolnay/rust-toolchain@stable' <<< "$out"; then
    ok "pins default report-only lists unpinned refs"
else
    bad "pins report rc=$rc: $out"
fi
out=$(bash "$pins" --root "$pins_bad" --json 2>&1)
if python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["unpinned"].__len__()==2 and d["pinned"]==1' "$out"; then ok "pins --json report parses"; else bad "pins json: $out"; fi

# --- release/supply-chain workflow wiring (W213) ----------------------------
workflow_test="$here/test_release_container_workflow.py"
if [ ! -f "$workflow_test" ]; then
    bad "missing $workflow_test"
else
    out=$(python3 "$workflow_test" 2>&1); rc=$?
    if [ "$rc" -eq 0 ] && grep -Eq '^test_release_container_workflow\.py: [0-9]+ passed, 0 failed$' <<< "$out"; then
        ok "release container workflow wiring + strict action pins ($(tail -n 1 <<< "$out"))"
    else
        bad "release container workflow wiring rc=$rc: $out"
    fi
fi

printf 'test_container_signing.sh: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
