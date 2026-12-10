#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d "$ROOT_DIR/.tmp-smoke.XXXXXX")"
COMPOSE_FILE="$TMP_DIR/docker-compose.yaml"
HTTP_PORT="${HTTP_PORT:-18080}"
HTTPS_PORT="${HTTPS_PORT:-18443}"

if command -v docker-compose >/dev/null 2>&1; then
    COMPOSE=(docker-compose -f "$COMPOSE_FILE")
else
    COMPOSE=(docker compose -f "$COMPOSE_FILE")
fi

cleanup() {
    "${COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
    if [[ -n "${STREAM_COMPOSE_FILE:-}" && -f "$STREAM_COMPOSE_FILE" ]]; then
        "${STREAM_COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
    fi
    if [[ -n "${H3_COMPOSE_FILE:-}" && -f "$H3_COMPOSE_FILE" ]]; then
        "${H3_COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
    fi
    # The proxy writes its certificates into the bind-mounted ssl directories
    # as root. On Linux they stay root-owned on the host and the rm below
    # would fail (and, under set -e, fail the run); hand them back first.
    docker run --rm -v "$TMP_DIR:/t" nginx:alpine \
        chown -R "$(id -u):$(id -g)" /t >/dev/null 2>&1 || true
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

mkdir -p "$TMP_DIR/backend" "$TMP_DIR/custom" "$TMP_DIR/sites/default.local"
printf 'backend OK\n' > "$TMP_DIR/backend/index.html"
printf 'custom root OK\n' > "$TMP_DIR/custom/index.html"
printf 'rewrite landing OK\n' > "$TMP_DIR/sites/default.local/landing.html"
# The backend serves its files and, at /headers, echoes the forwarding headers
# it received from the proxy.
cat > "$TMP_DIR/backend.conf" <<'NGINXEOF'
server {
    listen 80;
    root /usr/share/nginx/html;
    location = /headers {
        default_type text/plain;
        return 200 "xri=$http_x_real_ip|xff=$http_x_forwarded_for|xfh=$http_x_forwarded_host|fwd=$http_forwarded\n";
    }
}
NGINXEOF

cat > "$COMPOSE_FILE" <<EOF
services:
  proxy:
    build:
      context: "$ROOT_DIR/nginx-auto-tls-proxy"
    ports:
      - "127.0.0.1:$HTTP_PORT:80"
      - "127.0.0.1:$HTTPS_PORT:443"
    volumes:
      - "$TMP_DIR/ssl:/ssl"
      - "$TMP_DIR/sites:/sites"
      - "$TMP_DIR/custom:/custom/custom.local"
    environment:
      # Several list values are YAML block scalars on purpose: since 1.1.0 the
      # whole value is read, and whitespace and line breaks around separators
      # are ignored (1.0.x silently dropped everything after the first line).
      STATIC_SITES: |
        default.local,
        custom.local,
        allowed.local,
        locked.local
      STATIC_SITE_ROOTS: "custom.local:/custom/custom.local"
      PROXY_SITES: |
        proxy.local :
          http://backend/
      SITE_ALIASES: "default.local:www.default.local"
      # Every site denies crawlers except default.local (named through its
      # alias) and custom.local, which beat the '*'.
      ROBOTS_TXT_DENY_HOSTS: "*"
      ROBOTS_TXT_ALLOW_HOSTS: "www.default.local, custom.local"
      SITE_REDIRECTS: |
        shallow.local : default.local ,
        deep.local : default.local : deep ,
        explicit.local : default.local : no-deep
      SITE_REWRITES: |
        default.local ^/code/([A-Z]{4}-[A-Z]{4})\$ /landing.html
        default.local ^/robots\.txt\$ /landing.html
      SITE_ALLOWED_IPS: |
        allowed.local: 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, [2001:db8::/32];
        locked.local:
          10.255.255.0/24,
          [2001:db8::/32]
      DEFAULT_SITE: "default.local"
      HSTS_MAX_AGE: "31536000"
      STATIC_FALLBACK_PAGES: "1"
      REAL_IP_FROM: "10.0.0.0/8,172.16.0.0/12,192.168.0.0/16"
      REAL_IP_HEADER: "X-Forwarded-For"
      LETSENCRYPT_EMAIL: ""
      CLIENT_MAX_BODY_SIZE: "16m"
      PROXY_READ_TIMEOUT: "60s"
      PROXY_SEND_TIMEOUT: "60s"
  backend:
    image: nginx:alpine
    volumes:
      - "$TMP_DIR/backend:/usr/share/nginx/html:ro"
      - "$TMP_DIR/backend.conf:/etc/nginx/conf.d/default.conf:ro"
EOF

"${COMPOSE[@]}" up -d --build

for _ in $(seq 1 30); do
    if "${COMPOSE[@]}" exec -T proxy /usr/local/bin/healthcheck.sh >/dev/null 2>&1; then
        break
    fi
    sleep 1
done
"${COMPOSE[@]}" exec -T proxy /usr/local/bin/healthcheck.sh

# The management API is off by default: no process, no socket, no API
# configuration.
api_off="$("${COMPOSE[@]}" exec -T proxy sh -c 'ps -o args; ls -d /run/proxy-api /etc/nginx-auto-tls-proxy/api 2>&1' || true)"
[[ "$api_off" == *proxy_api* || "$api_off" != *"/run/proxy-api: No such file"* \
    || "$api_off" != *"/etc/nginx-auto-tls-proxy/api: No such file"* ]] \
    && { printf 'FAIL: the management API must be off by default:\n%s\n' "$api_off"; exit 1; }

"${COMPOSE[@]}" exec -T proxy sh -c \
    'mkdir -p /var/www/acme/.well-known/acme-challenge && printf challenge-ok > /var/www/acme/.well-known/acme-challenge/smoke-token'

redirect_headers="$(curl -ksS -D - -o /dev/null -H 'Host: default.local' "http://127.0.0.1:$HTTP_PORT/path")"
printf '%s\n' "$redirect_headers" | grep -q '^HTTP/1.1 302'
printf '%s\n' "$redirect_headers" | grep -q '^Location: https://default.local/path'

curl -fsS -H 'Host: default.local' \
    "http://127.0.0.1:$HTTP_PORT/.well-known/acme-challenge/smoke-token" \
    | grep -q 'challenge-ok'

curl -fksS --resolve "default.local:$HTTPS_PORT:127.0.0.1" \
    "https://default.local:$HTTPS_PORT/" \
    | grep -q 'Site: default.local'

curl -fksS --resolve "custom.local:$HTTPS_PORT:127.0.0.1" \
    "https://custom.local:$HTTPS_PORT/" \
    | grep -q 'custom root OK'

curl -fksS --resolve "proxy.local:$HTTPS_PORT:127.0.0.1" \
    "https://proxy.local:$HTTPS_PORT/" \
    | grep -q 'backend OK'

# Forwarding headers (1.2.2): the client's own X-Real-IP, X-Forwarded-Host and
# Forwarded must not reach the upstream. X-Real-IP is the address the proxy
# resolved ($remote_addr, the rightmost X-Forwarded-For entry), X-Forwarded-Host
# the Host, Forwarded is dropped; X-Forwarded-For still keeps the client's
# entries and appends the peer (dependents rely on that).
fwd="$(curl -fksS --resolve "proxy.local:$HTTPS_PORT:127.0.0.1" \
    -H 'X-Real-IP: 6.6.6.6' -H 'X-Forwarded-Host: evil.example' -H 'Forwarded: for=6.6.6.6' \
    "https://proxy.local:$HTTPS_PORT/headers")"
fwd_peer="${fwd#*|xff=}"; fwd_peer="${fwd_peer%%|*}"
[[ -n "$fwd_peer" && "$fwd_peer" != *,* && "$fwd" == "xri=$fwd_peer|xff=$fwd_peer|xfh=proxy.local:$HTTPS_PORT|fwd=" ]] \
    || { printf 'FAIL: forged forwarding headers reached the upstream: %s\n' "$fwd"; exit 1; }
# A trusted X-Forwarded-For (REAL_IP_FROM covers the test client) is resolved,
# and X-Real-IP carries the resolved address. nginx appends $remote_addr, which
# is then the resolved address too, not the connecting one.
fwd="$(curl -fksS --resolve "proxy.local:$HTTPS_PORT:127.0.0.1" \
    -H 'X-Forwarded-For: 10.255.255.5' "https://proxy.local:$HTTPS_PORT/headers")"
[[ "$fwd" == "xri=10.255.255.5|xff=10.255.255.5, 10.255.255.5|"* ]] \
    || { printf 'FAIL: X-Real-IP does not follow REAL_IP_FROM: %s\n' "$fwd"; exit 1; }

"${COMPOSE[@]}" exec -T proxy sh -c \
    "grep -q 'proxy_set_header Upgrade' /etc/nginx/conf.d/nginx-auto-tls-proxy-proxy.local.conf && grep -q 'proxy_set_header Connection' /etc/nginx/conf.d/nginx-auto-tls-proxy-proxy.local.conf"

"${COMPOSE[@]}" exec -T proxy sh -c \
    "grep -q 'resolver 127.0.0.11 valid=5s' /etc/nginx/conf.d/nginx-auto-tls-proxy-proxy.local.conf \
     && grep -q 'set \$natp_upstream http://backend' /etc/nginx/conf.d/nginx-auto-tls-proxy-proxy.local.conf \
     && grep -q 'proxy_pass \$natp_upstream\$request_uri' /etc/nginx/conf.d/nginx-auto-tls-proxy-proxy.local.conf"

# --- SITE_REWRITES coverage ---
# The generated config carries a quoted, internal `rewrite ... last;` line.
"${COMPOSE[@]}" exec -T proxy sh -c \
    'grep -q "rewrite \"\^/code/(\[A-Z\]{4}-\[A-Z\]{4})\$\" \"/landing.html\" last;" /etc/nginx/conf.d/nginx-auto-tls-proxy-default.local.conf' \
    || { printf 'FAIL: SITE_REWRITES did not emit the expected quoted rewrite line\n'; exit 1; }

# A matching public path is served internally: the client URL does NOT change
# (no 302) and the body of the rewrite target is returned with a 200.
rewrite_code="$(curl -ksS -o /dev/null -w '%{http_code}' \
    --resolve "default.local:$HTTPS_PORT:127.0.0.1" "https://default.local:$HTTPS_PORT/code/ASDF-YUIO")"
[[ "$rewrite_code" == "200" ]] \
    || { printf 'FAIL: internal rewrite returned %s, expected 200 (must not redirect)\n' "$rewrite_code"; exit 1; }
curl -fksS --resolve "default.local:$HTTPS_PORT:127.0.0.1" \
    "https://default.local:$HTTPS_PORT/code/ASDF-YUIO" \
    | grep -q 'rewrite landing OK' \
    || { printf 'FAIL: internal rewrite did not serve the target content\n'; exit 1; }

# A non-matching path is untouched by the rewrite (still served by the site).
curl -fksS --resolve "default.local:$HTTPS_PORT:127.0.0.1" \
    "https://default.local:$HTTPS_PORT/" \
    | grep -q 'Site: default.local' \
    || { printf 'FAIL: rewrite leaked onto non-matching paths\n'; exit 1; }

# --- SITE_REDIRECTS coverage ---
# Assert that a curl request returns 302 with the expected redirect_url. Uses
# curl's `-w '%{redirect_url}'` writeout, which is reliable across HTTP/1.1
# (Location:) and HTTP/2 (location:) without local header parsing.
assert_redirect() {
    local desc="$1" expected="$2"; shift 2
    local code redir
    code="$(curl -ksS -o /dev/null -w '%{http_code}'    "$@")"
    redir="$(curl -ksS -o /dev/null -w '%{redirect_url}' "$@")"
    [[ "$code" == "302" ]] \
        || { printf 'FAIL: %s status was %s, expected 302\n' "$desc" "$code"; exit 1; }
    [[ "$redir" == "$expected" ]] \
        || { printf 'FAIL: %s redirected to %q, expected %q\n' "$desc" "$redir" "$expected"; exit 1; }
}

# no-deep (default): HTTPS request on shallow.local/any/path -> root of destination.
assert_redirect 'HTTPS shallow.local (default no-deep)' \
    'https://default.local/' \
    --resolve "shallow.local:$HTTPS_PORT:127.0.0.1" "https://shallow.local:$HTTPS_PORT/some/path?q=1"

# Explicit :no-deep behaves the same as the default.
assert_redirect 'HTTPS explicit.local (explicit no-deep)' \
    'https://default.local/' \
    --resolve "explicit.local:$HTTPS_PORT:127.0.0.1" "https://explicit.local:$HTTPS_PORT/deep/path"

# deep: HTTPS request preserves $request_uri (path + query).
assert_redirect 'HTTPS deep.local (deep)' \
    'https://default.local/some/path?q=1' \
    --resolve "deep.local:$HTTPS_PORT:127.0.0.1" "https://deep.local:$HTTPS_PORT/some/path?q=1"

# HTTP-side single-hop: redirect goes directly to the final destination, NOT
# via https://<self>/ first. shallow.local on HTTP should land on
# https://default.local/ (no-deep) regardless of the request path.
assert_redirect 'HTTP shallow.local (single-hop no-deep)' \
    'https://default.local/' \
    -H 'Host: shallow.local' "http://127.0.0.1:$HTTP_PORT/some/path?q=1"

# HTTP-side single-hop deep mode.
assert_redirect 'HTTP deep.local (single-hop deep)' \
    'https://default.local/some/path?q=1' \
    -H 'Host: deep.local' "http://127.0.0.1:$HTTP_PORT/some/path?q=1"

# Redirect sources still serve ACME challenges on port 80 (so cert renewal works).
"${COMPOSE[@]}" exec -T proxy sh -c \
    'printf challenge-shallow > /var/www/acme/.well-known/acme-challenge/shallow-token'
curl -fsS -H 'Host: shallow.local' \
    "http://127.0.0.1:$HTTP_PORT/.well-known/acme-challenge/shallow-token" \
    | grep -q 'challenge-shallow' \
    || { printf 'FAIL: ACME challenge passthrough broken on redirect source shallow.local\n'; exit 1; }

# --- Generated robots.txt (ROBOTS_TXT_DENY_HOSTS / ROBOTS_TXT_ALLOW_HOSTS) ---
robots_deny=$'User-agent: *\nDisallow: /\n'
robots_allow=$'User-agent: *\nDisallow:\n'
robots_check() {
    local host="$1" want="$2" what="$3" got ctype
    got="$(curl -fksS --resolve "$host:$HTTPS_PORT:127.0.0.1" "https://$host:$HTTPS_PORT/robots.txt"; printf x)"
    got="${got%x}"
    [ "$got" = "$want" ] \
        || { printf 'FAIL: %s/robots.txt should be the %s file; got:\n%s\n' "$host" "$what" "$got"; exit 1; }
    ctype="$(curl -ksS -o /dev/null -w '%{content_type}' --resolve "$host:$HTTPS_PORT:127.0.0.1" "https://$host:$HTTPS_PORT/robots.txt")"
    [ "$ctype" = "text/plain" ] \
        || { printf 'FAIL: %s/robots.txt Content-Type is %s, expected text/plain\n' "$host" "$ctype"; exit 1; }
}
# An explicit ALLOW entry beats DENY='*', also through an alias, and the
# site's own SITE_REWRITES rule for /robots.txt does not capture it.
robots_check default.local "$robots_allow" allow
robots_check www.default.local "$robots_allow" allow
robots_check custom.local "$robots_allow" allow
# DENY='*' reaches proxy and redirect sites: generated, not proxied or redirected.
robots_check proxy.local "$robots_deny" deny
robots_check shallow.local "$robots_deny" deny
# SITE_ALLOWED_IPS still applies to it.
robots_locked="$(curl -ksS -o /dev/null -w '%{http_code}' \
    --resolve "locked.local:$HTTPS_PORT:127.0.0.1" "https://locked.local:$HTTPS_PORT/robots.txt")"
[ "$robots_locked" = "403" ] \
    || { printf 'FAIL: locked.local/robots.txt returned %s, expected 403 from its allow list\n' "$robots_locked"; exit 1; }

# --- SITE_ALLOWED_IPS coverage ---
# The generated HTTPS block carries the allow/deny list; IPv6 brackets are
# stripped for nginx, and the HTTP (port 80) block stays open for ACME.
"${COMPOSE[@]}" exec -T proxy sh -c \
    'grep -q "allow 10.255.255.0/24;" /etc/nginx/conf.d/nginx-auto-tls-proxy-locked.local.conf \
     && grep -q "allow 2001:db8::/32;" /etc/nginx/conf.d/nginx-auto-tls-proxy-locked.local.conf \
     && grep -q "deny all;" /etc/nginx/conf.d/nginx-auto-tls-proxy-locked.local.conf' \
    || { printf 'FAIL: SITE_ALLOWED_IPS did not emit the expected allow/deny lines\n'; exit 1; }

# Backwards compatible: a site without an allow list gets no deny directive.
! "${COMPOSE[@]}" exec -T proxy sh -c \
    'grep -q "deny all;" /etc/nginx/conf.d/nginx-auto-tls-proxy-default.local.conf' \
    || { printf 'FAIL: a site without SITE_ALLOWED_IPS must not carry a deny rule\n'; exit 1; }

# The test client reaches nginx via the Docker bridge gateway (RFC1918), which
# allowed.local permits -> 200, and locked.local does not -> 403.
allowed_code="$(curl -ksS -o /dev/null -w '%{http_code}' \
    --resolve "allowed.local:$HTTPS_PORT:127.0.0.1" "https://allowed.local:$HTTPS_PORT/")"
[[ "$allowed_code" == "200" ]] \
    || { printf 'FAIL: allowed.local returned %s, expected 200 (client IP is in the allow list)\n' "$allowed_code"; exit 1; }

locked_code="$(curl -ksS -o /dev/null -w '%{http_code}' \
    --resolve "locked.local:$HTTPS_PORT:127.0.0.1" "https://locked.local:$HTTPS_PORT/")"
[[ "$locked_code" == "403" ]] \
    || { printf 'FAIL: locked.local returned %s, expected 403 (client IP not in the allow list)\n' "$locked_code"; exit 1; }

# Plain HTTP stays open on a locked site: ACME passthrough and the HTTP->HTTPS
# redirect must both still work (the allow list is HTTPS-only).
"${COMPOSE[@]}" exec -T proxy sh -c \
    'printf challenge-locked > /var/www/acme/.well-known/acme-challenge/locked-token'
curl -fsS -H 'Host: locked.local' \
    "http://127.0.0.1:$HTTP_PORT/.well-known/acme-challenge/locked-token" \
    | grep -q 'challenge-locked' \
    || { printf 'FAIL: ACME challenge passthrough broken on IP-locked locked.local\n'; exit 1; }
assert_redirect 'HTTP locked.local (open for redirect)' \
    'https://locked.local/some/path' \
    -H 'Host: locked.local' "http://127.0.0.1:$HTTP_PORT/some/path"

# --- DEFAULT_SITE / HSTS_MAX_AGE / STATIC_FALLBACK_PAGES / REAL_IP_FROM ---
# An unknown HTTP hostname lands on DEFAULT_SITE rather than 404.
assert_redirect 'HTTP unknown host (DEFAULT_SITE)' \
    'https://default.local/some/path' \
    -H 'Host: nosuch.local' "http://127.0.0.1:$HTTP_PORT/some/path"

# Unknown HTTPS SNI is still rejected even with DEFAULT_SITE set -- the variable
# is documented as HTTP-only.
sni_code="$(curl -ksS -o /dev/null -w '%{http_code}' -m 5 \
    --resolve "nosuch.local:$HTTPS_PORT:127.0.0.1" "https://nosuch.local:$HTTPS_PORT/" 2>/dev/null || true)"
[[ "$sni_code" != "200" ]] \
    || { printf 'FAIL: unknown HTTPS SNI was served; DEFAULT_SITE must not apply to HTTPS\n'; exit 1; }

# HSTS is present on HTTPS and absent from the plain-HTTP redirect.
# grep -c exits 1 on a zero count, which `set -e` would treat as fatal.
hsts="$(curl -ksSI --resolve "default.local:$HTTPS_PORT:127.0.0.1" "https://default.local:$HTTPS_PORT/" 2>/dev/null | tr -d '\r' | grep -ci '^strict-transport-security: max-age=31536000' || true)"
[[ "$hsts" == "1" ]] \
    || { printf 'FAIL: HSTS_MAX_AGE did not emit a Strict-Transport-Security header\n'; exit 1; }
hsts_http="$(curl -sSI -H 'Host: default.local' "http://127.0.0.1:$HTTP_PORT/" 2>/dev/null | tr -d '\r' | grep -ci '^strict-transport-security' || true)"
[[ "$hsts_http" == "0" ]] \
    || { printf 'FAIL: HSTS must not be sent over plain HTTP\n'; exit 1; }

# STATIC_FALLBACK_PAGES generates the pages and nginx actually serves them.
"${COMPOSE[@]}" exec -T proxy test -f /sites/default.local/404.html \
    || { printf 'FAIL: STATIC_FALLBACK_PAGES did not create 404.html\n'; exit 1; }
"${COMPOSE[@]}" exec -T proxy test -f /sites/default.local/50x.html \
    || { printf 'FAIL: STATIC_FALLBACK_PAGES did not create 50x.html\n'; exit 1; }
fb_code="$(curl -ksS -o /dev/null -w '%{http_code}' --resolve "default.local:$HTTPS_PORT:127.0.0.1" "https://default.local:$HTTPS_PORT/definitely-missing")"
[[ "$fb_code" == "404" ]] \
    || { printf 'FAIL: missing path returned %s, expected 404\n' "$fb_code"; exit 1; }

# REAL_IP_FROM + REAL_IP_HEADER: with the test client inside a trusted range,
# an X-Forwarded-For header replaces $remote_addr -- which SITE_ALLOWED_IPS then
# matches against. locked.local allows only 10.255.255.0/24, so the same request
# is 403 without the header and 200 with a forwarded address inside that range.
xff_denied="$(curl -ksS -o /dev/null -w '%{http_code}' \
    --resolve "locked.local:$HTTPS_PORT:127.0.0.1" "https://locked.local:$HTTPS_PORT/")"
[[ "$xff_denied" == "403" ]] \
    || { printf 'FAIL: locked.local without X-Forwarded-For returned %s, expected 403\n' "$xff_denied"; exit 1; }
xff_allowed="$(curl -ksS -o /dev/null -w '%{http_code}' -H 'X-Forwarded-For: 10.255.255.5' \
    --resolve "locked.local:$HTTPS_PORT:127.0.0.1" "https://locked.local:$HTTPS_PORT/")"
[[ "$xff_allowed" == "200" ]] \
    || { printf 'FAIL: locked.local with a trusted X-Forwarded-For returned %s, expected 200 (REAL_IP_FROM not applied)\n' "$xff_allowed"; exit 1; }

# Capture the built image ID before tearing down (compose state is lost after down).
PORT_IMG="$("${COMPOSE[@]}" images -q proxy 2>/dev/null | head -1)"

# Tear down the main stack before the negative-test substack, so we don't fight
# over container names / ports.
"${COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true


# --- PROXY_STREAM_PATHS: live streaming behaviour (own compose substack) ---
# Run in a dedicated stack rather than the main one so the main stack keeps
# exercising the documented PROXY_READ_TIMEOUT default of 60s. Here the global
# is deliberately 2s while the stream path overrides to 30s, which makes the
# override provable in seconds instead of minutes.
STREAM_HTTPS_PORT="${STREAM_HTTPS_PORT:-18444}"
STREAM_COMPOSE_FILE="$TMP_DIR/docker-compose-stream.yaml"

mkdir -p "$TMP_DIR/sse" "$TMP_DIR/streamauth"

# SSE upstream: emits an event immediately, a second one after ~3s (a gap wider
# than the 2s global timeout), then holds the connection open with heartbeats.
# Every path is served identically, so the only difference between the streaming
# and non-streaming assertions below is the generated nginx config.
cat > "$TMP_DIR/sse/sse-server.py" <<'PYEOF'
import socket, threading, time

def handle(conn):
    try:
        conn.recv(65536)
        conn.sendall(b"HTTP/1.1 200 OK\r\n"
                     b"Content-Type: text/event-stream\r\n"
                     b"Cache-Control: no-cache\r\n"
                     b"Connection: close\r\n\r\n")
        conn.sendall(b"data: one\n\n")
        time.sleep(3)
        conn.sendall(b"data: two\n\n")
        while True:
            time.sleep(5)
            conn.sendall(b": ping\n\n")
    except Exception:
        pass
    finally:
        try:
            conn.close()
        except Exception:
            pass

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("0.0.0.0", 8080))
srv.listen(64)
while True:
    _c, _ = srv.accept()
    threading.Thread(target=handle, args=(_c,), daemon=True).start()
