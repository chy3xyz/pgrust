#!/usr/bin/env bash
# Validate the etcd v3 JSON gateway (mTLS + auth token) for the pgrust HA lab.
#
# This script runs on a client host (for example a third VPS allowed by the
# etcd firewall). It never prints passwords or auth tokens; only sanitized
# HTTP status codes and response bodies are written to the output directory.
#
# Requirements:
#   - curl, jq, base64, openssl not required (TLS handled by curl)
#   - gateway client cert with EMPTY Subject CN (etcd v3.5 rejects non-empty
#     CN on /v3/ gateway requests when auth + client-cert-auth are enabled)
#   - pgrust password file containing the password for etcd user "pgrust"
#     (role with readwrite on the /pgrust/ prefix)
#   - optionally a root password file and a non-empty-CN client cert to
#     document the gateway CN rejection and root admin path
#
# Usage:
#   etcd_lab_validate.sh --endpoint URL --ca FILE \
#       --gateway-cert FILE --gateway-key FILE \
#       --pgrust-password-file FILE --out DIR [options]
#
# Exit codes: 0 all checks PASS, 1 a check failed, 2 usage/setup error.

set -euo pipefail

ENDPOINT=""
CA=""
GATEWAY_CERT=""
GATEWAY_KEY=""
CLIENT_CERT=""
CLIENT_KEY=""
PGRUST_PW_FILE=""
ROOT_PW_FILE=""
OUT_DIR=""
PREFIX="/pgrust/w249-lab"
LEASE_TTL=6
EXPIRY_WAIT=8
WATCH_MAX=6

usage() {
    cat <<'EOF'
usage: etcd_lab_validate.sh --endpoint URL --ca FILE \
         --gateway-cert FILE --gateway-key FILE \
         --pgrust-password-file FILE --out DIR [options]

Required:
  --endpoint URL             etcd v3 client endpoint (https://HOST:2379)
  --ca FILE                  CA certificate that signed the etcd certs
  --gateway-cert FILE        client cert with EMPTY Subject CN (JSON gateway)
  --gateway-key FILE         private key for --gateway-cert
  --pgrust-password-file FILE  file holding etcd password for user pgrust
  --out DIR                  evidence output directory (created/replaced)

Options:
  --prefix PREFIX            key prefix used for test keys
                             (default: /pgrust/w249-lab)
  --client-cert FILE         non-empty-CN client cert (gRPC/etcdctl client);
                             when set, also checks JSON gateway rejects it
  --client-key FILE          private key for --client-cert
  --root-password-file FILE  when set, also checks root token admin access
  --lease-ttl N              lease TTL seconds for expiry test (default: 6)
  --expiry-wait N            seconds to wait after keepalive (default: 8)
  --watch-max N              max seconds for watch stream (default: 6)
  -h, --help                 show this help

Checks:
  auth token flow, KV put/range, txn CAS leader create + term mod revision
  success/failure, lease grant/keepalive/expiry deletion/revoke, watch stream
  events, permission denied outside /pgrust/, unauthenticated failures,
  wrong password failure, optional gateway CN-rejection/root admin checks.
EOF
}

die() {
    echo "etcd_lab_validate: $*" >&2
    exit 2
}

need_arg() {
    [ "$#" -ge 2 ] || die "option $1 requires a value"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --endpoint) need_arg "$@"; ENDPOINT=$2; shift 2 ;;
        --ca) need_arg "$@"; CA=$2; shift 2 ;;
        --gateway-cert) need_arg "$@"; GATEWAY_CERT=$2; shift 2 ;;
        --gateway-key) need_arg "$@"; GATEWAY_KEY=$2; shift 2 ;;
        --client-cert) need_arg "$@"; CLIENT_CERT=$2; shift 2 ;;
        --client-key) need_arg "$@"; CLIENT_KEY=$2; shift 2 ;;
        --pgrust-password-file) need_arg "$@"; PGRUST_PW_FILE=$2; shift 2 ;;
        --root-password-file) need_arg "$@"; ROOT_PW_FILE=$2; shift 2 ;;
        --out) need_arg "$@"; OUT_DIR=$2; shift 2 ;;
        --prefix) need_arg "$@"; PREFIX=$2; shift 2 ;;
        --lease-ttl) need_arg "$@"; LEASE_TTL=$2; shift 2 ;;
        --expiry-wait) need_arg "$@"; EXPIRY_WAIT=$2; shift 2 ;;
        --watch-max) need_arg "$@"; WATCH_MAX=$2; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1 (try --help)" ;;
    esac
done

