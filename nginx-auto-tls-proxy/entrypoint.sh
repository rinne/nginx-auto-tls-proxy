#!/bin/bash
# nginx-auto-tls-proxy entrypoint
# Generates nginx config from environment, prepares static roots and fallback
# certs, then optionally manages Let's Encrypt certificates. When the image is
# built with WITH_PHP=1 and STATIC_PHP_SITES is non-empty, also configures and
# supervises php-fpm.
set -uo pipefail

log()  { echo "[nginx-auto-tls-proxy] $*"; }
warn() { echo "[nginx-auto-tls-proxy] WARNING: $*" >&2; }
err()  { echo "[nginx-auto-tls-proxy] ERROR: $*" >&2; }
die()  { err "$*"; exit 1; }

# Paths and helpers shared with natp-certbot and natp-cert-export.
# shellcheck source=lib/certlib.sh
source /usr/local/lib/nginx-auto-tls-proxy/certlib.sh

trim_spaces() {
    local value="$1"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s' "$value"
}

# split_list <separator> <value> <array-name>: split value on the one-character
# separator into the named array. The whole value is read, line breaks
# included, so list variables may span several lines (YAML block scalars,
# multi-line quoted values); `IFS=, read -ra x <<< "$v"` stopped at the first
# line break and silently dropped the rest. Fields keep their surrounding
# whitespace (line breaks too) for the caller's trim_spaces, and as before an
# empty last field is dropped.
split_list() {
    local -n _split_out="$3"
    IFS="$1" read -rd '' -a _split_out < <(printf '%s' "$2") || true
}

lower() {
    printf '%s' "${1,,}"
}

upper() {
    printf '%s' "${1^^}"
}