PYEOF

# htpasswd for the basic-auth stream site: streamuser / streampass (apr1).
printf 'streamuser:$apr1$smoke123$Y6/ZY5vxyJvtD3ITEgH1x.\n' > "$TMP_DIR/streamauth/htpasswd"
chmod -R a+rX "$TMP_DIR/sse" "$TMP_DIR/streamauth"

cat > "$STREAM_COMPOSE_FILE" <<EOF
services:
  proxy:
    build:
      context: "$ROOT_DIR/nginx-auto-tls-proxy"
    ports:
      - "127.0.0.1:$STREAM_HTTPS_PORT:443"
    volumes:
      - "$TMP_DIR/ssl-stream:/ssl"
      - "$TMP_DIR/streamauth:/auth:ro"
    environment:
      PROXY_SITES: "sse.local:http://sse-backend:8080/,authsse.local:http://sse-backend:8080/"
      BASIC_AUTH_FILES: "authsse.local:/auth/htpasswd"
      PROXY_STREAM_PATHS: "sse.local:/events:30s,authsse.local:/events:30s"
      # Interaction coverage: the same site carries HTTP/3, a streaming path,
      # basic auth and an IP allow list simultaneously. 127.0.0.1 admits
      # in-container probes; the RFC1918 ranges admit the host probes (NATed
      # through the docker gateway) and the h3client sidecar on the compose
      # network.
      HTTP3_SITES: "authsse.local"
      SITE_ALLOWED_IPS: "authsse.local:127.0.0.1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16"
      PROXY_READ_TIMEOUT: "2s"
      PROXY_SEND_TIMEOUT: "60s"
      LETSENCRYPT_EMAIL: ""
  sse-backend:
    image: python:3-alpine
    volumes:
      - "$TMP_DIR/sse:/srv:ro"
    command: ["python3", "/srv/sse-server.py"]
  h3client:
    build:
      context: "$ROOT_DIR/tests/h3client"
