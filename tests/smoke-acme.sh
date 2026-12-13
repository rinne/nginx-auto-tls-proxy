#!/bin/bash
# ACME smoke test: real issuance and renewal against Pebble, Let's Encrypt's
# test CA, with HTTP-01 validation over the compose network. Covers key reuse
# (REUSE_CERT_KEYS), key types (CERT_KEY_TYPE) and certificate export
# (CERT_EXPORT_*): generations, the atomic switch, permissions, meta.json,
# pruning, and that restarts and self-signed certificates export nothing.
# Then the management API (PROXY_API_*) on the same stack: off by default (no
# process, no socket), and when on its authentication, permissions, status,
# forced renewal, key rotation, rate limit and event stream; and managed
# sites: routes to an upstream, every default action, robots.txt, ACME
# issuance and export, ownership and refusals, a restart, removal and purge.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d "$ROOT_DIR/.tmp-smoke.XXXXXX")"
COMPOSE_FILE="$TMP_DIR/docker-compose.yaml"
PEBBLE_IMAGE="${PEBBLE_IMAGE:-ghcr.io/letsencrypt/pebble:latest}"
PROJECT="$(basename "$TMP_DIR" | tr -cd '[:alnum:]' | tr '[:upper:]' '[:lower:]')acme"

if command -v docker-compose >/dev/null 2>&1; then
    COMPOSE=(docker-compose -p "$PROJECT" -f "$COMPOSE_FILE")
else
    COMPOSE=(docker compose -p "$PROJECT" -f "$COMPOSE_FILE")
fi

cleanup() {
    "${COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
    docker run --rm -v "$TMP_DIR:/t" nginx:alpine \
        chown -R "$(id -u):$(id -g)" /t >/dev/null 2>&1 || true
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    "${COMPOSE[@]}" logs --no-color --tail 60 proxy >&2 || true
    exit 1
}

docker pull -q "$PEBBLE_IMAGE" >/dev/null
_pebble="$(docker create "$PEBBLE_IMAGE")"
docker cp "$_pebble:/test/certs/pebble.minica.pem" "$TMP_DIR/minica.pem" >/dev/null
docker cp "$_pebble:/test/certs/localhost" "$TMP_DIR/pebble-certs" >/dev/null
docker rm "$_pebble" >/dev/null
chmod 644 "$TMP_DIR/minica.pem"
mkdir -p "$TMP_DIR/secrets"
MAILER_TOKEN="$(od -An -tx1 -N24 /dev/urandom | tr -d ' \n')"
OTHER_TOKEN="$(od -An -tx1 -N24 /dev/urandom | tr -d ' \n')"
printf '%s\n' "$MAILER_TOKEN" > "$TMP_DIR/secrets/mailer"
printf '%s\n' "$OTHER_TOKEN" > "$TMP_DIR/secrets/other"

# Pebble validates HTTP-01 on port 80 of the names, which Docker's DNS resolves
# to the proxy through its network aliases. d.test has no alias: its
# validation fails and it stays self-signed.
cat > "$TMP_DIR/pebble-config.json" <<'EOF'
{
  "pebble": {
    "listenAddress": "0.0.0.0:14000",
    "managementListenAddress": "0.0.0.0:15000",
    "certificate": "test/certs/localhost/cert.pem",
    "privateKey": "test/certs/localhost/key.pem",
    "httpPort": 80,
    "tlsPort": 443,
    "ocspResponderURL": "",
    "externalAccountBindingRequired": false,
    "retryAfter": { "authz": 1, "order": 1 },
    "keyAlgorithm": "ecdsa",
    "profiles": { "default": { "description": "smoke", "validityPeriod": 7776000 } }
  }
}
EOF

# The upstream of the managed sites.
cat > "$TMP_DIR/mailer.conf" <<'EOF'
server {
    listen 8082;
    default_type text/plain;
    location = /.well-known/mta-sts.txt { return 200 "version: STSv1\nmode: enforce\n"; }
    location /u/ { return 200 "mailer u: $request_uri xri=$http_x_real_ip fwd=$http_forwarded\n"; }
    location / { return 200 "mailer root: $request_uri\n"; }
}
EOF

cat > "$COMPOSE_FILE" <<EOF
services:
  mailer:
    image: nginx:alpine
    volumes:
      - "$TMP_DIR/mailer.conf:/etc/nginx/conf.d/default.conf:ro"
  pebble:
    image: "$PEBBLE_IMAGE"
    environment:
      PEBBLE_VA_NOSLEEP: "1"
      PEBBLE_WFE_NONCEREJECT: "0"
    volumes:
      - "$TMP_DIR/pebble-config.json:/test/config/pebble-config.json:ro"
  proxy:
    build:
      context: "$ROOT_DIR/nginx-auto-tls-proxy"
    depends_on: [pebble]
    networks:
      default:
        aliases: [a.test, www.a.test, b.test, c.test, m.test, mta-sts.m.test, n.test, e.test]
    volumes:
      - "$TMP_DIR/ssl:/ssl"
      - "$TMP_DIR/export:/export"
      - "$TMP_DIR/minica.pem:/minica.pem:ro"
      - "$TMP_DIR/secrets:/secrets:ro"
      - "api_socket:/run/proxy-api"
    environment:
      STATIC_SITES: "a.test,b.test,c.test,d.test"
      SITE_ALIASES: "a.test:www.a.test"
      LETSENCRYPT_EMAIL: "smoke@example.com"
      LETSENCRYPT_SERVER: "https://pebble:14000/dir"
      REQUESTS_CA_BUNDLE: "/minica.pem"
      REUSE_CERT_KEYS: "\${SMOKE_REUSE-www.a.test}"
      CERT_KEY_TYPE: "\${SMOKE_KEY_TYPE-ecdsa-p256,b.test:rsa-2048,c.test:ecdsa-p384}"
      CERT_EXPORT_DIR: "/export"
      CERT_EXPORT_SITES: "a.test,b.test,d.test"
      CERT_EXPORT_GID: "4242"
      PROXY_API_ENABLE: "\${SMOKE_API-0}"
      PROXY_API_CLIENTS: "mailer:/secrets/mailer, other:/secrets/other"
      PROXY_API_SITES: "mailer:www.a.test|b.test"
      PROXY_API_GID: "4243"
      PROXY_API_UPSTREAMS: "mailer:http://mailer:8082"