[ -n "$ENDPOINT" ] || die "--endpoint is required"
[ -n "$CA" ] || die "--ca is required"
[ -n "$GATEWAY_CERT" ] || die "--gateway-cert is required"
[ -n "$GATEWAY_KEY" ] || die "--gateway-key is required"
[ -n "$PGRUST_PW_FILE" ] || die "--pgrust-password-file is required"
[ -n "$OUT_DIR" ] || die "--out is required"
[ -r "$CA" ] || die "cannot read CA file: $CA"
[ -r "$GATEWAY_CERT" ] || die "cannot read gateway cert: $GATEWAY_CERT"
[ -r "$GATEWAY_KEY" ] || die "cannot read gateway key: $GATEWAY_KEY"
[ -r "$PGRUST_PW_FILE" ] || die "cannot read pgrust password file: $PGRUST_PW_FILE"
[ -r "$ROOT_PW_FILE" ] || die "cannot read root password file: $ROOT_PW_FILE"
[ -z "$CLIENT_CERT" ] || [ -r "$CLIENT_CERT" ] || die "cannot read client cert: $CLIENT_CERT"
if [ -n "$CLIENT_CERT" ]; then
    [ -n "$CLIENT_KEY" ] || die "--client-key is required with --client-cert"
    [ -r "$CLIENT_KEY" ] || die "cannot read client key: $CLIENT_KEY"