EOF

# Its own compose project name: the streaming stack shares TMP_DIR with the main
# stack, and without this compose would derive the same project name and retag
# the proxy image, invalidating the image ID the DRY_RUN checks below reuse.
STREAM_PROJECT="$(basename "$TMP_DIR" | tr -cd '[:alnum:]' | tr '[:upper:]' '[:lower:]')stream"
if command -v docker-compose >/dev/null 2>&1; then
    STREAM_COMPOSE=(docker-compose -p "$STREAM_PROJECT" -f "$STREAM_COMPOSE_FILE")
else
    STREAM_COMPOSE=(docker compose -p "$STREAM_PROJECT" -f "$STREAM_COMPOSE_FILE")
fi

"${STREAM_COMPOSE[@]}" up -d --build

for _ in $(seq 1 30); do
    if "${STREAM_COMPOSE[@]}" exec -T proxy /usr/local/bin/healthcheck.sh >/dev/null 2>&1; then
        break
    fi
    sleep 1
done
"${STREAM_COMPOSE[@]}" exec -T proxy /usr/local/bin/healthcheck.sh

# Read an SSE endpoint for at most N seconds and print whatever body arrived.
# curl exits 28 on our own cutoff; the partial body is still on stdout, which is
# exactly what we want to assert on.
sse_read() {
    local secs="$1"; shift
    curl -ksS -N --max-time "$secs" "$@" 2>/dev/null || true
}

# Same, but report how many seconds the transfer actually lasted. Used to prove
# who closed the connection: our cutoff, or nginx hitting proxy_read_timeout.
sse_elapsed() {
    local secs="$1"; shift
    local t0 t1
    t0="$(date +%s)"
    curl -ksS -N --max-time "$secs" "$@" >/dev/null 2>&1 || true
    t1="$(date +%s)"
    printf '%s' "$((t1 - t0))"
}

# 1. Unbuffered delivery. With nginx's default proxy_buffering on, NOTHING
#    reaches the client until the response ends — which for SSE is never — so
#    the arrival of the first event within 2s is the whole assertion. A config
#    grep alone would pass while the feature is broken.
body="$(sse_read 2 --resolve "sse.local:$STREAM_HTTPS_PORT:127.0.0.1" "https://sse.local:$STREAM_HTTPS_PORT/events")"
printf '%s\n' "$body" | grep -q 'data: one' \
    || { printf 'FAIL: streaming path buffered the response; nothing arrived within 2s. Got: %q\n' "$body"; exit 1; }

# 2. The per-path timeout overrides the global. The second event is emitted ~3s
#    in, well past the 2s PROXY_READ_TIMEOUT this stack runs with; it can only
#    arrive if the location's own 30s timeout took effect.
body="$(sse_read 5 --resolve "sse.local:$STREAM_HTTPS_PORT:127.0.0.1" "https://sse.local:$STREAM_HTTPS_PORT/events")"
printf '%s\n' "$body" | grep -q 'data: two' \
    || { printf 'FAIL: stream was cut before the 3s mark; per-path timeout did not override the 2s global. Got: %q\n' "$body"; exit 1; }

# 3. Negative — an unlisted path on the SAME host still buffers. At 1s the
#    global timeout has not fired yet, so with buffering on the client must
#    still have nothing.
body="$(sse_read 1 --resolve "sse.local:$STREAM_HTTPS_PORT:127.0.0.1" "https://sse.local:$STREAM_HTTPS_PORT/plain")"
printf '%s\n' "$body" | grep -q 'data: one' \
    && { printf 'FAIL: unlisted path delivered unbuffered; PROXY_STREAM_PATHS leaked beyond its prefix. Got: %q\n' "$body"; exit 1; }

# 4. Negative — the unlisted path still uses the 2s global timeout: nginx closes
#    it at ~2s, before the 3s event, so our 6s cutoff is never reached.
elapsed="$(sse_elapsed 6 --resolve "sse.local:$STREAM_HTTPS_PORT:127.0.0.1" "https://sse.local:$STREAM_HTTPS_PORT/plain")"
[[ "$elapsed" -lt 4 ]] \
    || { printf 'FAIL: unlisted path stayed open %ss; it should have been cut by the 2s global timeout\n' "$elapsed"; exit 1; }

# 5. Basic auth is NOT inherited by a location block, so the generated stream
#    location must carry auth_basic itself. Without this the feature would open
#    an unauthenticated hole in every site using BASIC_AUTH_FILES.
# The `|| true` matters: if auth_basic were missing the request would stream
# forever and curl would exit 28, killing the suite under `set -e` with an
# opaque timeout instead of naming the hole.
auth_code="$(curl -ksS -o /dev/null -w '%{http_code}' --max-time 5 \
    --resolve "authsse.local:$STREAM_HTTPS_PORT:127.0.0.1" "https://authsse.local:$STREAM_HTTPS_PORT/events" 2>/dev/null || true)"
[[ "$auth_code" == "401" ]] \
    || { printf 'FAIL: stream path on a basic-auth site returned %q without credentials, expected 401 — auth_basic is missing from the stream location\n' "$auth_code"; exit 1; }

# Belt and braces: no stream content may reach an unauthenticated client.
body="$(sse_read 2 --resolve "authsse.local:$STREAM_HTTPS_PORT:127.0.0.1" "https://authsse.local:$STREAM_HTTPS_PORT/events")"
printf '%s\n' "$body" | grep -q 'data: one' \
    && { printf 'FAIL: unauthenticated client received stream content from a basic-auth site\n'; exit 1; }

# ...and with credentials it must actually stream (proving the 401 above comes
# from auth, not from a broken location).
body="$(sse_read 2 -u streamuser:streampass \
    --resolve "authsse.local:$STREAM_HTTPS_PORT:127.0.0.1" "https://authsse.local:$STREAM_HTTPS_PORT/events")"
printf '%s\n' "$body" | grep -q 'data: one' \
    || { printf 'FAIL: authenticated stream did not deliver; got: %q\n' "$body"; exit 1; }

# 6. Config shape, in the existing style, alongside the behavioural assertions.
"${STREAM_COMPOSE[@]}" exec -T proxy sh -c \
    'grep -q "location \^~ /events" /etc/nginx/conf.d/nginx-auto-tls-proxy-sse.local.conf \
     && grep -q "proxy_buffering                    off" /etc/nginx/conf.d/nginx-auto-tls-proxy-sse.local.conf \
     && grep -q "proxy_read_timeout                 30s" /etc/nginx/conf.d/nginx-auto-tls-proxy-sse.local.conf' \
    || { printf 'FAIL: PROXY_STREAM_PATHS did not emit the expected location/buffering/timeout lines\n'; exit 1; }

# 7. Drift pin. The proxy body is duplicated between `location /` and the stream
#    location on purpose (proxy_pass legitimately differs), so pin the part that
#    must NOT diverge: the forwarded header set.
"${STREAM_COMPOSE[@]}" exec -T proxy sh -c '
conf=/etc/nginx/conf.d/nginx-auto-tls-proxy-sse.local.conf
a=$(awk "/^    location \/ \{/,/^    \}/" "$conf" | grep proxy_set_header | sort)
b=$(awk "/^    location \^~ \/events \{/,/^    \}/" "$conf" | grep proxy_set_header | sort)
[ -n "$a" ] || { echo "FAIL: could not read location / headers"; exit 1; }
[ "$a" = "$b" ] || { echo "FAIL: proxy_set_header sets have drifted apart"; printf "%s\n---\n%s\n" "$a" "$b"; exit 1; }
' || exit 1

# 9. Feature interaction: HTTP/3 + streaming + basic auth + IP allow list on one
#    site. Everything else in this suite tests these in isolation; this asserts
#    they compose. An unbuffered SSE event must arrive over HTTP/3, through a
#    location carrying auth_basic, on a server block with an allow list.
"${STREAM_COMPOSE[@]}" exec -T h3client curl -V | grep -q 'HTTP3' \
    || { printf 'FAIL: h3client curl has no HTTP3 support; the h3 assertions would be meaningless\n'; exit 1; }
h3_stream="$("${STREAM_COMPOSE[@]}" exec -T h3client sh -c \
    'curl -ksS --http3-only -N -m 3 -u streamuser:streampass \
     --connect-to authsse.local:443:proxy:443 https://authsse.local/events 2>/dev/null' || true)"
printf '%s\n' "$h3_stream" | grep -q 'data: one' \
    || { printf 'FAIL: SSE did not stream over HTTP/3 with basic auth and an allow list; got: %q\n' "$h3_stream"; exit 1; }

#    ...and the same request without credentials is still refused over HTTP/3.
h3_401="$("${STREAM_COMPOSE[@]}" exec -T h3client sh -c \
    'curl -ksS --http3-only -o /dev/null -w "%{http_code}" -m 5 \
     --connect-to authsse.local:443:proxy:443 https://authsse.local/events 2>/dev/null' || true)"
[[ "$h3_401" == "401" ]] \
    || { printf 'FAIL: unauthenticated HTTP/3 stream request returned %q, expected 401\n' "$h3_401"; exit 1; }

"${STREAM_COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true


# --- HTTP3_SITES + STRICT_SNI: live HTTP/3 (own compose substack) ---
# HTTP/3 assertions run from the h3client sidecar (tests/h3client, a Debian
# curl built with HTTP3). The image's own curl cannot be used: Alpine's curl is
# built without HTTP/3 as of 8.21, and the host's curl frequently lacks it too
# (macOS, most Linux distro builds). Probing over the compose network also
# means the test needs no published UDP port.
H3_HTTPS_PORT="${H3_HTTPS_PORT:-18445}"
H3_ALT_PORT="${H3_ALT_PORT:-18446}"
H3_COMPOSE_FILE="$TMP_DIR/docker-compose-h3.yaml"

cat > "$H3_COMPOSE_FILE" <<EOF
services:
  proxy:
    build:
      context: "$ROOT_DIR/nginx-auto-tls-proxy"
    ports:
      - "127.0.0.1:$H3_HTTPS_PORT:443"
      - "127.0.0.1:$H3_ALT_PORT:4444"
    volumes:
      - "$TMP_DIR/ssl-h3:/ssl"
    environment:
      STATIC_SITES: "h3.local,alt.local,plain.local"
      HTTPS_PORT_OVERRIDE: "alt.local:4444"
      HTTP3_SITES: "h3.local,alt.local"
      LETSENCRYPT_EMAIL: ""
  h3client:
    build:
      context: "$ROOT_DIR/tests/h3client"
