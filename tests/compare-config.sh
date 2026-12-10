#!/bin/bash
# Configuration comparison: for a set of configurations that use none of the
# settings added since the baseline, the nginx (and PHP) configuration this
# build generates must be byte for byte the one the baseline release
# generates. It proves that new features change nothing unless configured.
#
#   tests/compare-config.sh [baseline-version]      (default 1.2.3)
#
# The baseline images are pulled from Docker Hub (BASELINE_IMAGE overrides the
# repository). When a release changes the generated configuration on purpose,
# the baseline moves to that release.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASELINE_VERSION="${1:-1.2.3}"
BASELINE_IMAGE="${BASELINE_IMAGE:-timorinne/nginx-auto-tls-proxy}"
TMP_DIR="$(mktemp -d "$ROOT_DIR/.tmp-smoke.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

docker pull -q "$BASELINE_IMAGE:$BASELINE_VERSION" >/dev/null
docker pull -q "$BASELINE_IMAGE:$BASELINE_VERSION-php" >/dev/null
NEW_IMG="$(docker build -q "$ROOT_DIR/nginx-auto-tls-proxy")"
NEW_PHP_IMG="$(docker build -q --build-arg WITH_PHP=1 "$ROOT_DIR/nginx-auto-tls-proxy")"

# Everything the entrypoint generates, one file after the other. Stock files
# of the base image and of Alpine's PHP package are left out: they follow the
# base image, not this project.
# shellcheck disable=SC2016 # expanded by the shell in the container
DUMP='
/entrypoint.sh > /tmp/entrypoint.log 2>&1 || { cat /tmp/entrypoint.log >&2; exit 1; }
cd /
{
    ls etc/nginx/nginx.conf
    find etc/nginx/conf.d etc/nginx/site-conf.d etc/nginx/stream.d -type f
    [ -d etc/nginx-auto-tls-proxy/robots ] && find etc/nginx-auto-tls-proxy/robots -type f
    ls etc/nginx-auto-tls-proxy/php/conf.d/zz-*.ini etc/nginx-auto-tls-proxy/php/php-fpm.d/* \
        etc/nginx-auto-tls-proxy/php/php-fpm.conf 2>/dev/null
} | sort | while read -r f; do
    printf "=== %s\n" "$f"
    cat "$f"
done
'

failures=0
compare() {
    local name="$1" variant="$2"
    shift 2
    local old_img="$BASELINE_IMAGE:$BASELINE_VERSION" new_img="$NEW_IMG"
    if [[ "$variant" == "php" ]]; then
        old_img="$BASELINE_IMAGE:$BASELINE_VERSION-php"
        new_img="$NEW_PHP_IMG"
    fi
    docker run --rm "$@" -e DRY_RUN=1 --entrypoint bash "$old_img" -c "$DUMP" > "$TMP_DIR/old" \
        || { printf 'FAIL: %s: the baseline rejected the configuration\n' "$name"; failures=$((failures + 1)); return; }
    docker run --rm "$@" -e DRY_RUN=1 --entrypoint bash "$new_img" -c "$DUMP" > "$TMP_DIR/new" \
        || { printf 'FAIL: %s: this build rejected the configuration\n' "$name"; failures=$((failures + 1)); return; }
    if cmp -s "$TMP_DIR/old" "$TMP_DIR/new"; then
        printf 'same: %s (%s files)\n' "$name" "$(grep -c '^=== ' "$TMP_DIR/new")"
    else
        printf 'FAIL: %s: the generated configuration differs from %s\n' "$name" "$BASELINE_VERSION"
        diff -u "$TMP_DIR/old" "$TMP_DIR/new" | head -n 80 || true
        failures=$((failures + 1))
    fi
}

compare "no sites" plain

compare "main smoke stack" plain \
    -e STATIC_SITES="default.local,custom.local,allowed.local,locked.local" \
    -e STATIC_SITE_ROOTS="custom.local:/custom/custom.local" \
    -e PROXY_SITES="proxy.local:http://backend/" \
    -e SITE_ALIASES="default.local:www.default.local" \
    -e ROBOTS_TXT_DENY_HOSTS="*" \
    -e ROBOTS_TXT_ALLOW_HOSTS="www.default.local,custom.local" \
    -e SITE_REDIRECTS="shallow.local:default.local,deep.local:default.local:deep,explicit.local:default.local:no-deep" \
    -e SITE_REWRITES=$'default.local ^/code/([A-Z]{4}-[A-Z]{4})$ /landing.html\ndefault.local ^/robots\\.txt$ /landing.html' \
    -e SITE_ALLOWED_IPS="allowed.local:10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,[2001:db8::/32];locked.local:10.255.255.0/24,[2001:db8::/32]" \
    -e DEFAULT_SITE="default.local" \
    -e HSTS_MAX_AGE="31536000" \
    -e STATIC_FALLBACK_PAGES="1" \
    -e REAL_IP_FROM="10.0.0.0/8,172.16.0.0/12,192.168.0.0/16" \
    -e REAL_IP_HEADER="X-Forwarded-For" \
    -e LETSENCRYPT_EMAIL="admin@example.com" \
    -e CLIENT_MAX_BODY_SIZE="16m" \
    -e PROXY_READ_TIMEOUT="60s" \
    -e PROXY_SEND_TIMEOUT="60s"

compare "ports, HTTP/3, streaming, TLS terminator" plain \
    -e STATIC_SITES="normal.local,alt.local" \
    -e PROXY_SITES="proxy.local:http://backend:3000/,sse.local:http://sse:8000/" \
    -e SITE_REDIRECTS="redir.local:alt.local" \
    -e HTTPS_PORT_OVERRIDE="alt.local:4444,proxy.local:5555,redir.local:6666" \
    -e HTTP3_SITES="normal.local,alt.local,proxy.local" \
    -e PROXY_STREAM_PATHS="sse.local:/events,proxy.local:/live:2h" \
    -e TLS_TERMINATOR_PROXY="db.local:4343:postgres:5432,mq.local:5671:rabbit:5672:proxy_protocol" \
    -e OCSP_STAPLING="1" \
    -e PROXY_RESOLVER_VALID="30s"

compare "STRICT_SNI=0, default resolver, all on custom ports" plain \
    -e STATIC_SITES="a.local" \
    -e PROXY_SITES="b.local:http://127.0.0.1:8080/" \
    -e HTTPS_PORT_OVERRIDE="a.local:4444,b.local:4444" \
    -e HTTP3_SITES="*" \
    -e STRICT_SNI="0" \
    -e PROXY_RESOLVER="default"

label63="$(printf 'a%.0s' $(seq 63))"
max_host="$label63.$label63.$label63.$(printf 'b%.0s' $(seq 61))"
long_host="a-rather-long-service-name.staging-environment.example-company.local"
many_sites=""
for i in $(seq 100); do
    many_sites+="service-$i.dev01.example-company.local:http://svc$i:8080/,"
done
compare "long hostnames, 100 proxy sites" plain \
    -e STATIC_SITES="$max_host,static-$long_host" \
    -e PROXY_SITES="$long_host:http://backend:8080/,$many_sites" \
    -e SITE_ALIASES="$long_host:alias-$long_host" \
    -e SITE_REDIRECTS="old-$long_host:$long_host:deep" \
    -e TLS_TERMINATOR_PROXY="tls-$long_host:4343:backend:5432" \
    -e PROXY_STREAM_PATHS="$long_host:/events"

compare "PHP sites" php \
    -e STATIC_SITES="static.local" \
    -e STATIC_PHP_SITES="php.local,wp.local" \
    -e STATIC_SITE_ROOTS="wp.local:/htdocs/wp" \
    -e SITE_ALIASES="wp.local:www.wp.local" \
    -e SITE_REWRITES=$'wp.local ^/item/(\\d+)$ /index.php?id=$1' \
    -e ROBOTS_TXT_DENY_HOSTS="php.local" \
    -e PHP_FPM_PROFILE="L" \
    -e PHP_MEMORY_LIMIT="256M" \
    -e PHP_MAX_EXECUTION_TIME="60" \
    -e CLIENT_MAX_BODY_SIZE="64m"

if [[ "$failures" -gt 0 ]]; then
    printf 'configuration comparison FAILED: %s configuration(s) differ from %s\n' "$failures" "$BASELINE_VERSION"
    exit 1
fi
printf 'configuration comparison passed: identical to %s\n' "$BASELINE_VERSION"