is_valid_hostname() {
    local host="$1"
    [[ ${#host} -ge 1 && ${#host} -le 253 ]] || return 1
    [[ "$host" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$ ]]
}

require_hostname() {
    local host="$1"
    local source="$2"
    is_valid_hostname "$host" || die "Invalid hostname in $source: $host"
}

is_safe_path() {
    local path="$1"
    [[ "$path" == /* ]] || return 1
    [[ "$path" =~ ^/[A-Za-z0-9._/-]*$ ]]
}

require_safe_path() {
    local path="$1"
    local source="$2"
    is_safe_path "$path" || die "$source must be an absolute path containing only letters, numbers, dot, dash, underscore, and slash: $path"
}

is_safe_url() {
    local url="$1"
    [[ "$url" =~ ^https?://[^[:space:]\;\"\`\$]+$ ]]
}

# True when a PROXY_SITES upstream URL carries a path of its own, i.e. anything
# after host[:port] beyond a bare trailing slash. `http://b:3000/` and
# `http://b:3000` have no path; `http://b:3000/api/` does. Used by
# PROXY_STREAM_PATHS, where a path-carrying upstream cannot be reproduced inside
# a prefix location without a resolver.
proxy_url_has_path() {
    local url="$1"
    local rest="${url#*://}"
    [[ "$rest" == */* ]] || return 1
    [[ "/${rest#*/}" == "/" ]] && return 1
    return 0
}

is_safe_size() {
    [[ "$1" =~ ^[0-9]+[kKmMgG]?$ ]]
}

is_safe_duration() {
    [[ "$1" =~ ^[0-9]+[smhd]?$ ]]
}

is_positive_int() {
    [[ "$1" =~ ^[1-9][0-9]*$ ]]
}

is_non_negative_int() {
    [[ "$1" =~ ^(0|[1-9][0-9]*)$ ]]
}

# Validate a single SITE_ALLOWED_IPS token: an IPv4 address, an IPv4 CIDR
# (a.b.c.d/0-32), a bracketed IPv6 address ([2001:db8::1]), or a bracketed IPv6
# CIDR ([2001:db8::/32]). Bracketing IPv6 keeps its colons from colliding with
# the host:ip delimiter. The character set is restricted to what nginx
# allow/deny accept, so values can be emitted into the config verbatim.
is_allowed_ip() {
    local v="$1"
    if [[ "$v" == \[*\] ]]; then
        local inner="${v:1:${#v}-2}"
        local addr="$inner"
        if [[ "$inner" == */* ]]; then
            addr="${inner%/*}"
            local len="${inner#*/}"
            [[ "$len" =~ ^[0-9]{1,3}$ ]] || return 1
            (( len >= 0 && len <= 128 )) || return 1
        fi
        [[ "$addr" == *:* ]] || return 1
        [[ "$addr" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
        return 0
    fi
    local addr="$v"
    if [[ "$v" == */* ]]; then
        addr="${v%/*}"
        local len="${v#*/}"
        [[ "$len" =~ ^[0-9]{1,2}$ ]] || return 1
        (( len >= 0 && len <= 32 )) || return 1
    fi
    [[ "$addr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    local IFS=. octet
    for octet in $addr; do
        (( octet <= 255 )) || return 1
    done
    return 0
}

# PHP memory limit: integer + optional K/M/G suffix, or '-1' for unlimited.
is_php_memory_limit() {
    [[ "$1" == "-1" ]] && return 0
    [[ "$1" =~ ^[1-9][0-9]*[KMG]?$ ]]
}

# Convert a nginx-style size (e.g. 16m, 512K, 2g) to PHP-style (uppercase suffix).
# Bare integers pass through unchanged.
nginx_size_to_php() {
    local v="$1"
    if [[ "$v" =~ ^([0-9]+)([kKmMgG])$ ]]; then
        printf '%s%s' "${BASH_REMATCH[1]}" "$(upper "${BASH_REMATCH[2]}")"
    else
        printf '%s' "$v"
    fi
}

site_has_http3() {
    [[ "${HTTP3_SITE_MAP["$1"]+isset}" == "isset" ]]
}

site_exists() {
    [[ "${ALL_SITE_MAP["$1"]+isset}" == "isset" ]]
}

site_aliases() {
    printf '%s' "${SITE_ALIASES_MAP["$1"]:-}"
}

site_static_root() {
    local site="$1"
    printf '%s' "${STATIC_ROOT_MAP["$site"]:-/sites/$site}"
}

site_mode() {
    local site="$1"
    if [[ "${PROXY_MAP["$site"]+isset}" == "isset" ]]; then
        printf 'proxy'
    elif [[ "${STATIC_PHP_SITE_MAP["$site"]+isset}" == "isset" ]]; then
        printf 'static-php'
    elif [[ "${REDIRECT_MAP["$site"]+isset}" == "isset" ]]; then
        printf 'redirect'
    elif [[ "${TLS_TERM_MAP["$site"]+isset}" == "isset" ]]; then
        printf 'tls-terminator'
    else
        printf 'static'
    fi
}

is_valid_redirect_mode() {
    [[ "$1" == "deep" || "$1" == "no-deep" ]]
}

site_https_port() {
    local site="$1"
    if [[ "${TLS_TERM_PORT_MAP["$site"]+isset}" == "isset" ]]; then
        printf '%s' "${TLS_TERM_PORT_MAP["$site"]}"
        return
    fi
    if [[ "${SERVER_NAME_OWNER["$site"]+isset}" == "isset" ]]; then
        local primary="${SERVER_NAME_OWNER["$site"]}"
        if [[ "${TLS_TERM_PORT_MAP["$primary"]+isset}" == "isset" ]]; then
            printf '%s' "${TLS_TERM_PORT_MAP["$primary"]}"
            return
        fi
        printf '%s' "${SITE_HTTPS_PORT["$primary"]:-443}"
    else
        printf '443'
    fi
}

nginx_auth_lines() {
    local site="$1"
    [[ "${BASIC_AUTH_MAP["$site"]+isset}" == "isset" ]] || return 0
    cat <<EOF
        auth_basic "Restricted";
        auth_basic_user_file ${BASIC_AUTH_MAP["$site"]};
EOF
}

nginx_hsts_line() {
    [[ "${HSTS_MAX_AGE:-0}" != "0" ]] || return 0
    printf '    add_header Strict-Transport-Security "max-age=%s" always;\n' "$HSTS_MAX_AGE"
}

nginx_ocsp_lines() {
    local site="$1"
    [[ "${OCSP_STAPLING:-0}" == "1" ]] || return 0
    cat <<EOF
    ssl_trusted_certificate /ssl/$site/chain.crt;
    ssl_stapling on;
    ssl_stapling_verify on;
    resolver 1.1.1.1 1.0.0.1 valid=300s;
    resolver_timeout 5s;
EOF
}

nginx_static_fallback_lines() {
    [[ "${STATIC_FALLBACK_PAGES:-0}" == "1" ]] || return 0
    cat <<'EOF'
    error_page 404 /404.html;
    error_page 500 502 503 504 /50x.html;
EOF
}

# Server-level internal rewrites for a site (from SITE_REWRITES). Each stored
# entry is already a fully-quoted `rewrite "<re>" "<repl>" <flag>;` line.
nginx_rewrite_lines() {
    local site="$1"
    [[ "${SITE_REWRITES_MAP["$site"]+isset}" == "isset" ]] || return 0
    printf '%s' "${SITE_REWRITES_MAP["$site"]}"
}

# Server-scope IP allow list for a site (from SITE_ALLOWED_IPS). Each stored
# entry is already a fully-formed `    allow <ip>;` line; we close the list with
# `deny all;` so every non-matching client gets a 403. Emitted only on the HTTPS
# server block, so the port-80 block stays open for ACME challenges and the
# HTTP->HTTPS redirect. When a site has no entry, all clients are allowed (the
# directives are simply absent), keeping the default backwards-compatible.
nginx_allow_lines() {
    local site="$1"
    [[ "${SITE_ALLOWED_IPS_MAP["$site"]+isset}" == "isset" ]] || return 0
    printf '%s    deny all;\n' "${SITE_ALLOWED_IPS_MAP["$site"]}"
}

# Generated /robots.txt for a site (from ROBOTS_TXT_DENY_HOSTS and
# ROBOTS_TXT_ALLOW_HOSTS), served from the file written at startup. A static
# file is served in the content phase, after the access phase, so
# SITE_ALLOWED_IPS applies to it; a `return 200 "..."` would answer in the
# rewrite phase and bypass the allow list. The exact-match location wins over
# every prefix and regex location, including proxy_pass and PHP. Server-level
# rewrites run before any location is chosen, so the `break` comes before
# SITE_REWRITES: it ends the server's rewrite processing for this one path,
# and a catch-all rewrite cannot capture it (and is why this is `root`, not
# `alias`: nginx refuses alias once the URI has been through a rewrite). No
# auth_basic here (it is set per location), so crawlers can read the file on a
# protected site.
ROBOTS_DIR=/etc/nginx-auto-tls-proxy/robots
nginx_robots_lines() {
    local site="$1"
    [[ -n "${ROBOTS_MAP["$site"]:-}" ]] || return 0
    cat <<EOF
    rewrite ^/robots\.txt\$ /robots.txt break;
    location = /robots.txt {
        root $ROBOTS_DIR/${ROBOTS_MAP["$site"]};
    }
EOF
}

# Curated sensitive-path denylist applied to STATIC_PHP_SITES server blocks.
nginx_php_denylist() {
    cat <<'EOF'
    location ~ /\.                                                                      { deny all; return 404; }
    location ~ ^/(composer\.(json|lock)|package(-lock)?\.json|yarn\.lock|\.env([^/]*)?)$ { deny all; return 404; }
    location ~ \.(bak|swp|orig)$                                                        { deny all; return 404; }
    location ~ ~$                                                                       { deny all; return 404; }
    location ~ ^/(vendor|node_modules)/.*\.php$                                         { deny all; return 404; }
EOF
}

cert_source() {
    local site="$1"
    local cert="/ssl/$site/ssl.crt"
    [[ -f "$cert" ]] || { printf 'missing'; return 0; }
    if openssl x509 -in "$cert" -noout -issuer 2>/dev/null | grep -qi "Let's Encrypt"; then
        printf 'letsencrypt'
    elif [[ "$(openssl x509 -in "$cert" -noout -subject_hash 2>/dev/null)" \
            != "$(openssl x509 -in "$cert" -noout -issuer_hash 2>/dev/null)" ]]; then
        # Issued by another CA: a private ACME server (LETSENCRYPT_SERVER) or
        # a certificate placed in /ssl/<site>/ by hand.
        printf 'ca'
    else
        printf 'self-signed'
    fi
}

# Whitespace around a setting's value is ignored, line breaks included:
# `HSTS_MAX_AGE=" 31536000"` and a YAML block scalar ending in a newline mean
# the same as the bare value. Done once here, before anything reads them, so
# every check and every generated directive sees the trimmed value. List
# variables are additionally trimmed per entry and field as they are split.
for _setting in \
    STATIC_SITES STATIC_PHP_SITES PROXY_SITES SITE_REDIRECTS SITE_REWRITES \
    TLS_TERMINATOR_PROXY SITE_ALIASES STATIC_SITE_ROOTS BASIC_AUTH_FILES \
    SITE_ALLOWED_IPS DEFAULT_SITE HTTPS_PORT_OVERRIDE PROXY_STREAM_PATHS \
    HTTP3_SITES REAL_IP_FROM REAL_IP_HEADER \
    ROBOTS_TXT_DENY_HOSTS ROBOTS_TXT_ALLOW_HOSTS \
    CLIENT_MAX_BODY_SIZE PROXY_READ_TIMEOUT PROXY_SEND_TIMEOUT \
    PROXY_RESOLVER PROXY_RESOLVER_VALID \
    HSTS_MAX_AGE OCSP_STAPLING STRICT_SNI STATIC_FALLBACK_PAGES \
    LETSENCRYPT_EMAIL LETSENCRYPT_DISABLE LETSENCRYPT_STAGING \
    LETSENCRYPT_SERVER LETSENCRYPT_RENEW_INTERVAL_SECONDS LE_RENEW_BEFORE_DAYS \
    REUSE_CERT_KEYS CERT_KEY_TYPE CERT_EXPORT_DIR CERT_EXPORT_SITES CERT_EXPORT_GID \
    PROXY_API_ENABLE PROXY_API_SOCKET PROXY_API_GID PROXY_API_CLIENTS PROXY_API_SITES \
    PROXY_API_FORCE_INTERVAL PROXY_API_ORDERS_PER_HOUR PROXY_API_UPSTREAMS \
    PROXY_API_DELETE_GRACE_DAYS \
    PHP_MEMORY_LIMIT PHP_MAX_EXECUTION_TIME PHP_FPM_PROFILE \
    DRY_RUN; do
    [[ -n "${!_setting+isset}" ]] && printf -v "$_setting" '%s' "$(trim_spaces "${!_setting}")"
done

# On/off switches that are only ever compared with "1". Anything else has
# always meant off; say so instead of silently ignoring, e.g., "true".
for _setting in DRY_RUN LETSENCRYPT_DISABLE LETSENCRYPT_STAGING PROXY_API_ENABLE; do
    case "${!_setting:-}" in
        ""|0|1) ;;
        *) warn "$_setting=${!_setting} is treated as 0 (off); set it to 1 to turn it on" ;;
    esac
done

# Basic volume and directory setup.
if ! grep -qs " /ssl " /proc/mounts 2>/dev/null; then
    warn "/ssl is not mounted as a volume. TLS certificates will not persist across restarts."
fi

mkdir -p \
    /var/www/acme/.well-known/acme-challenge \
    /etc/nginx/conf.d \
    /etc/nginx/site-conf.d \
    /ssl \
    /sites

declare -A STATIC_SITE_MAP=()
declare -A STATIC_PHP_SITE_MAP=()
declare -A PROXY_MAP=()
declare -A REDIRECT_MAP=()
declare -A REDIRECT_MODE_MAP=()
declare -A SITE_REWRITES_MAP=()
declare -A SITE_ALLOWED_IPS_MAP=()
declare -A PROXY_STREAM_MAP=()
declare -A PROXY_STREAM_SEEN=()
declare -A HTTP3_SITE_MAP=()
declare -A ROBOTS_MAP=()
declare -A HTTP3_PORTS=()
declare -A HTTP3_REUSEPORT_SITE=()
declare -A SITE_ALIASES_MAP=()
declare -A STATIC_ROOT_MAP=()
declare -A ALL_SITE_MAP=()
declare -A SERVER_NAME_OWNER=()
declare -A BASIC_AUTH_MAP=()
declare -A HTTPS_PORT_MAP=()
declare -A SITE_HTTPS_PORT=()
declare -A TLS_TERM_MAP=()
declare -A TLS_TERM_PORT_MAP=()
declare -A TLS_TERM_PP_MAP=()
declare -a STATIC_SITES_ARR=()
declare -a STATIC_PHP_SITES_ARR=()
declare -a PROXY_SITES_ARR=()
declare -a REDIRECT_SITES_ARR=()
declare -a TLS_TERM_SITES_ARR=()
declare -a ALL_SITES=()
# Scratch arrays filled by split_list.
declare -a _parts=() _fields=() _ip_groups=() _ips=() _real_ip_sources=() _hosts=()

# Static sites: STATIC_SITES=domain.com,domain2.com
if [[ -n "${STATIC_SITES:-}" ]]; then
    split_list ',' "$STATIC_SITES" _parts
    for _p in "${_parts[@]}"; do
        _site="$(lower "$(trim_spaces "$_p")")"
        [[ -z "$_site" ]] && continue
        require_hostname "$_site" "STATIC_SITES"
        [[ "${STATIC_SITE_MAP["$_site"]+isset}" == "isset" ]] && die "Duplicate STATIC_SITES entry: $_site"
        STATIC_SITE_MAP["$_site"]=1
        STATIC_SITES_ARR+=("$_site")
        ALL_SITE_MAP["$_site"]=1
        ALL_SITES+=("$_site")
    done
fi

# PHP-enabled static sites: STATIC_PHP_SITES=blog.example.com,wiki.example.com
# These behave like STATIC_SITES except *.php files are executed via php-fpm.
# Only valid when the image was built with WITH_PHP=1.
if [[ -n "${STATIC_PHP_SITES:-}" ]]; then
    if ! command -v php-fpm >/dev/null 2>&1; then
        die "STATIC_PHP_SITES is set but this image was built without PHP support; use the nginx-auto-tls-proxy:<ver>-php tag"
    fi
    split_list ',' "$STATIC_PHP_SITES" _parts
    for _p in "${_parts[@]}"; do
        _site="$(lower "$(trim_spaces "$_p")")"
        [[ -z "$_site" ]] && continue
        require_hostname "$_site" "STATIC_PHP_SITES"
        [[ "${STATIC_SITE_MAP["$_site"]+isset}" == "isset" ]] && die "$_site is configured in both STATIC_SITES and STATIC_PHP_SITES"
        [[ "${STATIC_PHP_SITE_MAP["$_site"]+isset}" == "isset" ]] && die "Duplicate STATIC_PHP_SITES entry: $_site"
        STATIC_PHP_SITE_MAP["$_site"]=1
        STATIC_PHP_SITES_ARR+=("$_site")
        ALL_SITE_MAP["$_site"]=1
        ALL_SITES+=("$_site")
    done
fi

# Proxy sites: PROXY_SITES=app.com:http://backend:3000/
if [[ -n "${PROXY_SITES:-}" ]]; then
    split_list ',' "$PROXY_SITES" _parts
    for _p in "${_parts[@]}"; do
        _p="$(trim_spaces "$_p")"
        [[ -z "$_p" ]] && continue
        [[ "$_p" == *:* ]] || die "Malformed PROXY_SITES entry, expected domain:upstream-url: $_p"
        _site="$(lower "$(trim_spaces "${_p%%:*}")")"
        _url="$(trim_spaces "${_p#*:}")"
        require_hostname "$_site" "PROXY_SITES"
        is_safe_url "$_url" || die "Invalid upstream URL for $_site in PROXY_SITES: $_url"
        [[ "${STATIC_SITE_MAP["$_site"]+isset}" == "isset" ]] && die "$_site is configured in both STATIC_SITES and PROXY_SITES"
        [[ "${STATIC_PHP_SITE_MAP["$_site"]+isset}" == "isset" ]] && die "$_site is configured in both STATIC_PHP_SITES and PROXY_SITES"
        [[ "${PROXY_MAP["$_site"]+isset}" == "isset" ]] && die "Duplicate PROXY_SITES entry: $_site"
        PROXY_MAP["$_site"]="$_url"
        PROXY_SITES_ARR+=("$_site")
        ALL_SITE_MAP["$_site"]=1
        ALL_SITES+=("$_site")
    done
fi

# Redirect-only sites: SITE_REDIRECTS=source:destination[:mode]
# Mode is 'no-deep' (default, redirects every path to https://destination/)
# or 'deep' (redirects to https://destination + the original request URI).
# Destination is a bare hostname; scheme is implicitly https.
if [[ -n "${SITE_REDIRECTS:-}" ]]; then
    split_list ',' "$SITE_REDIRECTS" _parts
    for _p in "${_parts[@]}"; do
        _p="$(trim_spaces "$_p")"
        [[ -z "$_p" ]] && continue
        split_list ':' "$_p" _fields
        if [[ ${#_fields[@]} -lt 2 || ${#_fields[@]} -gt 3 ]]; then
            die "Malformed SITE_REDIRECTS entry, expected source:destination[:mode]: $_p"
        fi
        _src="$(lower "$(trim_spaces "${_fields[0]}")")"
        _dst="$(lower "$(trim_spaces "${_fields[1]}")")"
        if [[ ${#_fields[@]} -eq 3 ]]; then
            _mode="$(lower "$(trim_spaces "${_fields[2]}")")"
        else
            _mode="no-deep"
        fi
        require_hostname "$_src" "SITE_REDIRECTS"
        require_hostname "$_dst" "SITE_REDIRECTS"
        is_valid_redirect_mode "$_mode" || die "SITE_REDIRECTS mode for $_src must be 'no-deep' or 'deep'; got: $_mode"
        [[ "$_src" == "$_dst" ]] && die "Redirect source cannot equal destination in SITE_REDIRECTS: $_src"
        [[ "${STATIC_SITE_MAP["$_src"]+isset}"     == "isset" ]] && die "$_src is configured in both STATIC_SITES and SITE_REDIRECTS"
        [[ "${STATIC_PHP_SITE_MAP["$_src"]+isset}" == "isset" ]] && die "$_src is configured in both STATIC_PHP_SITES and SITE_REDIRECTS"
        [[ "${PROXY_MAP["$_src"]+isset}"           == "isset" ]] && die "$_src is configured in both PROXY_SITES and SITE_REDIRECTS"
        [[ "${REDIRECT_MAP["$_src"]+isset}"        == "isset" ]] && die "Duplicate SITE_REDIRECTS source: $_src"
        REDIRECT_MAP["$_src"]="$_dst"
        REDIRECT_MODE_MAP["$_src"]="$_mode"
        REDIRECT_SITES_ARR+=("$_src")
        ALL_SITE_MAP["$_src"]=1
        ALL_SITES+=("$_src")
    done
fi

# TLS terminator proxy: TLS_TERMINATOR_PROXY=host:port:backend_host:backend_port[:proxy_protocol]
if [[ -n "${TLS_TERMINATOR_PROXY:-}" ]]; then
    split_list ',' "$TLS_TERMINATOR_PROXY" _parts
    for _p in "${_parts[@]}"; do
        _p="$(trim_spaces "$_p")"
        [[ -z "$_p" ]] && continue
        split_list ':' "$_p" _fields
        if [[ ${#_fields[@]} -lt 4 || ${#_fields[@]} -gt 5 ]]; then
            die "Malformed TLS_TERMINATOR_PROXY entry, expected host:port:backend_host:backend_port[:proxy_protocol]: $_p"
        fi
        _site="$(lower "$(trim_spaces "${_fields[0]}")")"
        _listen_port="$(trim_spaces "${_fields[1]}")"
        _backend_host="$(trim_spaces "${_fields[2]}")"
        _backend_port="$(trim_spaces "${_fields[3]}")"
        _pp=""
        if [[ ${#_fields[@]} -eq 5 ]]; then
            _pp="$(lower "$(trim_spaces "${_fields[4]}")")"
            [[ "$_pp" == "proxy_protocol" ]] || die "TLS_TERMINATOR_PROXY 5th field must be 'proxy_protocol'; got: $_pp (in $_p)"
        fi
        require_hostname "$_site" "TLS_TERMINATOR_PROXY"
        [[ "$_backend_host" =~ ^[A-Za-z0-9._-]+$ ]] || die "Invalid backend host in TLS_TERMINATOR_PROXY: $_backend_host"
        is_positive_int "$_listen_port" || die "TLS_TERMINATOR_PROXY listen port must be a positive integer: $_listen_port"
        [[ "$_listen_port" -le 65535 ]] || die "TLS_TERMINATOR_PROXY listen port must be 1-65535: $_listen_port"
        [[ "$_listen_port" -eq 80 ]] && die "TLS_TERMINATOR_PROXY listen port 80 is forbidden (reserved for HTTP): $_p"
        is_positive_int "$_backend_port" || die "TLS_TERMINATOR_PROXY backend port must be a positive integer: $_backend_port"
        [[ "$_backend_port" -le 65535 ]] || die "TLS_TERMINATOR_PROXY backend port must be 1-65535: $_backend_port"
        [[ "${STATIC_SITE_MAP["$_site"]+isset}" == "isset" ]]     && die "$_site is configured in both STATIC_SITES and TLS_TERMINATOR_PROXY"
        [[ "${STATIC_PHP_SITE_MAP["$_site"]+isset}" == "isset" ]] && die "$_site is configured in both STATIC_PHP_SITES and TLS_TERMINATOR_PROXY"
        [[ "${PROXY_MAP["$_site"]+isset}" == "isset" ]]           && die "$_site is configured in both PROXY_SITES and TLS_TERMINATOR_PROXY"
        [[ "${REDIRECT_MAP["$_site"]+isset}" == "isset" ]]        && die "$_site is configured in both SITE_REDIRECTS and TLS_TERMINATOR_PROXY"
        [[ "${TLS_TERM_MAP["$_site"]+isset}" == "isset" ]]        && die "Duplicate TLS_TERMINATOR_PROXY frontend host: $_site"
        TLS_TERM_MAP["$_site"]="${_backend_host}:${_backend_port}"
        TLS_TERM_PORT_MAP["$_site"]="$_listen_port"
        [[ -n "$_pp" ]] && TLS_TERM_PP_MAP["$_site"]=1
        TLS_TERM_SITES_ARR+=("$_site")
        ALL_SITE_MAP["$_site"]=1
        ALL_SITES+=("$_site")
    done
fi

# Aliases: SITE_ALIASES=domain.com:www.domain.com,old.example.com,domain2.com:www.domain2.com
if [[ -n "${SITE_ALIASES:-}" ]]; then
    _current_site=""
    split_list ',' "$SITE_ALIASES" _parts
    for _p in "${_parts[@]}"; do
        _p="$(trim_spaces "$_p")"
        [[ -z "$_p" ]] && continue
        if [[ "$_p" == *:* ]]; then
            _current_site="$(lower "$(trim_spaces "${_p%%:*}")")"
            _alias="$(lower "$(trim_spaces "${_p#*:}")")"
            require_hostname "$_current_site" "SITE_ALIASES"
            require_hostname "$_alias" "SITE_ALIASES"
            [[ "$_alias" == "$_current_site" ]] && die "Alias cannot equal primary site in SITE_ALIASES: $_alias"
            SITE_ALIASES_MAP["$_current_site"]="${SITE_ALIASES_MAP["$_current_site"]:-} $_alias"
        elif [[ -n "$_current_site" ]]; then
            _alias="$(lower "$_p")"
            require_hostname "$_alias" "SITE_ALIASES"
            [[ "$_alias" == "$_current_site" ]] && die "Alias cannot equal primary site in SITE_ALIASES: $_alias"
            SITE_ALIASES_MAP["$_current_site"]="${SITE_ALIASES_MAP["$_current_site"]:-} $_alias"
        else
            die "SITE_ALIASES must start with a primary:alias entry before bare aliases: $_p"
        fi
    done
fi

# Custom roots for static sites: STATIC_SITE_ROOTS=domain.com:/custom/htdocs
# Also valid for STATIC_PHP_SITES entries.
if [[ -n "${STATIC_SITE_ROOTS:-}" ]]; then
    split_list ',' "$STATIC_SITE_ROOTS" _parts
    for _p in "${_parts[@]}"; do
        _p="$(trim_spaces "$_p")"
        [[ -z "$_p" ]] && continue
        [[ "$_p" == *:* ]] || die "Malformed STATIC_SITE_ROOTS entry, expected domain:absolute-path: $_p"
        _site="$(lower "$(trim_spaces "${_p%%:*}")")"
        _root="$(trim_spaces "${_p#*:}")"
        require_hostname "$_site" "STATIC_SITE_ROOTS"
        require_safe_path "$_root" "STATIC_SITE_ROOTS root for $_site"
        if [[ "${STATIC_SITE_MAP["$_site"]+isset}" != "isset" \
              && "${STATIC_PHP_SITE_MAP["$_site"]+isset}" != "isset" ]]; then
            die "STATIC_SITE_ROOTS entry for $_site has no matching STATIC_SITES or STATIC_PHP_SITES entry"
        fi
        STATIC_ROOT_MAP["$_site"]="$_root"
    done
fi

# Optional basic auth: BASIC_AUTH_FILES=domain.com:/run/secrets/domain.htpasswd
if [[ -n "${BASIC_AUTH_FILES:-}" ]]; then
    split_list ',' "$BASIC_AUTH_FILES" _parts
    for _p in "${_parts[@]}"; do
        _p="$(trim_spaces "$_p")"
        [[ -z "$_p" ]] && continue
        [[ "$_p" == *:* ]] || die "Malformed BASIC_AUTH_FILES entry, expected domain:absolute-path: $_p"
        _site="$(lower "$(trim_spaces "${_p%%:*}")")"
        _file="$(trim_spaces "${_p#*:}")"
        require_hostname "$_site" "BASIC_AUTH_FILES"
        require_safe_path "$_file" "BASIC_AUTH_FILES path for $_site"
        site_exists "$_site" || die "BASIC_AUTH_FILES entry for $_site has no matching site"
        [[ "${TLS_TERM_MAP["$_site"]+isset}" == "isset" ]] && die "BASIC_AUTH_FILES cannot be used with TLS_TERMINATOR_PROXY site: $_site (no HTTP layer)"
        BASIC_AUTH_MAP["$_site"]="$_file"
    done
fi

# Validate alias ownership and duplicate server names.
for _site in "${ALL_SITES[@]}"; do
    SERVER_NAME_OWNER["$_site"]="$_site"
done

for _site in "${!SITE_ALIASES_MAP[@]}"; do
    site_exists "$_site" || die "SITE_ALIASES primary has no matching site: $_site"
    _deduped_aliases=""
    declare -A _alias_seen=()
    for _alias in ${SITE_ALIASES_MAP["$_site"]}; do
        [[ "${_alias_seen["$_alias"]+isset}" == "isset" ]] && continue
        _alias_seen["$_alias"]=1
        if [[ "${SERVER_NAME_OWNER["$_alias"]+isset}" == "isset" && "${SERVER_NAME_OWNER["$_alias"]}" != "$_site" ]]; then
            die "Hostname $_alias is assigned to both ${SERVER_NAME_OWNER["$_alias"]} and $_site"
        fi
        SERVER_NAME_OWNER["$_alias"]="$_site"
        _deduped_aliases="$_deduped_aliases $_alias"
    done
    SITE_ALIASES_MAP["$_site"]="$_deduped_aliases"
    unset _alias_seen
done

# Internal rewrites: SITE_REWRITES is newline-delimited; each line is
#   <host> <regex> <replacement> [last|break]
# whitespace-separated (so regex commas/colons and replacement slashes/queries
# don't collide with a delimiter). Rewrites are applied server-side with no
# redirect to the client. The replacement must be a path (leading '/') so nginx
# keeps the rewrite internal; an http(s):// target would silently become a 302.
# Only static and static-php sites are supported. Rules attach to the owning
# server block, so a rule may target a primary host or any of its aliases.
if [[ -n "${SITE_REWRITES:-}" ]]; then
    while IFS= read -r _line; do
        _line="$(trim_spaces "$_line")"
        [[ -z "$_line" ]] && continue
        read -r _rw_host _rw_pattern _rw_repl _rw_flag _rw_extra <<< "$_line"
        [[ -z "$_rw_host" || -z "$_rw_pattern" || -z "$_rw_repl" ]] \
            && die "Malformed SITE_REWRITES line, expected '<host> <regex> <replacement> [last|break]': $_line"
        [[ -n "$_rw_extra" ]] \
            && die "Too many fields in SITE_REWRITES line (regex and replacement must not contain whitespace): $_line"
        _rw_host="$(lower "$_rw_host")"
        require_hostname "$_rw_host" "SITE_REWRITES"
        [[ "${SERVER_NAME_OWNER["$_rw_host"]+isset}" == "isset" ]] \
            || die "SITE_REWRITES host must be a configured site or alias: $_rw_host"
        _rw_owner="${SERVER_NAME_OWNER["$_rw_host"]}"
        _rw_mode="$(site_mode "$_rw_owner")"
        case "$_rw_mode" in
            static|static-php) ;;
            *) die "SITE_REWRITES is only valid for static or static-php sites; $_rw_host resolves to $_rw_owner (mode=$_rw_mode)" ;;
        esac
        [[ "$_rw_repl" == /* ]] \
            || die "SITE_REWRITES replacement must be a path starting with '/' (got '$_rw_repl'); use SITE_REDIRECTS for external targets"
        [[ "$_rw_pattern" == *'"'* || "$_rw_repl" == *'"'* ]] \
            && die "SITE_REWRITES fields must not contain a double quote: $_line"
        [[ "$_rw_pattern" == *'\' || "$_rw_repl" == *'\' ]] \
            && die "SITE_REWRITES fields must not end with a backslash: $_line"
        _rw_flag="${_rw_flag:-last}"
        [[ "$_rw_flag" == "last" || "$_rw_flag" == "break" ]] \
            || die "SITE_REWRITES flag must be 'last' or 'break'; got: $_rw_flag (in $_line)"
        SITE_REWRITES_MAP["$_rw_owner"]="${SITE_REWRITES_MAP["$_rw_owner"]:-}    rewrite \"$_rw_pattern\" \"$_rw_repl\" $_rw_flag;"$'\n'
    done <<< "$SITE_REWRITES"
fi

# Per-site IP allow lists: SITE_ALLOWED_IPS is a SEMICOLON-separated list of
# `host:ip[,ip...]` groups (semicolons keep one site's IP list visually distinct
# from the next site's host). Within a group the comma-separated tokens are the
# allowed addresses: IPv4 addresses/CIDRs are bare (1.2.3.4, 1.2.3.0/24) and IPv6
# addresses/CIDRs are bracketed ([2001:db8::1], [2001:db8::/32]). A host may be a
# primary site or any of its aliases; groups accumulate on the owning server
# block. TLS-terminator sites are rejected (no HTTP layer to return 403).
# Absence of any entry for a site means all client IPs are allowed (the default).
if [[ -n "${SITE_ALLOWED_IPS:-}" ]]; then
    split_list ';' "$SITE_ALLOWED_IPS" _ip_groups
    for _g in "${_ip_groups[@]}"; do
        _g="$(trim_spaces "$_g")"
        [[ -z "$_g" ]] && continue
        [[ "$_g" == *:* ]] || die "Malformed SITE_ALLOWED_IPS group, expected host:ip[,ip...]: $_g"
        _ip_label="$(lower "$(trim_spaces "${_g%%:*}")")"
        _ip_list="${_g#*:}"
        require_hostname "$_ip_label" "SITE_ALLOWED_IPS"
        [[ "${SERVER_NAME_OWNER["$_ip_label"]+isset}" == "isset" ]] \
            || die "SITE_ALLOWED_IPS host must be a configured site or alias: $_ip_label"
        _ip_owner="${SERVER_NAME_OWNER["$_ip_label"]}"
        [[ "$(site_mode "$_ip_owner")" == "tls-terminator" ]] \
            && die "SITE_ALLOWED_IPS cannot be used with TLS_TERMINATOR_PROXY site: $_ip_owner (no HTTP layer to return 403)"
        _ip_count=0
        split_list ',' "$_ip_list" _ips
        for _ip in "${_ips[@]}"; do
            _ip="$(trim_spaces "$_ip")"
            [[ -z "$_ip" ]] && continue
            if ! is_allowed_ip "$_ip"; then
                # `host:ip` here is a new group written after a comma instead
                # of a semicolon. Unbracketed IPv6 cannot look like this: the
                # part after its first colon is never a valid address alone.
                _ip_next_host="$(lower "$(trim_spaces "${_ip%%:*}")")"
                _ip_next_addr="$(trim_spaces "${_ip#*:}")"
                if [[ "$_ip" == *:* ]] && is_valid_hostname "$_ip_next_host" && is_allowed_ip "$_ip_next_addr"; then
                    die "SITE_ALLOWED_IPS groups are separated by ';', not ',': $_ip after the addresses of $_ip_label starts a new group (write ...;$_ip)"
                fi
                die "Invalid IP/CIDR in SITE_ALLOWED_IPS for $_ip_label: $_ip (IPv6 must be bracketed, e.g. [2001:db8::/32])"
            fi
            # Strip brackets: nginx allow/deny take the bare IPv6 address.
            _nip="$_ip"
            [[ "$_nip" == \[*\] ]] && _nip="${_nip:1:${#_nip}-2}"
            SITE_ALLOWED_IPS_MAP["$_ip_owner"]="${SITE_ALLOWED_IPS_MAP["$_ip_owner"]:-}    allow $_nip;"$'\n'
            _ip_count=$((_ip_count + 1))
        done
        [[ "$_ip_count" -gt 0 ]] || die "SITE_ALLOWED_IPS group for $_ip_label has no IP addresses: $_g"
    done
fi

DEFAULT_SITE="$(lower "$(trim_spaces "${DEFAULT_SITE:-}")")"
if [[ -n "$DEFAULT_SITE" ]]; then
    site_exists "$DEFAULT_SITE" || die "DEFAULT_SITE must match a configured primary site: $DEFAULT_SITE"
    [[ "${TLS_TERM_MAP["$DEFAULT_SITE"]+isset}" == "isset" ]] && die "DEFAULT_SITE cannot be a TLS_TERMINATOR_PROXY site: $DEFAULT_SITE"
fi

# HTTPS port overrides: HTTPS_PORT_OVERRIDE=host:port,...
if [[ -n "${HTTPS_PORT_OVERRIDE:-}" ]]; then
    split_list ',' "$HTTPS_PORT_OVERRIDE" _parts
    for _p in "${_parts[@]}"; do
        _p="$(trim_spaces "$_p")"
        [[ -z "$_p" ]] && continue
        [[ "$_p" == *:* ]] || die "Malformed HTTPS_PORT_OVERRIDE entry, expected host:port: $_p"
        _host="$(lower "$(trim_spaces "${_p%%:*}")")"
        _port="$(trim_spaces "${_p#*:}")"
        require_hostname "$_host" "HTTPS_PORT_OVERRIDE"
        is_positive_int "$_port" || die "HTTPS_PORT_OVERRIDE port must be a positive integer: $_port"
        [[ "$_port" -le 65535 ]] || die "HTTPS_PORT_OVERRIDE port must be 1-65535: $_port"
        [[ "$_port" -eq 80 ]] && die "HTTPS_PORT_OVERRIDE port 80 is forbidden (reserved for HTTP): $_host:$_port"
        [[ "${SERVER_NAME_OWNER["$_host"]+isset}" == "isset" ]] \
            || die "HTTPS_PORT_OVERRIDE host must be a configured site or alias: $_host"
        _hp_primary="${SERVER_NAME_OWNER["$_host"]}"
        [[ "${TLS_TERM_MAP["$_hp_primary"]+isset}" == "isset" ]] \
            && die "HTTPS_PORT_OVERRIDE cannot be used with TLS_TERMINATOR_PROXY site $_hp_primary (host: $_host)"
        [[ "${HTTPS_PORT_MAP["$_host"]+isset}" == "isset" ]] && die "Duplicate HTTPS_PORT_OVERRIDE entry: $_host"
        HTTPS_PORT_MAP["$_host"]="$_port"
    done
    for _host in "${!HTTPS_PORT_MAP[@]}"; do
        _port="${HTTPS_PORT_MAP["$_host"]}"
        _primary="${SERVER_NAME_OWNER["$_host"]}"
        if [[ "${SITE_HTTPS_PORT["$_primary"]+isset}" == "isset" ]]; then
            [[ "${SITE_HTTPS_PORT["$_primary"]}" == "$_port" ]] \
                || die "Conflicting HTTPS_PORT_OVERRIDE ports for server block $_primary: ${SITE_HTTPS_PORT["$_primary"]} vs $_port (from $_host)"
        else
            SITE_HTTPS_PORT["$_primary"]="$_port"
        fi
    done
fi

# Validate TLS terminator port uniqueness and conflicts.
if [[ ${#TLS_TERM_SITES_ARR[@]} -gt 0 ]]; then
    declare -A _tls_term_ports_seen=()
    for _site in "${TLS_TERM_SITES_ARR[@]}"; do
        _port="${TLS_TERM_PORT_MAP["$_site"]}"
        if [[ "${_tls_term_ports_seen["$_port"]+isset}" == "isset" ]]; then
            die "TLS_TERMINATOR_PROXY listen port $_port is used by both ${_tls_term_ports_seen["$_port"]} and $_site (stream cannot share ports via SNI)"
        fi
        _tls_term_ports_seen["$_port"]="$_site"
        for _hp in "${!SITE_HTTPS_PORT[@]}"; do
            if [[ "${SITE_HTTPS_PORT["$_hp"]}" == "$_port" ]]; then
                die "TLS_TERMINATOR_PROXY listen port $_port ($_site) conflicts with HTTPS_PORT_OVERRIDE port on $_hp"
            fi
        done
        if [[ "$_port" == "443" ]]; then
            for _s in "${ALL_SITES[@]}"; do
                [[ "${TLS_TERM_MAP["$_s"]+isset}" == "isset" ]] && continue
                _sp="$(site_https_port "$_s")"
                if [[ "$_sp" == "443" ]]; then
                    die "TLS_TERMINATOR_PROXY listen port 443 ($_site) conflicts with site $_s on port 443"
                fi
            done
        fi
    done
    unset _tls_term_ports_seen
fi

CLIENT_MAX_BODY_SIZE="${CLIENT_MAX_BODY_SIZE:-16m}"
PROXY_READ_TIMEOUT="${PROXY_READ_TIMEOUT:-60s}"
PROXY_SEND_TIMEOUT="${PROXY_SEND_TIMEOUT:-60s}"
HSTS_MAX_AGE="${HSTS_MAX_AGE:-0}"
OCSP_STAPLING="${OCSP_STAPLING:-0}"
STRICT_SNI="${STRICT_SNI:-1}"
STATIC_FALLBACK_PAGES="${STATIC_FALLBACK_PAGES:-0}"
PROXY_RESOLVER="${PROXY_RESOLVER:-127.0.0.11}"
PROXY_RESOLVER_VALID="${PROXY_RESOLVER_VALID:-5s}"
REAL_IP_HEADER="${REAL_IP_HEADER:-X-Forwarded-For}"
LETSENCRYPT_RENEW_INTERVAL_SECONDS="${LETSENCRYPT_RENEW_INTERVAL_SECONDS:-43200}"
LE_RENEW_BEFORE_DAYS="${LE_RENEW_BEFORE_DAYS:-30}"

# PHP-related env (only meaningful on the -php image with PHP sites configured).
PHP_MEMORY_LIMIT="${PHP_MEMORY_LIMIT:-128M}"
PHP_MAX_EXECUTION_TIME="${PHP_MAX_EXECUTION_TIME:-30}"
PHP_FPM_PROFILE_RAW="${PHP_FPM_PROFILE:-M}"
PHP_FPM_PROFILE="$(upper "$(trim_spaces "$PHP_FPM_PROFILE_RAW")")"

if [[ "$PROXY_RESOLVER" != "default" ]]; then
    [[ "$PROXY_RESOLVER" =~ ^[A-Za-z0-9.:]+$ ]] || die "PROXY_RESOLVER must be an IP/hostname or 'default'; got: $PROXY_RESOLVER"
    is_safe_duration "$PROXY_RESOLVER_VALID" || die "PROXY_RESOLVER_VALID must look like 5s, 10s, or 30s; got: $PROXY_RESOLVER_VALID"
fi
is_safe_size "$CLIENT_MAX_BODY_SIZE" || die "CLIENT_MAX_BODY_SIZE must look like 16m, 512k, or 1g"
is_safe_duration "$PROXY_READ_TIMEOUT" || die "PROXY_READ_TIMEOUT must look like 60s, 5m, or 1h"
is_safe_duration "$PROXY_SEND_TIMEOUT" || die "PROXY_SEND_TIMEOUT must look like 60s, 5m, or 1h"
[[ "$HSTS_MAX_AGE" =~ ^[0-9]+$ ]] || die "HSTS_MAX_AGE must be a non-negative integer"
[[ "$OCSP_STAPLING" == "0" || "$OCSP_STAPLING" == "1" ]] || die "OCSP_STAPLING must be 0 or 1"
[[ "$STRICT_SNI" == "0" || "$STRICT_SNI" == "1" ]] || die "STRICT_SNI must be 0 or 1"
[[ "$STATIC_FALLBACK_PAGES" == "0" || "$STATIC_FALLBACK_PAGES" == "1" ]] || die "STATIC_FALLBACK_PAGES must be 0 or 1"
[[ "$REAL_IP_HEADER" =~ ^[A-Za-z0-9-]+$ ]] || die "REAL_IP_HEADER must be an HTTP header name"
is_positive_int "$LETSENCRYPT_RENEW_INTERVAL_SECONDS" || die "LETSENCRYPT_RENEW_INTERVAL_SECONDS must be a positive integer"
is_positive_int "$LE_RENEW_BEFORE_DAYS" || die "LE_RENEW_BEFORE_DAYS must be a positive integer"
if [[ -n "${LETSENCRYPT_SERVER:-}" ]]; then
    if [[ "$LETSENCRYPT_SERVER" != https://* ]] || ! is_safe_url "$LETSENCRYPT_SERVER"; then
        die "LETSENCRYPT_SERVER must be an https:// ACME directory URL; got: $LETSENCRYPT_SERVER"
    fi
    [[ "${LETSENCRYPT_STAGING:-0}" == "1" ]] \
        && die "LETSENCRYPT_SERVER and LETSENCRYPT_STAGING=1 both choose the ACME server; set only one"
fi

is_php_memory_limit "$PHP_MEMORY_LIMIT" || die "PHP_MEMORY_LIMIT must look like 128M, 256M, 1G, or -1; got: $PHP_MEMORY_LIMIT"
is_non_negative_int "$PHP_MAX_EXECUTION_TIME" || die "PHP_MAX_EXECUTION_TIME must be a non-negative integer (0 = unlimited); got: $PHP_MAX_EXECUTION_TIME"
case "$PHP_FPM_PROFILE" in
    S|M|L|XL|XXL) ;;
    *) die "PHP_FPM_PROFILE must be one of S, M, L, XL, XXL (case-insensitive); got: $PHP_FPM_PROFILE_RAW" ;;
esac

# Derived values used by both nginx and PHP configs.
PHP_UPLOAD_LIMIT="$(nginx_size_to_php "$CLIENT_MAX_BODY_SIZE")"
PHP_REQUEST_TERMINATE_TIMEOUT=$((PHP_MAX_EXECUTION_TIME + 5))
FASTCGI_READ_TIMEOUT_SECONDS=$((PHP_MAX_EXECUTION_TIME + 30))

# Long-lived streaming paths: PROXY_STREAM_PATHS=host:/path[:timeout],...
# Comma-separated `host:/path-prefix[:timeout]` entries. The host is everything
# before the FIRST colon; the optional timeout is everything after the LAST one
# (unambiguous because is_safe_path forbids colons in the path). Each entry adds
# one `location ^~ <path>` to that site's HTTPS block with response buffering
# disabled and its own read/send timeouts, so a Server-Sent Events stream is
# delivered as it is produced instead of being buffered until the response ends
# (which for SSE never happens) and cut by the global PROXY_READ_TIMEOUT.
#
# Parsed here rather than beside the other per-site variables because the
# PROXY_RESOLVER validation below needs the resolved resolver mode.
if [[ -n "${PROXY_STREAM_PATHS:-}" ]]; then
    split_list ',' "$PROXY_STREAM_PATHS" _parts
    for _p in "${_parts[@]}"; do
        _p="$(trim_spaces "$_p")"
        [[ -z "$_p" ]] && continue
        [[ "$_p" == *:* ]] || die "Malformed PROXY_STREAM_PATHS entry, expected host:/path[:timeout]: $_p"
        _ps_host="$(lower "$(trim_spaces "${_p%%:*}")")"
        _ps_rest="$(trim_spaces "${_p#*:}")"
        if [[ "$_ps_rest" == *:* ]]; then
            _ps_path="$(trim_spaces "${_ps_rest%:*}")"
            _ps_timeout="$(trim_spaces "${_ps_rest##*:}")"
        else
            _ps_path="$_ps_rest"
            _ps_timeout="10m"
        fi
        require_hostname "$_ps_host" "PROXY_STREAM_PATHS"
        [[ "${SERVER_NAME_OWNER["$_ps_host"]+isset}" == "isset" ]] \
            || die "PROXY_STREAM_PATHS host must be a configured site or alias: $_ps_host"
        _ps_owner="${SERVER_NAME_OWNER["$_ps_host"]}"
        _ps_mode="$(site_mode "$_ps_owner")"
        [[ "$_ps_mode" == "proxy" ]] \
            || die "PROXY_STREAM_PATHS is only valid for PROXY_SITES; $_ps_host resolves to $_ps_owner (mode=$_ps_mode)"
        is_safe_path "$_ps_path" \
            || die "PROXY_STREAM_PATHS path must be an absolute path containing only letters, numbers, dot, dash, underscore, and slash: $_ps_path (in $_p)"
        # nginx treats `location ^~ /` and `location /` as the same location and
        # refuses to start, so '/' has to be rejected here rather than at nginx -t.
        [[ "$_ps_path" == "/" ]] \
            && die "PROXY_STREAM_PATHS path must be more specific than '/' (in $_p); nginx treats 'location ^~ /' and 'location /' as the same location"
        is_safe_duration "$_ps_timeout" \
            || die "PROXY_STREAM_PATHS timeout must look like 30s, 10m, or 1h; got: $_ps_timeout (in $_p)"
        [[ "${PROXY_STREAM_SEEN["$_ps_owner|$_ps_path"]+isset}" == "isset" ]] \
            && die "Duplicate PROXY_STREAM_PATHS path for $_ps_owner: $_ps_path (nginx rejects duplicate locations)"
        # With PROXY_RESOLVER=default the generated proxy_pass carries a URI, and
        # inside a prefix location nginx substitutes that URI for the matched
        # prefix — so an upstream with a path of its own cannot be reproduced
        # faithfully. Refuse rather than silently route the stream somewhere else.
        if [[ "$PROXY_RESOLVER" == "default" ]] && proxy_url_has_path "${PROXY_MAP["$_ps_owner"]}"; then
            die "PROXY_STREAM_PATHS on $_ps_owner needs a resolver: with PROXY_RESOLVER=default and an upstream that carries a path (${PROXY_MAP["$_ps_owner"]}), a prefix location would rewrite the upstream path. Set PROXY_RESOLVER to a resolver address (e.g. 127.0.0.11), or point the upstream at the host root."
        fi
        PROXY_STREAM_SEEN["$_ps_owner|$_ps_path"]=1
        PROXY_STREAM_MAP["$_ps_owner"]="${PROXY_STREAM_MAP["$_ps_owner"]:-}$_ps_path $_ps_timeout"$'\n'
    done
fi

# HTTP/3: HTTP3_SITES=host1,host2 | '*' (every eligible site) | '' (disabled).
# An empty value is identical to the variable being absent. A host may be a
# primary or an alias and resolves to the owning server block. '*' skips
# TLS-terminator sites silently -- they are layer 4 and have no HTTP layer --
# whereas naming one explicitly is an error, since that asks for something
# impossible rather than "everything that can".
HTTP3_SITES_RAW="$(trim_spaces "${HTTP3_SITES:-}")"
if [[ -n "$HTTP3_SITES_RAW" ]]; then
    nginx -V 2>&1 | grep -q 'http_v3_module' \
        || die "HTTP3_SITES is set but this nginx build has no HTTP/3 support (--with-http_v3_module is absent)"
    if [[ "$HTTP3_SITES_RAW" == "*" ]]; then
        for _site in "${ALL_SITES[@]}"; do
            [[ "$(site_mode "$_site")" == "tls-terminator" ]] && continue
            HTTP3_SITE_MAP["$_site"]=1
        done
    else
        [[ "$HTTP3_SITES_RAW" == *"*"* ]] \
            && die "HTTP3_SITES '*' selects every site and cannot be combined with other entries; got: $HTTP3_SITES_RAW"
        split_list ',' "$HTTP3_SITES_RAW" _parts
        for _p in "${_parts[@]}"; do
            _h3_host="$(lower "$(trim_spaces "$_p")")"
            [[ -z "$_h3_host" ]] && continue
            require_hostname "$_h3_host" "HTTP3_SITES"
            [[ "${SERVER_NAME_OWNER["$_h3_host"]+isset}" == "isset" ]] \
                || die "HTTP3_SITES host must be a configured site or alias: $_h3_host"
            _h3_owner="${SERVER_NAME_OWNER["$_h3_host"]}"
            [[ "$(site_mode "$_h3_owner")" == "tls-terminator" ]] \
                && die "HTTP3_SITES cannot be used with TLS_TERMINATOR_PROXY site: $_h3_owner (HTTP/3 is an HTTP-layer protocol; stream sites have no HTTP layer)"
            HTTP3_SITE_MAP["$_h3_owner"]=1
        done
    fi
    for _site in "${!HTTP3_SITE_MAP[@]}"; do
        HTTP3_PORTS["$(site_https_port "$_site")"]=1
    done
fi

# robots.txt: ROBOTS_TXT_DENY_HOSTS / ROBOTS_TXT_ALLOW_HOSTS = host1,host2 |
# '*' (every site with an HTTP layer) | '' (off). Hosts may be aliases and
# resolve to the owning site, as for HTTP3_SITES; TLS-terminator sites have no
# HTTP layer, so '*' skips them and naming one is an error. A site in both
# lists is denied, except that an explicit ALLOW entry beats DENY='*'. Sites in
# neither list are untouched: /robots.txt goes to the site like any request.
declare -A _robots_deny=() _robots_allow=()
_robots_deny_all=0
_robots_allow_all=0
parse_robots_hosts() {
    local var="$1" value="${!1:-}"
    local -n _rh_set="$2" _rh_all="$3"
    [[ -n "$value" ]] || return 0
    if [[ "$value" == "*" ]]; then
        _rh_all=1
        return 0
    fi
    [[ "$value" == *"*"* ]] \
        && die "$var '*' selects every site and cannot be combined with other entries; got: $value"
    local _rh_p _rh_host _rh_owner
    split_list ',' "$value" _parts
    for _rh_p in "${_parts[@]}"; do
        _rh_host="$(lower "$(trim_spaces "$_rh_p")")"
        [[ -z "$_rh_host" ]] && continue
        require_hostname "$_rh_host" "$var"
        [[ "${SERVER_NAME_OWNER["$_rh_host"]+isset}" == "isset" ]] \
            || die "$var host must be a configured site or alias: $_rh_host"
        _rh_owner="${SERVER_NAME_OWNER["$_rh_host"]}"
        [[ "$(site_mode "$_rh_owner")" == "tls-terminator" ]] \
            && die "$var cannot be used with TLS_TERMINATOR_PROXY site: $_rh_owner (no HTTP layer to serve robots.txt)"
        _rh_set["$_rh_owner"]=1
    done
}
parse_robots_hosts ROBOTS_TXT_DENY_HOSTS _robots_deny _robots_deny_all
parse_robots_hosts ROBOTS_TXT_ALLOW_HOSTS _robots_allow _robots_allow_all
for _site in "${ALL_SITES[@]}"; do
    [[ "$(site_mode "$_site")" == "tls-terminator" ]] && continue
    _r_deny=0
    _r_allow=0
    [[ "$_robots_deny_all" == "1" || "${_robots_deny["$_site"]+isset}" == "isset" ]] && _r_deny=1
    [[ "$_robots_allow_all" == "1" || "${_robots_allow["$_site"]+isset}" == "isset" ]] && _r_allow=1
    if [[ "$_r_deny" == "1" && "$_r_allow" == "1" ]]; then
        # Only DENY='*' against an explicit ALLOW entry goes to ALLOW.
        if [[ "$_robots_deny_all" == "1" && "$_robots_allow_all" != "1" ]]; then
            ROBOTS_MAP["$_site"]=allow
        else
            ROBOTS_MAP["$_site"]=deny
        fi
    elif [[ "$_r_deny" == "1" ]]; then
        ROBOTS_MAP["$_site"]=deny
    elif [[ "$_r_allow" == "1" ]]; then
        ROBOTS_MAP["$_site"]=allow
    fi
done
if [[ ${#ROBOTS_MAP[@]} -gt 0 ]]; then
    mkdir -p "$ROBOTS_DIR/deny" "$ROBOTS_DIR/allow"
    printf 'User-agent: *\nDisallow: /\n' > "$ROBOTS_DIR/deny/robots.txt"
    printf 'User-agent: *\nDisallow:\n' > "$ROBOTS_DIR/allow/robots.txt"
    chmod 644 "$ROBOTS_DIR/deny/robots.txt" "$ROBOTS_DIR/allow/robots.txt"
fi

# Certificate settings: REUSE_CERT_KEYS, CERT_KEY_TYPE and CERT_EXPORT_*.
# Hosts may be aliases and resolve to the owning site, whose certificate also
# covers the alias. Unset, none of them changes anything.
#
# cert_site_list <var> <map>: '*' selects every site, otherwise a comma list.
cert_site_list() {
    local var="$1" value="${!1:-}"
    local -n _cs_map="$2"
    local _cs_p _cs_host _cs_site
    if [[ "$value" == "*" ]]; then
        for _cs_site in "${ALL_SITES[@]}"; do
            _cs_map["$_cs_site"]=1
        done
        return 0
    fi
    [[ "$value" == *"*"* ]] \
        && die "$var '*' selects every site and cannot be combined with other entries; got: $value"
    split_list ',' "$value" _parts
    for _cs_p in "${_parts[@]}"; do
        _cs_host="$(lower "$(trim_spaces "$_cs_p")")"
        [[ -z "$_cs_host" ]] && continue
        require_hostname "$_cs_host" "$var"
        [[ "${SERVER_NAME_OWNER["$_cs_host"]+isset}" == "isset" ]] \
            || die "$var host must be a configured site or alias: $_cs_host"
        _cs_map["${SERVER_NAME_OWNER["$_cs_host"]}"]=1
    done
}

# REUSE_CERT_KEYS: unset or 0 = off (a new key at every renewal), 1 or '*' =
# every site, otherwise a list of sites. Once set, every site's choice is
# passed to certbot explicitly, so taking a site off the list turns reuse off.
declare -A CERT_REUSE_MAP=()
CERT_REUSE_EXPLICIT=0
case "${REUSE_CERT_KEYS:-}" in
    ""|0) ;;
    1) REUSE_CERT_KEYS="*" ;;
esac
if [[ -n "${REUSE_CERT_KEYS:-}" ]]; then
    CERT_REUSE_EXPLICIT=1
    [[ "$REUSE_CERT_KEYS" != "0" ]] && cert_site_list REUSE_CERT_KEYS CERT_REUSE_MAP
fi

# CERT_KEY_TYPE: an optional default type and optional host:type entries,
# e.g. "ecdsa-p384" or "ecdsa-p256,old.example.com:rsa-2048". Unset leaves the
# choice to certbot (ECDSA P-256 for new certificates).
declare -A CERT_KEY_TYPE_MAP=()
CERT_KEY_TYPE_DEFAULT=""
if [[ -n "${CERT_KEY_TYPE:-}" ]]; then
    split_list ',' "$CERT_KEY_TYPE" _parts
    for _p in "${_parts[@]}"; do
        _p="$(lower "$(trim_spaces "$_p")")"
        [[ -z "$_p" ]] && continue
        if [[ "$_p" == *:* ]]; then
            _kt_host="$(trim_spaces "${_p%%:*}")"
            _kt_type="$(trim_spaces "${_p#*:}")"
            require_hostname "$_kt_host" CERT_KEY_TYPE
            [[ "${SERVER_NAME_OWNER["$_kt_host"]+isset}" == "isset" ]] \
                || die "CERT_KEY_TYPE host must be a configured site or alias: $_kt_host"
            is_cert_key_type "$_kt_type" \
                || die "CERT_KEY_TYPE for $_kt_host must be one of ecdsa-p256, ecdsa-p384, rsa-2048, rsa-3072, rsa-4096; got: $_kt_type"
            CERT_KEY_TYPE_MAP["${SERVER_NAME_OWNER["$_kt_host"]}"]="$_kt_type"
        else
            is_cert_key_type "$_p" \
                || die "CERT_KEY_TYPE must be one of ecdsa-p256, ecdsa-p384, rsa-2048, rsa-3072, rsa-4096 (optionally host:type entries); got: $_p"
            [[ -n "$CERT_KEY_TYPE_DEFAULT" ]] \
                && die "CERT_KEY_TYPE has more than one default type: $CERT_KEY_TYPE_DEFAULT and $_p"
            CERT_KEY_TYPE_DEFAULT="$_p"
        fi
    done
fi
site_key_type() {
    printf '%s' "${CERT_KEY_TYPE_MAP["$1"]:-$CERT_KEY_TYPE_DEFAULT}"
}

# CERT_EXPORT_DIR / CERT_EXPORT_SITES / CERT_EXPORT_GID: export the listed
# sites' CA-issued certificates for co-located consumers.
declare -A CERT_EXPORT_MAP=()
CERT_EXPORT_GID="${CERT_EXPORT_GID:-0}"
if [[ -n "${CERT_EXPORT_DIR:-}" ]]; then
    CERT_EXPORT_DIR="${CERT_EXPORT_DIR%/}"
    if [[ -z "$CERT_EXPORT_DIR" || "$CERT_EXPORT_DIR/" == *"/../"* || "$CERT_EXPORT_DIR/" == *"/./"* ]] \
            || ! is_safe_path "$CERT_EXPORT_DIR"; then
        die "CERT_EXPORT_DIR must be an absolute path; got: $CERT_EXPORT_DIR"
    fi
    [[ "$CERT_EXPORT_DIR" == "/ssl" || "$CERT_EXPORT_DIR" == /ssl/* ]] \
        && die "CERT_EXPORT_DIR must not be inside /ssl, which holds certbot's account key; use a volume of its own"
    if [[ ! "$CERT_EXPORT_GID" =~ ^[0-9]{1,10}$ ]] || (( 10#$CERT_EXPORT_GID > 2147483647 )); then
        die "CERT_EXPORT_GID must be a numeric group id; got: $CERT_EXPORT_GID"
    fi
    CERT_EXPORT_GID=$((10#$CERT_EXPORT_GID))
    [[ -n "${CERT_EXPORT_SITES:-}" ]] && cert_site_list CERT_EXPORT_SITES CERT_EXPORT_MAP
elif [[ -n "${CERT_EXPORT_SITES:-}" ]]; then
    die "CERT_EXPORT_SITES needs CERT_EXPORT_DIR, the directory to export to"
fi

# The management API (PROXY_API_*): off unless PROXY_API_ENABLE=1. Off means
# no process and no socket; the other PROXY_API_* settings are then ignored.
PROXY_API_ENABLED=0
PROXY_API_CONFIG=/etc/nginx-auto-tls-proxy/api/config.json
declare -A PROXY_API_CLIENT_MAP=()
declare -A PROXY_API_GRANTS=()
declare -A PROXY_API_UPSTREAM_MAP=()
if [[ "${PROXY_API_ENABLE:-0}" == "1" ]]; then
    PROXY_API_ENABLED=1
    PROXY_API_SOCKET="${PROXY_API_SOCKET:-/run/proxy-api/api.sock}"
    PROXY_API_GID="${PROXY_API_GID:-0}"
    PROXY_API_FORCE_INTERVAL="${PROXY_API_FORCE_INTERVAL:-3600}"
    PROXY_API_ORDERS_PER_HOUR="${PROXY_API_ORDERS_PER_HOUR:-20}"
    PROXY_API_DELETE_GRACE_DAYS="${PROXY_API_DELETE_GRACE_DAYS:-30}"
    if [[ "$PROXY_API_SOCKET" == */ || "$PROXY_API_SOCKET/" == *"/../"* || "$PROXY_API_SOCKET/" == *"/./"* ]] \
            || ! is_safe_path "$PROXY_API_SOCKET" || [[ "$(dirname "$PROXY_API_SOCKET")" == "/" ]]; then
        die "PROXY_API_SOCKET must be an absolute path below a directory, such as /run/proxy-api/api.sock; got: $PROXY_API_SOCKET"
    fi
    [[ "$PROXY_API_SOCKET" == /ssl/* ]] \
        && die "PROXY_API_SOCKET must not be inside /ssl; give the socket a volume of its own"
    if [[ ! "$PROXY_API_GID" =~ ^[0-9]{1,10}$ ]] || (( 10#$PROXY_API_GID > 2147483647 )); then
        die "PROXY_API_GID must be a numeric group id; got: $PROXY_API_GID"
    fi
    PROXY_API_GID=$((10#$PROXY_API_GID))
    is_non_negative_int "$PROXY_API_FORCE_INTERVAL" \
        || die "PROXY_API_FORCE_INTERVAL must be a number of seconds; got: $PROXY_API_FORCE_INTERVAL"
    is_positive_int "$PROXY_API_ORDERS_PER_HOUR" \
        || die "PROXY_API_ORDERS_PER_HOUR must be a positive integer; got: $PROXY_API_ORDERS_PER_HOUR"
    is_non_negative_int "$PROXY_API_DELETE_GRACE_DAYS" \
        || die "PROXY_API_DELETE_GRACE_DAYS must be a number of days; got: $PROXY_API_DELETE_GRACE_DAYS"
    # Managed sites are served on port 443, which a stream site cannot share.
    for _site in "${TLS_TERM_SITES_ARR[@]}"; do
        [[ "${TLS_TERM_PORT_MAP["$_site"]}" == "443" ]] \
            && die "PROXY_API_ENABLE=1 serves managed sites on port 443, which TLS_TERMINATOR_PROXY site $_site uses; give it another port"
    done

    # PROXY_API_CLIENTS=name:/path/to/token-file[,name:file...]
    [[ -n "${PROXY_API_CLIENTS:-}" ]] \
        || die "PROXY_API_ENABLE=1 needs PROXY_API_CLIENTS (name:/run/secrets/token-file[,...])"
    split_list ',' "$PROXY_API_CLIENTS" _parts
    for _p in "${_parts[@]}"; do
        _p="$(trim_spaces "$_p")"
        [[ -z "$_p" ]] && continue
        [[ "$_p" == *:* ]] || die "PROXY_API_CLIENTS entries look like name:/path/to/token-file; got: $_p"
        _c_name="$(trim_spaces "${_p%%:*}")"
        _c_file="$(trim_spaces "${_p#*:}")"
        [[ "$_c_name" =~ ^[a-z0-9][a-z0-9_-]{0,31}$ ]] \
            || die "PROXY_API_CLIENTS name must be 1-32 lowercase letters, digits, '-' or '_': $_c_name"
        [[ "${PROXY_API_CLIENT_MAP["$_c_name"]+isset}" == "isset" ]] && die "PROXY_API_CLIENTS lists $_c_name twice"
        is_safe_path "$_c_file" || die "PROXY_API_CLIENTS token file of $_c_name must be an absolute path; got: $_c_file"
        [[ -f "$_c_file" && -r "$_c_file" ]] || die "PROXY_API_CLIENTS token file of $_c_name is missing or unreadable: $_c_file"
        _c_token="$(trim_spaces "$(<"$_c_file")")"
        [[ ${#_c_token} -ge 32 && "$_c_token" =~ ^[!-~]+$ ]] \
            || die "PROXY_API_CLIENTS token of $_c_name ($_c_file) must be at least 32 printable characters without spaces"
        PROXY_API_CLIENT_MAP["$_c_name"]="$_c_file"
    done
    unset _c_token
    [[ ${#PROXY_API_CLIENT_MAP[@]} -gt 0 ]] || die "PROXY_API_CLIENTS names no clients"

    # PROXY_API_SITES=name:host|host[,name:host...]: sites from the
    # environment whose certificates a client may renew and rotate.
    if [[ -n "${PROXY_API_SITES:-}" ]]; then
        split_list ',' "$PROXY_API_SITES" _parts
        for _p in "${_parts[@]}"; do
            _p="$(trim_spaces "$_p")"
            [[ -z "$_p" ]] && continue
            [[ "$_p" == *:* ]] || die "PROXY_API_SITES entries look like client:host|host; got: $_p"
            _c_name="$(trim_spaces "${_p%%:*}")"
            [[ "${PROXY_API_CLIENT_MAP["$_c_name"]+isset}" == "isset" ]] \
                || die "PROXY_API_SITES names a client that is not in PROXY_API_CLIENTS: $_c_name"
            split_list '|' "${_p#*:}" _hosts
            for _h in "${_hosts[@]}"; do
                _h="$(lower "$(trim_spaces "$_h")")"
                [[ -z "$_h" ]] && continue
                require_hostname "$_h" PROXY_API_SITES
                [[ "${SERVER_NAME_OWNER["$_h"]+isset}" == "isset" ]] \
                    || die "PROXY_API_SITES host must be a configured site or alias: $_h"
                PROXY_API_GRANTS["$_c_name"]+="${SERVER_NAME_OWNER["$_h"]} "
            done
        done
    fi

    # PROXY_API_UPSTREAMS=name:http://host:port|...[,name:...]: the only
    # upstreams a client's managed sites may route to. Scheme, host and
    # optional port; no path.
    if [[ -n "${PROXY_API_UPSTREAMS:-}" ]]; then
        split_list ',' "$PROXY_API_UPSTREAMS" _parts
        for _p in "${_parts[@]}"; do
            _p="$(trim_spaces "$_p")"
            [[ -z "$_p" ]] && continue
            [[ "$_p" == *:* ]] || die "PROXY_API_UPSTREAMS entries look like client:http://host:port|...; got: $_p"
            _c_name="$(trim_spaces "${_p%%:*}")"
            [[ "${PROXY_API_CLIENT_MAP["$_c_name"]+isset}" == "isset" ]] \
                || die "PROXY_API_UPSTREAMS names a client that is not in PROXY_API_CLIENTS: $_c_name"
            split_list '|' "${_p#*:}" _hosts
            for _u in "${_hosts[@]}"; do
                _u="$(lower "$(trim_spaces "$_u")")"
                [[ -z "$_u" ]] && continue
                [[ "$_u" =~ ^(https?://[a-z0-9]([a-z0-9.-]*[a-z0-9])?)(:([0-9]{1,5}))?/?$ ]] \
                    || die "PROXY_API_UPSTREAMS URL must look like http://host:port, without a path; got: $_u"
                _u="${BASH_REMATCH[1]}"
                if [[ -n "${BASH_REMATCH[4]}" ]]; then
                    (( 10#${BASH_REMATCH[4]} >= 1 && 10#${BASH_REMATCH[4]} <= 65535 )) \
                        || die "PROXY_API_UPSTREAMS port must be 1-65535; got: $_u:${BASH_REMATCH[4]}"
                    _u+=":$(( 10#${BASH_REMATCH[4]} ))"
                fi
                PROXY_API_UPSTREAM_MAP["$_c_name"]+="$_u "
            done
        done
    fi
else
    for _setting in PROXY_API_SOCKET PROXY_API_GID PROXY_API_CLIENTS PROXY_API_SITES \
        PROXY_API_FORCE_INTERVAL PROXY_API_ORDERS_PER_HOUR PROXY_API_UPSTREAMS \
        PROXY_API_DELETE_GRACE_DAYS; do
        [[ -n "${!_setting:-}" ]] && warn "$_setting is ignored: the management API is off (PROXY_API_ENABLE=1 turns it on)"
    done
fi

# `reuseport` may appear on only one listen directive per address:port, and QUIC
# needs it: without it the workers share one UDP socket and packets land on
# workers that do not hold the connection, so handshakes stall intermittently.
# Normally the per-port catch-all owns it. With STRICT_SNI=0 there is no
# catch-all on HTTPS_PORT_OVERRIDE ports, so the first HTTP/3 site on such a
# port carries it instead -- and unknown-SNI fall-through then differs between
# HTTP/2 and HTTP/3, which we say out loud.
if [[ "$STRICT_SNI" != "1" && ${#HTTP3_SITE_MAP[@]} -gt 0 ]]; then
    for _site in "${ALL_SITES[@]}"; do
        site_has_http3 "$_site" || continue
        _h3_port="$(site_https_port "$_site")"
        [[ "$_h3_port" == "443" ]] && continue
        [[ "${HTTP3_REUSEPORT_SITE["$_h3_port"]+isset}" == "isset" ]] && continue
        HTTP3_REUSEPORT_SITE["$_h3_port"]="$_site"
        warn "STRICT_SNI=0 and HTTP/3 on port $_h3_port: an unknown SNI falls through to the first site on that port over HTTP/2, but to $_site over HTTP/3. STRICT_SNI=1 (the default) rejects unknown SNI on both."
    done
fi

log "Sites: ${ALL_SITES[*]:-<none>}"

# Prepare static roots and placeholder content (for both static and static-php sites).
for _site in "${STATIC_SITES_ARR[@]}" "${STATIC_PHP_SITES_ARR[@]}"; do
    _dir="$(site_static_root "$_site")"
    mkdir -p "$_dir"
    if [[ ! -f "$_dir/index.html" ]]; then
        log "Creating placeholder index.html for $_site in $_dir"
        cat > "$_dir/index.html" <<HTMLEOF
<!DOCTYPE html>
<html>
<head><title>$_site</title></head>
<body>
<h1>$(hostname)</h1>
<p>Site: $_site</p>
</body>
</html>
HTMLEOF
    fi
    if [[ "$STATIC_FALLBACK_PAGES" == "1" && ! -f "$_dir/404.html" ]]; then
        cat > "$_dir/404.html" <<HTMLEOF
<!DOCTYPE html>
<html>
<head><title>Not found - $_site</title></head>
<body>
<h1>Not found</h1>
<p>Site: $_site</p>
</body>
</html>
HTMLEOF
    fi
    if [[ "$STATIC_FALLBACK_PAGES" == "1" && ! -f "$_dir/50x.html" ]]; then
        cat > "$_dir/50x.html" <<HTMLEOF
<!DOCTYPE html>
<html>
<head><title>Server error - $_site</title></head>
<body>
<h1>Server error</h1>
<p>Site: $_site</p>
</body>
</html>
HTMLEOF
    fi
done

create_selfsigned_cert() {
    local site="$1"
    local ssl_dir="/ssl/$site"

    if [[ -f "$ssl_dir/ssl.crt" && -f "$ssl_dir/ssl.key" ]]; then
        log "Cert already present for $site ($(cert_source "$site"))"
        return 0
    fi

    log "Generating self-signed cert for $site"
    mkdir -p "$ssl_dir"

    local san="DNS:$site"
    local alias
    for alias in $(site_aliases "$site"); do
        san="$san,DNS:$alias"
    done

    # X.509 limits the common name to 64 characters, and openssl refuses a
    # longer one. Clients match the SAN, so a longer hostname goes there only.
    local subject="/CN=$site"
    (( ${#site} > 64 )) && subject="/CN=nginx-auto-tls-proxy"

    if ! openssl req -x509 \
            -newkey rsa:2048 \
            -keyout "$ssl_dir/ssl.key" \
            -out    "$ssl_dir/ssl.crt" \
            -days   365 \
            -nodes \
            -subj   "$subject" \
            -addext "subjectAltName=$san" \
            2>/dev/null; then
        err "openssl failed for $site"
        return 1
    fi

    cp "$ssl_dir/ssl.crt" "$ssl_dir/chain.crt"
    chmod 600 "$ssl_dir/ssl.key"
    log "Self-signed cert created for $site (SAN: $san)"
}

for _site in "${ALL_SITES[@]}"; do
    create_selfsigned_cert "$_site" || warn "Could not create cert for $_site"
done

generate_real_ip_config() {
    [[ -n "${REAL_IP_FROM:-}" ]] || return 0
    local conf="/etc/nginx/conf.d/nginx-auto-tls-proxy-01-real-ip.conf"
    : > "$conf"
    split_list ',' "$REAL_IP_FROM" _real_ip_sources
    local source
    for source in "${_real_ip_sources[@]}"; do
        source="$(trim_spaces "$source")"
        [[ -z "$source" ]] && continue
        [[ "$source" =~ ^[A-Za-z0-9:./_-]+$ ]] || die "Unsafe REAL_IP_FROM value: $source"
        printf 'set_real_ip_from %s;\n' "$source" >> "$conf"
    done
    cat >> "$conf" <<EOF
real_ip_header $REAL_IP_HEADER;
real_ip_recursive on;
EOF
}

generate_stream_config() {
    local site="$1"
    local conf="/etc/nginx/stream.d/nginx-auto-tls-proxy-${site}.conf"
    local listen_port="${TLS_TERM_PORT_MAP["$site"]}"
    local backend="${TLS_TERM_MAP["$site"]}"
    local var_slug="${site//[^a-zA-Z0-9]/_}"

    local resolver_lines=""
    local proxy_pass_line=""
    if [[ "$PROXY_RESOLVER" != "default" ]]; then
        resolver_lines="    resolver $PROXY_RESOLVER valid=$PROXY_RESOLVER_VALID;
    resolver_timeout 3s;"
        # One variable name for every stream server, not one per site: nginx
        # keeps variable names in a hash with 64-byte buckets, so per-site
        # names derived from the hostname made nginx refuse to start for
        # hostnames of 39+ characters. `set` runs per connection in its own
        # server block, so sharing the name does not mix up backends.
        proxy_pass_line="    set \$natp_backend $backend;
    proxy_pass \$natp_backend;"
    else
        if [[ "${OCSP_STAPLING:-0}" == "1" ]]; then
            resolver_lines="    resolver 1.1.1.1 1.0.0.1 valid=300s;
    resolver_timeout 5s;"
        fi
        proxy_pass_line="    proxy_pass $backend;"
    fi

    local pp_line=""
    [[ "${TLS_TERM_PP_MAP["$site"]+isset}" == "isset" ]] && pp_line="    proxy_protocol on;"

    local ocsp_lines=""
    if [[ "${OCSP_STAPLING:-0}" == "1" ]]; then
        ocsp_lines="    ssl_trusted_certificate /ssl/$site/chain.crt;
    ssl_stapling on;
    ssl_stapling_verify on;"
    fi

    cat > "$conf" <<NGINXEOF
server {
    listen $listen_port ssl;
    ssl_certificate     /ssl/$site/ssl.crt;
    ssl_certificate_key /ssl/$site/ssl.key;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers on;
    ssl_ciphers ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256;
    ssl_session_cache shared:STREAM_SSL_${var_slug}:1m;
    ssl_session_timeout 10m;
    ssl_session_tickets off;
$ocsp_lines

$resolver_lines
$proxy_pass_line
$pp_line
    proxy_timeout $PROXY_READ_TIMEOUT;
    proxy_connect_timeout $PROXY_SEND_TIMEOUT;
}
NGINXEOF

    log "Stream config written for $site (port=$listen_port backend=$backend)"
}

generate_site_config() {
    local site="$1"
    local conf="/etc/nginx/conf.d/nginx-auto-tls-proxy-${site}.conf"
    local server_names="$site"
    local alias
    local mode
    mode="$(site_mode "$site")"
    local site_port
    site_port="$(site_https_port "$site")"

    # HTTP/3 fragments. Both carry their own trailing newline and are
    # interpolated at the start of an existing line, so a site without HTTP/3
    # yields byte-identical output to before the feature existed.
    local _h3_listen="" _h3_altsvc=""
    if site_has_http3 "$site"; then
        local _h3_rp=""
        [[ "${HTTP3_REUSEPORT_SITE["$site_port"]:-}" == "$site" ]] && _h3_rp=" reuseport"
        _h3_listen="    listen $site_port quic${_h3_rp};"$'\n'"    http3 on;"$'\n'
        _h3_altsvc="    add_header Alt-Svc 'h3=\":$site_port\"; ma=86400' always;"$'\n'
    fi

    for alias in $(site_aliases "$site"); do
        server_names="$server_names $alias"
    done

    # HTTP-side redirect target. For redirect sites we go straight to the final
    # destination — no wasteful double 302 through https://<self>. For every
    # other mode the HTTP block 302s to the matching HTTPS server block on the
    # same host, as before.
    local http_redirect_target
    if [[ "$mode" == "redirect" ]]; then
        local _dst_host="${REDIRECT_MAP["$site"]}"
        local _dst_mode="${REDIRECT_MODE_MAP["$site"]}"
        local _dst_port _dst_port_suffix=""
        _dst_port="$(site_https_port "$_dst_host")"
        [[ "$_dst_port" != "443" ]] && _dst_port_suffix=":${_dst_port}"
        if [[ "$_dst_mode" == "deep" ]]; then
            http_redirect_target="https://${_dst_host}${_dst_port_suffix}\$request_uri"
        else
            http_redirect_target="https://${_dst_host}${_dst_port_suffix}/"
        fi
    else
        local _port_suffix=""
        [[ "$site_port" != "443" ]] && _port_suffix=":${site_port}"
        http_redirect_target="https://${site}${_port_suffix}\$request_uri"
    fi

    cat > "$conf" <<NGINXEOF
server {
    listen 80;
    server_name $server_names;

    location /.well-known/acme-challenge/ {
        root /var/www/acme;
        try_files \$uri =404;
    }

    location / {
        return 302 $http_redirect_target;
    }
}

NGINXEOF

    if [[ "$mode" == "tls-terminator" ]]; then
        log "Config written for $site (mode=tls-terminator, HTTP-only for ACME/redirect)"
        return
    fi

    if [[ "$mode" == "redirect" ]]; then
        cat >> "$conf" <<NGINXEOF
server {
    listen $site_port ssl;
${_h3_listen}    http2 on;
${_h3_altsvc}    server_name $server_names;

    ssl_certificate     /ssl/$site/ssl.crt;
    ssl_certificate_key /ssl/$site/ssl.key;
$(nginx_ocsp_lines "$site")
$(nginx_hsts_line)
    include /etc/nginx/site-conf.d/$site/*.conf;
$(nginx_allow_lines "$site")
$(nginx_robots_lines "$site")
    location / {
$(nginx_auth_lines "$site")
        return 302 $http_redirect_target;
    }
}
NGINXEOF
        log "Config written for $site (mode=redirect -> $http_redirect_target)"
        return
    fi

    if [[ "$mode" == "proxy" ]]; then
        local proxy_url="${PROXY_MAP["$site"]}"
        local resolver_lines=""
        local proxy_pass_lines=""
        # proxy_pass for PROXY_STREAM_PATHS locations. It cannot always be the
        # same string as location /'s: inside a prefix location nginx replaces
        # the matched prefix with the proxy_pass URI, so a form carrying a URI
        # would rewrite the path. The $request_uri form is already immune; the
        # resolver-less form is made immune by dropping the URI entirely, which
        # makes nginx forward the client's URI untouched.
        local stream_proxy_pass_lines=""
        if [[ "$PROXY_RESOLVER" != "default" ]]; then
            local _proxy_var_url="${proxy_url%/}"
            resolver_lines="        resolver $PROXY_RESOLVER valid=$PROXY_RESOLVER_VALID;
        resolver_timeout 3s;"
            # One variable name for every site (see generate_stream_config):
            # per-site names made nginx refuse to start for hostnames of 38+
            # characters, and warn about the variables hash from ~20 sites.
            proxy_pass_lines="        set \$natp_upstream ${_proxy_var_url};
        proxy_pass \$natp_upstream\$request_uri;"
            stream_proxy_pass_lines="$proxy_pass_lines"
        else
            proxy_pass_lines="        proxy_pass $proxy_url;"
            stream_proxy_pass_lines="        proxy_pass ${proxy_url%/};"
        fi
        cat >> "$conf" <<NGINXEOF
server {
    listen $site_port ssl;
${_h3_listen}    http2 on;
${_h3_altsvc}    server_name $server_names;

    ssl_certificate     /ssl/$site/ssl.crt;
    ssl_certificate_key /ssl/$site/ssl.key;
$(nginx_ocsp_lines "$site")
    client_max_body_size $CLIENT_MAX_BODY_SIZE;
$(nginx_hsts_line)
    include /etc/nginx/site-conf.d/$site/*.conf;
$(nginx_allow_lines "$site")
$(nginx_robots_lines "$site")
    location / {
$(nginx_auth_lines "$site")
$resolver_lines
$proxy_pass_lines
        proxy_http_version 1.1;
        proxy_set_header Host              \$http_host;
        proxy_set_header X-Real-IP         \$remote_addr;
        proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Host  \$http_host;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header X-Forwarded-Port  \$server_port;
        proxy_set_header Upgrade           \$http_upgrade;
        proxy_set_header Connection        \$connection_upgrade;
        proxy_set_header Forwarded         "";
        proxy_read_timeout                 $PROXY_READ_TIMEOUT;
        proxy_send_timeout                 $PROXY_SEND_TIMEOUT;
    }
NGINXEOF
        # Streaming locations (PROXY_STREAM_PATHS). Appended after location /
        # rather than substituted into the block above, so that a site without
        # stream paths produces byte-identical config to before this feature
        # existed. Prefix locations match by longest prefix regardless of the
        # order they appear in the file, so position carries no meaning.
        #
        # The proxy body is duplicated rather than shared with location / on
        # purpose: proxy_pass legitimately differs between the two, and
        # auth_basic MUST be repeated because nginx_auth_lines is emitted at
        # location scope — a stream location that omitted it would be an
        # unauthenticated hole in a site that is otherwise behind basic auth.
        # (The server-scope SITE_ALLOWED_IPS allow/deny list, by contrast, is
        # inherited here automatically.) tests/smoke.sh pins both properties.
        if [[ "${PROXY_STREAM_MAP["$site"]+isset}" == "isset" ]]; then
            local _sp_path _sp_timeout
            while read -r _sp_path _sp_timeout; do
                [[ -z "$_sp_path" ]] && continue
                cat >> "$conf" <<NGINXEOF

    location ^~ $_sp_path {
$(nginx_auth_lines "$site")
$resolver_lines
$stream_proxy_pass_lines
        proxy_http_version 1.1;
        proxy_set_header Host              \$http_host;
        proxy_set_header X-Real-IP         \$remote_addr;
        proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Host  \$http_host;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header X-Forwarded-Port  \$server_port;
        proxy_set_header Upgrade           \$http_upgrade;
        proxy_set_header Connection        \$connection_upgrade;
        proxy_set_header Forwarded         "";
        proxy_buffering                    off;
        proxy_cache                        off;
        gzip                               off;
        proxy_read_timeout                 $_sp_timeout;
        proxy_send_timeout                 $_sp_timeout;
    }
NGINXEOF
            done <<< "${PROXY_STREAM_MAP["$site"]}"
        fi
        printf '}\n' >> "$conf"
    elif [[ "$mode" == "static-php" ]]; then
        local site_root
        site_root="$(site_static_root "$site")"
        cat >> "$conf" <<NGINXEOF
server {
    listen $site_port ssl;
${_h3_listen}    http2 on;
${_h3_altsvc}    server_name $server_names;

    ssl_certificate     /ssl/$site/ssl.crt;
    ssl_certificate_key /ssl/$site/ssl.key;
$(nginx_ocsp_lines "$site")
    client_max_body_size $CLIENT_MAX_BODY_SIZE;
$(nginx_hsts_line)
    include /etc/nginx/site-conf.d/$site/*.conf;
$(nginx_allow_lines "$site")
$(nginx_robots_lines "$site")
    root "$site_root";
    index index.php index.html index.htm;
$(nginx_static_fallback_lines)

$(nginx_php_denylist)
$(nginx_rewrite_lines "$site")
    location / {
$(nginx_auth_lines "$site")
        try_files \$uri \$uri/ =404;
    }

    location ~ \.php\$ {
$(nginx_auth_lines "$site")
        try_files \$uri =404;
        fastcgi_split_path_info ^(.+\.php)(/.+)\$;
        fastcgi_pass unix:/run/php-fpm.sock;
        fastcgi_index index.php;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_param PATH_INFO \$fastcgi_path_info;
        fastcgi_param HTTPS on;
        fastcgi_buffer_size       16k;
        fastcgi_buffers         8 16k;
        fastcgi_busy_buffers_size 32k;
        fastcgi_read_timeout      ${FASTCGI_READ_TIMEOUT_SECONDS}s;
    }
}
NGINXEOF
    else
        local site_root
        site_root="$(site_static_root "$site")"
        cat >> "$conf" <<NGINXEOF
server {
    listen $site_port ssl;
${_h3_listen}    http2 on;
${_h3_altsvc}    server_name $server_names;

    ssl_certificate     /ssl/$site/ssl.crt;
    ssl_certificate_key /ssl/$site/ssl.key;
$(nginx_ocsp_lines "$site")
    client_max_body_size $CLIENT_MAX_BODY_SIZE;
$(nginx_hsts_line)
    include /etc/nginx/site-conf.d/$site/*.conf;
$(nginx_allow_lines "$site")
$(nginx_robots_lines "$site")
    root "$site_root";
    index index.html index.htm;
$(nginx_static_fallback_lines)
$(nginx_rewrite_lines "$site")
    location / {
$(nginx_auth_lines "$site")
        try_files \$uri \$uri/ =404;
    }
}
NGINXEOF
    fi

    log "Config written for $site (mode=$mode)"
}

print_startup_summary() {
    log "Startup site plan:"
    if [[ ${#ALL_SITES[@]} -eq 0 ]]; then
        log "  <no sites configured>"
        return 0
    fi
    local site mode aliases target
    for site in "${ALL_SITES[@]}"; do
        mode="$(site_mode "$site")"
        aliases="$(trim_spaces "$(site_aliases "$site")")"
        case "$mode" in
            proxy)
                target="${PROXY_MAP["$site"]}" ;;
            redirect)
                target="https://${REDIRECT_MAP["$site"]} (${REDIRECT_MODE_MAP["$site"]})" ;;
            tls-terminator)
                target="${TLS_TERM_MAP["$site"]} (stream/L4)" ;;
            *)
                target="$(site_static_root "$site")" ;;
        esac
        local _port_info=""
        local _sp; _sp="$(site_https_port "$site")"
        [[ "$_sp" != "443" ]] && _port_info=" port=$_sp"
        if [[ "$mode" == "tls-terminator" ]]; then
            _port_info=" stream-port=${TLS_TERM_PORT_MAP["$site"]}"
            [[ "${TLS_TERM_PP_MAP["$site"]+isset}" == "isset" ]] && _port_info="$_port_info proxy_protocol=on"
        fi
        local _rw_info=""
        if [[ "${SITE_REWRITES_MAP["$site"]+isset}" == "isset" ]]; then
            _rw_info=" rewrites=$(grep -c . <<< "${SITE_REWRITES_MAP["$site"]}")"
        fi
        local _ip_info=""
        if [[ "${SITE_ALLOWED_IPS_MAP["$site"]+isset}" == "isset" ]]; then
            _ip_info=" allowed-ips=$(grep -c . <<< "${SITE_ALLOWED_IPS_MAP["$site"]}")"
        fi
        local _sp_info=""
        if [[ "${PROXY_STREAM_MAP["$site"]+isset}" == "isset" ]]; then
            _sp_info=" stream-paths=$(grep -c . <<< "${PROXY_STREAM_MAP["$site"]}")"
        fi
        local _h3_info=""
        site_has_http3 "$site" && _h3_info=" http3=on"
        local _robots_info=""
        [[ -n "${ROBOTS_MAP["$site"]:-}" ]] && _robots_info=" robots=${ROBOTS_MAP["$site"]}"
        local _key_info=""
        [[ -n "$(site_key_type "$site")" ]] && _key_info=" key-type=$(site_key_type "$site")"
        [[ "${CERT_REUSE_MAP["$site"]+isset}" == "isset" ]] && _key_info="$_key_info reuse-key=on"
        [[ "${CERT_EXPORT_MAP["$site"]+isset}" == "isset" ]] && _key_info="$_key_info export=on"
        log "  $site mode=$mode aliases=${aliases:-<none>} target=$target cert=$(cert_source "$site")${_port_info}${_rw_info}${_ip_info}${_sp_info}${_h3_info}${_robots_info}${_key_info}"
    done
}

# Render the FPM pool from PHP_FPM_PROFILE, plus the derived ini drop-in.
render_php_runtime_config() {
    [[ "${#STATIC_PHP_SITES_ARR[@]}" -gt 0 ]] || return 0

    local php_conf_d="/etc/nginx-auto-tls-proxy/php/conf.d"
    local fpm_pool_d="/etc/nginx-auto-tls-proxy/php/php-fpm.d"
    mkdir -p "$php_conf_d" "$fpm_pool_d"

    # Derived ini: ties memory/upload/timeout to the env vars.
    cat > "$php_conf_d/zz-derived.ini" <<INIEOF
; nginx-auto-tls-proxy entrypoint-derived PHP settings.
; Written at startup; overwritten on every container start.

memory_limit = $PHP_MEMORY_LIMIT
max_execution_time = $PHP_MAX_EXECUTION_TIME

; upload_max_filesize and post_max_size stay in lockstep with nginx's
; client_max_body_size so users can't get silent body truncation.
upload_max_filesize = $PHP_UPLOAD_LIMIT
post_max_size       = $PHP_UPLOAD_LIMIT
INIEOF

    # FPM pool config — values chosen by PHP_FPM_PROFILE.
    local pm pm_lines max_children start_servers min_spare max_spare max_requests
    case "$PHP_FPM_PROFILE" in
        S)
            pm=ondemand;  max_children=5;   max_requests=500;
            pm_lines="" ;;
        M)
            pm=dynamic;   max_children=20;  start_servers=2;  min_spare=1; max_spare=4;  max_requests=500
            pm_lines=$'pm.start_servers = 2\npm.min_spare_servers = 1\npm.max_spare_servers = 4' ;;
        L)
            pm=dynamic;   max_children=50;  start_servers=4;  min_spare=2; max_spare=10; max_requests=500
            pm_lines=$'pm.start_servers = 4\npm.min_spare_servers = 2\npm.max_spare_servers = 10' ;;
        XL)
            pm=dynamic;   max_children=100; start_servers=8;  min_spare=4; max_spare=20; max_requests=500
            pm_lines=$'pm.start_servers = 8\npm.min_spare_servers = 4\npm.max_spare_servers = 20' ;;
        XXL)
            pm=static;    max_children=200; max_requests=1000
            pm_lines="" ;;
    esac

    cat > "$fpm_pool_d/www.conf" <<FPMEOF
; nginx-auto-tls-proxy entrypoint-rendered FPM pool.
; Written at startup from PHP_FPM_PROFILE=$PHP_FPM_PROFILE.
; Overwritten on every container start. Add overrides as separate files
; in this directory (sorted lexically; later files override).

[www]
user  = nginx
group = nginx
listen = /run/php-fpm.sock
listen.owner = nginx
listen.group = nginx
listen.mode  = 0660

pm = $pm
pm.max_children = $max_children
pm.max_requests = $max_requests
pm.process_idle_timeout = 10s
${pm_lines}

request_terminate_timeout = ${PHP_REQUEST_TERMINATE_TIMEOUT}s

; Hardening: refuse to execute anything that isn't .php.
security.limit_extensions = .php

; Health probe used by /usr/local/bin/healthcheck.sh.
ping.path = /ping
ping.response = pong

; Worker stderr captured by FPM so 'docker logs' shows PHP errors.
catch_workers_output = yes
decorate_workers_output = no
clear_env = no
FPMEOF

    log "PHP_FPM_PROFILE=$PHP_FPM_PROFILE -> pm=$pm max_children=$max_children"
    log "PHP runtime: memory_limit=$PHP_MEMORY_LIMIT max_execution_time=${PHP_MAX_EXECUTION_TIME}s upload/post=$PHP_UPLOAD_LIMIT"
}

# Remove only configs generated by this image. Mounted custom snippets are left alone.
rm -f /etc/nginx/conf.d/nginx-auto-tls-proxy-*.conf
rm -f /etc/nginx/stream.d/nginx-auto-tls-proxy-*.conf
mkdir -p /etc/nginx/stream.d

# Per-certificate settings for natp-certbot and natp-cert-export, which run
# from certbot's deploy hook as well, where this script's variables are gone.
write_cert_settings() {
    rm -rf "$CERT_RUN_DIR"
    mkdir -p "$CERT_SETTINGS_DIR"
    local site reuse names alias
    for site in "${ALL_SITES[@]}"; do
        names="$site"
        for alias in $(site_aliases "$site"); do
            names+=" $alias"
        done
        reuse=0
        [[ "${CERT_REUSE_MAP["$site"]+isset}" == "isset" ]] && reuse=1
        {
            printf 'domains=%s\n' "$names"
            printf 'key_type=%s\n' "$(site_key_type "$site")"
            printf 'reuse_key=%s\n' "$reuse"
            printf 'reuse_explicit=%s\n' "$CERT_REUSE_EXPLICIT"
            printf 'export=%s\n' "$([[ "${CERT_EXPORT_MAP["$site"]+isset}" == "isset" ]] && echo 1 || echo 0)"
            printf 'source=env\n'
        } > "$CERT_SETTINGS_DIR/$site"
    done
    {
        printf 'email=%s\n' "${LETSENCRYPT_EMAIL:-}"
        printf 'server=%s\n' "${LETSENCRYPT_SERVER:-}"
        printf 'staging=%s\n' "$([[ "${LETSENCRYPT_STAGING:-0}" == "1" ]] && echo 1 || echo 0)"
        printf 'renew_before_days=%s\n' "$LE_RENEW_BEFORE_DAYS"
    } > "$CERTBOT_CONF"
    if [[ -n "${CERT_EXPORT_DIR:-}" ]]; then
        printf 'dir=%s\ngid=%s\n' "$CERT_EXPORT_DIR" "$CERT_EXPORT_GID" > "$CERT_EXPORT_CONF"
    fi
}
write_cert_settings

# The management API's configuration, as JSON; only when it is on.
json_list() {
    local out="" item
    for item in "$@"; do
        out+="${out:+, }$(json_str "$item")"
    done
    printf '[%s]' "$out"
}
write_api_config() {
    rm -rf "$(dirname "$PROXY_API_CONFIG")"
    [[ "$PROXY_API_ENABLED" == "1" ]] || return 0
    mkdir -p "$(dirname "$PROXY_API_CONFIG")"
    chmod 700 "$(dirname "$PROXY_API_CONFIG")"
    local acme_enabled=false server site name first target
    [[ -n "${LETSENCRYPT_EMAIL:-}" && "${LETSENCRYPT_DISABLE:-0}" != "1" ]] && acme_enabled=true
    if [[ -n "${LETSENCRYPT_SERVER:-}" ]]; then
        server="$LETSENCRYPT_SERVER"
    elif [[ "${LETSENCRYPT_STAGING:-0}" == "1" ]]; then
        server="https://acme-staging-v02.api.letsencrypt.org/directory"
    else
        server="https://acme-v02.api.letsencrypt.org/directory"
    fi
    local -a export_sites=()
    for site in "${!CERT_EXPORT_MAP[@]}"; do
        export_sites+=("$site")
    done
    {
        printf '{\n'
        printf '  "socket": %s,\n' "$(json_str "$PROXY_API_SOCKET")"
        printf '  "gid": %s,\n' "$PROXY_API_GID"
        printf '  "clients": {'
        first=1
        for name in $(printf '%s\n' "${!PROXY_API_CLIENT_MAP[@]}" | sort); do
            [[ "$first" == 1 ]] || printf ', '
            first=0
            printf '%s: %s' "$(json_str "$name")" "$(json_str "${PROXY_API_CLIENT_MAP["$name"]}")"
        done
        printf '},\n'
        printf '  "site_grants": {'
        first=1
        for name in $(printf '%s\n' "${!PROXY_API_GRANTS[@]}" | sort); do
            [[ "$first" == 1 ]] || printf ', '
            first=0
            # shellcheck disable=SC2086 # the grant list is space-separated hostnames
            printf '%s: %s' "$(json_str "$name")" "$(json_list ${PROXY_API_GRANTS["$name"]})"
        done
        printf '},\n'
        printf '  "upstreams": {'
        first=1
        for name in $(printf '%s\n' "${!PROXY_API_UPSTREAM_MAP[@]}" | sort); do
            [[ "$first" == 1 ]] || printf ', '
            first=0
            # shellcheck disable=SC2086 # the list is space-separated URLs
            printf '%s: %s' "$(json_str "$name")" "$(json_list ${PROXY_API_UPSTREAM_MAP["$name"]})"
        done
        printf '},\n'
        printf '  "delete_grace_days": %s,\n' "$PROXY_API_DELETE_GRACE_DAYS"
        printf '  "robots_dir": "/etc/nginx-auto-tls-proxy/managed-robots",\n'
        _ocsp=false
        [[ "${OCSP_STAPLING:-0}" == "1" ]] && _ocsp=true
        printf '  "nginx": {"resolver": %s, "resolver_valid": %s, "read_timeout": %s, "send_timeout": %s, "client_max_body_size": %s, "hsts_max_age": %s, "ocsp_stapling": %s},\n' \
            "$(json_str "$PROXY_RESOLVER")" "$(json_str "$PROXY_RESOLVER_VALID")" "$(json_str "$PROXY_READ_TIMEOUT")" \
            "$(json_str "$PROXY_SEND_TIMEOUT")" "$(json_str "$CLIENT_MAX_BODY_SIZE")" "$(json_str "$HSTS_MAX_AGE")" "$_ocsp"
        printf '  "force_interval": %s,\n' "$PROXY_API_FORCE_INTERVAL"
        printf '  "orders_per_hour": %s,\n' "$PROXY_API_ORDERS_PER_HOUR"
        printf '  "renew_interval": %s,\n' "$LETSENCRYPT_RENEW_INTERVAL_SECONDS"
        printf '  "renew_before_days": %s,\n' "$LE_RENEW_BEFORE_DAYS"
        printf '  "acme_enabled": %s,\n' "$acme_enabled"
        printf '  "acme_server": %s,\n' "$(json_str "$server")"
        printf '  "email": %s,\n' "$(json_str "${LETSENCRYPT_EMAIL:-}")"
        printf '  "state_dir": "/ssl/proxy-api",\n'
        if [[ -n "${CERT_EXPORT_DIR:-}" ]]; then
            printf '  "export_dir": %s,\n' "$(json_str "$CERT_EXPORT_DIR")"
        else
            printf '  "export_dir": null,\n'
        fi
        printf '  "export_sites": %s,\n' "$(json_list "${export_sites[@]}")"
        printf '  "sites": ['
        first=1
        for site in "${ALL_SITES[@]}"; do
            [[ "$first" == 1 ]] || printf ','
            first=0
            case "$(site_mode "$site")" in
                proxy) target="${PROXY_MAP["$site"]}" ;;
                redirect) target="https://${REDIRECT_MAP["$site"]}" ;;
                tls-terminator) target="${TLS_TERM_MAP["$site"]}" ;;
                *) target="$(site_static_root "$site")" ;;
            esac
            # shellcheck disable=SC2046 # aliases are space-separated hostnames
            printf '\n    {"host": %s, "mode": %s, "aliases": %s, "target": %s, "https_port": %s}' \
                "$(json_str "$site")" "$(json_str "$(site_mode "$site")")" \
                "$(json_list $(site_aliases "$site"))" "$(json_str "$target")" "$(site_https_port "$site")"
        done
        printf '\n  ]\n}\n'
    } > "$PROXY_API_CONFIG"
    chmod 600 "$PROXY_API_CONFIG"
}
write_api_config

cat > /etc/nginx/conf.d/nginx-auto-tls-proxy-00-default.conf <<NGINXEOF
server {
    listen 80 default_server;
    server_name _;

    location /.well-known/acme-challenge/ {
        root /var/www/acme;
        try_files \$uri =404;
    }

    location / {
NGINXEOF

if [[ -n "$DEFAULT_SITE" ]]; then
    _ds_port="$(site_https_port "$DEFAULT_SITE")"
    _ds_port_suffix=""
    [[ "$_ds_port" != "443" ]] && _ds_port_suffix=":${_ds_port}"
    cat >> /etc/nginx/conf.d/nginx-auto-tls-proxy-00-default.conf <<NGINXEOF
        return 302 https://${DEFAULT_SITE}${_ds_port_suffix}\$request_uri;
NGINXEOF
else
    cat >> /etc/nginx/conf.d/nginx-auto-tls-proxy-00-default.conf <<'NGINXEOF'
        return 404;
NGINXEOF
fi

cat >> /etc/nginx/conf.d/nginx-auto-tls-proxy-00-default.conf <<'NGINXEOF'
    }
}
NGINXEOF

# HTTPS ports actually in use by HTTP-layer sites (TLS terminators live in the
# stream module and are not part of this).
declare -A _https_ports_used=()
for _site in "${ALL_SITES[@]}"; do
    [[ "${TLS_TERM_MAP["$_site"]+isset}" == "isset" ]] && continue
    _https_ports_used["$(site_https_port "$_site")"]=1
done
_has_port_443=0
[[ "${_https_ports_used[443]+isset}" == "isset" ]] && _has_port_443=1

# The catch-all rejects unknown SNI, and when HTTP/3 is enabled on the port it
# also owns the single permitted `reuseport`.
_default_quic_443=""
[[ "${HTTP3_PORTS[443]+isset}" == "isset" ]] \
    && _default_quic_443="    listen 443 quic reuseport default_server;"$'\n'
# Managed sites (management API) always use port 443, so with the API on the
# catch-all is there even when no site from the environment uses the port.
if [[ "$_has_port_443" == "1" || ${#ALL_SITES[@]} -eq 0 || "$PROXY_API_ENABLED" == "1" ]]; then
    cat >> /etc/nginx/conf.d/nginx-auto-tls-proxy-00-default.conf <<NGINXEOF

server {
    listen 443 ssl default_server;
${_default_quic_443}    server_name _;
    ssl_reject_handshake on;
}
NGINXEOF
fi

# STRICT_SNI (default 1) extends the same treatment to HTTPS_PORT_OVERRIDE
# ports, which historically had no catch-all at all: a request carrying an
# unknown SNI -- or none, as when connecting by bare IP -- was served by
# whichever site's config file sorted first, together with that site's
# certificate. STRICT_SNI=0 restores that older behaviour.
if [[ "$STRICT_SNI" == "1" ]]; then
    for _port in $(printf '%s\n' "${!_https_ports_used[@]}" | sort -n); do
        [[ "$_port" == "443" ]] && continue
        _default_quic_port=""
        [[ "${HTTP3_PORTS["$_port"]+isset}" == "isset" ]] \
            && _default_quic_port="    listen $_port quic reuseport default_server;"$'\n'
        cat >> /etc/nginx/conf.d/nginx-auto-tls-proxy-00-default.conf <<NGINXEOF

server {
    listen $_port ssl default_server;
${_default_quic_port}    server_name _;
    ssl_reject_handshake on;
}
NGINXEOF
    done
fi

generate_real_ip_config

if [[ ${#ALL_SITES[@]} -gt 0 ]]; then
    for _site in "${ALL_SITES[@]}"; do
        generate_site_config "$_site"
    done
else
    log "No sites configured."
fi

for _site in "${TLS_TERM_SITES_ARR[@]}"; do
    generate_stream_config "$_site"
done

# Managed sites of the management API, from /ssl/managed-sites, before nginx
# is tested and started. Sites that no longer fit are left out and reported.
if [[ "$PROXY_API_ENABLED" == "1" ]]; then
    python3 -I /usr/local/lib/nginx-auto-tls-proxy/proxy_api.py --restore "$PROXY_API_CONFIG" \
        || die "Restoring the management API's managed sites failed"
fi

render_php_runtime_config
print_startup_summary
if [[ "$PROXY_API_ENABLED" == "1" ]]; then
    log "Management API: on, socket $PROXY_API_SOCKET (mode 0660, group $PROXY_API_GID), clients: $(printf '%s\n' "${!PROXY_API_CLIENT_MAP[@]}" | sort | paste -sd, -)"
fi

log "Testing nginx config..."
if ! nginx -t 2>&1; then
    die "nginx config test failed"
fi

if [[ "${DRY_RUN:-0}" == "1" ]]; then
    log "DRY_RUN=1 set; nginx and certbot will not be started."
    exit 0
fi

log "Starting nginx..."
nginx -g 'daemon off;' &
NGINX_PID=$!

PHP_FPM_PID=""
if [[ "${#STATIC_PHP_SITES_ARR[@]}" -gt 0 ]]; then
    log "Starting php-fpm (profile=$PHP_FPM_PROFILE)..."
    /usr/local/sbin/php-fpm --nodaemonize --force-stderr &
    PHP_FPM_PID=$!
fi

PROXY_API_PID=""
_shutdown() {
    log "Shutting down..."
    if [[ -n "$PROXY_API_PID" ]]; then
        kill "$PROXY_API_PID" 2>/dev/null || true
        wait "$PROXY_API_PID" 2>/dev/null || true
    fi
    if [[ -n "$PHP_FPM_PID" ]]; then
        kill "$PHP_FPM_PID" 2>/dev/null || true
    fi
    kill "$NGINX_PID" 2>/dev/null || true
    if [[ -n "$PHP_FPM_PID" ]]; then
        wait "$PHP_FPM_PID" 2>/dev/null || true
    fi
    wait "$NGINX_PID" 2>/dev/null || true
}
trap '_shutdown; exit 0' SIGTERM SIGINT
trap 'nginx -s reload' SIGHUP

sleep 2
rm -f /run/proxy-api.pid

if [[ -n "${LETSENCRYPT_EMAIL:-}" && "${LETSENCRYPT_DISABLE:-0}" != "1" ]]; then
    log "Let's Encrypt enabled (email: $LETSENCRYPT_EMAIL)"
    mkdir -p "$CERTBOT_CONFIG_DIR" "$CERTBOT_WORK_DIR" "$CERTBOT_LOGS_DIR"

    [[ "${LETSENCRYPT_STAGING:-0}" == "1" ]] && log "Using LE staging server"
    [[ -n "${LETSENCRYPT_SERVER:-}" ]] && log "Using ACME server $LETSENCRYPT_SERVER"

    if [[ "$PROXY_API_ENABLED" == "1" ]]; then
        # The management API's scheduler issues, renews and retries
        # certificates itself, so that it knows their state.
        log "Certificates are scheduled by the management API"
    else
        # A current certificate (valid for longer than LE_RENEW_BEFORE_DAYS,
        # covering every name, of the configured key type) is deployed as it
        # is; anything else goes to certbot. natp-certbot logs and warns.
        for _site in "${ALL_SITES[@]}"; do
            natp-certbot startup "$_site" || true
        done

        (
            while true; do
                sleep "$LETSENCRYPT_RENEW_INTERVAL_SECONDS"
                log "Running certbot renewal check..."
                certbot renew \
                    "--config-dir" "$CERTBOT_CONFIG_DIR" \
                    "--work-dir" "$CERTBOT_WORK_DIR" \
                    "--logs-dir" "$CERTBOT_LOGS_DIR" \
                    "--deploy-hook" "/usr/local/bin/certbot-deploy.sh" \
                    --quiet 2>&1 || warn "certbot renew had issues"
                # Retries an export that failed in the deploy hook; a no-op
                # for certificates the export already holds.
                for _site in "${!CERT_EXPORT_MAP[@]}"; do
                    natp-cert-export "$_site" || warn "Export of the certificate for $_site failed"
                done
            done
        ) &
        log "LE renewal loop started (every ${LETSENCRYPT_RENEW_INTERVAL_SECONDS}s)"
    fi
elif [[ -n "${LETSENCRYPT_EMAIL:-}" ]]; then
    log "Let's Encrypt disabled by LETSENCRYPT_DISABLE=1"
fi

# Export what is in place now; the deploy hook exports every renewal from here
# on. A no-op for certificates that are unchanged since their last export.
for _site in "${!CERT_EXPORT_MAP[@]}"; do
    natp-cert-export "$_site" || warn "Export of the certificate for $_site failed"
done

# The management API: only with PROXY_API_ENABLE=1. Otherwise there is no
# process and no socket.
if [[ "$PROXY_API_ENABLED" == "1" ]]; then
    log "Starting the management API on $PROXY_API_SOCKET"
    python3 -I /usr/local/lib/nginx-auto-tls-proxy/proxy_api.py "$PROXY_API_CONFIG" &
    PROXY_API_PID=$!
    printf '%s\n' "$PROXY_API_PID" > /run/proxy-api.pid
fi

log "nginx-auto-tls-proxy ready."
_supervised=("$NGINX_PID")
[[ -n "$PHP_FPM_PID" ]] && _supervised+=("$PHP_FPM_PID")
[[ -n "$PROXY_API_PID" ]] && _supervised+=("$PROXY_API_PID")
if [[ ${#_supervised[@]} -gt 1 ]]; then
    wait -n "${_supervised[@]}"
    log "A supervised process exited; gracefully stopping the others before exiting."
    _shutdown
else
    wait "$NGINX_PID"
fi