EOF

H3_PROJECT="$(basename "$TMP_DIR" | tr -cd '[:alnum:]' | tr '[:upper:]' '[:lower:]')h3"
if command -v docker-compose >/dev/null 2>&1; then
    H3_COMPOSE=(docker-compose -p "$H3_PROJECT" -f "$H3_COMPOSE_FILE")
else
    H3_COMPOSE=(docker compose -p "$H3_PROJECT" -f "$H3_COMPOSE_FILE")
fi

"${H3_COMPOSE[@]}" up -d --build

for _ in $(seq 1 30); do
    if "${H3_COMPOSE[@]}" exec -T proxy /usr/local/bin/healthcheck.sh >/dev/null 2>&1; then
        break
    fi
    sleep 1
done
"${H3_COMPOSE[@]}" exec -T proxy /usr/local/bin/healthcheck.sh

# The sidecar's curl must actually support HTTP/3, or every assertion below
# would "pass" as a false negative.
"${H3_COMPOSE[@]}" exec -T h3client curl -V | grep -q 'HTTP3' \
    || { printf 'FAIL: h3client curl has no HTTP3 support; the h3 assertions would be meaningless\n'; exit 1; }

# How many of N forced-h3 attempts succeed. Repeated rather than single-shot:
# QUIC without `reuseport` fails intermittently rather than outright, and a
# one-attempt test would mostly pass while the config was broken.
h3_ok() {
    local host="$1" port="$2" tries="${3:-3}"
    "${H3_COMPOSE[@]}" exec -T h3client sh -c "
        ok=0
        for i in \$(seq 1 $tries); do
            c=\$(curl -ksS --http3-only -m 6 -o /dev/null -w '%{http_code}' \
                 --connect-to $host:$port:proxy:$port https://$host:$port/ 2>/dev/null)
            [ \"\$c\" = 200 ] && ok=\$((ok+1))
        done
        printf '%s' \"\$ok\"" 2>/dev/null | tr -d '\r'
}

# 1. HTTP/3 is actually negotiated, on 443 and on an HTTPS_PORT_OVERRIDE port.
[[ "$(h3_ok h3.local 443)" == "3" ]] \
    || { printf 'FAIL: h3.local did not serve HTTP/3 on 443 (got %s/3)\n' "$(h3_ok h3.local 443)"; exit 1; }
[[ "$(h3_ok alt.local 4444)" == "3" ]] \
    || { printf 'FAIL: alt.local did not serve HTTP/3 on its override port 4444\n'; exit 1; }

# 2. A site not listed in HTTP3_SITES has no QUIC listener at all.
[[ "$(h3_ok plain.local 443 2)" == "0" ]] \
    || { printf 'FAIL: plain.local answered HTTP/3 but is not in HTTP3_SITES\n'; exit 1; }

# 3. STRICT_SNI (default): unknown SNI is refused over HTTP/3 on every port,
#    matching the TCP behaviour rather than leaking the first site.
[[ "$(h3_ok zz.local 443 2)" == "0" ]] \
    || { printf 'FAIL: unknown SNI was served over HTTP/3 on 443\n'; exit 1; }
[[ "$(h3_ok zz.local 4444 2)" == "0" ]] \
    || { printf 'FAIL: unknown SNI was served over HTTP/3 on 4444\n'; exit 1; }

# 4. STRICT_SNI on the TCP side: a bare-IP request to an override port used to
#    be served by whichever site sorted first. It must now be refused.
bare_code="$(curl -ksS -m 5 -o /dev/null -w '%{http_code}' "https://127.0.0.1:$H3_ALT_PORT/" 2>/dev/null || true)"
[[ "$bare_code" != "200" ]] \
    || { printf 'FAIL: bare-IP request to an override port returned 200; STRICT_SNI did not take effect\n'; exit 1; }

# 5. Alt-Svc is what makes a browser upgrade, and it must carry the site's real
#    port. Absent entirely on a site without HTTP/3.
alt_443="$(curl -ksSI -m 5 --resolve "h3.local:$H3_HTTPS_PORT:127.0.0.1" "https://h3.local:$H3_HTTPS_PORT/" 2>/dev/null | tr -d '\r' | grep -i '^alt-svc:' || true)"
printf '%s' "$alt_443" | grep -q 'h3=":443"' \
    || { printf 'FAIL: Alt-Svc missing or wrong on h3.local, got: %q\n' "$alt_443"; exit 1; }
alt_4444="$(curl -ksSI -m 5 --resolve "alt.local:$H3_ALT_PORT:127.0.0.1" "https://alt.local:$H3_ALT_PORT/" 2>/dev/null | tr -d '\r' | grep -i '^alt-svc:' || true)"
printf '%s' "$alt_4444" | grep -q 'h3=":4444"' \
    || { printf 'FAIL: Alt-Svc on an override-port site must advertise :4444, got: %q\n' "$alt_4444"; exit 1; }
alt_plain="$(curl -ksSI -m 5 --resolve "plain.local:$H3_HTTPS_PORT:127.0.0.1" "https://plain.local:$H3_HTTPS_PORT/" 2>/dev/null | tr -d '\r' | grep -ci '^alt-svc:' || true)"
[[ "$alt_plain" == "0" ]] \
    || { printf 'FAIL: a site without HTTP/3 must not advertise Alt-Svc\n'; exit 1; }

# 6. HTTP/2 is untouched for a site that has no HTTP/3.
plain_code="$(curl -ksS -m 5 -o /dev/null -w '%{http_code}' --resolve "plain.local:$H3_HTTPS_PORT:127.0.0.1" "https://plain.local:$H3_HTTPS_PORT/")"
[[ "$plain_code" == "200" ]] \
    || { printf 'FAIL: plain.local over HTTPS returned %s, expected 200\n' "$plain_code"; exit 1; }

# 7. Exactly one `reuseport` per port. nginx refuses to start with two, and with
#    none QUIC fails intermittently -- so pin the invariant rather than trusting
#    that a passing run means it is right.
"${H3_COMPOSE[@]}" exec -T proxy sh -c '
dupes=$(grep -ho "listen [0-9]* quic reuseport" /etc/nginx/conf.d/*.conf | sort | uniq -c | awk "\$1 != 1")
[ -z "$dupes" ] || { echo "FAIL: reuseport is not exactly once per port:"; echo "$dupes"; exit 1; }
for p in 443 4444; do
    n=$(grep -ho "listen $p quic reuseport" /etc/nginx/conf.d/*.conf | wc -l | tr -d " ")
    [ "$n" = "1" ] || { echo "FAIL: port $p has $n reuseport listeners, expected exactly 1"; exit 1; }
done' || exit 1

# 8. The UDP listener is actually bound on each HTTP/3 port.
"${H3_COMPOSE[@]}" exec -T proxy sh -c '
for p in 443 4444; do
    netstat -lun 2>/dev/null | grep -q ":$p " || { echo "FAIL: no UDP listener on port $p"; exit 1; }
done' || exit 1

"${H3_COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true

# --- HTTPS_PORT_OVERRIDE config generation (DRY_RUN) ---
port_check() {
    docker run --rm \
        -e STATIC_SITES="normal.local,alt.local" \
        -e PROXY_SITES="proxy.local:http://backend:3000/" \
        -e SITE_REDIRECTS="redir.local:alt.local" \
        -e HTTPS_PORT_OVERRIDE="alt.local:4444,proxy.local:5555,redir.local:6666" \
        -e DRY_RUN=1 \
        --entrypoint bash "$PORT_IMG" -c "$1"
}

port_check '
/entrypoint.sh >/dev/null 2>&1
grep -q "listen 443 ssl" /etc/nginx/conf.d/nginx-auto-tls-proxy-normal.local.conf \
    || { echo "FAIL: normal.local should listen on 443"; exit 1; }
grep -q "listen 4444 ssl" /etc/nginx/conf.d/nginx-auto-tls-proxy-alt.local.conf \
    || { echo "FAIL: alt.local should listen on 4444"; exit 1; }
grep -q "listen 5555 ssl" /etc/nginx/conf.d/nginx-auto-tls-proxy-proxy.local.conf \
    || { echo "FAIL: proxy.local should listen on 5555"; exit 1; }
grep -q "listen 6666 ssl" /etc/nginx/conf.d/nginx-auto-tls-proxy-redir.local.conf \
    || { echo "FAIL: redir.local should listen on 6666"; exit 1; }
grep -q "return 302 https://normal.local\$request_uri" /etc/nginx/conf.d/nginx-auto-tls-proxy-normal.local.conf \
    || { echo "FAIL: normal.local HTTP redirect should not include port"; exit 1; }
grep -q "return 302 https://alt.local:4444\$request_uri" /etc/nginx/conf.d/nginx-auto-tls-proxy-alt.local.conf \
    || { echo "FAIL: alt.local HTTP redirect should include :4444"; exit 1; }
grep -q "return 302 https://alt.local:4444/" /etc/nginx/conf.d/nginx-auto-tls-proxy-redir.local.conf \
    || { echo "FAIL: redir.local should redirect to alt.local:4444"; exit 1; }
grep -q "listen 443 ssl default_server" /etc/nginx/conf.d/nginx-auto-tls-proxy-00-default.conf \
    || { echo "FAIL: 443 default_server should exist when a site uses 443"; exit 1; }
! grep -q "listen 443 ssl" /etc/nginx/conf.d/nginx-auto-tls-proxy-alt.local.conf \
    || { echo "FAIL: alt.local should NOT listen on 443"; exit 1; }
'

# All sites on custom ports — no 443 catch-all.
docker run --rm \
    -e STATIC_SITES="a.local" \
    -e HTTPS_PORT_OVERRIDE="a.local:4444" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh >/dev/null 2>&1
! grep -q "listen 443" /etc/nginx/conf.d/nginx-auto-tls-proxy-00-default.conf \
    || { echo "FAIL: 443 catch-all should be omitted when no site uses 443"; exit 1; }
'

# --- SITE_REWRITES config generation & validation (DRY_RUN) ---
# Positive: a rule written against an ALIAS lands on the owner's server block,
# and the optional `break` flag is honored.
docker run --rm \
    -e STATIC_SITES="a.local" \
    -e SITE_ALIASES="a.local:www.a.local" \
    -e SITE_REWRITES=$'www.a.local ^/x$ /y.html break' \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh >/dev/null 2>&1
grep -q "rewrite \"\^/x\$\" \"/y.html\" break;" /etc/nginx/conf.d/nginx-auto-tls-proxy-a.local.conf \
    || { echo "FAIL: alias rewrite should land on owner block with break flag"; exit 1; }
'

# Negative: replacement without a leading slash (would become an external 302).
docker run --rm \
    -e STATIC_SITES="a.local" \
    -e SITE_REWRITES=$'a.local ^/x$ http://evil.example/' \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected non-path replacement"; exit 1; }
true
' | grep -q 'replacement must be a path starting' \
    || { printf 'FAIL: should reject SITE_REWRITES replacement without leading slash\n'; exit 1; }

# Negative: rewrites are not allowed on proxy sites.
docker run --rm \
    -e PROXY_SITES="p.local:http://backend:3000/" \
    -e SITE_REWRITES=$'p.local ^/x$ /y' \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected rewrite on proxy site"; exit 1; }
true
' | grep -q 'only valid for static or static-php sites' \
    || { printf 'FAIL: should reject SITE_REWRITES on a proxy site\n'; exit 1; }

# Negative: rewrite host that is not a configured site/alias.
docker run --rm \
    -e STATIC_SITES="a.local" \
    -e SITE_REWRITES=$'nope.local ^/x$ /y' \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected unknown rewrite host"; exit 1; }
true
' | grep -q 'must be a configured site or alias' \
    || { printf 'FAIL: should reject SITE_REWRITES for an unknown host\n'; exit 1; }

# --- Multi-line list values (DRY_RUN) ---
# Whitespace and line breaks around ',', ';' and ':' are ignored, so a value
# spread over lines generates exactly the config of its one-line form. Only
# the first ':' of a PROXY_SITES entry separates; the URL keeps its own.
docker run --rm \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
gen() {
    env "$@" /entrypoint.sh >/dev/null 2>&1 || { echo "FAIL: entrypoint rejected: $*"; exit 1; }
    cat /etc/nginx/conf.d/*.conf /etc/nginx/site-conf.d/*.conf 2>/dev/null | sha256sum
    rm -f /etc/nginx/conf.d/nginx-auto-tls-proxy-* /etc/nginx/site-conf.d/*
}
one="$(gen STATIC_SITES=a.local,b.local \
    PROXY_SITES=p.local:http://127.0.0.1:3000/ \
    SITE_REDIRECTS=r.local:a.local:deep \
    SITE_ALLOWED_IPS="a.local:10.0.0.0/8,[2001:db8::/32];b.local:192.168.0.0/16")" || { echo "$one"; exit 1; }
multi="$(gen STATIC_SITES="
    a.local ,
    b.local
" PROXY_SITES="
    p.local :
        http://127.0.0.1:3000/
" SITE_REDIRECTS="
    r.local : a.local :
        deep
" SITE_ALLOWED_IPS="
    a.local :
        10.0.0.0/8 ,
        [2001:db8::/32] ;
    b.local : 192.168.0.0/16
")" || { echo "$multi"; exit 1; }
[ "$one" = "$multi" ] || { echo "FAIL: multi-line list values generate a different config"; exit 1; }
'

# Negative: a line break is not a separator; a missing comma is an error, not
# a silently dropped site.
docker run --rm \
    -e PROXY_SITES=$'a.local:http://127.0.0.1:3000/\nb.local:http://127.0.0.1:3001/' \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected a missing comma"; exit 1; }
true
' | grep -q 'Invalid upstream URL for a.local in PROXY_SITES' \
    || { printf 'FAIL: should reject PROXY_SITES entries on separate lines without a comma\n'; exit 1; }

# --- Whitespace around single-value settings (DRY_RUN) ---
# Every setting is trimmed before use, line breaks included: spaced values
# generate the config of their bare form, and DRY_RUN=" 1" still means dry run
# (`timeout` stops the entrypoint if it starts nginx instead).
docker run --rm \
    -e DRY_RUN=$' 1\n' \
    --entrypoint bash "$PORT_IMG" -c '
gen() {
    timeout 30 env "$@" /entrypoint.sh >/tmp/log 2>&1
    grep -q "ERROR" /tmp/log && { echo "FAIL: entrypoint rejected: $*"; cat /tmp/log; exit 1; }
    grep -q "DRY_RUN=1 set" /tmp/log || { echo "FAIL: DRY_RUN with surrounding whitespace was not honoured: $*"; exit 1; }
    cat /etc/nginx/nginx.conf /etc/nginx/conf.d/*.conf 2>/dev/null | sha256sum
    rm -f /etc/nginx/conf.d/nginx-auto-tls-proxy-*
}
bare="$(gen STATIC_SITES=a.local DEFAULT_SITE=a.local HSTS_MAX_AGE=31536000 \
    CLIENT_MAX_BODY_SIZE=32m PROXY_READ_TIMEOUT=90s STRICT_SNI=0 \
    REAL_IP_FROM=10.0.0.0/8 REAL_IP_HEADER=X-Real-IP)" || { echo "$bare"; exit 1; }
spaced="$(gen STATIC_SITES=" a.local " DEFAULT_SITE=" a.local" HSTS_MAX_AGE=" 31536000 " \
    CLIENT_MAX_BODY_SIZE="32m
" PROXY_READ_TIMEOUT="	90s" STRICT_SNI=" 0" \
    REAL_IP_FROM=" 10.0.0.0/8" REAL_IP_HEADER="X-Real-IP ")" || { echo "$spaced"; exit 1; }
[ "$bare" = "$spaced" ] || { echo "FAIL: settings with surrounding whitespace generate a different config"; exit 1; }
' || { printf 'FAIL: whitespace around single-value settings\n'; exit 1; }

# An on/off switch set to anything but 0 or 1 still means off, but now says so.
switch_log="$(docker run --rm \
    -e STATIC_SITES="a.local" \
    -e LETSENCRYPT_DISABLE=true \
    -e DRY_RUN=1 \
    "$PORT_IMG" 2>&1)" || true
grep -q 'LETSENCRYPT_DISABLE=true is treated as 0 (off)' <<< "$switch_log" \
    || { printf 'FAIL: LETSENCRYPT_DISABLE=true should warn that it is treated as 0\n'; exit 1; }

# --- Long hostnames and many sites (DRY_RUN) ---
# Up to 1.1.0 nginx refused to start with long hostnames: upstream variables
# were named after the site ($upstream_<host> from 38 characters, stream
# $backend_<host> from 39) and overflowed the 64-byte variables hash buckets,
# server names from 47 characters overflowed server_names_hash, and names over
# 64 characters made openssl reject the self-signed certificate's CN. About 20
# proxy sites also made nginx warn about the variables hash. Any valid hostname
# (up to 253 characters) must now work for every site type and alias.
label63="$(printf 'a%.0s' $(seq 63))"
max_host="$label63.$label63.$label63.$(printf 'b%.0s' $(seq 61))"
long_host="a-rather-long-service-name.staging-environment.example-company.local"
[ "${#max_host}" -eq 253 ] || { printf 'FAIL: test setup, max_host is %s characters\n' "${#max_host}"; exit 1; }
many_sites=""
for i in $(seq 100); do
    many_sites+="service-$i.dev01.example-company.local:http://svc$i:8080/,"
done
long_log="$(docker run --rm \
    -e STATIC_SITES="$max_host,static-$long_host" \
    -e PROXY_SITES="$long_host:http://backend:8080/,$many_sites" \
    -e SITE_ALIASES="$long_host:alias-$long_host" \
    -e SITE_REDIRECTS="old-$long_host:$long_host:deep" \
    -e TLS_TERMINATOR_PROXY="tls-$long_host:4343:backend:5432" \
    -e PROXY_STREAM_PATHS="$long_host:/events" \
    -e DRY_RUN=1 \
    "$PORT_IMG" 2>&1)" \
    || { printf 'FAIL: long hostnames or 100 proxy sites stopped the container\n%s\n' "$long_log"; exit 1; }
grep -q 'could not build' <<< "$long_log" \
    && { printf 'FAIL: nginx warned about a hash size\n%s\n' "$long_log"; exit 1; }
grep -q 'DRY_RUN=1 set' <<< "$long_log" \
    || { printf 'FAIL: long-hostname dry run did not complete\n%s\n' "$long_log"; exit 1; }

# --- robots.txt precedence and validation (DRY_RUN) ---
# A site in both lists is denied, except an explicit ALLOW entry beats
# DENY='*'; '*' skips TLS terminators; naming one, an unknown host, or '*'
# mixed with names is an error.
robots_plan() {
    docker run --rm -e DRY_RUN=1 \
        -e STATIC_SITES="a.local,b.local" \
        -e TLS_TERMINATOR_PROXY="t.local:4343:backend:5432" \
        "$@" "$PORT_IMG" 2>&1
}
robots_expect() {
    local plan="$1" site="$2" want="$3" got
    got="$(grep -oE "  $site mode=.*" <<< "$plan" | grep -oE 'robots=[a-z]+' || true)"
    [ "$got" = "$want" ] \
        || { printf 'FAIL: %s should have %s, got %s\n%s\n' "$site" "${want:-no robots}" "${got:-no robots}" "$plan"; exit 1; }
}
plan="$(robots_plan -e ROBOTS_TXT_DENY_HOSTS="a.local" -e ROBOTS_TXT_ALLOW_HOSTS="a.local,b.local")"
robots_expect "$plan" a.local robots=deny
robots_expect "$plan" b.local robots=allow
plan="$(robots_plan -e ROBOTS_TXT_DENY_HOSTS="*" -e ROBOTS_TXT_ALLOW_HOSTS="*")"
robots_expect "$plan" a.local robots=deny
robots_expect "$plan" t.local ""
plan="$(robots_plan -e ROBOTS_TXT_DENY_HOSTS="b.local" -e ROBOTS_TXT_ALLOW_HOSTS="*")"
robots_expect "$plan" a.local robots=allow
robots_expect "$plan" b.local robots=deny
plan="$(robots_plan -e ROBOTS_TXT_DENY_HOSTS="*" -e ROBOTS_TXT_ALLOW_HOSTS="b.local")"
robots_expect "$plan" a.local robots=deny
robots_expect "$plan" b.local robots=allow
plan="$(robots_plan)"
robots_expect "$plan" a.local ""
grep -q "cannot be combined with other entries" <<< "$(robots_plan -e ROBOTS_TXT_DENY_HOSTS="*,a.local")" \
    || { printf 'FAIL: ROBOTS_TXT_DENY_HOSTS should reject * mixed with names\n'; exit 1; }
grep -q "ROBOTS_TXT_ALLOW_HOSTS host must be a configured site or alias" <<< "$(robots_plan -e ROBOTS_TXT_ALLOW_HOSTS="nope.local")" \
    || { printf 'FAIL: ROBOTS_TXT_ALLOW_HOSTS should reject an unknown host\n'; exit 1; }
grep -q "cannot be used with TLS_TERMINATOR_PROXY site" <<< "$(robots_plan -e ROBOTS_TXT_DENY_HOSTS="t.local")" \
    || { printf 'FAIL: ROBOTS_TXT_DENY_HOSTS should reject a TLS terminator site\n'; exit 1; }

# --- SITE_ALLOWED_IPS config generation & validation (DRY_RUN) ---
# Positive: a rule written against an ALIAS lands on the owner's HTTPS block,
# IPv6 brackets are stripped, and the list is closed with `deny all;`.
docker run --rm \
    -e STATIC_SITES="a.local" \
    -e SITE_ALIASES="a.local:www.a.local" \
    -e SITE_ALLOWED_IPS="www.a.local:10.1.2.0/24,[2001:db8::1]" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh >/dev/null 2>&1
grep -q "allow 10.1.2.0/24;" /etc/nginx/conf.d/nginx-auto-tls-proxy-a.local.conf \
    || { echo "FAIL: alias allow rule should land on owner block"; exit 1; }
grep -q "allow 2001:db8::1;" /etc/nginx/conf.d/nginx-auto-tls-proxy-a.local.conf \
    || { echo "FAIL: bracketed IPv6 should be emitted without brackets"; exit 1; }
grep -q "deny all;" /etc/nginx/conf.d/nginx-auto-tls-proxy-a.local.conf \
    || { echo "FAIL: allow list should be closed with deny all"; exit 1; }
'

# Negative: invalid IP/CIDR is rejected.
docker run --rm \
    -e STATIC_SITES="a.local" \
    -e SITE_ALLOWED_IPS="a.local:10.0.0.0/33" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected invalid CIDR"; exit 1; }
true
' | grep -q 'Invalid IP/CIDR in SITE_ALLOWED_IPS' \
    || { printf 'FAIL: should reject an out-of-range CIDR in SITE_ALLOWED_IPS\n'; exit 1; }

# Negative: a group started after a comma instead of a semicolon gets a hint
# about the separator, not the generic IPv6 one.
groups_log="$(docker run --rm \
    -e STATIC_SITES="a.local,b.local" \
    -e SITE_ALLOWED_IPS="a.local:10.0.0.1, b.local:10.0.0.2" \
    -e DRY_RUN=1 \
    "$PORT_IMG" 2>&1)" && { printf 'FAIL: should have rejected comma-separated SITE_ALLOWED_IPS groups\n'; exit 1; }
grep -q "groups are separated by ';', not ','" <<< "$groups_log" \
    || { printf 'FAIL: comma-separated SITE_ALLOWED_IPS groups should get the separator hint\n%s\n' "$groups_log"; exit 1; }

# Negative: unbracketed IPv6 is rejected (must be bracketed).
docker run --rm \
    -e STATIC_SITES="a.local" \
    -e SITE_ALLOWED_IPS="a.local:2001:db8::1" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected unbracketed IPv6"; exit 1; }
true
' | grep -q 'Invalid IP/CIDR in SITE_ALLOWED_IPS' \
    || { printf 'FAIL: should reject unbracketed IPv6 in SITE_ALLOWED_IPS\n'; exit 1; }

# Negative: a group with no host:ip colon (e.g. a bare IP) is rejected.
docker run --rm \
    -e STATIC_SITES="a.local" \
    -e SITE_ALLOWED_IPS="10.0.0.1" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected a group without host:ip"; exit 1; }
true
' | grep -q 'Malformed SITE_ALLOWED_IPS group' \
    || { printf 'FAIL: should reject a group without a host:ip in SITE_ALLOWED_IPS\n'; exit 1; }

# Negative: a host group with an empty IP list is rejected.
docker run --rm \
    -e STATIC_SITES="a.local" \
    -e SITE_ALLOWED_IPS="a.local:" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected an empty IP list"; exit 1; }
true
' | grep -q 'has no IP addresses' \
    || { printf 'FAIL: should reject a host group with no IPs in SITE_ALLOWED_IPS\n'; exit 1; }

# Negative: unknown host is rejected.
docker run --rm \
    -e STATIC_SITES="a.local" \
    -e SITE_ALLOWED_IPS="nope.local:10.0.0.1" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected unknown host"; exit 1; }
true
' | grep -q 'must be a configured site or alias' \
    || { printf 'FAIL: should reject SITE_ALLOWED_IPS for an unknown host\n'; exit 1; }

# Negative: SITE_ALLOWED_IPS is not allowed on a TLS-terminator site.
docker run --rm \
    -e TLS_TERMINATOR_PROXY="s.local:4343:backend:8080" \
    -e SITE_ALLOWED_IPS="s.local:10.0.0.1" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected allow list on TLS-terminator"; exit 1; }
true
' | grep -q 'cannot be used with TLS_TERMINATOR_PROXY' \
    || { printf 'FAIL: should reject SITE_ALLOWED_IPS on a TLS_TERMINATOR_PROXY site\n'; exit 1; }

# --- TLS_TERMINATOR_PROXY config generation (DRY_RUN) ---
# Basic stream config: correct listen port, variable proxy_pass, HTTP ACME block, no HTTPS in conf.d
docker run --rm \
    -e STATIC_SITES="normal.local" \
    -e TLS_TERMINATOR_PROXY="stream.local:4343:backend:8080,stream2.local:5555:backend2:9090:proxy_protocol" \
    -e SITE_ALIASES="stream.local:www.stream.local" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh >/dev/null 2>&1
grep -q "listen 4343 ssl" /etc/nginx/stream.d/nginx-auto-tls-proxy-stream.local.conf \
    || { echo "FAIL: stream.local should listen on 4343 in stream.d"; exit 1; }
grep -q "proxy_pass \$natp_backend;" /etc/nginx/stream.d/nginx-auto-tls-proxy-stream.local.conf \
    || { echo "FAIL: stream.local should use variable proxy_pass"; exit 1; }
grep -q "ssl_protocols" /etc/nginx/stream.d/nginx-auto-tls-proxy-stream.local.conf \
    || { echo "FAIL: stream config should include ssl_protocols"; exit 1; }
grep -q "listen 80" /etc/nginx/conf.d/nginx-auto-tls-proxy-stream.local.conf \
    || { echo "FAIL: stream.local should have HTTP block for ACME"; exit 1; }
grep -q "return 302 https://stream.local:4343\$request_uri" /etc/nginx/conf.d/nginx-auto-tls-proxy-stream.local.conf \
    || { echo "FAIL: stream.local HTTP redirect should include :4343"; exit 1; }
grep -q "server_name stream.local www.stream.local" /etc/nginx/conf.d/nginx-auto-tls-proxy-stream.local.conf \
    || { echo "FAIL: stream.local HTTP block should include alias"; exit 1; }
! grep -q "listen 4343 ssl" /etc/nginx/conf.d/nginx-auto-tls-proxy-stream.local.conf \
    || { echo "FAIL: stream.local should NOT have HTTPS block in conf.d"; exit 1; }
grep -q "proxy_protocol on" /etc/nginx/stream.d/nginx-auto-tls-proxy-stream2.local.conf \
    || { echo "FAIL: stream2.local should have proxy_protocol on"; exit 1; }
'

# Duplicate stream port rejection
docker run --rm \
    -e TLS_TERMINATOR_PROXY="a.local:4343:b1:80,b.local:4343:b2:80" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected duplicate stream ports"; exit 1; }
true
' | grep -q 'stream cannot share ports via SNI' \
    || { printf 'FAIL: should reject duplicate stream ports\n'; exit 1; }

# Port conflict with HTTPS_PORT_OVERRIDE
docker run --rm \
    -e STATIC_SITES="a.local" \
    -e HTTPS_PORT_OVERRIDE="a.local:4444" \
    -e TLS_TERMINATOR_PROXY="b.local:4444:bg:80" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected conflicting ports"; exit 1; }
true
' | grep -q 'conflicts with HTTPS_PORT_OVERRIDE' \
    || { printf 'FAIL: should reject stream port conflicting with HTTPS_PORT_OVERRIDE\n'; exit 1; }


# --- PROXY_STREAM_PATHS config generation & validation (DRY_RUN) ---
# Positive: an entry written against an ALIAS lands on the owner's block, the
# timeout defaults to 10m, basic auth is repeated into the stream location, and
# the server-scope allow list still covers it.
docker run --rm \
    -e PROXY_SITES="p.local:http://backend:3000/" \
    -e SITE_ALIASES="p.local:www.p.local" \
    -e BASIC_AUTH_FILES="p.local:/run/secrets/x.htpasswd" \
    -e SITE_ALLOWED_IPS="p.local:10.0.0.0/8" \
    -e PROXY_STREAM_PATHS="www.p.local:/events" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh >/dev/null 2>&1
conf=/etc/nginx/conf.d/nginx-auto-tls-proxy-p.local.conf
grep -q "location \^~ /events" "$conf" \
    || { echo "FAIL: alias-targeted stream path should land on the owner block"; exit 1; }
grep -q "proxy_read_timeout                 10m" "$conf" \
    || { echo "FAIL: stream timeout should default to 10m"; exit 1; }
[ "$(grep -c "auth_basic_user_file" "$conf")" = "2" ] \
    || { echo "FAIL: auth_basic must be repeated in the stream location"; exit 1; }
grep -q "proxy_cache                        off" "$conf" \
    || { echo "FAIL: stream location should disable proxy_cache"; exit 1; }
grep -q "gzip                               off" "$conf" \
    || { echo "FAIL: stream location should disable gzip"; exit 1; }
'

# Byte-shape guarantee: with the variable unset, nothing about the generated
# config changes. This is the cheap permanent guard that mainstream output is
# untouched by the feature existing.
docker run --rm \
    -e STATIC_SITES="a.local" \
    -e PROXY_SITES="p.local:http://backend:3000/" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh >/dev/null 2>&1
! grep -rq "proxy_buffering" /etc/nginx/conf.d/ \
    || { echo "FAIL: proxy_buffering emitted without PROXY_STREAM_PATHS"; exit 1; }
! grep -rq "location \^~" /etc/nginx/conf.d/ \
    || { echo "FAIL: prefix location emitted without PROXY_STREAM_PATHS"; exit 1; }
'

# Negative: only proxy sites may carry stream paths.
docker run --rm \
    -e STATIC_SITES="a.local" \
    -e PROXY_STREAM_PATHS="a.local:/events" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected stream path on a static site"; exit 1; }
true
' | grep -q 'only valid for PROXY_SITES' \
    || { printf 'FAIL: should reject PROXY_STREAM_PATHS on a static site\n'; exit 1; }

# Negative: TLS-terminator sites have no HTTP layer at all.
docker run --rm \
    -e TLS_TERMINATOR_PROXY="s.local:4343:backend:8080" \
    -e PROXY_STREAM_PATHS="s.local:/events" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected stream path on TLS-terminator"; exit 1; }
true
' | grep -q 'only valid for PROXY_SITES' \
    || { printf 'FAIL: should reject PROXY_STREAM_PATHS on a TLS_TERMINATOR_PROXY site\n'; exit 1; }

# Negative: unknown host.
docker run --rm \
    -e PROXY_SITES="p.local:http://backend:3000/" \
    -e PROXY_STREAM_PATHS="nope.local:/events" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected unknown host"; exit 1; }
true
' | grep -q 'must be a configured site or alias' \
    || { printf 'FAIL: should reject PROXY_STREAM_PATHS for an unknown host\n'; exit 1; }

# Negative: "/" collides with location / and nginx would refuse to start.
docker run --rm \
    -e PROXY_SITES="p.local:http://backend:3000/" \
    -e PROXY_STREAM_PATHS="p.local:/" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected / as a stream path"; exit 1; }
true
' | grep -q "must be more specific than '/'" \
    || { printf 'FAIL: should reject / as a PROXY_STREAM_PATHS path\n'; exit 1; }

# Negative: two entries for the same prefix on one server block.
docker run --rm \
    -e PROXY_SITES="p.local:http://backend:3000/" \
    -e SITE_ALIASES="p.local:www.p.local" \
    -e PROXY_STREAM_PATHS="p.local:/events,www.p.local:/events" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected duplicate stream paths"; exit 1; }
true
' | grep -q 'Duplicate PROXY_STREAM_PATHS path' \
    || { printf 'FAIL: should reject duplicate PROXY_STREAM_PATHS prefixes on one site\n'; exit 1; }

# Negative: malformed timeout.
docker run --rm \
    -e PROXY_SITES="p.local:http://backend:3000/" \
    -e PROXY_STREAM_PATHS="p.local:/events:5x" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected a bad timeout"; exit 1; }
true
' | grep -q 'timeout must look like' \
    || { printf 'FAIL: should reject a malformed PROXY_STREAM_PATHS timeout\n'; exit 1; }

# Negative: PROXY_RESOLVER=default with a path-carrying upstream cannot be
# reproduced inside a prefix location, so it is refused rather than mis-routed.
docker run --rm \
    -e PROXY_SITES="p.local:http://backend:3000/api/" \
    -e PROXY_RESOLVER=default \
    -e PROXY_STREAM_PATHS="p.local:/events" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected default resolver + path upstream"; exit 1; }
true
' | grep -q 'needs a resolver' \
    || { printf 'FAIL: should reject PROXY_STREAM_PATHS with PROXY_RESOLVER=default and a path-carrying upstream\n'; exit 1; }

# Positive counterpart: the same resolver mode with a root upstream is fine and
# emits a URI-less proxy_pass, which forwards the client URI untouched.
docker run --rm \
    -e PROXY_SITES="p.local:http://backend:3000/" \
    -e PROXY_RESOLVER=default \
    -e PROXY_STREAM_PATHS="p.local:/events" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh >/dev/null 2>&1
conf=/etc/nginx/conf.d/nginx-auto-tls-proxy-p.local.conf
awk "/^    location \^~ \/events \{/,/^    \}/" "$conf" | grep -q "proxy_pass http://backend:3000;" \
    || { echo "FAIL: resolver-less stream location should use a URI-less proxy_pass"; exit 1; }
'


# --- HTTP3_SITES / STRICT_SNI config generation & validation (DRY_RUN) ---
# Positive: '*' enables every eligible site, skipping TLS-terminator silently,
# and an alias-targeted entry lands on the owner block.
docker run --rm \
    -e STATIC_SITES="a.local" \
    -e SITE_ALIASES="a.local:www.a.local" \
    -e TLS_TERMINATOR_PROXY="s.local:4343:backend:8080" \
    -e HTTP3_SITES="*" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh >/dev/null 2>&1
grep -q "listen 443 quic;" /etc/nginx/conf.d/nginx-auto-tls-proxy-a.local.conf \
    || { echo "FAIL: * should enable HTTP/3 on a.local"; exit 1; }
grep -q "http3 on;" /etc/nginx/conf.d/nginx-auto-tls-proxy-a.local.conf \
    || { echo "FAIL: http3 directive missing"; exit 1; }
grep -q "add_header Alt-Svc .h3=\":443\"" /etc/nginx/conf.d/nginx-auto-tls-proxy-a.local.conf \
    || { echo "FAIL: Alt-Svc missing on an HTTP/3 site"; exit 1; }
! grep -q "quic" /etc/nginx/conf.d/nginx-auto-tls-proxy-s.local.conf \
    || { echo "FAIL: * must skip TLS-terminator sites"; exit 1; }
grep -q "listen 443 quic reuseport default_server;" /etc/nginx/conf.d/nginx-auto-tls-proxy-00-default.conf \
    || { echo "FAIL: the catch-all should own reuseport for port 443"; exit 1; }
'

# An alias may be used to enable the owning site.
docker run --rm \
    -e STATIC_SITES="a.local" -e SITE_ALIASES="a.local:www.a.local" \
    -e HTTP3_SITES="www.a.local" -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh >/dev/null 2>&1
grep -q "listen 443 quic;" /etc/nginx/conf.d/nginx-auto-tls-proxy-a.local.conf \
    || { echo "FAIL: alias-targeted HTTP3_SITES should enable the owner block"; exit 1; }
'

# Byte-shape guarantee: neither an unset nor an empty HTTP3_SITES emits any
# HTTP/3 config. An empty value must behave exactly like the absent variable.
h3_absent_check='
/entrypoint.sh >/dev/null 2>&1
! grep -rq "quic" /etc/nginx/conf.d/ || { echo "FAIL: quic emitted without HTTP3_SITES"; exit 1; }
! grep -rq "http3" /etc/nginx/conf.d/ || { echo "FAIL: http3 emitted without HTTP3_SITES"; exit 1; }
! grep -rq "Alt-Svc" /etc/nginx/conf.d/ || { echo "FAIL: Alt-Svc emitted without HTTP3_SITES"; exit 1; }
'
docker run --rm \
    -e STATIC_SITES="a.local" -e PROXY_SITES="p.local:http://backend:3000/" \
    -e DRY_RUN=1 --entrypoint bash "$PORT_IMG" -c "$h3_absent_check"
docker run --rm \
    -e STATIC_SITES="a.local" -e PROXY_SITES="p.local:http://backend:3000/" \
    -e HTTP3_SITES="" -e DRY_RUN=1 --entrypoint bash "$PORT_IMG" -c "$h3_absent_check"

# STRICT_SNI defaults to 1: every HTTPS port in use gets a rejecting catch-all.
docker run --rm \
    -e STATIC_SITES="a.local,b.local" -e HTTPS_PORT_OVERRIDE="b.local:4444" \
    -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh >/dev/null 2>&1
conf=/etc/nginx/conf.d/nginx-auto-tls-proxy-00-default.conf
grep -q "listen 443 ssl default_server;"  "$conf" || { echo "FAIL: no 443 catch-all"; exit 1; }
grep -q "listen 4444 ssl default_server;" "$conf" || { echo "FAIL: STRICT_SNI should add a catch-all for override port 4444"; exit 1; }
[ "$(grep -c "ssl_reject_handshake on;" "$conf")" = "2" ] || { echo "FAIL: expected two rejecting catch-alls"; exit 1; }
'

# STRICT_SNI=0 restores the pre-0.10.0 behaviour: no catch-all on override ports.
docker run --rm \
    -e STATIC_SITES="a.local,b.local" -e HTTPS_PORT_OVERRIDE="b.local:4444" \
    -e STRICT_SNI=0 -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh >/dev/null 2>&1
conf=/etc/nginx/conf.d/nginx-auto-tls-proxy-00-default.conf
grep -q "listen 443 ssl default_server;" "$conf" || { echo "FAIL: 443 catch-all should still exist"; exit 1; }
! grep -q "listen 4444 ssl default_server;" "$conf" || { echo "FAIL: STRICT_SNI=0 must not add an override-port catch-all"; exit 1; }
'

# STRICT_SNI=0 with HTTP/3 on an override port: reuseport moves onto the first
# HTTP/3 site there, and the resulting asymmetry is warned about.
docker run --rm \
    -e STATIC_SITES="a.local,b.local" -e HTTPS_PORT_OVERRIDE="b.local:4444" \
    -e HTTP3_SITES="b.local" -e STRICT_SNI=0 -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
out=$(/entrypoint.sh 2>&1)
printf "%s" "$out" | grep -q "STRICT_SNI=0 and HTTP/3 on port 4444" \
    || { echo "FAIL: expected a warning about the HTTP/2 vs HTTP/3 fall-through asymmetry"; exit 1; }
grep -q "listen 4444 quic reuseport;" /etc/nginx/conf.d/nginx-auto-tls-proxy-b.local.conf \
    || { echo "FAIL: with no catch-all, the first HTTP/3 site on the port must carry reuseport"; exit 1; }
'

# Negative: a host that is not a configured site or alias.
docker run --rm \
    -e STATIC_SITES="a.local" -e HTTP3_SITES="nope.local" -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected an unknown host"; exit 1; }
true
' | grep -q 'HTTP3_SITES host must be a configured site or alias' \
    || { printf 'FAIL: should reject HTTP3_SITES for an unknown host\n'; exit 1; }

# Negative: naming a TLS-terminator site explicitly is an error (unlike '*').
docker run --rm \
    -e TLS_TERMINATOR_PROXY="s.local:4343:backend:8080" -e HTTP3_SITES="s.local" -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected HTTP/3 on a TLS-terminator"; exit 1; }
true
' | grep -q 'cannot be used with TLS_TERMINATOR_PROXY' \
    || { printf 'FAIL: should reject HTTP3_SITES on a TLS_TERMINATOR_PROXY site\n'; exit 1; }

# Negative: '*' cannot be mixed with explicit entries.
docker run --rm \
    -e STATIC_SITES="a.local" -e HTTP3_SITES="*,a.local" -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected * combined with entries"; exit 1; }
true
' | grep -q "cannot be combined with other entries" \
    || { printf 'FAIL: should reject HTTP3_SITES mixing * with explicit hosts\n'; exit 1; }

# Negative: STRICT_SNI must be 0 or 1.
docker run --rm \
    -e STATIC_SITES="a.local" -e STRICT_SNI="yes" -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected STRICT_SNI=yes"; exit 1; }
true
' | grep -q 'STRICT_SNI must be 0 or 1' \
    || { printf 'FAIL: should reject a non-boolean STRICT_SNI\n'; exit 1; }

# --- OCSP_STAPLING / DEFAULT_SITE / REAL_IP_FROM config generation (DRY_RUN) ---
# OCSP stapling needs a real CA to exercise end to end, so pin the directives.
docker run --rm \
    -e STATIC_SITES="a.local" -e OCSP_STAPLING=1 -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh >/dev/null 2>&1
conf=/etc/nginx/conf.d/nginx-auto-tls-proxy-a.local.conf
grep -q "ssl_stapling on;" "$conf"        || { echo "FAIL: no ssl_stapling"; exit 1; }
grep -q "ssl_stapling_verify on;" "$conf" || { echo "FAIL: no ssl_stapling_verify"; exit 1; }
grep -q "ssl_trusted_certificate /ssl/a.local/chain.crt;" "$conf" || { echo "FAIL: no trusted chain"; exit 1; }
grep -q "resolver 1.1.1.1" "$conf"        || { echo "FAIL: stapling needs a resolver"; exit 1; }
'
# Off by default: no stapling directives unless asked for.
docker run --rm \
    -e STATIC_SITES="a.local" -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh >/dev/null 2>&1
! grep -rq "ssl_stapling" /etc/nginx/conf.d/ || { echo "FAIL: OCSP stapling must be off by default"; exit 1; }
'

# Negative: DEFAULT_SITE must name a configured primary site.
docker run --rm \
    -e STATIC_SITES="a.local" -e DEFAULT_SITE="nope.local" -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected an unknown DEFAULT_SITE"; exit 1; }
true
' | grep -q 'DEFAULT_SITE must match a configured primary site' \
    || { printf 'FAIL: should reject an unknown DEFAULT_SITE\n'; exit 1; }

# Negative: DEFAULT_SITE cannot be a TLS-terminator (no HTTP layer to fall back to).
docker run --rm \
    -e TLS_TERMINATOR_PROXY="s.local:4343:backend:8080" -e DEFAULT_SITE="s.local" -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected a TLS-terminator DEFAULT_SITE"; exit 1; }
true
' | grep -q 'DEFAULT_SITE cannot be a TLS_TERMINATOR_PROXY site' \
    || { printf 'FAIL: should reject a TLS-terminator DEFAULT_SITE\n'; exit 1; }

# PROXY_RESOLVER_VALID reaches the generated resolver directive, and
# PROXY_RESOLVER=default omits the resolver entirely.
docker run --rm \
    -e PROXY_SITES="p.local:http://backend:3000/" -e PROXY_RESOLVER_VALID="30s" -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh >/dev/null 2>&1
grep -q "resolver 127.0.0.11 valid=30s;" /etc/nginx/conf.d/nginx-auto-tls-proxy-p.local.conf \
    || { echo "FAIL: PROXY_RESOLVER_VALID did not reach the resolver directive"; exit 1; }
'
docker run --rm \
    -e PROXY_SITES="p.local:http://backend:3000/" -e PROXY_RESOLVER="default" -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh >/dev/null 2>&1
! grep -q "resolver " /etc/nginx/conf.d/nginx-auto-tls-proxy-p.local.conf \
    || { echo "FAIL: PROXY_RESOLVER=default must emit no resolver directive"; exit 1; }
'
# Negative: PROXY_RESOLVER_VALID must look like a duration.
docker run --rm \
    -e PROXY_SITES="p.local:http://backend:3000/" -e PROXY_RESOLVER_VALID="soon" -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected a bad PROXY_RESOLVER_VALID"; exit 1; }
true
' | grep -q 'PROXY_RESOLVER_VALID must look like' \
    || { printf 'FAIL: should reject a malformed PROXY_RESOLVER_VALID\n'; exit 1; }

# Negative: REAL_IP_FROM rejects values that would be unsafe to interpolate.
docker run --rm \
    -e STATIC_SITES="a.local" -e REAL_IP_FROM='1.2.3.4; bad "' -e DRY_RUN=1 \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 && { echo "FAIL: should have rejected an unsafe REAL_IP_FROM"; exit 1; }
true
' | grep -q 'Unsafe REAL_IP_FROM value' \
    || { printf 'FAIL: should reject an unsafe REAL_IP_FROM value\n'; exit 1; }

# --- Certificate settings: REUSE_CERT_KEYS, CERT_KEY_TYPE, CERT_EXPORT_* (DRY_RUN) ---
# The settings reach natp-certbot and natp-cert-export through the files under
# /etc/nginx-auto-tls-proxy/certs. Hosts may be aliases. Issuance itself is
# covered by tests/smoke-acme.sh against Pebble.
cert_settings_log="$(docker run --rm -e DRY_RUN=1 \
    -e STATIC_SITES="a.local,b.local" \
    -e PROXY_SITES="p.local:http://127.0.0.1:3000/" \
    -e SITE_ALIASES="a.local:www.a.local" \
    -e REUSE_CERT_KEYS=" www.a.local " \
    -e CERT_KEY_TYPE="ecdsa-p384, b.local : rsa-4096" \
    -e CERT_EXPORT_DIR="/export/" \
    -e CERT_EXPORT_SITES="*" \
    -e CERT_EXPORT_GID="1000" \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh 2>&1 || exit 1
d=/etc/nginx-auto-tls-proxy/certs
echo "--- a"; cat $d/sites/a.local
echo "--- b"; cat $d/sites/b.local
echo "--- export"; cat $d/export.conf
')" || { printf 'FAIL: certificate settings were rejected\n%s\n' "$cert_settings_log"; exit 1; }
for want in \
    'a.local mode=static .* key-type=ecdsa-p384 reuse-key=on export=on' \
    'b.local mode=static .* key-type=rsa-4096 export=on' \
    'p.local mode=proxy .* key-type=ecdsa-p384 export=on' \
    '^domains=a.local www.a.local$' '^key_type=ecdsa-p384$' '^reuse_key=1$' '^reuse_explicit=1$' \
    '^key_type=rsa-4096$' '^reuse_key=0$' '^export=1$' '^source=env$' \
    '^dir=/export$' '^gid=1000$'; do
    grep -q -- "$want" <<< "$cert_settings_log" \
        || { printf 'FAIL: certificate settings: expected %s\n%s\n' "$want" "$cert_settings_log"; exit 1; }
done
grep -q 'b.local mode=static .*reuse-key=on' <<< "$cert_settings_log" \
    && { printf 'FAIL: b.local is not in REUSE_CERT_KEYS\n'; exit 1; }

# Unset, the settings record nothing beyond the domains: no key type, no
# explicit reuse choice, no export.
cert_unset_log="$(docker run --rm -e DRY_RUN=1 -e STATIC_SITES="a.local" \
    --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh >/dev/null 2>&1 || exit 1
cat /etc/nginx-auto-tls-proxy/certs/sites/a.local
test -e /etc/nginx-auto-tls-proxy/certs/export.conf && echo "export.conf exists"
true
')" || { printf 'FAIL: dry run without certificate settings\n'; exit 1; }
[ "$cert_unset_log" = "$(printf 'domains=a.local\nkey_type=\nreuse_key=0\nreuse_explicit=0\nexport=0\nsource=env')" ] \
    || { printf 'FAIL: unset certificate settings recorded:\n%s\n' "$cert_unset_log"; exit 1; }

# REUSE_CERT_KEYS=1 means every site; 0 is an explicit "off" for every site.
for reuse in 1 0; do
    reuse_log="$(docker run --rm -e DRY_RUN=1 -e STATIC_SITES="a.local,b.local" -e REUSE_CERT_KEYS="$reuse" \
        --entrypoint bash "$PORT_IMG" -c '
/entrypoint.sh >/dev/null 2>&1 || exit 1
cat /etc/nginx-auto-tls-proxy/certs/sites/a.local /etc/nginx-auto-tls-proxy/certs/sites/b.local
')" || { printf 'FAIL: REUSE_CERT_KEYS=%s was rejected\n' "$reuse"; exit 1; }
    [ "$(grep -c "^reuse_key=$reuse\$" <<< "$reuse_log")" = 2 ] && [ "$(grep -c '^reuse_explicit=1$' <<< "$reuse_log")" = 2 ] \
        || { printf 'FAIL: REUSE_CERT_KEYS=%s should apply to both sites:\n%s\n' "$reuse" "$reuse_log"; exit 1; }
done

# Negative: invalid values stop the container with a clear message.
cert_neg() {
    local expect="$1"
    shift
    local out
    out="$(docker run --rm -e DRY_RUN=1 -e STATIC_SITES="a.local" "$@" "$PORT_IMG" 2>&1)" \
        && { printf 'FAIL: should have been rejected: %s\n' "$*"; exit 1; }
    grep -qF -- "$expect" <<< "$out" \
        || { printf 'FAIL: expected "%s" for %s, got:\n%s\n' "$expect" "$*" "$out"; exit 1; }
}
cert_neg 'CERT_KEY_TYPE must be one of' -e CERT_KEY_TYPE="ecdsa-p521"
cert_neg 'CERT_KEY_TYPE for a.local must be one of' -e CERT_KEY_TYPE="a.local:ed25519"
cert_neg 'CERT_KEY_TYPE host must be a configured site or alias: nope.local' -e CERT_KEY_TYPE="nope.local:rsa-2048"
cert_neg 'CERT_KEY_TYPE has more than one default type' -e CERT_KEY_TYPE="ecdsa-p256,rsa-2048"
cert_neg "REUSE_CERT_KEYS '*' selects every site" -e REUSE_CERT_KEYS="*,a.local"
cert_neg 'REUSE_CERT_KEYS host must be a configured site or alias: nope.local' -e REUSE_CERT_KEYS="nope.local"
cert_neg 'CERT_EXPORT_SITES needs CERT_EXPORT_DIR' -e CERT_EXPORT_SITES="a.local"
cert_neg 'CERT_EXPORT_DIR must not be inside /ssl' -e CERT_EXPORT_DIR="/ssl/export"
cert_neg 'CERT_EXPORT_DIR must be an absolute path' -e CERT_EXPORT_DIR="export"
cert_neg 'CERT_EXPORT_DIR must be an absolute path' -e CERT_EXPORT_DIR="/export/../etc"
cert_neg 'CERT_EXPORT_GID must be a numeric group id' -e CERT_EXPORT_DIR="/export" -e CERT_EXPORT_GID="mail"
cert_neg 'LETSENCRYPT_SERVER must be an https:// ACME directory URL' -e LETSENCRYPT_SERVER="http://acme.local/dir"
cert_neg 'LETSENCRYPT_SERVER and LETSENCRYPT_STAGING=1 both choose the ACME server' \
    -e LETSENCRYPT_SERVER="https://acme.local/dir" -e LETSENCRYPT_STAGING=1

# --- The management API (DRY_RUN and the running stack) ---
# The API itself is exercised in tests/smoke-acme.sh; its default (off) is
# checked on the main stack above.
api_on_log="$(docker run --rm -e DRY_RUN=1 \
    -e STATIC_SITES="a.local,b.local" -e SITE_ALIASES="a.local:www.a.local" \
    -e PROXY_API_ENABLE=1 -e PROXY_API_GID=4243 \
    -e PROXY_API_CLIENTS="mailer:/tmp/mailer.token, ops:/tmp/ops.token" \
    -e PROXY_API_SITES="mailer:www.a.local|b.local,ops:b.local" \
    -e PROXY_API_UPSTREAMS="mailer:HTTP://Mailer:08082/ | https://api.internal, ops:http://10.0.0.5:80" \
    --entrypoint bash "$PORT_IMG" -c '
printf "%s\n" 0123456789abcdef0123456789abcdef > /tmp/mailer.token
printf "%s\n" fedcba9876543210fedcba9876543210 > /tmp/ops.token
/entrypoint.sh 2>&1 || exit 1
python3 -I -c "import json, sys; c = json.load(open(sys.argv[1])); print(\"grants\", json.dumps(c[\"site_grants\"], sort_keys=True)); print(\"socket\", c[\"socket\"], c[\"gid\"], sorted(c[\"clients\"])); print(\"upstreams\", json.dumps(c[\"upstreams\"], sort_keys=True), c[\"delete_grace_days\"])" \
    /etc/nginx-auto-tls-proxy/api/config.json
stat -c "config %a" /etc/nginx-auto-tls-proxy/api/config.json
')" || { printf 'FAIL: API settings were rejected\n%s\n' "$api_on_log"; exit 1; }
for want in \
    'Management API: on, socket /run/proxy-api/api.sock (mode 0660, group 4243), clients: mailer,ops' \
    'grants {"mailer": \["a.local", "b.local"\], "ops": \["b.local"\]}' \
    "socket /run/proxy-api/api.sock 4243 \['mailer', 'ops'\]" \
    'upstreams {"mailer": \["http://mailer:8082", "https://api.internal"\], "ops": \["http://10.0.0.5:80"\]} 30' \
    'config 600'; do
    grep -q -- "$want" <<< "$api_on_log" || { printf 'FAIL: API dry run: expected %s\n%s\n' "$want" "$api_on_log"; exit 1; }
done
grep -q '0123456789abcdef' <<< "$api_on_log" && { printf 'FAIL: a token appeared in the output\n'; exit 1; }

api_neg() {
    local expect="$1"
    shift
    local out
    out="$(docker run --rm -e DRY_RUN=1 -e STATIC_SITES="a.local" -e PROXY_API_ENABLE=1 "$@" \
        --entrypoint bash "$PORT_IMG" -c '
printf "%s\n" 0123456789abcdef0123456789abcdef > /tmp/good.token
printf "%s\n" short > /tmp/short.token
exec /entrypoint.sh' 2>&1)" && { printf 'FAIL: should have been rejected: %s\n' "$*"; exit 1; }
    grep -qF -- "$expect" <<< "$out" \
        || { printf 'FAIL: expected "%s" for %s, got:\n%s\n' "$expect" "$*" "$out"; exit 1; }
}
api_neg 'PROXY_API_ENABLE=1 needs PROXY_API_CLIENTS'
api_neg 'token file of mailer is missing or unreadable: /tmp/none.token' -e PROXY_API_CLIENTS="mailer:/tmp/none.token"
api_neg 'token of mailer (/tmp/short.token) must be at least 32 printable characters' -e PROXY_API_CLIENTS="mailer:/tmp/short.token"
api_neg 'PROXY_API_CLIENTS name must be' -e PROXY_API_CLIENTS="Mailer:/tmp/good.token"
api_neg 'PROXY_API_CLIENTS lists mailer twice' -e PROXY_API_CLIENTS="mailer:/tmp/good.token,mailer:/tmp/good.token"
api_neg 'PROXY_API_SITES names a client that is not in PROXY_API_CLIENTS: ops' \
    -e PROXY_API_CLIENTS="mailer:/tmp/good.token" -e PROXY_API_SITES="ops:a.local"
api_neg 'PROXY_API_SITES host must be a configured site or alias: nope.local' \
    -e PROXY_API_CLIENTS="mailer:/tmp/good.token" -e PROXY_API_SITES="mailer:nope.local"
api_neg 'PROXY_API_SOCKET must not be inside /ssl' -e PROXY_API_CLIENTS="mailer:/tmp/good.token" -e PROXY_API_SOCKET="/ssl/api.sock"
api_neg 'PROXY_API_SOCKET must be an absolute path below a directory' -e PROXY_API_CLIENTS="mailer:/tmp/good.token" -e PROXY_API_SOCKET="/api.sock"
api_neg 'PROXY_API_GID must be a numeric group id' -e PROXY_API_CLIENTS="mailer:/tmp/good.token" -e PROXY_API_GID="mail"
api_neg 'PROXY_API_ORDERS_PER_HOUR must be a positive integer' -e PROXY_API_CLIENTS="mailer:/tmp/good.token" -e PROXY_API_ORDERS_PER_HOUR=0
api_neg 'PROXY_API_UPSTREAMS URL must look like http://host:port, without a path' \
    -e PROXY_API_CLIENTS="mailer:/tmp/good.token" -e PROXY_API_UPSTREAMS="mailer:http://mailer:8082/api"
api_neg 'PROXY_API_UPSTREAMS port must be 1-65535' \
    -e PROXY_API_CLIENTS="mailer:/tmp/good.token" -e PROXY_API_UPSTREAMS="mailer:http://mailer:70000"
api_neg 'PROXY_API_UPSTREAMS names a client that is not in PROXY_API_CLIENTS: ops' \
    -e PROXY_API_CLIENTS="mailer:/tmp/good.token" -e PROXY_API_UPSTREAMS="ops:http://mailer:8082"
api_neg 'PROXY_API_DELETE_GRACE_DAYS must be a number of days' \
    -e PROXY_API_CLIENTS="mailer:/tmp/good.token" -e PROXY_API_DELETE_GRACE_DAYS="-1"
api_neg 'PROXY_API_ENABLE=1 serves managed sites on port 443, which TLS_TERMINATOR_PROXY site t.local uses' \
    -e PROXY_API_CLIENTS="mailer:/tmp/good.token" -e HTTPS_PORT_OVERRIDE="a.local:4444" \
    -e TLS_TERMINATOR_PROXY="t.local:443:backend:5432"
# Anything but 1 is off, with a warning, as for the other switches.
api_yes="$(docker run --rm -e DRY_RUN=1 -e STATIC_SITES="a.local" -e PROXY_API_ENABLE=yes \
    -e PROXY_API_UPSTREAMS="mailer:http://mailer:8082" "$PORT_IMG" 2>&1)" \
    || { printf 'FAIL: PROXY_API_ENABLE=yes should only warn\n%s\n' "$api_yes"; exit 1; }
grep -q 'PROXY_API_ENABLE=yes is treated as 0 (off)' <<< "$api_yes" \
    || { printf 'FAIL: PROXY_API_ENABLE=yes should warn that it is off\n%s\n' "$api_yes"; exit 1; }
grep -q 'PROXY_API_UPSTREAMS is ignored: the management API is off' <<< "$api_yes" \
    || { printf 'FAIL: PROXY_API_UPSTREAMS without the API should warn\n%s\n' "$api_yes"; exit 1; }
grep -q 'nginx-auto-tls-proxy-managed\|managed site' <<< "$api_yes" \
    && { printf 'FAIL: managed sites must not be restored with the API off\n%s\n' "$api_yes"; exit 1; }

# --- Negative: plain image must reject STATIC_PHP_SITES with a clear error. ---
NEG_COMPOSE_FILE="$TMP_DIR/docker-compose-php-negative.yaml"
cat > "$NEG_COMPOSE_FILE" <<EOF
services:
  proxy:
    build:
      context: "$ROOT_DIR/nginx-auto-tls-proxy"
    environment:
      STATIC_PHP_SITES: "must-fail.local"
      LETSENCRYPT_EMAIL: ""
EOF

if command -v docker-compose >/dev/null 2>&1; then
    NEG_COMPOSE=(docker-compose -f "$NEG_COMPOSE_FILE")
else
    NEG_COMPOSE=(docker compose -f "$NEG_COMPOSE_FILE")
fi

# `up` is expected to fail because the container exits with non-zero. Capture
# logs and grep for the documented "use the <ver>-php tag" message.
"${NEG_COMPOSE[@]}" up --abort-on-container-exit --exit-code-from proxy >/dev/null 2>&1 || true
neg_logs="$("${NEG_COMPOSE[@]}" logs --no-color 2>&1 || true)"
"${NEG_COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
printf '%s\n' "$neg_logs" | grep -q 'STATIC_PHP_SITES is set but this image was built without PHP support' \
    || { printf 'negative-test FAILED: plain image did not reject STATIC_PHP_SITES with the expected message\n'; printf '%s\n' "$neg_logs"; exit 1; }

printf 'smoke test passed\n'