fi
case "$PREFIX" in
    /pgrust/*) ;;
    *) die "--prefix must be under /pgrust/ (got: $PREFIX)" ;;
esac
case "$LEASE_TTL" in ''|*[!0-9]*) die "--lease-ttl must be an integer" ;; esac
case "$EXPIRY_WAIT" in ''|*[!0-9]*) die "--expiry-wait must be an integer" ;; esac
case "$WATCH_MAX" in ''|*[!0-9]*) die "--watch-max must be an integer" ;; esac

for cmd in curl jq base64; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

umask 077
mkdir -p "$OUT_DIR/json-api" "$OUT_DIR/auth-negatives"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/etcd-lab-validate.XXXXXX")
trap 'rm -rf "$WORK"' EXIT HUP INT TERM

PASS=0
FAIL=0
SUMMARY="$OUT_DIR/SUMMARY.txt"
: > "$SUMMARY"

note() {
    printf '%s\n' "$*" | tee -a "$SUMMARY"
}

pass() {
    PASS=$((PASS + 1))
    note "PASS: $*"
}

fail() {
    FAIL=$((FAIL + 1))
    note "FAIL: $*"
}

b64() {
    printf '%s' "$1" | base64 | tr -d '\n'
}

# curl_json CERT KEY AUTH_BOOL OUT_FILE PATH BODY_FILE
# prints HTTP status code; writes response body to OUT_FILE.
curl_json() {
    local cert=$1 key=$2 auth=$3 out=$4 path=$5 body=$6
    if [ -n "$auth" ]; then
        curl -sS --max-time 20 --cacert "$CA" --cert "$cert" --key "$key" \
            -o "$out" -w '%{http_code}' -X POST "$ENDPOINT$path" \
            -H "Authorization: $auth" --data-binary @"$body"
    else
        curl -sS --max-time 20 --cacert "$CA" --cert "$cert" --key "$key" \
            -o "$out" -w '%{http_code}' -X POST "$ENDPOINT$path" \
            --data-binary @"$body"
    fi
}

write_kv_body() {
    local file=$1 key=$2 value=$3 lease=${4:-}
    if [ -n "$lease" ]; then
        printf '{"key":"%s","value":"%s","lease":"%s"}\n' \
            "$(b64 "$key")" "$(b64 "$value")" "$lease" > "$file"
    else
        printf '{"key":"%s","value":"%s"}\n' "$(b64 "$key")" "$(b64 "$value")" > "$file"
    fi
}

write_range_body() {
    local file=$1 key=$2
    printf '{"key":"%s"}\n' "$(b64 "$key")" > "$file"
}

authenticate() {
    local pw_file=$1 out=$2
    local pw
    pw=$(cat "$pw_file")
    # Passwords in this lab are hex strings; still build the request in a
    # mode-0600 temp file and never echo it.
    printf '{"name":"pgrust","password":"%s"}\n' "$pw" > "$WORK/auth_req.json"
    curl -sS --max-time 20 --cacert "$CA" --cert "$GATEWAY_CERT" --key "$GATEWAY_KEY" \
        -o "$out" -w '%{http_code}' -X POST "$ENDPOINT/v3/auth/authenticate" \
        --data-binary @"$WORK/auth_req.json"
}

# --- 1. Authentication token flow (sanitized output) ----------------------
AUTH_RESP="$WORK/auth_resp.json"
AUTH_CODE=$(authenticate "$PGRUST_PW_FILE" "$AUTH_RESP")
TOKEN=$(jq -r '.token // empty' "$AUTH_RESP" 2>/dev/null || true)
jq '{http_status: '"$AUTH_CODE"', token_present: ((.token // "") | length > 0), token_length: ((.token // "") | length), header: .header, error: .error, message: .message}' \
    "$AUTH_RESP" > "$OUT_DIR/json-api/00-authenticate-pgrust.json" 2>/dev/null || \
    printf '{"http_status":%s,"raw_non_json":true}\n' "$AUTH_CODE" > "$OUT_DIR/json-api/00-authenticate-pgrust.json"
rm -f "$WORK/auth_req.json" "$AUTH_RESP"
if [ "$AUTH_CODE" = "200" ] && [ -n "$TOKEN" ]; then
    pass "pgrust /v3/auth/authenticate returned HTTP 200 and non-empty token (len $(printf '%s' "$TOKEN" | wc -c | tr -d ' '))"
else
    fail "pgrust /v3/auth/authenticate failed (http=$AUTH_CODE)"
    note "cannot continue without token"
    note "RESULT: PASS=$PASS FAIL=$FAIL"
    exit 1
fi

# --- 2. KV put / range -----------------------------------------------------
LEADER_KEY="$PREFIX/leader"
LEADER_V1='{"term":1,"holder":"vps3","state":"leader"}'
write_kv_body "$WORK/put.json" "$LEADER_KEY" "$LEADER_V1"
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$OUT_DIR/json-api/01-kv-put.json" /v3/kv/put "$WORK/put.json")
jq --arg code "$CODE" '. + {http_status: ($code|tonumber)}' "$OUT_DIR/json-api/01-kv-put.json" > "$WORK/t" && mv "$WORK/t" "$OUT_DIR/json-api/01-kv-put.json"
if [ "$CODE" = "200" ] && jq -e '.header.revision' "$OUT_DIR/json-api/01-kv-put.json" >/dev/null; then
    pass "POST /v3/kv/put under /pgrust/ returned HTTP 200"
else
    fail "POST /v3/kv/put failed (http=$CODE)"
fi

write_range_body "$WORK/range.json" "$LEADER_KEY"
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$OUT_DIR/json-api/02-kv-range.json" /v3/kv/range "$WORK/range.json")
jq --arg code "$CODE" '. + {http_status: ($code|tonumber)}' "$OUT_DIR/json-api/02-kv-range.json" > "$WORK/t" && mv "$WORK/t" "$OUT_DIR/json-api/02-kv-range.json"
if [ "$CODE" = "200" ] && [ "$(jq -r '.kvs[0].value // empty' "$OUT_DIR/json-api/02-kv-range.json" | base64 -d 2>/dev/null || true)" = "$LEADER_V1" ]; then
    pass "POST /v3/kv/range returned the exact base64-encoded value"
else
    fail "POST /v3/kv/range did not return expected value (http=$CODE)"
fi

# --- 3. txn CAS: leader create success/failure, term mod revision ----------
LEADER_B64=$(b64 "$LEADER_KEY")
write_kv_body "$WORK/leader_v2.json" "$LEADER_KEY" '{"term":2,"holder":"vps3","state":"leader"}'
V2_B64=$(b64 '{"term":2,"holder":"vps3","state":"leader"}')

cat > "$WORK/txn_create.json" <<EOF
{"compare":[{"result":"EQUAL","target":"CREATE","key":"$LEADER_B64","create_revision":"0"}],
 "success":[{"request_put":{"key":"$LEADER_B64","value":"$(b64 "$LEADER_V1")"}}],
 "failure":[{"request_range":{"key":"$LEADER_B64"}}]}
EOF
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$OUT_DIR/json-api/03-txn-create-fail-existing.json" /v3/kv/txn "$WORK/txn_create.json")
jq --arg code "$CODE" '. + {http_status: ($code|tonumber)}' "$OUT_DIR/json-api/03-txn-create-fail-existing.json" > "$WORK/t" && mv "$WORK/t" "$OUT_DIR/json-api/03-txn-create-fail-existing.json"
if [ "$CODE" = "200" ] && [ "$(jq -r '.succeeded // false' "$OUT_DIR/json-api/03-txn-create-fail-existing.json")" = "false" ] && \
   [ "$(jq -r '.responses[0].response_range.kvs[0].value // empty' "$OUT_DIR/json-api/03-txn-create-fail-existing.json" | base64 -d 2>/dev/null || true)" = "$LEADER_V1" ]; then
    pass "CAS create_revision=0 on existing leader failed (succeeded=false, failure range returned current leader)"
else
    fail "CAS create-existing txn unexpected result (http=$CODE)"
fi

# Delete test prefix before create-success test so create_revision=0 is free.
# Use etcdctl if present; otherwise use root/gateway delete range via API is
# complex; use etcdctl when available, else rely on unique prefix run.
# To stay gateway-only, this script tests create success on a fresh key.
FREE_KEY="$PREFIX/leader-create-$$"
FREE_B64=$(b64 "$FREE_KEY")
cat > "$WORK/txn_create_ok.json" <<EOF
{"compare":[{"result":"EQUAL","target":"CREATE","key":"$FREE_B64","create_revision":"0"}],
 "success":[{"request_put":{"key":"$FREE_B64","value":"$(b64 '{"term":1,"holder":"vps3"}')"}}],
 "failure":[{"request_range":{"key":"$FREE_B64"}}]}
EOF
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$OUT_DIR/json-api/04-txn-create-success.json" /v3/kv/txn "$WORK/txn_create_ok.json")
jq --arg code "$CODE" '. + {http_status: ($code|tonumber)}' "$OUT_DIR/json-api/04-txn-create-success.json" > "$WORK/t" && mv "$WORK/t" "$OUT_DIR/json-api/04-txn-create-success.json"
if [ "$CODE" = "200" ] && [ "$(jq -r '.succeeded' "$OUT_DIR/json-api/04-txn-create-success.json")" = "true" ]; then
    pass "CAS create_revision=0 on fresh key succeeded (succeeded=true)"
else
    fail "CAS create-success txn unexpected result (http=$CODE)"
fi

# Re-read leader revisions
write_range_body "$WORK/range.json" "$LEADER_KEY"
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$OUT_DIR/json-api/05-read-leader-revisions.json" /v3/kv/range "$WORK/range.json")
jq --arg code "$CODE" '. + {http_status: ($code|tonumber)}' "$OUT_DIR/json-api/05-read-leader-revisions.json" > "$WORK/t" && mv "$WORK/t" "$OUT_DIR/json-api/05-read-leader-revisions.json"
MOD_REV=$(jq -r '.kvs[0].mod_revision // empty' "$OUT_DIR/json-api/05-read-leader-revisions.json")
CREATE_REV=$(jq -r '.kvs[0].create_revision // empty' "$OUT_DIR/json-api/05-read-leader-revisions.json")
if [ -n "$MOD_REV" ] && [ -n "$CREATE_REV" ]; then
    pass "leader key has create_revision=$CREATE_REV mod_revision=$MOD_REV"
else
    fail "could not read leader create/mod revision"
fi

cat > "$WORK/txn_term2.json" <<EOF
{"compare":[{"result":"EQUAL","target":"MOD","key":"$LEADER_B64","mod_revision":"$MOD_REV"}],
 "success":[{"request_put":{"key":"$LEADER_B64","value":"$V2_B64"}}],
 "failure":[{"request_range":{"key":"$LEADER_B64"}}]}
EOF
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$OUT_DIR/json-api/06-txn-term2-mod-success.json" /v3/kv/txn "$WORK/txn_term2.json")
jq --arg code "$CODE" '. + {http_status: ($code|tonumber)}' "$OUT_DIR/json-api/06-txn-term2-mod-success.json" > "$WORK/t" && mv "$WORK/t" "$OUT_DIR/json-api/06-txn-term2-mod-success.json"
NEW_MOD=$(jq -r '.responses[0].response_put.header.revision // empty' "$OUT_DIR/json-api/06-txn-term2-mod-success.json")
if [ "$CODE" = "200" ] && [ "$(jq -r '.succeeded' "$OUT_DIR/json-api/06-txn-term2-mod-success.json")" = "true" ] && [ -n "$NEW_MOD" ]; then
    pass "CAS leader term 2 update with mod_revision=$MOD_REV succeeded (new revision=$NEW_MOD)"
else
    fail "CAS leader term 2 update failed (http=$CODE)"
fi

# Stale mod revision must fail and return term 2 in failure range.
cat > "$WORK/txn_stale.json" <<EOF
{"compare":[{"result":"EQUAL","target":"MOD","key":"$LEADER_B64","mod_revision":"$MOD_REV"}],
 "success":[{"request_put":{"key":"$LEADER_B64","value":"$(b64 '{"term":3,"holder":"stale"}')"}}],
 "failure":[{"request_range":{"key":"$LEADER_B64"}}]}
EOF
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$OUT_DIR/json-api/07-txn-stale-mod-fail.json" /v3/kv/txn "$WORK/txn_stale.json")
jq --arg code "$CODE" '. + {http_status: ($code|tonumber)}' "$OUT_DIR/json-api/07-txn-stale-mod-fail.json" > "$WORK/t" && mv "$WORK/t" "$OUT_DIR/json-api/07-txn-stale-mod-fail.json"
if [ "$CODE" = "200" ] && [ "$(jq -r '.succeeded // false' "$OUT_DIR/json-api/07-txn-stale-mod-fail.json")" = "false" ] && \
   [ "$(jq -r '.responses[0].response_range.kvs[0].value // empty' "$OUT_DIR/json-api/07-txn-stale-mod-fail.json" | base64 -d 2>/dev/null || true)" = '{"term":2,"holder":"vps3","state":"leader"}' ]; then
    pass "CAS stale mod_revision=$MOD_REV failed (succeeded=false, current term 2 returned, leader unchanged)"
else
    fail "CAS stale mod_revision unexpected result (http=$CODE)"
fi

# --- 4. Lease grant / keepalive / expiry deletion / revoke -----------------
LEASE_KEY="$PREFIX/lease-key"
printf '{"TTL":%s}\n' "$LEASE_TTL" > "$WORK/lease_grant.json"
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$OUT_DIR/json-api/08-lease-grant-expiry.json" /v3/lease/grant "$WORK/lease_grant.json")
jq --arg code "$CODE" '. + {http_status: ($code|tonumber)}' "$OUT_DIR/json-api/08-lease-grant-expiry.json" > "$WORK/t" && mv "$WORK/t" "$OUT_DIR/json-api/08-lease-grant-expiry.json"
LEASE_ID=$(jq -r '.ID // empty' "$OUT_DIR/json-api/08-lease-grant-expiry.json")
if [ "$CODE" = "200" ] && [ -n "$LEASE_ID" ]; then
    pass "POST /v3/lease/grant returned lease ID (TTL=${LEASE_TTL}s)"
else
    fail "POST /v3/lease/grant failed (http=$CODE)"
fi

write_kv_body "$WORK/lease_put.json" "$LEASE_KEY" "lease-attached" "$LEASE_ID"
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$OUT_DIR/json-api/09-lease-kv-put.json" /v3/kv/put "$WORK/lease_put.json")
jq --arg code "$CODE" '. + {http_status: ($code|tonumber)}' "$OUT_DIR/json-api/09-lease-kv-put.json" > "$WORK/t" && mv "$WORK/t" "$OUT_DIR/json-api/09-lease-kv-put.json"
if [ "$CODE" = "200" ]; then
    pass "lease-attached KV put returned HTTP 200"
else
    fail "lease-attached KV put failed (http=$CODE)"
fi

write_range_body "$WORK/range.json" "$LEASE_KEY"
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$OUT_DIR/json-api/10-lease-range-before.json" /v3/kv/range "$WORK/range.json")
jq --arg code "$CODE" '. + {http_status: ($code|tonumber)}' "$OUT_DIR/json-api/10-lease-range-before.json" > "$WORK/t" && mv "$WORK/t" "$OUT_DIR/json-api/10-lease-range-before.json"
if [ "$CODE" = "200" ] && [ "$(jq -r '.count // "0"' "$OUT_DIR/json-api/10-lease-range-before.json")" = "1" ]; then
    pass "lease-attached key readable before expiry"
else
    fail "lease-attached key missing before expiry (http=$CODE)"
fi

printf '{"ID":"%s"}\n' "$LEASE_ID" > "$WORK/lease_keepalive.json"
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$OUT_DIR/json-api/11-lease-keepalive.json" /v3/lease/keepalive "$WORK/lease_keepalive.json")
# keepalive response may be a stream of JSON objects; normalize/append status.
jq -s --arg code "$CODE" '{http_status: ($code|tonumber), responses: .}' "$OUT_DIR/json-api/11-lease-keepalive.json" > "$WORK/t" && mv "$WORK/t" "$OUT_DIR/json-api/11-lease-keepalive.json" 2>/dev/null || true
if [ "$CODE" = "200" ] && jq -e --arg id "$LEASE_ID" '.responses[0].result.ID == $id and ((.responses[0].result.TTL // "0") | tonumber) > 0' "$OUT_DIR/json-api/11-lease-keepalive.json" >/dev/null 2>&1; then
    pass "POST /v3/lease/keepalive returned HTTP 200 with the lease ID and refreshed TTL"
else
    fail "POST /v3/lease/keepalive failed or missing lease ID (http=$CODE)"
fi

CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$OUT_DIR/json-api/12-lease-range-after-keepalive.json" /v3/kv/range "$WORK/range.json")
jq --arg code "$CODE" '. + {http_status: ($code|tonumber)}' "$OUT_DIR/json-api/12-lease-range-after-keepalive.json" > "$WORK/t" && mv "$WORK/t" "$OUT_DIR/json-api/12-lease-range-after-keepalive.json"
if [ "$CODE" = "200" ] && [ "$(jq -r '.count // "0"' "$OUT_DIR/json-api/12-lease-range-after-keepalive.json")" = "1" ]; then
    pass "lease-attached key still present immediately after keepalive"
else
    fail "lease-attached key missing after keepalive (http=$CODE)"
fi

sleep "$EXPIRY_WAIT"
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$OUT_DIR/json-api/13-lease-range-after-expiry.json" /v3/kv/range "$WORK/range.json")
jq --arg code "$CODE" '. + {http_status: ($code|tonumber)}' "$OUT_DIR/json-api/13-lease-range-after-expiry.json" > "$WORK/t" && mv "$WORK/t" "$OUT_DIR/json-api/13-lease-range-after-expiry.json"
if [ "$CODE" = "200" ] && [ "$(jq -r '.count // "0"' "$OUT_DIR/json-api/13-lease-range-after-expiry.json")" = "0" ]; then
    pass "lease expired after ${EXPIRY_WAIT}s wait and attached key was deleted (count=0)"
else
    fail "lease-attached key still present after expiry wait ${EXPIRY_WAIT}s (http=$CODE)"
fi

REVOKE_KEY="$PREFIX/lease-revoke-key"
printf '{"TTL":300}\n' > "$WORK/lease_grant2.json"
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$OUT_DIR/json-api/14-lease-grant-revoke.json" /v3/lease/grant "$WORK/lease_grant2.json")
jq --arg code "$CODE" '. + {http_status: ($code|tonumber)}' "$OUT_DIR/json-api/14-lease-grant-revoke.json" > "$WORK/t" && mv "$WORK/t" "$OUT_DIR/json-api/14-lease-grant-revoke.json"
LEASE2=$(jq -r '.ID // empty' "$OUT_DIR/json-api/14-lease-grant-revoke.json")
write_kv_body "$WORK/lease_put2.json" "$REVOKE_KEY" "revoke-me" "$LEASE2"
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$OUT_DIR/json-api/15-lease-kv-put-revoke.json" /v3/kv/put "$WORK/lease_put2.json")
jq --arg code "$CODE" '. + {http_status: ($code|tonumber)}' "$OUT_DIR/json-api/15-lease-kv-put-revoke.json" > "$WORK/t" && mv "$WORK/t" "$OUT_DIR/json-api/15-lease-kv-put-revoke.json"
printf '{"ID":"%s"}\n' "$LEASE2" > "$WORK/lease_revoke.json"
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$OUT_DIR/json-api/16-lease-revoke.json" /v3/lease/revoke "$WORK/lease_revoke.json")
jq --arg code "$CODE" '. + {http_status: ($code|tonumber)}' "$OUT_DIR/json-api/16-lease-revoke.json" > "$WORK/t" && mv "$WORK/t" "$OUT_DIR/json-api/16-lease-revoke.json"
write_range_body "$WORK/range2.json" "$REVOKE_KEY"
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$OUT_DIR/json-api/17-lease-range-after-revoke.json" /v3/kv/range "$WORK/range2.json")
jq --arg code "$CODE" '. + {http_status: ($code|tonumber)}' "$OUT_DIR/json-api/17-lease-range-after-revoke.json" > "$WORK/t" && mv "$WORK/t" "$OUT_DIR/json-api/17-lease-range-after-revoke.json"
if [ -n "$LEASE2" ] && [ "$CODE" = "200" ] && [ "$(jq -r '.count // "0"' "$OUT_DIR/json-api/17-lease-range-after-revoke.json")" = "0" ]; then
    pass "POST /v3/lease/revoke returned HTTP 200 and deleted attached key (count=0)"
else
    fail "POST /v3/lease/revoke did not delete attached key (http=$CODE)"
fi

# --- 5. Watch stream (bounded) ---------------------------------------------
WATCH_KEY="$PREFIX/watch-key"
WATCH_B64=$(b64 "$WATCH_KEY")
printf '{"create_request":{"key":"%s"}}\n' "$WATCH_B64" > "$WORK/watch_req.json"
RAW_WATCH="$WORK/watch_raw.jsonl"
(
    curl -sS -N --max-time "$WATCH_MAX" --cacert "$CA" --cert "$GATEWAY_CERT" --key "$GATEWAY_KEY" \
        -H "Authorization: $TOKEN" -X POST "$ENDPOINT/v3/watch" \
        --data-binary @"$WORK/watch_req.json" > "$RAW_WATCH" 2> "$WORK/watch.err" || true
) &
WATCH_PID=$!
sleep 1
write_kv_body "$WORK/watch_put1.json" "$WATCH_KEY" "watch-value-1"
curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$WORK/watch_put1_resp.json" /v3/kv/put "$WORK/watch_put1.json" >/dev/null || true
sleep 0.5
write_kv_body "$WORK/watch_put2.json" "$WATCH_KEY" "watch-value-2"
curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$WORK/watch_put2_resp.json" /v3/kv/put "$WORK/watch_put2.json" >/dev/null || true
wait "$WATCH_PID" 2>/dev/null || true
cp "$RAW_WATCH" "$OUT_DIR/json-api/18-watch-events.jsonl"
if [ -s "$RAW_WATCH" ] && grep -q "$WATCH_B64" "$RAW_WATCH" && grep -q "$(b64 'watch-value-1')" "$RAW_WATCH"; then
    pass "POST /v3/watch streamed PUT events for watched key (bounded to ${WATCH_MAX}s stream)"
else
    fail "POST /v3/watch did not stream expected PUT events"
    cp "$WORK/watch.err" "$OUT_DIR/json-api/18-watch-stderr.txt" 2>/dev/null || true
fi

# --- 6. Permission negatives -------------------------------------------------
OUTSIDE_KEY="/w249-outside/denied"
write_kv_body "$WORK/outside_put.json" "$OUTSIDE_KEY" "must-be-denied"
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$WORK/outside_put_resp.json" /v3/kv/put "$WORK/outside_put.json")
{
    echo "request: POST /v3/kv/put key=$OUTSIDE_KEY (pgrust token, gateway-client empty-CN cert)"
    echo "http_status: $CODE"
    cat "$WORK/outside_put_resp.json"; echo
} > "$OUT_DIR/auth-negatives/outside-prefix-put.txt"
if [ "$CODE" = "403" ]; then
    pass "pgrust token put outside /pgrust/ denied HTTP 403"
else
    fail "pgrust token put outside /pgrust/ unexpected http=$CODE"
fi

write_range_body "$WORK/outside_range.json" "$OUTSIDE_KEY"
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$WORK/outside_range_resp.json" /v3/kv/range "$WORK/outside_range.json")
{
    echo "request: POST /v3/kv/range key=$OUTSIDE_KEY (pgrust token, gateway-client empty-CN cert)"
    echo "http_status: $CODE"
    cat "$WORK/outside_range_resp.json"; echo
} > "$OUT_DIR/auth-negatives/outside-prefix-range.txt"
if [ "$CODE" = "403" ]; then
    pass "pgrust token range outside /pgrust/ denied HTTP 403"
else
    fail "pgrust token range outside /pgrust/ unexpected http=$CODE"
fi

BOUNDARY_KEY="/pgrust2/w249-escape"
write_kv_body "$WORK/boundary_put.json" "$BOUNDARY_KEY" "must-be-denied"
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$TOKEN" "$WORK/boundary_resp.json" /v3/kv/put "$WORK/boundary_put.json")
{
    echo "request: POST /v3/kv/put key=$BOUNDARY_KEY (pgrust token; prefix boundary /pgrust/ must not allow /pgrust2/)"
    echo "http_status: $CODE"
    cat "$WORK/boundary_resp.json"; echo
} > "$OUT_DIR/auth-negatives/prefix-boundary-put.txt"
if [ "$CODE" = "403" ]; then
    pass "pgrust token put /pgrust2/... (prefix boundary) denied HTTP 403"
else
    fail "pgrust token prefix boundary put unexpected http=$CODE"
fi

# No token with empty-CN mTLS client cert must fail closed.
write_range_body "$WORK/notoken_range.json" "$LEADER_KEY"
CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "" "$WORK/notoken_resp.json" /v3/kv/range "$WORK/notoken_range.json")
{
    echo "request: POST /v3/kv/range (gateway-client empty-CN mTLS cert, no Authorization token)"
    echo "http_status: $CODE"
    cat "$WORK/notoken_resp.json"; echo
} > "$OUT_DIR/auth-negatives/no-token-gateway.txt"
if [ "$CODE" != "200" ]; then
    pass "gateway request with empty-CN mTLS cert but no token failed closed (http=$CODE)"
else
    fail "gateway request without token unexpectedly succeeded (http=$CODE)"
fi

# Wrong password must fail closed (use a clearly fake literal, never a secret).
printf '{"name":"pgrust","password":"w249-wrong-password-probe"}\n' > "$WORK/auth_wrong.json"
CODE=$(curl -sS --max-time 20 --cacert "$CA" --cert "$GATEWAY_CERT" --key "$GATEWAY_KEY" \
    -o "$WORK/wrong_resp.json" -w '%{http_code}' -X POST "$ENDPOINT/v3/auth/authenticate" \
    --data-binary @"$WORK/auth_wrong.json")
{
    echo "request: POST /v3/auth/authenticate name=pgrust password=<wrong-probe>"
    echo "http_status: $CODE"
    cat "$WORK/wrong_resp.json"; echo
} > "$OUT_DIR/auth-negatives/wrong-password.txt"
if [ "$CODE" != "200" ] && ! jq -e '.token' "$WORK/wrong_resp.json" >/dev/null 2>&1; then
    pass "wrong password authenticate failed closed (http=$CODE)"
else
    fail "wrong password unexpectedly returned token (http=$CODE)"
fi
rm -f "$WORK/auth_wrong.json" "$WORK/wrong_resp.json"

# No client certificate at all must fail at TLS (client-cert-auth=true).
set +e
curl -sS --max-time 8 --cacert "$CA" -o "$WORK/nocert_body.txt" -w '%{http_code}' \
    -X POST "$ENDPOINT/v3/kv/range" -d "{\"key\":\"$(b64 "$LEADER_KEY")\"}" \
    > "$WORK/nocert_code.txt" 2> "$WORK/nocert_err.txt"
NOCERT_RC=$?
set -e
{
    echo "request: POST /v3/kv/range without client certificate (client-cert-auth=true)"
    echo "curl_exit_code: $NOCERT_RC"
    echo "curl_stderr: $(cat "$WORK/nocert_err.txt")"
    echo "http_status_if_any: $(cat "$WORK/nocert_code.txt" 2>/dev/null || true)"
} > "$OUT_DIR/auth-negatives/no-client-cert-tls.txt"
if [ "$NOCERT_RC" -ne 0 ]; then
    pass "no-client-certificate request rejected at TLS layer (curl rc=$NOCERT_RC)"
else
    fail "no-client-certificate request unexpectedly completed (rc=0)"
fi

# Optional: non-empty CN client certificate is rejected by the v3.5 gateway.
if [ -n "$CLIENT_CERT" ]; then
    write_range_body "$WORK/cn_range.json" "$LEADER_KEY"
    CODE=$(curl_json "$CLIENT_CERT" "$CLIENT_KEY" "$TOKEN" "$WORK/cn_resp.json" /v3/kv/range "$WORK/cn_range.json")
    {
        echo "request: POST /v3/kv/range with valid pgrust token but non-empty-CN client cert (CN pgrust-controller)"
        echo "http_status: $CODE"
        cat "$WORK/cn_resp.json"; echo
    } > "$OUT_DIR/auth-negatives/gateway-nonempty-cn-rejected.txt"
    if [ "$CODE" = "400" ] && grep -q "CommonName of client sending a request against gateway will be ignored" "$WORK/cn_resp.json"; then
        pass "etcd v3.5 gateway rejected non-empty-CN client cert with HTTP 400 (documented behavior)"
    else
        fail "non-empty-CN client cert gateway rejection unexpected (http=$CODE)"
    fi
fi

# Optional: root token admin path (authenticate as root, put/delete outside /pgrust/).
if [ -n "$ROOT_PW_FILE" ]; then
    printf '{"name":"root","password":"%s"}\n' "$(cat "$ROOT_PW_FILE")" > "$WORK/auth_root.json"
    CODE=$(curl -sS --max-time 20 --cacert "$CA" --cert "$GATEWAY_CERT" --key "$GATEWAY_KEY" \
        -o "$WORK/root_auth_resp.json" -w '%{http_code}' -X POST "$ENDPOINT/v3/auth/authenticate" \
        --data-binary @"$WORK/auth_root.json")
    rm -f "$WORK/auth_root.json"
    ROOT_TOKEN=$(jq -r '.token // empty' "$WORK/root_auth_resp.json" 2>/dev/null || true)
    jq '{http_status: '"$CODE"', token_present: ((.token // "") | length > 0), token_length: ((.token // "") | length), header: .header}' \
        "$WORK/root_auth_resp.json" > "$OUT_DIR/json-api/00-authenticate-root.json" 2>/dev/null || true
    rm -f "$WORK/root_auth_resp.json"
    if [ "$CODE" = "200" ] && [ -n "$ROOT_TOKEN" ]; then
        ROOT_KEY="/w249-root-admin-probe"
        write_kv_body "$WORK/root_put.json" "$ROOT_KEY" "root-ok"
        CODE=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$ROOT_TOKEN" "$WORK/root_put_resp.json" /v3/kv/put "$WORK/root_put.json")
        write_range_body "$WORK/root_range.json" "$ROOT_KEY"
        CODE2=$(curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$ROOT_TOKEN" "$WORK/root_range_resp.json" /v3/kv/range "$WORK/root_range.json")
        curl_json "$GATEWAY_CERT" "$GATEWAY_KEY" "$ROOT_TOKEN" "$WORK/root_del_resp.json" /v3/kv/deleterange "$WORK/root_range.json" >/dev/null || true
        {
            echo "request: root token put/range/delete key=$ROOT_KEY outside /pgrust/"
            echo "put_http_status: $CODE"
            echo "range_http_status: $CODE2"
            echo "range_response:"
            cat "$WORK/root_range_resp.json"; echo
        } > "$OUT_DIR/auth-negatives/root-admin-outside-prefix.txt"
        if [ "$CODE" = "200" ] && [ "$CODE2" = "200" ] && [ "$(jq -r '.count // "0"' "$WORK/root_range_resp.json")" = "1" ]; then
            pass "root password token can write/read outside /pgrust/ via JSON gateway"
        else
            fail "root token admin path failed (put=$CODE range=$CODE2)"
        fi
    else
        fail "root /v3/auth/authenticate failed (http=$CODE)"
    fi
fi

note "RESULT: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
exit 0