volumes:
  api_socket:
EOF

px() { "${COMPOSE[@]}" exec -T proxy "$@"; }

# wait_ready <n>: until the proxy has logged "ready" n times (restarts keep the
# log, a recreated container starts a new one).
wait_ready() {
    local want="$1"
    for _ in $(seq 1 180); do
        local logs
        logs="$("${COMPOSE[@]}" logs --no-color proxy 2>/dev/null || true)"
        if [[ "$(grep -c 'nginx-auto-tls-proxy ready.' <<< "$logs")" -ge "$want" ]]; then
            return 0
        fi
        sleep 1
    done
    fail "proxy did not become ready"
}

key_spki() { px sh -c "openssl pkey -in '$1' -pubout -outform DER | sha256sum | cut -d' ' -f1"; }
cert_spki() { px sh -c "openssl x509 -in '$1' -noout -pubkey | openssl pkey -pubin -outform DER | sha256sum | cut -d' ' -f1"; }
current_gen() { px readlink "/export/$1/current" 2>/dev/null || true; }
# meta <host> <field>: a field of current/meta.json, as JSON.
meta() { px python3 -I -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))[sys.argv[2]]))' "/export/$1/current/meta.json" "$2"; }
served_key_type() { px bash -c ". /usr/local/lib/nginx-auto-tls-proxy/certlib.sh; key_type_of /ssl/$1/ssl.crt"; }
renewal_reuse() { px sed -n 's/^reuse_key = //p' "/ssl/letsencrypt/config/renewal/$1.conf"; }

"${COMPOSE[@]}" up -d --build
wait_ready 1

# --- First issuance ---
issuer() { px openssl x509 -in "/ssl/$1/ssl.crt" -noout -issuer; }
for site in a.test b.test c.test; do
    [[ "$(issuer "$site")" == *Pebble* ]] || fail "$site is not served with a certificate from the test CA"
done
[[ "$(issuer d.test)" == *Pebble* ]] && fail "d.test cannot be validated and should still be self-signed"
[[ "$(served_key_type a.test)" == "ecdsa-p256" ]] || fail "a.test key type: $(served_key_type a.test)"
[[ "$(served_key_type b.test)" == "rsa-2048" ]] || fail "b.test key type: $(served_key_type b.test)"
[[ "$(served_key_type c.test)" == "ecdsa-p384" ]] || fail "c.test key type: $(served_key_type c.test)"
[[ "$(renewal_reuse a.test)" == "True" ]] || fail "a.test lineage should record reuse_key = True (named through its alias)"
[[ "$(renewal_reuse b.test)" == "False" ]] || fail "b.test lineage should record reuse_key = False"
plan="$("${COMPOSE[@]}" logs --no-color proxy)"
grep -q 'a.test mode=static .* key-type=ecdsa-p256 reuse-key=on export=on' <<< "$plan" \
    || fail "site plan does not show a.test's certificate settings"

# --- The management API is off by default: no process, no socket ---
grep -q 'PROXY_API_CLIENTS is ignored: the management API is off' <<< "$plan" \
    || fail "PROXY_API_CLIENTS without PROXY_API_ENABLE=1 should be reported as ignored"
[[ "$(px ps -o args)" == *proxy_api* ]] && fail "the API daemon runs although PROXY_API_ENABLE is unset"
[[ -z "$(px ls -A /run/proxy-api)" ]] || fail "the socket directory should be empty with the API off"
px test -e /etc/nginx-auto-tls-proxy/api && fail "API configuration written with the API off"

# --- Export layout, permissions and meta.json ---
[[ "$(current_gen a.test)" == "gen-000001" ]] || fail "a.test current is '$(current_gen a.test)', expected gen-000001"
[[ "$(current_gen b.test)" == "gen-000001" ]] || fail "b.test current is '$(current_gen b.test)', expected gen-000001"
px test -e /export/c.test && fail "c.test is not in CERT_EXPORT_SITES and must not be exported"
px test -e /export/d.test && fail "d.test is self-signed and must not be exported"
perms="$(px sh -c 'cd /export/a.test && stat -c "%n %a %u:%g" . gen-000001 gen-000001/*')"
expected_perms=". 750 0:4242
gen-000001 750 0:4242
gen-000001/cert.pem 640 0:4242
gen-000001/chain.pem 640 0:4242
gen-000001/fullchain.pem 640 0:4242
gen-000001/meta.json 640 0:4242
gen-000001/privkey.pem 640 0:4242"
[[ "$perms" == "$expected_perms" ]] || fail "export permissions:
$perms"
[[ "$(px ls -A /export/a.test)" == *.tmp* ]] && fail "temporary files left in the export"

a_spki="$(key_spki /export/a.test/current/privkey.pem)"
[[ "$(meta a.test spki_sha256)" == "\"$a_spki\"" ]] || fail "meta.json spki_sha256 does not match the key"
[[ "$(cert_spki /export/a.test/current/cert.pem)" == "$a_spki" ]] || fail "exported cert.pem does not match privkey.pem"
[[ "$(meta a.test issuer_spki_sha256)" == "\"$(cert_spki /export/a.test/current/chain.pem)\"" ]] \
    || fail "meta.json issuer_spki_sha256 does not match chain.pem"
[[ "$(meta a.test host)" == '"a.test"' ]] || fail "meta.json host"
[[ "$(meta a.test generation)" == "1" ]] || fail "meta.json generation"
[[ "$(meta a.test names)" == '["a.test", "www.a.test"]' || "$(meta a.test names)" == '["www.a.test", "a.test"]' ]] \
    || fail "meta.json names: $(meta a.test names)"
