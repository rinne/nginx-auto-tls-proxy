#!/bin/bash
# ACME smoke test: real issuance and renewal against Pebble, Let's Encrypt's
# test CA, with HTTP-01 validation over the compose network. Covers key reuse
# (REUSE_CERT_KEYS), key types (CERT_KEY_TYPE) and certificate export
# (CERT_EXPORT_*): generations, the atomic switch, permissions, meta.json,
# pruning, and that restarts and self-signed certificates export nothing.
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

cat > "$COMPOSE_FILE" <<EOF
services:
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
        aliases: [a.test, www.a.test, b.test, c.test]
    volumes:
      - "$TMP_DIR/ssl:/ssl"
      - "$TMP_DIR/export:/export"
      - "$TMP_DIR/minica.pem:/minica.pem:ro"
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

printf 'acme smoke test passed\n'