[[ "$(meta a.test key_type)" == '"ecdsa-p256"' ]] || fail "meta.json key_type: $(meta a.test key_type)"
[[ "$(meta a.test key_reused)" == "false" ]] || fail "first generation cannot have a reused key"
[[ "$(meta a.test not_after)" =~ ^\"20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\"$ ]] || fail "meta.json not_after format"
[[ "$(meta a.test serial)" =~ ^\"[0-9a-f]{2}(:[0-9a-f]{2})+\"$ ]] || fail "meta.json serial format: $(meta a.test serial)"
[[ "$(meta a.test issuer)" == *Pebble* ]] || fail "meta.json issuer"
cmp -s <(px cat /export/a.test/current/fullchain.pem) <(px cat /ssl/a.test/ssl.crt) || fail "fullchain.pem differs from the served chain"

# The export checks the copies it writes from: a key that does not belong to
# the certificate, or a chain that does not start with its issuer, is refused,
# and the export is left as it was.
px sh -c 'cp /ssl/a.test/ssl.key /tmp/k && openssl ecparam -name prime256v1 -genkey -noout -out /ssl/a.test/ssl.key'
out="$(px natp-cert-export a.test 2>&1)" && fail "an export with another certificate's key should fail"
[[ "$out" == *"does not match the certificate"* ]] || fail "export with a foreign key: $out"
px sh -c 'cp /tmp/k /ssl/a.test/ssl.key && cp /ssl/a.test/chain.crt /tmp/c && openssl x509 -in /ssl/a.test/ssl.crt -out /ssl/a.test/chain.crt'
out="$(px natp-cert-export a.test 2>&1)" && fail "an export with a wrong chain should fail"
[[ "$out" == *"does not start with the issuer"* ]] || fail "export with a wrong chain: $out"
px sh -c 'cp /tmp/c /ssl/a.test/chain.crt && rm -f /tmp/k /tmp/c'
[[ "$(px ls /export/a.test)" == $'current\ngen-000001' && "$(px readlink /export/a.test/current)" == gen-000001 ]] \
    || fail "a refused export changed the export: $(px ls /export/a.test)"
[[ -z "$(px sh -c 'ls -d /run/natp-cert-export.* 2>/dev/null' || true)" ]] || fail "the export left its private copies behind"

# --- Key reuse across renewals ---
px natp-certbot renew a.test --force >/dev/null 2>&1 || fail "forced renewal of a.test failed"
px natp-certbot renew a.test --force >/dev/null 2>&1 || fail "second forced renewal of a.test failed"
[[ "$(current_gen a.test)" == "gen-000003" ]] || fail "two renewals should give gen-000003, got $(current_gen a.test)"
[[ "$(meta a.test spki_sha256)" == "\"$a_spki\"" ]] || fail "REUSE_CERT_KEYS: the key changed across renewals"
[[ "$(meta a.test key_reused)" == "true" ]] || fail "meta.json key_reused should be true"
[[ "$(key_spki /ssl/a.test/ssl.key)" == "$a_spki" ]] || fail "nginx does not serve the reused key"

# --- New keys, the atomic switch and pruning (b.test, no reuse) ---
# An expired generation below the others is pruned at the next export.
px sh -c 'mkdir -p /export/b.test/gen-000000 && cd /export/b.test/gen-000000 &&
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=expired \
        -keyout privkey.pem -out cert.pem -not_before 20200101000000Z -not_after 20200201000000Z 2>/dev/null'
# A reader resolving `current` once per round must always find a key and a
# certificate that belong together, while generations are being written.
px sh -c 'rm -f /tmp/reader.*'
# shellcheck disable=SC2016 # expanded by the shell in the container
"${COMPOSE[@]}" exec -T -d proxy bash -c '
n=0; bad=0
while [ ! -e /tmp/reader.stop ]; do
    g="$(readlink /export/b.test/current)"
    k="$(openssl pkey -in "/export/b.test/$g/privkey.pem" -pubout -outform DER 2>/dev/null | sha256sum)"
    c="$(openssl x509 -in "/export/b.test/$g/cert.pem" -noout -pubkey 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum)"
    [ "$k" = "$c" ] || { bad=$((bad + 1)); echo "$g" >> /tmp/reader.bad; }
    n=$((n + 1))
done
echo "$n $bad" > /tmp/reader.result'
b_spki1="$(meta b.test spki_sha256)"
px natp-certbot renew b.test --force >/dev/null 2>&1 || fail "forced renewal of b.test failed"
b_spki2="$(meta b.test spki_sha256)"
px natp-certbot renew b.test --force >/dev/null 2>&1 || fail "second forced renewal of b.test failed"
b_spki3="$(meta b.test spki_sha256)"
px touch /tmp/reader.stop
for _ in $(seq 1 30); do px test -e /tmp/reader.result && break; sleep 1; done
read -r reads bad <<< "$(px cat /tmp/reader.result)"
printf 'export reader: %s reads during two renewals, %s mismatched\n' "$reads" "$bad"
[[ "$bad" == "0" ]] || fail "the reader saw $bad mismatched key/certificate pairs in $reads reads"
[[ "$reads" -gt 10 ]] || fail "the reader only managed $reads reads"
[[ "$b_spki1" != "$b_spki2" && "$b_spki2" != "$b_spki3" ]] || fail "b.test should get a new key at every renewal"
[[ "$(meta b.test key_reused)" == "false" ]] || fail "b.test key_reused should be false"
[[ "$(meta b.test key_type)" == '"rsa-2048"' ]] || fail "b.test key_type"
[[ "$(current_gen b.test)" == "gen-000003" ]] || fail "b.test should be at gen-000003, got $(current_gen b.test)"
px test -e /export/b.test/gen-000000 && fail "the expired generation should have been pruned"
for g in gen-000001 gen-000002 gen-000003; do
    px test -d "/export/b.test/$g" || fail "unexpired generation b.test/$g should be kept"
done
# A generation that has expired by now goes at the next export; the last two
# stay whatever their dates.
px sh -c 'cd /export/b.test/gen-000001 && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=expired \
    -keyout privkey.pem -out cert.pem -not_before 20200101000000Z -not_after 20200201000000Z 2>/dev/null'
px natp-certbot renew b.test --force >/dev/null 2>&1 || fail "third forced renewal of b.test failed"
px test -e /export/b.test/gen-000001 && fail "expired b.test/gen-000001 should have been pruned"
px test -d /export/b.test/gen-000002 || fail "b.test/gen-000002 should be kept"
[[ "$(current_gen b.test)" == "gen-000004" ]] || fail "b.test should be at gen-000004"

# --- A restart exports nothing new ---
"${COMPOSE[@]}" restart proxy >/dev/null
wait_ready 2
[[ "$(current_gen a.test)" == "gen-000003" ]] || fail "a restart created a new a.test generation: $(current_gen a.test)"
[[ "$(current_gen b.test)" == "gen-000004" ]] || fail "a restart created a new b.test generation: $(current_gen b.test)"

# --- Rotating the key keeps reuse on ---
px natp-certbot renew a.test --force --new-key >/dev/null 2>&1 || fail "key rotation of a.test failed"
a_spki2="$(meta a.test spki_sha256)"
[[ "$a_spki2" != "\"$a_spki\"" ]] || fail "--new-key did not change the key"
[[ "$(meta a.test key_reused)" == "false" ]] || fail "a rotated key is not reused"
px natp-certbot renew a.test --force >/dev/null 2>&1 || fail "renewal after rotation failed"
[[ "$(meta a.test spki_sha256)" == "$a_spki2" ]] || fail "reuse did not continue after the rotation"
[[ "$(renewal_reuse a.test)" == "True" ]] || fail "reuse_key should stay True after the rotation"

# --- Changing the key type reissues at the next start, with reuse on ---
SMOKE_KEY_TYPE="ecdsa-p384,b.test:rsa-2048,c.test:ecdsa-p384" "${COMPOSE[@]}" up -d >/dev/null 2>&1
wait_ready 1
[[ "$(served_key_type a.test)" == "ecdsa-p384" ]] || fail "a.test should have been reissued with ecdsa-p384"
[[ "$(meta a.test key_type)" == '"ecdsa-p384"' ]] || fail "export should report ecdsa-p384"
[[ "$(renewal_reuse a.test)" == "True" ]] || fail "reuse_key should stay True after a key type change"
[[ "$(current_gen b.test)" == "gen-000004" ]] || fail "b.test was unchanged and should not be exported again"

# --- Taking reuse away turns it off for the next renewal ---
SMOKE_REUSE="" SMOKE_KEY_TYPE="ecdsa-p384,b.test:rsa-2048,c.test:ecdsa-p384" "${COMPOSE[@]}" up -d >/dev/null 2>&1
wait_ready 1
[[ "$(renewal_reuse a.test)" == "False" ]] || fail "unset REUSE_CERT_KEYS should record reuse_key = False"
a_spki3="$(meta a.test spki_sha256)"
SMOKE_REUSE="" SMOKE_KEY_TYPE="ecdsa-p384,b.test:rsa-2048,c.test:ecdsa-p384" \
    "${COMPOSE[@]}" exec -T proxy natp-certbot renew a.test --force >/dev/null 2>&1 || fail "renewal without reuse failed"
[[ "$(meta a.test spki_sha256)" != "$a_spki3" ]] || fail "without reuse the renewal should make a new key"

# --- The management API ---
API_ENV=(env SMOKE_API=1 SMOKE_REUSE="a.test,b.test" SMOKE_KEY_TYPE="ecdsa-p384,b.test:rsa-2048,c.test:ecdsa-p384")
"${API_ENV[@]}" "${COMPOSE[@]}" up -d >/dev/null 2>&1
wait_ready 1

# api <client-token|-> <method> <path> [curl args...]: status line, headers and
# body, as a member of the socket's group.
api() {
    local token="$1" method="$2" path="$3"
    shift 3
    local auth=()
    [[ "$token" != "-" ]] && auth=(-H "Authorization: Bearer $token")
    "${COMPOSE[@]}" exec -T -u 10001:4243 proxy curl -sS -i --unix-socket /run/proxy-api/api.sock \
        -X "$method" "${auth[@]}" "$@" "http://localhost$path"
}
status_of() { sed -n '1s/^HTTP\/1.1 \([0-9]*\).*/\1/p' <<< "$1"; }
body_of() { sed '1,/^\r\{0,1\}$/d' <<< "$1"; }
# jget <json> <dotted.path>: a value as JSON (strings quoted).
jget() {
    python3 -c 'import json, sys
v = json.loads(sys.argv[1])
for k in sys.argv[2].split(".") if sys.argv[2] else []:
    v = v[int(k)] if isinstance(v, list) else v[k]
print(json.dumps(v))' "$1" "$2"
}
mailer() { api "$MAILER_TOKEN" "$@"; }
expect_status() {
    local want="$1" resp="$2" what="$3"
    [[ "$(status_of "$resp")" == "$want" ]] || fail "$what: expected HTTP $want, got:
$resp"
}

[[ "$(px stat -c '%a %u:%g' /run/proxy-api/api.sock)" == "660 0:4243" ]] \
    || fail "socket mode/owner: $(px stat -c '%a %u:%g' /run/proxy-api/api.sock)"
"${COMPOSE[@]}" exec -T -u 10001:4299 proxy curl -sS --unix-socket /run/proxy-api/api.sock \
    http://localhost/v1/health >/dev/null 2>&1 && fail "a user outside PROXY_API_GID reached the socket"
expect_status 401 "$(api - GET /v1/health)" "no token"
expect_status 401 "$(api "${MAILER_TOKEN}x" GET /v1/health)" "wrong token"
resp="$(mailer GET /v1/health)"
expect_status 200 "$resp" "health"
[[ "$(jget "$(body_of "$resp")" status)" == '"ok"' ]] || fail "health: $resp"
grep -q 'Management API: on, socket /run/proxy-api/api.sock (mode 0660, group 4243), clients: mailer,other' \
    <<< "$("${COMPOSE[@]}" logs --no-color proxy)" || fail "the startup summary does not show the API"

# The scheduler handles startup: valid certificates stay, d.test fails.
for _ in $(seq 1 120); do
    d_cert="$(body_of "$(mailer GET /v1/certificates/d.test)")"
    [[ "$(jget "$d_cert" state)" == '"failed"' ]] && break
    sleep 1
done
[[ "$(jget "$d_cert" state)" == '"failed"' ]] || fail "d.test should be failed: $d_cert"
[[ "$(jget "$d_cert" last_error)" == *d.test* ]] || fail "d.test last_error: $(jget "$d_cert" last_error)"
[[ "$(jget "$d_cert" retry_at)" != null ]] || fail "d.test should have a retry time"
a_cert="$(body_of "$(mailer GET /v1/certificates/www.a.test)")"
[[ "$(jget "$a_cert" host)" == '"a.test"' && "$(jget "$a_cert" state)" == '"valid"' ]] || fail "a.test certificate: $a_cert"
[[ "$(jget "$a_cert" certificate.spki_sha256)" == "$(meta a.test spki_sha256)" ]] || fail "API and export disagree on a.test's key"
[[ "$(jget "$a_cert" renewal.ari)" == true && "$(jget "$a_cert" next_check_at)" != null ]] || fail "a.test renewal info: $a_cert"
[[ "$(jget "$a_cert" renewal.certbot_version)" =~ ^\"[0-9]+\.[0-9]+\.[0-9]+\"$ ]] || fail "a.test certbot version: $a_cert"
[[ "$(jget "$a_cert" export_in_sync)" == true && "$(jget "$a_cert" export_error)" == null ]] || fail "a.test export state: $a_cert"
c_cert="$(body_of "$(mailer GET /v1/certificates/c.test)")"
[[ "$(jget "$c_cert" certificate.key_type)" == '"ecdsa-p384"' && "$(jget "$c_cert" certificate.issuer_spki_sha256)" != null ]] \
    || fail "c.test (not exported) certificate details: $c_cert"
[[ "$(jget "$c_cert" export_in_sync)" == null ]] || fail "c.test is not exported: $c_cert"
sites="$(body_of "$(mailer GET /v1/sites)")"
[[ "$(jget "$sites" sites.0.host)" == '"a.test"' && "$(jget "$sites" sites.0.aliases)" == '["www.a.test"]' \
    && "$(jget "$sites" sites.0.source)" == '"env"' && "$(jget "$sites" sites.3.certificate.state)" == '"failed"' ]] \
    || fail "site list: $sites"
expect_status 404 "$(mailer GET /v1/sites/nope.test)" "unknown site"
expect_status 404 "$(mailer GET /v1/nothing)" "unknown endpoint"
expect_status 405 "$(mailer DELETE /v1/health)" "wrong method"
expect_status 413 "$(head -c 70000 /dev/zero | mailer POST /v1/certificates/a.test/renew --data-binary @-)" "oversized body"
events="$(body_of "$(mailer GET '/v1/events?after=0')")"
python3 -c 'import json, sys
ev = json.loads(sys.argv[1])["events"]
kinds = [(e["type"], e["data"].get("host")) for e in ev]
assert ("certificate.pending", "d.test") in kinds, kinds
assert ("certificate.failed", "d.test") in kinds, kinds
assert [e["id"] for e in ev] == sorted(e["id"] for e in ev), "events out of order"' "$events" || fail "events: $events"
last="$(jget "$events" last_id)"

# Only granted clients may force operations; aliases name their site.
expect_status 403 "$(api "$OTHER_TOKEN" POST /v1/certificates/a.test/renew)" "renewal by a client without a grant"
expect_status 403 "$(mailer POST /v1/certificates/c.test/renew)" "renewal of a site not granted"
# wait_event <after> <type> <host>: the first such event, waiting for it.
wait_event() {
    local after="$1" type="$2" host="$3" body found
    for _ in $(seq 1 6); do
        body="$(body_of "$(mailer GET "/v1/events?after=$after&wait=30")")"
        found="$(python3 -c 'import json, sys
for e in json.loads(sys.argv[1])["events"]:
    if e["type"] == sys.argv[2] and e["data"].get("host") == sys.argv[3]:
        print(json.dumps(e)); break' "$body" "$type" "$host")"
        [[ -n "$found" ]] && { printf '%s' "$found"; return 0; }
        after="$(jget "$body" last_id)"
    done
    fail "no $type event for $host"
}
a_spki="$(meta a.test spki_sha256)"
expect_status 202 "$(mailer POST /v1/certificates/www.a.test/renew)" "renewal"
ev="$(wait_event "$last" certificate.issued a.test)"
[[ "$(jget "$ev" data.key_changed)" == false ]] || fail "a forced renewal with reuse changed the key: $ev"
[[ "$(jget "$ev" data.generation)" == "$(meta a.test generation)" ]] || fail "issued event generation: $ev"
[[ "$(meta a.test spki_sha256)" == "$a_spki" ]] || fail "the key changed"
resp="$(mailer POST /v1/certificates/a.test/renew)"
expect_status 429 "$resp" "a second forced renewal within PROXY_API_FORCE_INTERVAL"
grep -qi '^Retry-After: [0-9]' <<< "$resp" || fail "429 without Retry-After: $resp"

# rotate-key: one new key, then reuse continues.
last="$(jget "$(body_of "$(mailer GET '/v1/events?after=0')")" last_id)"
b_spki="$(meta b.test spki_sha256)"
expect_status 202 "$(mailer POST /v1/certificates/b.test/rotate-key)" "key rotation"
ev="$(wait_event "$last" certificate.issued b.test)"
[[ "$(jget "$ev" data.key_changed)" == true && "$(jget "$ev" data.issuer_changed)" == false ]] \
    || fail "rotation event: $ev"
b_spki2="$(meta b.test spki_sha256)"
[[ "$b_spki2" != "$b_spki" ]] || fail "rotate-key did not change the key"
px natp-certbot renew b.test --force >/dev/null 2>&1 || fail "renewal after rotation failed"
[[ "$(meta b.test spki_sha256)" == "$b_spki2" ]] || fail "reuse did not continue after rotate-key"

# The ACME account, for CAA accounturi.
account="$(body_of "$(mailer GET /v1/acme/account)")"
regr_uri="$(px sh -c 'cat /ssl/letsencrypt/config/accounts/pebble:14000/dir/*/regr.json')"
[[ "$(jget "$account" account_uri)" == "$(jget "$regr_uri" uri)" ]] || fail "account: $account"
[[ "$(jget "$account" directory)" == '"https://pebble:14000/dir"' \
    && "$(jget "$account" contact)" == '["mailto:smoke@example.com"]' ]] || fail "account: $account"

# A long poll with nothing new answers empty when the wait is over.
last="$(jget "$(body_of "$(mailer GET '/v1/events?after=0')")" last_id)"
t0="$(date +%s)"
body="$(body_of "$(mailer GET "/v1/events?after=$last&wait=2")")"
[[ "$(jget "$body" events)" == "[]" && $(( $(date +%s) - t0 )) -ge 2 ]] || fail "long poll: $body"

# A client that hangs up during a long poll (as when it restarts) leaves no
# error and no traceback in the log.
"${COMPOSE[@]}" exec -T -u 10001:4243 proxy timeout 1 curl -sS --unix-socket /run/proxy-api/api.sock \
    -H "Authorization: Bearer $MAILER_TOKEN" "http://localhost/v1/events?after=$last&wait=3" >/dev/null 2>&1 || true
sleep 3
logs="$("${COMPOSE[@]}" logs proxy 2>&1)"
[[ "$logs" != *Traceback* && "$logs" != *"internal error on GET /v1/events"* ]] \
    || fail "a client hanging up during a long poll left errors in the log"

# Events survive a restart; ids carry on.
first="$(jget "$(body_of "$(mailer GET '/v1/events?after=0')")" events.0.id)"
"${API_ENV[@]}" "${COMPOSE[@]}" restart proxy >/dev/null
wait_ready 2
for _ in $(seq 1 30); do
    body="$(body_of "$(mailer GET "/v1/events?after=0")" 2>/dev/null)" && [[ -n "$body" ]] && break
    sleep 1
done
[[ "$(jget "$body" events.0.id)" == "$first" ]] || fail "events were lost in the restart: $body"
ev="$(wait_event "$last" certificate.failed d.test)"
[[ "$(jget "$ev" id)" -gt "$last" ]] || fail "event ids restarted: $ev"

# --- Managed sites ---
# https_get <host> <path>: body, then the status code on the last line, from
# inside the proxy (so no port needs publishing); headers with HDR=1.
https_get() {
    local opts=(-sk -w '\n%{http_code}' --resolve "$1:443:127.0.0.1")
    [[ "${HDR:-0}" == 1 ]] && opts+=(-D -)
    "${COMPOSE[@]}" exec -T proxy curl "${opts[@]}" "https://$1$2"
}
expect_https() {
    local host="$1" path="$2" code="$3" text="$4" out
    out="$(https_get "$host" "$path")" || fail "https://$host$path: no answer"
    [[ "${out##*$'\n'}" == "$code" && "$out" == *"$text"* ]] \
        || fail "https://$host$path: expected $code with '$text', got:
$out"
}
put_site() { mailer PUT "/v1/sites/$1" -H 'Content-Type: application/json' --data-binary "$2"; }
last="$(jget "$(body_of "$(mailer GET '/v1/events?after=0')")" last_id)"
m_site='{
  "aliases": ["mta-sts.m.test"],
  "tls": {"key_type": "ecdsa-p256", "reuse_key": true, "export": true},
  "http": {
    "routes": [
      {"path": "/.well-known/mta-sts.txt", "match": "exact", "upstream": "http://mailer:8082"},
      {"path": "/u/", "match": "prefix", "upstream": "http://mailer:8082"}
    ],
    "default": {"action": "redirect", "location": "https://example.com/", "status": 302, "keep_path": true},
    "robots": "deny",
    "hsts": false
  }
}'
resp="$(put_site m.test "$m_site")"
expect_status 202 "$resp" "creating a managed site that needs a certificate"
[[ "$(jget "$(body_of "$resp")" owner)" == '"mailer"' ]] || fail "managed site owner: $resp"
ev="$(wait_event "$last" certificate.issued m.test)"
[[ "$(jget "$ev" data.generation)" == 1 ]] || fail "managed site export generation: $ev"
[[ "$(issuer m.test)" == *Pebble* ]] || fail "m.test is not served with a certificate from the test CA"
[[ "$(served_key_type m.test)" == ecdsa-p256 ]] || fail "m.test key type"
[[ "$(meta m.test names)" == *mta-sts.m.test* ]] || fail "m.test certificate names: $(meta m.test names)"
expect_https m.test /.well-known/mta-sts.txt 200 "version: STSv1"
expect_https mta-sts.m.test /.well-known/mta-sts.txt 200 "version: STSv1"
expect_https m.test '/u/abc?x=1' 200 "mailer u: /u/abc?x=1"
expect_https m.test /robots.txt 200 "Disallow: /"
out="$(HDR=1 https_get m.test '/other?q=1')"
[[ "$out" == *"HTTP/2 302"* && "$out" == *"location: https://example.com/other?q=1"* ]] || fail "m.test default redirect: $out"
# A client's own X-Real-IP and Forwarded do not reach the upstream.
out="$("${COMPOSE[@]}" exec -T proxy curl -sk --resolve m.test:443:127.0.0.1 -H 'X-Real-IP: 6.6.6.6' \
    -H 'Forwarded: for=6.6.6.6' https://m.test/u/h)"
[[ "$out" == *"xri=127.0.0.1 fwd="* ]] || fail "managed route forwarding headers: $out"
http80="$("${COMPOSE[@]}" exec -T proxy curl -s -o /dev/null -w '%{http_code} %{redirect_url}' -H 'Host: m.test' http://127.0.0.1/x)"
[[ "$http80" == "302 https://m.test/x" ]] || fail "m.test port 80: $http80"
view="$(body_of "$(mailer GET /v1/sites/m.test)")"
[[ "$(jget "$view" source)" == '"managed"' && "$(jget "$view" site.http.routes.1.path)" == '"/u/"' \
    && "$(jget "$view" certificate.state)" == '"valid"' ]] || fail "managed site view: $view"

# Ownership and refusals.
expect_status 403 "$(api "$OTHER_TOKEN" PUT /v1/sites/m.test --data-binary '{}')" "another client's site"
expect_status 403 "$(api "$OTHER_TOKEN" DELETE /v1/sites/m.test)" "deleting another client's site"
expect_status 403 "$(api "$OTHER_TOKEN" POST /v1/certificates/m.test/renew)" "renewing another client's site"
expect_status 422 "$(api "$OTHER_TOKEN" PUT /v1/sites/n.test --data-binary \
    '{"http": {"default": {"action": "upstream", "upstream": "http://mailer:8082"}}}')" "an upstream the client may not use"
expect_status 409 "$(put_site a.test '{}')" "a site from the environment"
expect_status 409 "$(put_site n.test '{"aliases": ["www.a.test"]}')" "an alias from the environment"
expect_status 409 "$(put_site n.test '{"aliases": ["mta-sts.m.test"]}')" "another managed site's alias"
expect_status 422 "$(put_site n.test '{"http": {"routes": [{"path": "/x", "upstream": "http://evil:80"}]}}')" "a foreign upstream"
expect_status 400 "$(put_site n.test 'not json')" "a body that is not JSON"
px test -e /ssl/n.test && fail "refused requests left files behind"

# Default actions on a second site, and an invalid update that changes nothing.
expect_status 202 "$(put_site n.test '{"http": {"default": {"action": "placeholder"}, "robots": "allow"}}')" "placeholder site"
wait_event "$last" certificate.issued n.test >/dev/null
expect_https n.test / 200 "<!doctype html><title></title>"
expect_https n.test /robots.txt 200 "Disallow:"
expect_status 422 "$(put_site n.test '{"http": {"default": {"action": "status", "status": 302}}}')" "an invalid update"
expect_https n.test / 200 "<!doctype html><title></title>"
expect_status 200 "$(put_site n.test '{"http": {"default": {"action": "status", "status": 410}}}')" "status default"
expect_https n.test /x 410 ""
expect_status 200 "$(put_site n.test '{"http": {"default": {"action": "upstream", "upstream": "http://mailer:8082"}}}')" "upstream default"
expect_https n.test '/zzz?a=b' 200 "mailer root: /zzz?a=b"

# The owner may renew its managed site; the key is kept.
m_spki="$(meta m.test spki_sha256)"
last="$(jget "$(body_of "$(mailer GET '/v1/events?after=0')")" last_id)"
expect_status 202 "$(mailer POST /v1/certificates/mta-sts.m.test/renew)" "renewal of a managed site by its owner"
ev="$(wait_event "$last" certificate.issued m.test)"
[[ "$(jget "$ev" data.key_changed)" == false && "$(meta m.test spki_sha256)" == "$m_spki" ]] || fail "managed renewal: $ev"

# A failed export is noticed (here `current` is a directory, so it cannot be
# switched): the certificate is issued and served, the status and an event
# say the export is out of step, and the next export catches up.
e_site='{"tls": {"export": true}, "http": {"default": {"action": "placeholder"}}}'
last="$(jget "$(body_of "$(mailer GET '/v1/events?after=0')")" last_id)"
px sh -c 'mkdir -p /export/e.test/current && touch /export/e.test/current/keep'
expect_status 202 "$(put_site e.test "$e_site")" "an exported managed site"
ev="$(wait_event "$last" certificate.export_failed e.test)"
[[ "$(jget "$ev" data.error)" != null ]] || fail "certificate.export_failed without an error: $ev"
ev="$(wait_event "$last" certificate.issued e.test)"
[[ "$(jget "$ev" data.generation)" == null ]] || fail "certificate.issued names a generation the export does not hold: $ev"
e_cert="$(body_of "$(mailer GET /v1/certificates/e.test)")"
[[ "$(jget "$e_cert" state)" == '"valid"' && "$(jget "$e_cert" export_in_sync)" == false \
    && "$(jget "$e_cert" export_error)" != null && "$(jget "$e_cert" certificate.issuer)" == *Pebble* ]] \
    || fail "an export out of step should show in the status, with the served certificate: $e_cert"
px rm -rf /export/e.test/current
expect_status 200 "$(put_site e.test "$e_site")" "putting the same site again"
e_cert="$(body_of "$(mailer GET /v1/certificates/e.test)")"
[[ "$(jget "$e_cert" export_in_sync)" == true && "$(jget "$e_cert" export_error)" == null \
    && "$(jget "$e_cert" certificate.generation)" != null ]] || fail "the export should catch up: $e_cert"
cmp -s <(px cat /export/e.test/current/fullchain.pem) <(px cat /ssl/e.test/ssl.crt) || fail "e.test export differs from the served chain"
expect_status 200 "$(mailer DELETE '/v1/sites/e.test?purge=true')" "removing e.test"

# A renewal before the first certificate obtains it, instead of failing for
# want of a lineage (here it still fails: the CA cannot reach f.test).
last="$(jget "$(body_of "$(mailer GET '/v1/events?after=0')")" last_id)"
expect_status 202 "$(put_site f.test '{}')" "a managed site the CA cannot validate"
wait_event "$last" certificate.failed f.test >/dev/null
last="$(jget "$(body_of "$(mailer GET '/v1/events?after=0')")" last_id)"
expect_status 202 "$(mailer POST /v1/certificates/f.test/renew)" "renewing before the first certificate"
ev="$(wait_event "$last" certificate.failed f.test)"
[[ "$(jget "$ev" data.error)" != *lineage* ]] || fail "renewal before the first certificate ran certbot renew: $ev"
logs="$("${COMPOSE[@]}" logs proxy 2>&1)"
[[ "$logs" == *"certificate job force for f.test: issue f.test"* ]] || fail "renewal before the first certificate should issue"
expect_status 200 "$(mailer DELETE '/v1/sites/f.test?purge=true')" "removing f.test"

# Managed sites survive a restart. A stored site that no longer fits (here an
# upstream its owner may not use) is left out and reported; the rest start.
px sh -c 'printf "%s\n" "{\"host\": \"bad.test\", \"owner\": \"mailer\", \"created_at\": 1, \"site\": {\"http\": {\"default\": {\"action\": \"upstream\", \"upstream\": \"http://evil:80\"}}}}" > /ssl/managed-sites/bad.test.json'
"${API_ENV[@]}" "${COMPOSE[@]}" restart proxy >/dev/null
wait_ready 3
expect_https m.test /.well-known/mta-sts.txt 200 "version: STSv1"
expect_https n.test '/zzz' 200 "mailer root: /zzz"
[[ "$(jget "$(body_of "$(mailer GET /v1/sites/n.test)")" active)" == true ]] || fail "n.test not active after the restart"
bad="$(body_of "$(mailer GET /v1/sites/bad.test)")"
[[ "$(jget "$bad" active)" == false && "$(jget "$bad" problem)" == *"not among this client's upstreams"* ]] \
    || fail "a stored site that no longer fits should be reported inactive: $bad"
# The startup jobs of the restored sites find their certificates (their
# settings were written before the scheduler started).
for _ in $(seq 60); do
    logs="$("${COMPOSE[@]}" logs proxy 2>&1)"
    [[ "$logs" == *"n.test: [nginx-auto-tls-proxy] Valid LE cert already present for n.test"* \
        && "$logs" == *"m.test: [nginx-auto-tls-proxy] Valid LE cert already present for m.test"* ]] && break
    sleep 1
done
[[ "$logs" == *"Valid LE cert already present for m.test"* && "$logs" == *"Valid LE cert already present for n.test"* ]] \
    || fail "the restored managed sites' startup jobs did not deploy their certificates"
[[ "$logs" == *"managed site bad.test not restored"* ]] || fail "the left-out site should be logged"
px test -e /etc/nginx/conf.d/nginx-auto-tls-proxy-managed_bad.test.conf && fail "a left-out site got a configuration"
expect_status 200 "$(mailer DELETE '/v1/sites/bad.test?purge=true')" "removing and purging an inactive site"
px test -e /ssl/managed-sites/bad.test.json && fail "purge should forget the site record"
px test -e /ssl/managed-sites/deleted/bad.test.json && fail "purge should not keep a deleted record"

# Removal keeps the certificate for the grace period; purge drops it.
served_spki() {
    px sh -c "openssl x509 -in /ssl/$1/ssl.crt -noout -pubkey | openssl pkey -pubin -outform der | sha256sum"
}
n_spki="$(served_spki n.test)"
last="$(jget "$(body_of "$(mailer GET '/v1/events?after=0')")" last_id)"
expect_status 200 "$(mailer DELETE /v1/sites/n.test)" "removing a managed site"
wait_event "$last" site.removed n.test >/dev/null
https_get n.test / >/dev/null 2>&1 && fail "a removed site still answers"
px test -f /ssl/letsencrypt/config/renewal/n.test.conf || fail "the lineage of a removed site should be kept"
px test -f /ssl/managed-sites/deleted/n.test.json || fail "the removed site should be remembered for the grace period"
expect_status 404 "$(mailer GET /v1/sites/n.test)" "a removed site"
# Another client taking the name within the grace period starts afresh: the
# first client's certificate and key are purged, not handed over.
expect_status 202 "$(api "$OTHER_TOKEN" PUT /v1/sites/n.test --data-binary '{"http": {"default": {"action": "placeholder"}}}')" \
    "another client creating a removed site's name"
wait_event "$last" certificate.issued n.test >/dev/null
[[ "$(served_spki n.test)" != "$n_spki" ]] || fail "another client's site inherited the removed site's key"
logs="$("${COMPOSE[@]}" logs proxy 2>&1)"
[[ "$logs" == *"purged the certificate of removed managed site n.test"* ]] || fail "the removed site's certificate should be purged"
expect_status 403 "$(mailer DELETE '/v1/sites/n.test?purge=true')" "purging another client's site"
expect_status 200 "$(api "$OTHER_TOKEN" DELETE /v1/sites/n.test)" "removing a managed site"
expect_status 200 "$(api "$OTHER_TOKEN" DELETE '/v1/sites/n.test?purge=true')" "purging a removed site"
px test -e /ssl/n.test && fail "purge should remove the served certificate"
px test -e /ssl/letsencrypt/config/renewal/n.test.conf && fail "purge should remove the lineage"
px test -e /ssl/managed-sites/deleted/n.test.json && fail "purge should forget the removed site"
expect_https m.test /.well-known/mta-sts.txt 200 "version: STSv1"

printf 'acme smoke test passed\n'
