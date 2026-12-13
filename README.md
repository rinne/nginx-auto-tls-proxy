# nginx-auto-tls-proxy

Self-contained nginx reverse proxy container with automatic per-site TLS, Let's Encrypt renewal, static hosting, optional PHP, and upstream proxying configured entirely with environment variables.

`nginx-auto-tls-proxy` is intentionally small: nginx, certbot, optional php-fpm, shell scripts, and generated nginx config. No dashboard, database, Docker socket discovery, or control plane.

## Features

- Static sites from `/sites/<domain>` or a custom mounted htdocs root.
- Reverse proxy sites with WebSocket upgrade headers.
- Optional per-site **HTTP/3 (QUIC)** alongside HTTP/2.
- Long-lived streaming (SSE) endpoints with per-path buffering and timeout control.
- L4 TLS termination for non-HTTP backends via the nginx `stream` module.
- **Optional PHP-enabled static sites** via the separate `:<ver>-php` image tag.
- Per-site aliases and per-site SNI certificates.
- Self-signed fallback certificates on cold start.
- Optional Let's Encrypt issuance and renewal using HTTP-01 webroot challenges.
- Optional key reuse across renewals, a choice of key type, and certificate export for co-located consumers such as a mail server (DANE-friendly, atomic generations).
- An optional local management API on a Unix socket (off by default: no process, no socket) for certificate status, events, renewals and key rotation, and for sites that a co-located service creates and removes itself ("managed sites").
- HTTP to HTTPS redirects while preserving ACME challenge handling.
- Optional HSTS, OCSP stapling, basic auth files, real-ip trust, and proxy/body tuning.
- Dry-run mode and Docker healthcheck.

## Image Tags

Two image variants ship from one source tree:

| Tag                                          | Contents                                                           | When to use |
|---|---|---|
| `timorinne/nginx-auto-tls-proxy:<version>`   | nginx + certbot only                                               | Static and proxy sites without PHP. |
| `timorinne/nginx-auto-tls-proxy:<version>-php` | Same + `php-fpm` 8.5.x + curated extension set + `cgi-fcgi`     | Any deployment that needs `STATIC_PHP_SITES`. |
| `:latest` / `:latest-php`                    | Moving tags that always point at the most recent release pair.     | Convenience; pin a version for reproducible deploys. |

The two variants are always released in lockstep from the same git revision.

## Quick Start

Create `docker-compose.yaml`:

```yaml
services:
  nginx:
    image: timorinne/nginx-auto-tls-proxy:latest
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ssl_certs:/ssl
      - site_data:/sites
    environment:
      STATIC_SITES: "example.com"
      PROXY_SITES: "app.example.com:http://app:3000/"
      SITE_ALIASES: "example.com:www.example.com"
      LETSENCRYPT_EMAIL: "admin@example.com"
    restart: unless-stopped

  app:
    image: nginx:alpine

volumes:
  ssl_certs:
  site_data:
```

Run:

```bash
docker compose up -d
```

For local testing without Let's Encrypt:

```bash
docker compose -f dc/docker-compose.yaml up --build
```

## Try It Locally

The repository includes a demo stack with:

- `https://static.localhost` for a default static site
- `https://docs.localhost` for a static site using `STATIC_SITE_ROOTS`
- `https://app.localhost` for a proxied backend container

Run it:

```bash
docker compose -f dc/try/docker-compose.yaml up --build
```

Then open the URLs above. The certificates are self-signed, so your browser will show a warning.

Stop and remove demo volumes:

```bash
docker compose -f dc/try/docker-compose.yaml down -v
```

## Configuration

| Variable | Example | Purpose |
|---|---|---|
| `STATIC_SITES` | `example.com,docs.example.com` | Comma-separated static site hostnames. Defaults to `/sites/<domain>`. |
| `STATIC_PHP_SITES` | `blog.example.com,wiki.example.com` | Comma-separated PHP-enabled static site hostnames. See [PHP-Enabled Sites](#php-enabled-sites). **Requires the `:-php` image tag.** |
| `STATIC_SITE_ROOTS` | `docs.example.com:/htdocs/docs` | Optional `domain:absolute-path` overrides for selected static site roots (works for both `STATIC_SITES` and `STATIC_PHP_SITES`). |
| `PROXY_SITES` | `app.example.com:http://app:3000/` | Comma-separated `domain:upstream-url` reverse proxy mappings. |
| `TLS_TERMINATOR_PROXY` | `db.example.com:4343:postgres:5432` | Comma-separated `host:listen_port:backend_host:backend_port[:proxy_protocol]` entries for L4 TLS termination via the nginx `stream` module. Each entry needs its own listen port. See [TLS Terminator Proxies](#tls-terminator-proxies). |
| `SITE_REDIRECTS` | `old.example.com:example.com,api2.example.com:api.example.com:deep` | Comma-separated `source:destination[:mode]` 302-redirect rules. `mode` is `no-deep` (default) or `deep`. See [Redirect Sites](#redirect-sites). |
| `SITE_REWRITES` | `example.com ^/(\d+)$ /item.php?id=$1` | Newline-delimited internal rewrites (no client-visible redirect). One `<host> <regex> <replacement> [last\|break]` rule per line. See [Internal Rewrites](#internal-rewrites). |
| `SITE_ALIASES` | `example.com:www.example.com,old.example.com` | Aliases per primary site. Aliases inherit the primary's type (static, static-php, proxy, or redirect). Bare aliases extend the preceding `primary:alias` group. |
| `DEFAULT_SITE` | `example.com` | Optional target for unknown HTTP hostnames. May reference any primary from `STATIC_SITES`, `STATIC_PHP_SITES`, `PROXY_SITES`, or `SITE_REDIRECTS`. Unknown HTTPS SNI is still rejected. |
| `BASIC_AUTH_FILES` | `admin.example.com:/run/secrets/admin.htpasswd` | Optional mounted htpasswd files per site. |
| `SITE_ALLOWED_IPS` | `example.com:10.20.30.0/24,10.20.31.43,[2001:db8::/32];example2.com:127.0.0.1` | Optional per-site IP allow list enforced on the HTTPS server (non-matching clients get `403`). Semicolon-separated `host:ip[,ip...]` groups. IPv6 must be bracketed. See [IP Allow Lists](#ip-allow-lists). |
| `CLIENT_MAX_BODY_SIZE` | `16m` | nginx request body limit for generated HTTPS servers. On `:-php` images this also drives PHP's `upload_max_filesize` and `post_max_size` so the two layers never disagree. |
| `PROXY_READ_TIMEOUT` | `60s` | Reverse-proxy read timeout. |
| `PROXY_SEND_TIMEOUT` | `60s` | Reverse-proxy send timeout. |
| `PROXY_STREAM_PATHS` | `app.example.com:/events,api.example.com:/live:2h` | Comma-separated `host:/path-prefix[:timeout]` entries marking long-lived streaming endpoints on proxy sites. Disables response buffering and overrides the read/send timeouts for that prefix only. Timeout defaults to `10m`. See [Streaming Responses (SSE)](#streaming-responses-sse). |
| `PROXY_RESOLVER` | `127.0.0.11` | DNS resolver used for proxy and stream upstreams; default `127.0.0.11` (Docker's embedded DNS). `default` omits the resolver directive and falls back to nginx's startup-time resolution. See [Upstream DNS Resolution](#upstream-dns-resolution). |
| `PROXY_RESOLVER_VALID` | `5s` | How long nginx caches a resolved upstream address; default `5s`. Ignored when `PROXY_RESOLVER=default`. |
| `HTTPS_PORT_OVERRIDE` | `admin.example.com:4444` | Comma-separated `host:port` pairs serving specific hosts on a non-443 HTTPS port. Port `80` is rejected; `443` is a no-op. See [Non-Standard HTTPS Ports](#non-standard-https-ports). |
| `HTTP3_SITES` | `app.example.com,www.example.com` | Comma-separated hostnames to serve over HTTP/3 (QUIC) in addition to HTTP/2. `*` enables every eligible site; empty or unset disables HTTP/3 entirely. **Requires publishing the UDP port.** See [HTTP/3](#http3-quic). |
| `ROBOTS_TXT_DENY_HOSTS` | `staging.example.com,dev.example.com` | Comma-separated hosts, or `*` for every site with an HTTP layer, whose `/robots.txt` is generated to keep all crawlers out. See [Generated robots.txt](#generated-robotstxt). |
| `ROBOTS_TXT_ALLOW_HOSTS` | `www.example.com` | Comma-separated hosts, or `*`, whose `/robots.txt` is generated to let all crawlers in. See [Generated robots.txt](#generated-robotstxt). |
| `STRICT_SNI` | `1` | Reject connections whose SNI matches no configured site, on every HTTPS port. Default `1`. `0` restores the pre-0.10.0 behaviour where `HTTPS_PORT_OVERRIDE` ports served the first site instead. See [Unknown Hostnames](#unknown-hostnames-strict_sni). |
| `PHP_FPM_PROFILE` | `M` | One of `S`, `M`, `L`, `XL`, `XXL` (case-insensitive). FPM pool sizing profile; default `M`. See [PHP-Enabled Sites](#php-enabled-sites). |
| `PHP_MEMORY_LIMIT` | `128M` | PHP `memory_limit`; default `128M`. Format: integer + optional `K`/`M`/`G`, or `-1` for unlimited. |
| `PHP_MAX_EXECUTION_TIME` | `30` | PHP `max_execution_time` in seconds; default `30`. `0` = unlimited. FPM `request_terminate_timeout` and nginx `fastcgi_read_timeout` derive from this. |
| `HSTS_MAX_AGE` | `31536000` | Optional HSTS max-age. Disabled by default with `0`. |
| `STATIC_FALLBACK_PAGES` | `1` | Creates simple `404.html` and `50x.html` files for static sites when missing. Disabled by default with `0`. |
| `OCSP_STAPLING` | `1` | Optional OCSP stapling for real CA certificates. Disabled by default. |
| `REAL_IP_FROM` | `172.16.0.0/12` | Optional comma-separated trusted proxy ranges for nginx real-ip handling. |
| `REAL_IP_HEADER` | `X-Forwarded-For` | Header used with `REAL_IP_FROM`. |
| `LETSENCRYPT_EMAIL` | `admin@example.com` | Enables Let's Encrypt when set. |
| `LETSENCRYPT_DISABLE` | `1` | Temporarily disables Let's Encrypt even when `LETSENCRYPT_EMAIL` is configured. |
| `LETSENCRYPT_STAGING` | `1` | Uses the Let's Encrypt staging ACME server. |
| `LETSENCRYPT_SERVER` | `https://acme.example.net/directory` | Optional ACME directory URL of another CA, instead of Let's Encrypt. See [Other ACME servers](#other-acme-servers-letsencrypt_server). |
| `REUSE_CERT_KEYS` | `1` | Keep each certificate's private key across renewals: `1` or `*` for every site, or a comma-separated list of hosts. Unset or `0`: a new key at every renewal. See [Certificate Keys And Export](#certificate-keys-and-export). |
| `CERT_KEY_TYPE` | `ecdsa-p256,old.example.com:rsa-2048` | Key type for Let's Encrypt certificates: `ecdsa-p256`, `ecdsa-p384`, `rsa-2048`, `rsa-3072` or `rsa-4096`, as a default and/or per host. Unset: certbot's default, ECDSA P-256. |
| `CERT_EXPORT_DIR` | `/ssl-export` | Directory, normally a volume of its own, to export certificates to for other containers. See [Exporting certificates](#exporting-certificates). |
| `CERT_EXPORT_SITES` | `mail.example.com` | Comma-separated hosts, or `*`, whose certificates are exported to `CERT_EXPORT_DIR`. |
| `CERT_EXPORT_GID` | `1001` | Numeric group that may read the export; default `0`. |
| `PROXY_API_ENABLE` | `1` | Turns the [management API](#management-api) on. Off by default: no process runs and no socket exists. |
| `PROXY_API_CLIENTS` | `mailer:/run/secrets/proxy_api_mailer` | Required with the API: comma-separated `name:token-file` pairs. Each file holds a client's bearer token, at least 32 characters. |
| `PROXY_API_SOCKET` | `/run/proxy-api/api.sock` | The API's Unix socket (default shown). Never TCP. |
| `PROXY_API_GID` | `1001` | Numeric group of the socket, mode `0660`; default `0`. |
| `PROXY_API_SITES` | `mailer:mail.example.com\|mx.example.com` | Sites from the environment whose certificates a client may renew and rotate: `client:host\|host`, comma-separated per client. |
| `PROXY_API_FORCE_INTERVAL` | `3600` | Seconds between forced renewals or rotations of one certificate through the API; default `3600`. |
| `PROXY_API_ORDERS_PER_HOUR` | `20` | Ceiling on new certificate orders per hour that the API's scheduler places; default `20`. |
| `PROXY_API_UPSTREAMS` | `mailer:http://mailer:8082` | The only upstreams a client's [managed sites](#managed-sites) may route to: `client:url\|url`, comma-separated per client; scheme, host and optional port, no path. Without an entry a client's managed sites can redirect, answer a status or show a placeholder, but not proxy. |
| `PROXY_API_DELETE_GRACE_DAYS` | `30` | Days a removed managed site's certificate is kept, so that putting the site back reuses it; default `30`. |
| `LETSENCRYPT_RENEW_INTERVAL_SECONDS` | `43200` | Renewal loop interval. |
| `LE_RENEW_BEFORE_DAYS` | `30` | Existing LE certs are reused until this close to expiry. |
| `DRY_RUN` | `1` | Generates config, prints the site plan, runs `nginx -t`, and exits before starting nginx/certbot. |

### Long values on several lines

Whitespace around the separators of the list variables is ignored, and
line breaks count as whitespace. That covers the `,` between entries, the
`;` between `SITE_ALLOWED_IPS` groups, and the `:` between the fields of an
entry. Long lists can therefore be written one entry per line:

```yaml
    environment:
      PROXY_SITES: |
        app.example.com : http://app:3000/,
        api.example.com : http://api:8080/
      SITE_ALLOWED_IPS: |
        admin.example.com: 10.0.0.0/8, [2001:db8::/32];
        intranet.example.com: 192.168.0.0/16
```

Two rules keep this unambiguous:

- **A line break is not a separator.** Entries still need their commas (and
  `SITE_ALLOWED_IPS` groups their semicolons). Two entries on separate lines
  without a comma between them are an error, so the container refuses to
  start rather than dropping a site.
- **Only separators are trimmed, not values.** In `PROXY_SITES`,
  `STATIC_SITE_ROOTS`, `BASIC_AUTH_FILES`, `HTTPS_PORT_OVERRIDE` and the host
  part of `SITE_ALLOWED_IPS` and `PROXY_STREAM_PATHS`, only the first `:`
  separates the host from the rest, so the colons of a URL such as
  `http://app:3000/` belong to the URL. Whitespace inside a value, as in
  `http://app : 3000/`, is invalid.

`SITE_REWRITES` is different by design: it is one rule per line (see
[Internal Rewrites](#internal-rewrites)).

Whitespace around the value of every other setting is ignored as well, so
`HSTS_MAX_AGE: " 31536000"` or a block scalar (which ends in a line break)
works. The switches `DRY_RUN`, `LETSENCRYPT_DISABLE` and
`LETSENCRYPT_STAGING` are on only when set to `1`; any other value except `0`
or empty logs a warning that it is treated as off.

Releases before 1.1.0 read only the first line of every list variable and
silently ignored the rest, and took a switch with a stray space, such as
`DRY_RUN=" 1"`, as off. Keep values on one line and unpadded if the container
may run an older image.

## Static Sites

Static sites are rooted at `/sites/<domain>` by default. If the directory has no `index.html`, startup creates a small placeholder page so the site is immediately testable.

```yaml
environment:
  STATIC_SITES: "example.com,docs.example.com"
  STATIC_SITE_ROOTS: "docs.example.com:/htdocs/docs"
volumes:
  - site_data:/sites
  - ./docs-site:/htdocs/docs:ro
```

`docs.example.com` serves `/htdocs/docs`; `example.com` serves `/sites/example.com`.

## Redirect Sites

`SITE_REDIRECTS` declares hostnames that exist only to **302-redirect** to another host. Useful for retiring old domain names, consolidating brands onto a canonical site, or pointing one hostname at another while keeping certs and ACME challenges working on the source.

Format: comma-separated `source:destination[:mode]`. Mode is `no-deep` (default) or `deep`.

| Example entry | Result |
|---|---|
| `old.example.com:example.com` | Any request to `https://old.example.com/anything` 302s to `https://example.com/` (drops the path). |
| `old.example.com:example.com:no-deep` | Same — `:no-deep` is the default; this form is just explicit. |
| `api2.example.com:api.example.com:deep` | Any request to `https://api2.example.com/foo/bar?x=1` 302s to `https://api.example.com/foo/bar?x=1` (preserves the path and query). |

```yaml
environment:
  SITE_REDIRECTS: "old.example.com:example.com,api2.example.com:api.example.com:deep"
```

Other behavior worth knowing:

- **Destination is a bare hostname.** Scheme is implicitly `https`. The destination need not be one of your own configured sites — it can be any external host.
- **Source still gets its own TLS cert** (self-signed at first, Let's Encrypt if enabled), so the 302 can be served over HTTPS with the correct SNI. Make sure the source's DNS resolves to this container before enabling Let's Encrypt for it.
- **ACME challenges still work** on the source — port 80's `/.well-known/acme-challenge/` is handled before the redirect, so certbot can renew normally.
- **Single hop, not two.** Plain HTTP requests to the source 302 directly to the final destination rather than first 302'ing to `https://<self>/` (the usual HTTP→HTTPS pattern). One redirect, not two.
- **Mutually exclusive primaries.** A hostname listed in `SITE_REDIRECTS` cannot also be in `STATIC_SITES`, `STATIC_PHP_SITES`, or `PROXY_SITES`. The entrypoint fails fast on overlap.
- **Aliases work.** `SITE_ALIASES=old.example.com:legacy.example.com` together with a `SITE_REDIRECTS` entry for `old.example.com` makes `legacy.example.com` redirect to the same destination.

## Internal Rewrites

`SITE_REWRITES` rewrites a request path **server-side**, with no redirect — the browser's address bar keeps showing the public URL while nginx internally serves a different path. This is the counterpart to [Redirect Sites](#redirect-sites): redirects change the client URL (302), rewrites do not.

Typical use: expose a short, pretty public URL like `https://example.com/ASDF-YUIO` while the real handler lives at `/do/something/cool?code=ASDF-YUIO`.

Unlike the other variables, `SITE_REWRITES` is **newline-delimited** (one rule per line), because regexes and replacement URLs routinely contain commas, colons, and slashes that would collide with a delimited grammar. Each line is whitespace-separated:

```
<host>  <regex>  <replacement>  [last|break]
```

```yaml
environment:
  SITE_REWRITES: |
    example.com  ^/([A-Z]{4}-[A-Z]{4})$  /do/something/cool?code=$1
    example.com  ^/p/(\d+)$               /products.php?id=$1
```

| Field | Meaning |
|---|---|
| `host` | A configured `STATIC_SITES`/`STATIC_PHP_SITES` primary or one of its aliases. The rule attaches to that site's server block. |
| `regex` | nginx location regex matched against the request URI. Capture groups are referenced as `$1`…`$9` in the replacement. |
| `replacement` | The internal target. **Must start with `/`.** Regex captures and a `?query` are allowed. |
| `flag` | Optional: `last` (default — re-run location matching, e.g. to reach `try_files` or the `.php` handler) or `break` (stop rewriting, stay in the current location). |

### Common patterns

Each row is a single `SITE_REWRITES` line and the public→internal mapping it produces. `$1`, `$2`, … are the regex capture groups.

| Goal | Rule | A request for… | …is served from |
|---|---|---|---|
| Short code → real handler | `shop.example.com  ^/([A-Z]{4}-[A-Z]{4})$  /do/something/cool?code=$1` | `/ASDF-YUIO` | `/do/something/cool?code=ASDF-YUIO` |
| Pretty product URL → query | `shop.example.com  ^/p/(\d+)$  /products.php?id=$1` | `/p/42` | `/products.php?id=42` |
| Hide the `.html` extension | `docs.example.com  ^/([a-z0-9-]+)$  /$1.html` | `/getting-started` | `/getting-started.html` |
| Date-based blog permalinks | `blog.example.com  ^/(\d{4})/(\d{2})/([a-z0-9-]+)$  /post.php?y=$1&m=$2&slug=$3` | `/2026/06/hello-world` | `/post.php?y=2026&m=06&slug=hello-world` |
| Versioned path → flat file | `api.example.com  ^/v1/status$  /status.json` | `/v1/status` | `/status.json` |
| Front-controller (framework) routing | `app.example.com  ^/(?!index\.php)(.*)$  /index.php?route=$1` | `/users/7/edit` | `/index.php?route=users/7/edit` |

The last row is the classic "send everything that isn't a real file to a single PHP entry point" pattern. On a `static-php` site, pair it with `try_files` so genuine static assets (CSS, images) are still served directly:

```yaml
# static-php site that routes all unknown paths through index.php
environment:
  STATIC_PHP_SITES: "app.example.com"
  SITE_REWRITES: |
    app.example.com  ^/(?!index\.php$)(?!.*\.[a-z0-9]+$).*$  /index.php
```

That regex rewrites to `/index.php` only when the path is **not** already `index.php` and does **not** end in a file extension, so `/style.css` and `/logo.png` keep being served as static files while `/dashboard` and `/users/7` reach the front controller. (For real frameworks you can usually skip `SITE_REWRITES` entirely and mount the framework's own `try_files` rule as a [custom snippet](#custom-nginx-snippets) — see the [Symfony example](#worked-example--symfony-rewrite-snippet). `SITE_REWRITES` shines for ad-hoc, per-path pretty URLs rather than whole-app routing.)

A complete example, end to end — a single site carrying **several rewrites at once**:

```yaml
services:
  proxy:
    image: timorinne/nginx-auto-tls-proxy:latest-php
    ports: ["80:80", "443:443"]
    volumes:
      - ./ssl:/ssl
      - ./shop:/sites/shop.example.com
    environment:
      STATIC_PHP_SITES: "shop.example.com"
      LETSENCRYPT_EMAIL: "admin@example.com"
      SITE_REWRITES: |
        shop.example.com  ^/([A-Z]{4}-[A-Z]{4})$  /redeem.php?code=$1
        shop.example.com  ^/p/(\d+)$              /products.php?id=$1
        shop.example.com  ^/u/([a-z0-9_]+)$       /profile.php?user=$1
        shop.example.com  ^/sale$                 /index.php?promo=summer
```

All four rules attach to the same `shop.example.com` server block, in the order written. The result:

| Public URL | Served internally from |
|---|---|
| `https://shop.example.com/ASDF-YUIO` | `/redeem.php?code=ASDF-YUIO` |
| `https://shop.example.com/p/42` | `/products.php?id=42` |
| `https://shop.example.com/u/timo` | `/profile.php?user=timo` |
| `https://shop.example.com/sale` | `/index.php?promo=summer` |

In every case the customer's address bar keeps showing the short public URL while the matching PHP script handles the request. Rules are evaluated **top to bottom**, and the first one whose regex matches wins (the `last` flag then re-runs location matching to reach the PHP handler). When two patterns could overlap, put the more specific rule first — e.g. a literal `^/sale$` before a broad `^/([a-z0-9-]+)$` catch-all — otherwise the broad rule would match first and the specific one would never fire.

### The rewritten query string is server-side only

This is the most common surprise, so it's worth stating plainly:

> A rewrite is **internal** — the browser's address bar keeps showing the original public URL (`/ASDF-YUIO`), **not** the rewrite target. The `?…=$1` query you add in the replacement exists only *inside nginx*. It is handed to a dynamic handler (PHP, CGI, a proxied backend) as the request's query args, but it **never appears in the browser URL**.

The practical consequence:

- **Dynamic target (`.php` on the `-php` image): works.** `buy.php` reads `$_GET['id']` from nginx's server-side query, so `^/(...)$ → /buy.php?id=$1` delivers the captured value.
- **Static target (`.html`) with client-side JavaScript: the query is invisible.** nginx serves the file bytes and ignores the `?id=…`; meanwhile the page's JavaScript reads `window.location.search`, which is empty because the browser URL is still `/ASDF-YUIO`. The script sees no `id` and reports it missing — even though visiting `/buy.html?id=ASDF-YUIO` directly works fine.

If you want a **static** page to know the captured value while keeping the pretty URL, read it from the path instead of a query string. The code is already in `window.location.pathname`:

```yaml
# rewrite to a bare static file — no query needed
SITE_REWRITES: |
  shop.example.com  ^/([A-Z0-9]{3}-[A-Z0-9]{3})$  /buy.html
```

```js
// in buy.html — read the short code from the path the browser still shows
const id = location.pathname.slice(1);            // "ASDF-YUIO"
if (!/^[A-Z0-9]{3}-[A-Z0-9]{3}$/.test(id)) { /* invalid code */ }
```

Use the `?…=$1` form only when the target is a server-side handler (`.php`, CGI, proxy) that reads the query from nginx. If you genuinely need the browser to display `/buy.html?id=…`, that is a 302 **redirect**, not an internal rewrite, and it gives up the short URL — `SITE_REWRITES` intentionally cannot do it (the replacement must be a path, which keeps the rewrite internal).

Other behavior worth knowing:

- **Internal only.** The replacement must be a path. An `http(s)://` target would make nginx emit a 302 instead — for that, use `SITE_REDIRECTS`.
- **Static and static-php only.** Proxy, redirect, and TLS-terminator sites reject `SITE_REWRITES`; the entrypoint fails fast.
- **Query strings.** nginx appends the original query args unless the replacement contains a `?`. The `?code=$1` form above therefore replaces the original query; end the replacement with `?` to drop args entirely, or add `$is_args$args` to append them. Remember this query is server-side only — see [The rewritten query string is server-side only](#the-rewritten-query-string-is-server-side-only).
- **Avoid loops.** If a rewrite target also matches a rule, nginx will cycle (capped at 10) and return `500`. Anchor your regexes (`^…$`) so targets don't re-match.
- **Aliases work.** A rule written against an alias is applied to the owning primary's server block, so it takes effect for the primary and every alias that shares it.
- **`$` in docker-compose.** Capture references are always `$1`…`$9`, which Compose passes through literally (it only substitutes `${name}`-style variables). If you ever place a `$` directly in front of a name — e.g. to forward the original query with `$is_args$args` — double it as `$$is_args$$args` so Compose doesn't try to interpolate it.

## IP Allow Lists

`SITE_ALLOWED_IPS` restricts who may reach a site over HTTPS at the nginx level. When a site has an allow list, nginx emits `allow` rules for the listed addresses followed by `deny all`, so any client whose IP is not covered gets a plain `403 Forbidden`. Sites with no entry are unaffected — the default is still "all clients allowed", so adding the variable is fully backwards-compatible.

```yaml
environment:
  SITE_ALLOWED_IPS: "intranet.example.com:10.20.30.0/24,10.20.31.43,192.168.0.0/16;admin.example.com:127.0.0.1,[2001:db8::/32]"
```

The value is a **semicolon-separated** list of `host:ip[,ip...]` groups; within each group the **comma-separated** tokens are the addresses allowed for that host. The example above parses as:

| Host | Allowed clients |
|---|---|
| `intranet.example.com` | `10.20.30.0/24`, `10.20.31.43`, `192.168.0.0/16` |
| `admin.example.com` | `127.0.0.1`, `2001:db8::/32` |

> **Note — this variable's separators are deliberately the opposite way round from the rest.** Everywhere else in this image a comma separates per-site entries (`STATIC_SITES`, `PROXY_SITES`, `SITE_ALIASES`, …). `SITE_ALLOWED_IPS` instead uses a **semicolon between sites** and reserves the **comma for the IP list of a single site**. Without that split, the comma before the next hostname would read as just another IP in the previous site's list (`…192.168.0.0/16,admin.example.com:…`), which is the one genuinely confusing case. So: **comma always means "another IP for the same site"; semicolon starts a new site.**

What each token may contain:

- **A single IPv4 address** — `10.20.31.43`
- **An IPv4 network** in CIDR form — `10.20.30.0/24`, `192.168.0.0/16`
- **A single IPv6 address**, bracketed — `[2001:db8::1]`
- **An IPv6 network** in CIDR form, bracketed — `[2001:db8::/32]`

IPv6 is **bracketed** so its colons never collide with the `host:ip` delimiter. Explicit-netmask forms (`1.2.3.0/255.255.255.0`) and ranges (`1.2.3.4-1.2.3.7`) are not supported — use CIDR.

Behavior and scope:

- **HTTPS only.** The allow list is emitted on the HTTPS server block. Plain HTTP on port 80 stays open so ACME (`/.well-known/acme-challenge/`) and the HTTP→HTTPS redirect keep working even for a locked-down site.
- **All site types except TLS-terminator.** Static, static-php, proxy, and redirect sites accept `SITE_ALLOWED_IPS`. TLS-terminator (L4 `stream`) sites have no HTTP layer to return a 403 and are rejected at startup.
- **Aliases work.** A rule written against an alias applies to the owning primary's server block, so it covers the primary and every alias that shares it.
- **Behind a trusted proxy.** nginx matches the connecting `$remote_addr`. If clients reach this container through an upstream load balancer, set [`REAL_IP_FROM`](#configuration) / `REAL_IP_HEADER` so the real client IP is matched instead of the proxy's.

## Reverse Proxy Sites

Proxy sites use `PROXY_SITES`:

```yaml
environment:
  PROXY_SITES: "app.example.com:http://app:3000/,api.example.com:http://api:8080/"
```

Generated proxy blocks send these headers to the upstream:

| Header | Value |
|---|---|
| `Host` | The `Host` the client sent. |
| `X-Real-IP` | The client address as the proxy sees it (`$remote_addr`): the connecting address, or with [`REAL_IP_FROM`](#configuration) the address resolved from the trusted header. A client's own `X-Real-IP` is replaced. |
| `X-Forwarded-For` | The client's own `X-Forwarded-For` entries, if any, with the client address as the proxy sees it (the same as `X-Real-IP`) appended. Only the rightmost entry comes from the proxy; an upstream that trusts this proxy alone should take that one. |
| `X-Forwarded-Host` | Same as `Host`. A client's own `X-Forwarded-Host` is replaced. |
| `X-Forwarded-Proto` | `https`. |
| `X-Forwarded-Port` | The port the client connected to. |
| `Forwarded` | Not sent: a client's own `Forwarded` header is removed. |
| `Upgrade`, `Connection` | For WebSocket and other protocol upgrades. |

Any other header the client sends reaches the upstream unchanged, including
non-standard client-address headers such as `X-Client-IP` or
`True-Client-IP`; an upstream should not trust those behind this proxy.

### Reverse Proxy Network Layouts

`PROXY_SITES` accepts any upstream URL that nginx can reach from inside the container. The right upstream address depends on where the backend service is running.

For backends in the same Docker Compose file, use Compose service names. Docker's default Compose network provides DNS for service names, so no extra network configuration is needed:

```yaml
services:
  nginx:
    image: timorinne/nginx-auto-tls-proxy:latest
    ports:
      - "80:80"
      - "443:443"
    environment:
      PROXY_SITES: "app.example.com:http://app:3000/,api.example.com:http://api:8080/"

  app:
    image: example/app

  api:
    image: example/api
```

For backends bound to host loopback addresses such as `127.0.0.1`, remember that container loopback normally means the container itself, not the Docker host. If you need `PROXY_SITES` to target host-local loopback services directly, run the proxy with host networking:

```yaml
services:
  nginx:
    image: timorinne/nginx-auto-tls-proxy:latest
    network_mode: host
    environment:
      PROXY_SITES: "app.example.com:http://127.0.0.1:3000/,api.example.com:http://127.0.0.2:8080/"
```

With `network_mode: host`, do not publish `ports`; nginx binds the host's port 80 and 443 directly. On Linux, other addresses in `127.0.0.0/8` can be useful when several local services should have separate loopback bind addresses.

For backends on arbitrary reachable addresses, use the reachable IP address or hostname directly. This works for LAN services, VPN or WireGuard peers, routed private networks, and other interfaces visible from the container:

```yaml
services:
  nginx:
    image: timorinne/nginx-auto-tls-proxy:latest
    ports:
      - "80:80"
      - "443:443"
    environment:
      PROXY_SITES: "nas.example.com:http://192.168.1.50:8080/,wg-app.example.com:http://10.8.0.23:3000/"
```

The container must have a route to those addresses, and any host or network firewall must allow the connection from Docker's bridge network or from the host when using host networking.

### Upstream DNS Resolution

By default nginx resolves a `proxy_pass` hostname **once, when the configuration
loads**, and keeps that address forever. In Docker that is the wrong lifetime: a
backend container restarts, gets a new IP, and the proxy keeps sending traffic
to the old one until nginx itself is restarted.

This image avoids that by emitting the upstream through a variable together with
a `resolver`, so nginx re-resolves at request time:

```nginx
resolver 127.0.0.11 valid=5s;
set $natp_upstream http://app:3000;
proxy_pass $natp_upstream$request_uri;
```

`PROXY_RESOLVER` selects the resolver — `127.0.0.11` is Docker's embedded DNS and
is the default — and `PROXY_RESOLVER_VALID` (default `5s`) is how long a resolved
address is cached before it is looked up again. The same resolver is used for
`TLS_TERMINATOR_PROXY` stream upstreams.

Set `PROXY_RESOLVER=default` to omit the resolver directive entirely and use
nginx's built-in startup-time resolution instead:

```yaml
environment:
  PROXY_RESOLVER: "default"
```

That is the right choice when `127.0.0.11` does not exist — `network_mode: host`,
a non-Docker runtime — or when every upstream is a literal IP address and DNS is
not involved at all. Two consequences come with it:

- **Startup becomes strict.** If an upstream hostname does not resolve when nginx
  loads its configuration, nginx refuses to start. With a resolver configured the
  proxy starts anyway and returns `502` until the backend appears.
- **Addresses are never refreshed.** A backend that changes IP needs a restart of
  this container to be picked up.

## Streaming Responses (SSE)

A normal reverse-proxy response is buffered by nginx and bounded by
`PROXY_READ_TIMEOUT`. Both defaults are right for ordinary requests and wrong
for a stream that is meant to stay open: the client sees nothing until the
response ends — which for Server-Sent Events is never — and the connection is
cut after 60 seconds.

`PROXY_STREAM_PATHS` marks the endpoints where that trade should be reversed:

```yaml
environment:
  PROXY_SITES: "app.example.com:http://app:3000/"
  PROXY_STREAM_PATHS: "app.example.com:/events,app.example.com:/admapi/v1/live-stream:2h"
```

Each entry is `host:/path-prefix[:timeout]`. The timeout is optional and
defaults to `10m`; it accepts the same forms as `PROXY_READ_TIMEOUT` (`30s`,
`10m`, `1h`). For every entry the generated HTTPS server block gains one
location:

```nginx
location ^~ /events {
    # ... the same upstream and forwarded headers as location / ...
    proxy_buffering                    off;
    proxy_cache                        off;
    gzip                               off;
    proxy_read_timeout                 10m;
    proxy_send_timeout                 10m;
}
```

Everything else on the site is untouched. Ordinary responses keep their
buffering and the global timeout, which is why this is a per-path opt-in rather
than a per-site switch — turning buffering off for a whole site would slow every
normal response on it for the sake of one endpoint.

### Scope and interactions

- **Proxy sites only.** Static, static-php, redirect and TLS-terminator sites are
  rejected at startup.
- **A host may be a primary or an alias**; the location attaches to the owning
  server block and covers every name it serves.
- **`/` is not a valid path.** nginx treats `location ^~ /` and `location /` as
  the same location and refuses to start, so it is rejected up front — as are
  duplicate prefixes on one site.
- **`BASIC_AUTH_FILES` still applies.** The generated location carries its own
  `auth_basic`, so a streaming endpoint on an authenticated site stays
  authenticated. `SITE_ALLOWED_IPS` applies too — it is enforced at server scope.
- **Already using a `site-conf.d` snippet for this?** Remove it when you adopt
  the variable. Two definitions of the same location make nginx refuse to start.

### The `X-Accel-Buffering` alternative

nginx honours an `X-Accel-Buffering: no` response header from the upstream and
disables buffering for that one response. An application can therefore solve the
buffering half of this on its own, without any proxy configuration:

```
Content-Type: text/event-stream
X-Accel-Buffering: no
```

What it **cannot** do is extend the read timeout. A stream with that header set
still dies at `PROXY_READ_TIMEOUT` — 60 seconds by default — the moment it stays
idle that long. Use the header if you cannot change the proxy configuration; use
`PROXY_STREAM_PATHS` if you can, and both together do no harm.

### Send a heartbeat regardless

A well-behaved SSE upstream should emit a comment line every 20–30 seconds even
when it has nothing to say:

```
: ping

```

The timeout is a backstop for a wedged upstream, not a schedule to design
against. A heartbeat also keeps intermediate proxies, load balancers and NAT
tables from dropping an idle connection, none of which are governed by settings
in this image.

### Connection budget

Every open stream holds a connection slot for its entire lifetime, and a
**proxied** stream holds two — the client connection and the upstream
connection both count. `worker_connections` is `1024` in this image's
`nginx.conf` with no environment variable to change it, and because
`worker_processes` is `auto` that limit is *per worker* rather than a total,
with no guarantee that connections spread evenly across workers.

For a console with a handful of operators this is a non-issue. It is still a
shared resource: exhaust it and other sites on the same proxy stop accepting
connections. If you expect many concurrent streams, budget for it — making
`worker_connections` configurable is the natural follow-up when a real workload
needs it.

Note that HTTP/2 is already enabled on every generated HTTPS server block, so
browsers multiplex streams over one connection and the traditional
six-connections-per-origin limit does not apply.

## TLS Terminator Proxies

`PROXY_SITES` speaks HTTP: nginx parses the request, rewrites headers, and can
buffer. Some backends need none of that — a database, a message broker, an SMTP
or IMAP server, a game protocol. `TLS_TERMINATOR_PROXY` terminates TLS at the
edge and forwards the **decrypted TCP stream** to the backend through the nginx
`stream` module, with no HTTP parsing and no buffering:

```yaml
environment:
  TLS_TERMINATOR_PROXY: "db.example.com:4343:postgres:5432,mq.example.com:5671:rabbitmq:5672"
```

Each entry is `host:listen_port:backend_host:backend_port[:proxy_protocol]`.

### Every entry needs its own port

This is the one rule that surprises people. HTTPS server blocks all share port
443 and are told apart by SNI; the `stream` module has no such virtual hosting,
so **a stream site is identified by its listen port alone**. Two entries cannot
share a port, and startup refuses the configuration if they try. Ports are also
checked against `HTTPS_PORT_OVERRIDE` and against port 443 when any HTTP site is
using it.

Publish the ports you configure:

```yaml
ports:
  - "80:80"
  - "443:443"
  - "4343:4343"
  - "5671:5671"
```

### Client addresses

Because TLS is terminated here, the backend sees this container's address rather
than the client's. Append `proxy_protocol` as a fifth field to prepend a PROXY
protocol header to the connection:

```yaml
environment:
  TLS_TERMINATOR_PROXY: "db.example.com:4343:postgres:5432:proxy_protocol"
```

The backend must be configured to expect it — a backend that does not understand
PROXY protocol will treat the header as corrupt protocol data.

### Certificates still work normally

A TLS-terminator host is a site like any other: it gets its own SNI certificate,
its aliases land in the certificate SANs, and it is issued and renewed by Let's
Encrypt exactly as an HTTPS site is. That works because the host still gets a
plain **HTTP server block on port 80** for `/.well-known/acme-challenge/`, which
also 302-redirects everything else to `https://<host>:<listen_port>`.

### What does not apply

A stream block has no HTTP layer, so anything expressed in HTTP terms is refused
at startup rather than silently ignored:

| Variable | On a TLS-terminator site |
|---|---|
| `BASIC_AUTH_FILES` | Rejected — no HTTP layer to send `401` |
| `SITE_ALLOWED_IPS` | Rejected — no HTTP layer to return `403` |
| `HTTPS_PORT_OVERRIDE` | Rejected — the listen port is already explicit |
| `DEFAULT_SITE` | Rejected — cannot be a fallback for unknown HTTP hosts |
| `PROXY_STREAM_PATHS` | Rejected — there are no paths at layer 4 |

`PROXY_READ_TIMEOUT` and `PROXY_SEND_TIMEOUT` do apply, as the stream's
`proxy_timeout` and `proxy_connect_timeout`.

Generated stream configs live in `/etc/nginx/stream.d/nginx-auto-tls-proxy-<host>.conf`.

## Non-Standard HTTPS Ports

`HTTPS_PORT_OVERRIDE` serves selected hosts on an HTTPS port other than 443:

```yaml
environment:
  STATIC_SITES: "example.com"
  PROXY_SITES: "admin.example.com:http://admin:3000/"
  HTTPS_PORT_OVERRIDE: "admin.example.com:4444"
ports:
  - "80:80"
  - "443:443"
  - "4444:4444"
```

`example.com` stays on 443; `admin.example.com` is served **only** on 4444 and is
no longer reachable on 443. Several hosts may share one override port — unlike
`TLS_TERMINATOR_PROXY`, these are ordinary HTTPS server blocks and SNI still
tells them apart.

Details worth knowing:

- **Port 80 is rejected**, and `443` is accepted but does nothing.
- **The port propagates.** HTTP→HTTPS redirects for that host go to
  `https://host:4444/…`, and a `SITE_REDIRECTS` entry pointing at it redirects to
  its real port.
- **Aliases follow their primary.** An override written against an alias applies
  to the whole server block, and conflicting ports within one block are rejected.
- **ACME is unaffected.** Challenges are served on port 80 regardless, so Let's
  Encrypt works for hosts on non-standard ports — provided port 80 is reachable
  from the internet.
- **The 443 catch-all disappears** when no site uses 443. Normally an
  `ssl_reject_handshake` default server answers unknown SNI on 443; with every
  site moved off that port, nothing listens there at all.

## HTTP/3 (QUIC)

The image's nginx is built with `--with-http_v3_module` against OpenSSL 3.5, so
HTTP/3 needs no separate build. It is off by default and enabled per site:

```yaml
environment:
  STATIC_SITES: "example.com"
  PROXY_SITES: "app.example.com:http://app:3000/"
  HTTP3_SITES: "example.com,app.example.com"
ports:
  - "80:80"
  - "443:443"
  - "443:443/udp"     # REQUIRED - see below
```

`HTTP3_SITES` accepts a comma-separated host list, `*` for every eligible site,
or an empty value which is identical to leaving the variable out. A host may be
a primary or an alias and enables the whole server block. HTTP/2 is unaffected
and stays enabled everywhere — HTTP/3 is strictly additive.

### Publish the UDP port, or nothing happens

HTTP/3 runs over UDP. `- "443:443"` in Compose publishes **TCP only**, so
without the `/udp` line the QUIC listener is unreachable from outside the
container. Nothing breaks visibly: browsers try HTTP/3 once, get no answer, and
silently keep using HTTP/2 forever. If you enabled HTTP/3 and cannot tell
whether it works, check this first.

With `network_mode: host` there is nothing to publish and it works as-is.

### How a browser actually reaches HTTP/3

A browser cannot know a site speaks HTTP/3 until it is told, so every generated
HTTP/3 site advertises it on its ordinary HTTPS responses:

```
Alt-Svc: h3=":443"; ma=86400
```

The first request to a site is therefore always HTTP/2; subsequent ones may use
HTTP/3 for the next day. The advertised port always matches the port the site is
actually served on, including under `HTTPS_PORT_OVERRIDE`.

To confirm it works, use a client that supports HTTP/3 — note that many system
curl builds do not, and neither does the curl inside this image (Alpine builds
its curl package without HTTP/3), so check `curl -V | grep HTTP3` first:

```bash
curl -I --http3-only https://example.com/
```

### Scope and rules

- **Not for TLS-terminator sites.** `TLS_TERMINATOR_PROXY` is layer 4 with no
  HTTP layer. Naming one in `HTTP3_SITES` is a startup error; `*` skips them.
- **`*` may not be combined** with explicit entries — it already means all.
- **TLS 1.3 only**, which the image already requires; HTTP/3 has no TLS 1.2 mode.
- **`reuseport` is handled for you.** nginx allows it on only one listener per
  port and QUIC needs it, so the generated catch-all owns it. Do not add a `quic`
  listener in a `site-conf.d` snippet — a second `reuseport` makes nginx refuse
  to start, and one without it makes QUIC handshakes fail intermittently.
- **Connection budget applies as it does for streaming** — see
  [Connection budget](#connection-budget).

## Unknown Hostnames (`STRICT_SNI`)

When a TLS connection arrives whose SNI matches no configured site — or carries
no SNI at all, as when you connect to a bare IP address — nginx has to decide
what to serve. Since `STRICT_SNI` defaults to `1`, the answer is: nothing. Every
HTTPS port gets a catch-all that refuses the handshake.

```yaml
environment:
  STRICT_SNI: "1"   # default
```

Port 443 has always behaved this way. What changed in 0.10.0 is that
`HTTPS_PORT_OVERRIDE` ports now behave the same. Previously they had no
catch-all, so an unknown hostname on such a port was served by whichever site's
config file sorted first — along with that site's certificate.

**This can break bare-IP access.** If you reach an admin site as
`https://10.0.0.5:4444/` with no hostname, that now fails. Use the hostname, or
opt out:

```yaml
environment:
  STRICT_SNI: "0"   # pre-0.10.0 behaviour
```

`STRICT_SNI=0` restores the old behaviour exactly: port 443 still rejects
unknown SNI, override ports fall through to the first site.

One wrinkle if you combine `STRICT_SNI=0` with `HTTP3_SITES`: only sites with
HTTP/3 enabled have a QUIC listener, so an unknown hostname falls through to the
first site over HTTP/2 but to the first *HTTP/3* site over HTTP/3 — which may be
a different site. Startup warns when this applies. The default `STRICT_SNI=1`
has no such asymmetry, since both protocols simply refuse.

## Generated robots.txt

Two variables let the proxy answer `/robots.txt` itself, so sites that should
not be indexed (staging, internal tools) need no file of their own:

```yaml
    environment:
      ROBOTS_TXT_DENY_HOSTS: "*"
      ROBOTS_TXT_ALLOW_HOSTS: "www.example.com, docs.example.com"
```

A site in `ROBOTS_TXT_DENY_HOSTS` serves, as `text/plain`:

```
User-agent: *
Disallow: /
```

and a site in `ROBOTS_TXT_ALLOW_HOSTS`:

```
User-agent: *
Disallow:
```

- Each variable takes hostnames or aliases (an alias applies to its whole
  site), or `*` for every static, PHP, proxy and redirect site. `*` cannot be
  combined with names. TLS terminator sites have no HTTP layer: `*` skips them,
  and naming one is an error, as is a host that is not configured.
- A site in both lists is denied, with one exception: when
  `ROBOTS_TXT_DENY_HOSTS` is `*` and `ROBOTS_TXT_ALLOW_HOSTS` names the site,
  it is allowed. That makes "deny everything except these" one line each. With
  both set to `*`, every site is denied.
- A site in neither list is left alone: `/robots.txt` goes to the site like
  any other request, so a file in its root or the upstream's own answer is
  served.
- The generated file wins over everything else on the site: it is not proxied
  to the upstream, not redirected on redirect sites, and not captured by
  `SITE_REWRITES`. Basic auth (`BASIC_AUTH_FILES`) does not apply to it, so
  crawlers can read it on a protected site; `SITE_ALLOWED_IPS` still does.
- A `location = /robots.txt` in a site's own snippet under `site-conf.d`
  clashes with the generated one, and nginx refuses to start. Leave such a
  site out of both lists.
- The startup site plan shows `robots=deny` or `robots=allow` for each site
  that has one.

## TLS And Certificates

On startup, every configured primary site gets a certificate path:

```text
/ssl/<domain>/ssl.key
/ssl/<domain>/ssl.crt
/ssl/<domain>/chain.crt
```

If no certificate exists, a self-signed certificate is created with SANs for the primary domain and its aliases.

When `LETSENCRYPT_EMAIL` is set, certbot runs after nginx starts and uses `/var/www/acme` for HTTP-01 challenges. Certbot state is stored under `/ssl/letsencrypt`, so mount `/ssl` persistently.

Before enabling Let's Encrypt, every primary hostname and alias must resolve publicly to this container on port 80.

The PHP variant does not change cert behavior in any way — TLS, ACME, renewal, and SNI work identically across both image tags.

## Certificate Keys And Export

Three optional features for Let's Encrypt certificates, made with a
co-located mail server in mind that uses the proxy's certificates for SMTP and
publishes DANE records for them. Unset, nothing changes: certbot makes a new
key at every renewal, chooses the key type itself, and nothing is exported.

### Keeping the key across renewals

| `REUSE_CERT_KEYS` | Meaning |
|---|---|
| unset or `0` | A new key at every renewal (certbot's default, and the behaviour before 1.3.0). |
| `1` or `*` | Every site keeps its key across renewals. |
| `host[,host...]` | The listed sites keep their keys. A host may be an alias; it means its site, whose certificate covers it. |

A DANE `3 1 1` record pins the certificate's key. With a new key at every
renewal, DNS has to be updated each time or DANE-checking senders stop
delivering; with the key kept, a routine renewal changes nothing in DNS.

- A certificate that already exists picks up the setting at its **next
  renewal**; it is not renewed early. The choice is recorded in certbot's
  renewal configuration for the certificate at every start.
- Taking a site off the list, or unsetting the variable, turns reuse off
  again from the next renewal.
- **Rotating a kept key** is a single renewal with a new key, after which the
  new key is kept:

  ```bash
  docker compose exec proxy natp-certbot renew mail.example.com --force --new-key
  ```

  Like any forced renewal it counts against Let's Encrypt's rate limits. Make
  sure DNS can follow first, for example with a `2 1 1` record for the
  issuer.

### Choosing the key type

`CERT_KEY_TYPE` takes `ecdsa-p256`, `ecdsa-p384`, `rsa-2048`, `rsa-3072` or
`rsa-4096`, the types Let's Encrypt accepts. A bare type is the default for
every site and `host:type` entries set single sites, in any combination:

```yaml
CERT_KEY_TYPE: "ecdsa-p384"                           # every site
CERT_KEY_TYPE: "old-client.example.com:rsa-2048"      # one site; the rest stay at certbot's default
CERT_KEY_TYPE: "ecdsa-p256,old-client.example.com:rsa-2048"
```

Unset, certbot chooses: ECDSA P-256 for new certificates, and the existing
type for renewals. When a certificate's key does not have the configured
type, the certificate is issued again at the next start, with a new key of
that type, even when reuse is on (the new key is then the one kept). Each such
start counts against Let's Encrypt's limit of 5 certificates per week for the
same set of names. The self-signed placeholders are always RSA 2048.

### Exporting certificates

`CERT_EXPORT_DIR` and `CERT_EXPORT_SITES` export the certificates of the
listed sites (or `*` for all) to a directory, normally a volume of its own
that consumers mount read-only. `/ssl` itself, with certbot's account key,
is never shared, and `CERT_EXPORT_DIR` may not be inside it.

```text
/ssl-export/<site>/current -> gen-000042        (symlink, switched atomically)
/ssl-export/<site>/gen-000042/privkey.pem
/ssl-export/<site>/gen-000042/cert.pem          the certificate alone
/ssl-export/<site>/gen-000042/chain.pem         the issuer chain
/ssl-export/<site>/gen-000042/fullchain.pem     cert.pem followed by chain.pem
/ssl-export/<site>/gen-000042/meta.json
/ssl-export/<site>/gen-000041/...               kept until it expires
```

- **What is exported** is the certificate nginx serves for the site, once a
  CA has issued it: at startup and after every renewal. Self-signed
  placeholders are never exported, and nothing is written when the
  certificate has not changed since the last export, so restarts add no
  generations. With `LETSENCRYPT_DISABLE=1`, a CA certificate already in
  `/ssl/<site>/` is still exported.
- **Generations are atomic.** Each is written in full under a temporary name,
  `meta.json` last, synced to disk, and renamed into place; then `current` is
  switched by renaming a new symlink over it. A consumer that resolves
  `current` once and reads all files from the generation it points to always
  gets a key and certificate that belong together:

  ```bash
  gen="$(readlink /ssl-export/mail.example.com/current)"
  # then read /ssl-export/mail.example.com/$gen/privkey.pem, fullchain.pem, ...
  ```

  Opening `current/privkey.pem` and then `current/fullchain.pem` may, rarely,
  straddle a switch.
- **Earlier generations are kept** until their certificates expire, and the
  last two always, so a consumer can keep serving the previous certificate
  until its DNS records cover the new one.
- **Permissions:** directories `0750` and files `0640`, owned by root with
  group `CERT_EXPORT_GID` (default `0`). A consumer running as a non-root
  user in that group can read them. When `CERT_EXPORT_DIR` does not exist it
  is created with the same owner and mode; an existing directory is left as
  it is, and the group needs to be able to enter it.
- Generation numbers count up per site. They start again from 1 if the export
  directory is lost, which is otherwise harmless: it is rebuilt at the next
  start.
- **Checked before it is written.** The export takes one copy of the served
  key, certificate and chain, checks that the key belongs to the certificate
  and that the chain starts with its issuer, and writes the generation from
  that copy. A failed check or write leaves `current` as it was.
- **A failed export is retried.** nginx serves a renewed certificate even when
  its export fails (the deploy hook logs a warning). The export is tried again
  after every renewal check (`LETSENCRYPT_RENEW_INTERVAL_SECONDS`) and at
  every start; with the [management API](#management-api) on, the
  certificate's status shows `"export_in_sync": false` and a
  `certificate.export_failed` event tells clients.

`meta.json` describes its generation:

```json
{
  "host": "mail.example.com",
  "generation": 42,
  "names": ["mail.example.com", "mta-sts.mail.example.com"],
  "serial": "04:a1:9c:...",
  "not_before": "2026-12-10T08:00:00Z",
  "not_after": "2027-03-10T08:00:00Z",
  "key_type": "ecdsa-p256",
  "key_reused": true,
  "spki_sha256": "<hex>",
  "issuer": "C=US, O=Let's Encrypt, CN=E7",
  "issuer_spki_sha256": "<hex>",
  "issued_at": "2026-12-10T08:00:05Z"
}
```

`spki_sha256` and `issuer_spki_sha256` are the SHA-256 hashes of the DER
SubjectPublicKeyInfo of the certificate and of its issuer (the first
certificate in `chain.pem`): exactly the data of TLSA `3 1 1` and `2 1 1`
records. `key_reused` says whether the key is the previous generation's, and
`issued_at` is when the proxy exported the generation.

A mail server next to the proxy:

```yaml
services:
  proxy:
    image: timorinne/nginx-auto-tls-proxy:latest
    volumes:
      - ssl_certs:/ssl
      - ssl_export:/ssl-export
    environment:
      STATIC_SITES: "mail.example.com"
      LETSENCRYPT_EMAIL: "admin@example.com"
      REUSE_CERT_KEYS: "mail.example.com"
      CERT_EXPORT_DIR: "/ssl-export"
      CERT_EXPORT_SITES: "mail.example.com"
      CERT_EXPORT_GID: "1001"

  mailer:
    image: example/mailer
    group_add: ["1001"]
    volumes:
      - ssl_export:/ssl-export:ro

volumes:
  ssl_certs:
  ssl_export:
```

### Other ACME servers (`LETSENCRYPT_SERVER`)

`LETSENCRYPT_SERVER` points certbot at another ACME CA's directory URL
instead of Let's Encrypt; it cannot be combined with `LETSENCRYPT_STAGING=1`.
For a CA with a private root, mount the root certificate and set
`REQUESTS_CA_BUNDLE` to its path, as the project's own tests do with Pebble,
Let's Encrypt's test CA. certbot keeps one account per server under
`/ssl/letsencrypt`. The startup site plan shows certificates from a CA other
than Let's Encrypt as `cert=ca`.

## Management API

An optional HTTP/1.1 + JSON API on a Unix domain socket, for a co-located
service that needs to follow and steer the proxy's certificates: their state,
their keys and issuers, renewals and key rotation, as they happen. It can also
create and remove [managed sites](#managed-sites) of its own, such as the
MTA-STS host of a mail domain, without a restart of the proxy.

It is **off unless `PROXY_API_ENABLE=1`**. Off means no API process and no
socket at all; the certificate handling is then exactly as described above.
The API is never bound to a TCP port and never reachable through ports 80 or
443.

```yaml
services:
  proxy:
    image: timorinne/nginx-auto-tls-proxy:latest
    volumes:
      - ssl_certs:/ssl
      - ssl_export:/ssl-export
      - proxy_api:/run/proxy-api
    environment:
      STATIC_SITES: "mail.example.com"
      LETSENCRYPT_EMAIL: "admin@example.com"
      REUSE_CERT_KEYS: "mail.example.com"
      CERT_EXPORT_DIR: "/ssl-export"
      CERT_EXPORT_SITES: "mail.example.com"
      CERT_EXPORT_GID: "1001"
      PROXY_API_ENABLE: "1"
      PROXY_API_CLIENTS: "mailer:/run/secrets/proxy_api_mailer"
      PROXY_API_GID: "1001"
      PROXY_API_SITES: "mailer:mail.example.com"
      PROXY_API_UPSTREAMS: "mailer:http://mailer:8082"
    secrets:
      - proxy_api_mailer

  mailer:
    image: example/mailer
    group_add: ["1001"]
    volumes:
      - ssl_export:/ssl-export:ro
      - proxy_api:/run/proxy-api
    secrets:
      - proxy_api_mailer

secrets:
  proxy_api_mailer:
    file: ./secrets/proxy_api_mailer    # e.g. openssl rand -hex 32

volumes:
  ssl_certs:
  ssl_export:
  proxy_api:
```

### Access

- **The socket** is created with mode `0660`, owner root and group
  `PROXY_API_GID`; give it a volume of its own, shared only with the clients.
  When its directory does not exist it is created `0750` with the same group.
- **Clients** are named in `PROXY_API_CLIENTS`, each with a file holding its
  bearer token (a Docker secret, at least 32 printable characters). Every
  request needs `Authorization: Bearer <token>`; tokens are compared in
  constant time, and a missing or wrong one gets `401`.
- **Every client sees every site.** Certificate operations (renew, rotate)
  need a grant: `PROXY_API_SITES=client:host|host`. Sites from the environment
  are otherwise read-only through the API. A managed site belongs to the
  client that created it: only that client may change, remove, renew or
  rotate it.
- Request bodies are limited to 64 KiB, and every change is logged with the
  client's name.

```bash
TOKEN="$(cat /run/secrets/proxy_api_mailer)"
curl -sS --unix-socket /run/proxy-api/api.sock \
    -H "Authorization: Bearer $TOKEN" http://localhost/v1/certificates/mail.example.com
```

### Endpoints

| Method and path | Answer |
|---|---|
| `GET /v1/health` | `200` with `"status": "ok"` when nginx and the certificate scheduler are alive, else `503`. |
| `GET /v1/sites` | All sites, with source, mode, aliases and certificate state in brief. |
| `GET /v1/sites/{host}` | One site; for a managed site with its definition. |
| `PUT /v1/sites/{host}` | Creates or replaces a [managed site](#managed-sites): `201` created, `200` replaced, `202` when a certificate is being obtained. `422` for an invalid definition or one nginx refuses, `409` when a name belongs to a site from the environment or to another managed site, `403` for another client's site. |
| `DELETE /v1/sites/{host}` | Removes a managed site; its certificate is kept for `PROXY_API_DELETE_GRACE_DAYS`. `?purge=true` forgets the certificate at once, also of a site removed earlier. |
| `GET /v1/certificates` | The status of every certificate. |
| `GET /v1/certificates/{host}` | One certificate's status (below). An alias names its site's certificate. |
| `POST /v1/certificates/{host}/renew` | Renews now, or obtains the first certificate when there is none yet: `202`, the result arrives as an event. `403` without a grant, `429` with `Retry-After` within `PROXY_API_FORCE_INTERVAL` of the last forced operation, `409` without Let's Encrypt. |
| `POST /v1/certificates/{host}/rotate-key` | One renewal with a new key; with key reuse on, the new key is kept afterwards. Answers as `renew`, and `409` before the first certificate from the CA. |
| `GET /v1/events?after={id}&wait={seconds}` | Events newer than `id`, at once if there are any, otherwise as soon as one arrives or after `wait` seconds (at most 300) with an empty list. |
| `GET /v1/acme/account` | The ACME directory URL, the account URI and the contact; for Let's Encrypt also a CAA record value pinned to the account (RFC 8657). `404` before the account exists. |

Errors are JSON too: `{"error": "forbidden", "message": "..."}`.

### Certificate status

```json
{
  "host": "mail.example.com",
  "state": "valid",
  "acme": true,
  "exported": true,
  "last_attempt_at": "2026-12-10T08:00:00Z",
  "last_success_at": "2026-12-10T08:00:05Z",
  "last_error": null,
  "last_error_type": null,
  "retry_at": null,
  "next_check_at": "2026-12-10T20:00:05Z",
  "job": null,
  "export_in_sync": true,
  "export_error": null,
  "renewal": { "ari": true, "certbot_version": "5.10.0", "renew_before_days": 30, "check_interval_seconds": 43200 },
  "certificate": { "names": ["mail.example.com"], "not_after": "2027-03-10T07:00:00Z", "spki_sha256": "...", "...": "..." }
}
```

- `state` is `self-signed` (no CA certificate, nothing in progress),
  `pending` (the first certificate is being obtained), `valid`, `renewing` (a
  forced renewal or rotation is running), `failed` (the last attempt failed;
  `last_error` has certbot's or the CA's reason, and a still valid
  certificate stays in use) or `rate_limited` (by the CA, or by
  `PROXY_API_ORDERS_PER_HOUR`; `retry_at` says when it is tried again).
- `certificate` has the fields of the export's `meta.json` when the export
  holds the served certificate, and the same description of the served
  certificate otherwise.
- `export_in_sync` says whether the export's `current` generation holds the
  certificate nginx serves: `false` when an export failed (`export_error`
  has the reason; it is retried at the next check), `null` when there is
  nothing to export (the site is not exported, or its certificate is
  self-signed).
- `renewal.ari` is true when the bundled certbot (`certbot_version`, ARI since
  4.1.0) follows the CA's ACME Renewal Information (RFC 9773). It does so when
  the CA offers it, as Let's Encrypt does, and otherwise renews once two
  thirds of the certificate's lifetime have passed (30 days before expiry for
  a 90-day certificate). `renew_before_days` is `LE_RENEW_BEFORE_DAYS`, which
  decides at startup whether a certificate is current enough to keep.

### Events

| Type | Data |
|---|---|
| `certificate.pending` | `host`: a certificate is about to be obtained for a site without one. |
| `certificate.issued` | `host`, `generation` (of the export, or `null` when the site is not exported or its export failed), `key_changed`, `issuer_changed`, `not_after`. First issue and every renewal. |
| `certificate.export_failed` | `host`, `error`, `generation` (the one the export still holds): nginx serves a certificate that the export does not have. Retried at every check; repeated at most once a day while it lasts. |
| `certificate.failed` | `host`, `error`, `rate_limited`, `retry_at`. |
| `certificate.expiring` | `host`, `not_after`: an attempt failed and the certificate expires within 7 days. At most once a day. |
| `site.applied` | `host`, `owner`: a managed site was created or changed and nginx serves it. |
| `site.removed` | `host`, `owner`, `purged`. |
| `site.apply_failed` | `host`, `owner`, `error`: nginx refused a definition; the previous configuration stays. |
| `nginx.reload_failed` | `error`: nginx did not reload; the previous configuration was put back. |

Each event has an `id`, a `time`, a `type` and `data`. Ids only grow, also
across restarts. Events are kept on `/ssl` (in `/ssl/proxy-api`, with the
API's state) for at least 7 days or the last 1000, so a client that was down
catches up from the last id it saw:

```bash
curl -sS --unix-socket /run/proxy-api/api.sock -H "Authorization: Bearer $TOKEN" \
    "http://localhost/v1/events?after=41&wait=60"
```

### Scheduling with the API on

While the API runs, it is the proxy's certificate scheduler, so that it knows
every certificate's state: it does the startup work for each site (deploy a
current certificate, otherwise obtain one), checks for renewal every
`LETSENCRYPT_RENEW_INTERVAL_SECONDS`, and retries failures with a back-off
from one hour up to a day, or at the time the CA names. The renewal decision
itself is certbot's, as before; the bash renewal loop does not run.

### Managed sites

A client creates a site with `PUT /v1/sites/{host}`, and nginx serves it as
soon as the call returns. The definition is a JSON object; every field is
optional:

```json
{
  "aliases": ["mta-sts.notify.example.com"],
  "tls": { "key_type": "ecdsa-p256", "reuse_key": true, "export": true },
  "http": {
    "routes": [
      { "path": "/.well-known/mta-sts.txt", "match": "exact",  "upstream": "http://mailer:8082" },
      { "path": "/u/",                      "match": "prefix", "upstream": "http://mailer:8082" }
    ],
    "default": { "action": "redirect", "location": "https://example.com/", "status": 302, "keep_path": false },
    "robots": "deny",
    "hsts": false
  }
}
```

```bash
curl -sS --unix-socket /run/proxy-api/api.sock -H "Authorization: Bearer $TOKEN" \
    -X PUT -H 'Content-Type: application/json' --data-binary @notify.json \
    http://localhost/v1/sites/notify.example.com
```

- **Port 80** serves ACME challenges and redirects everything else to HTTPS,
  as every site's port-80 server does. **HTTPS** is on port 443 with HTTP/2.
- **`routes`** come first: `exact` matches one path, `prefix` (the default) a
  path and everything below it. A route is always proxied, with the same
  forwarded headers as `PROXY_SITES`, and never redirected (MTA-STS fetchers do
  not follow redirects). An upstream must be listed for the client in
  `PROXY_API_UPSTREAMS`. Paths are letters, digits and `. _ ~ / -`; a prefix
  route for `/` is refused, use the default action `upstream` instead.
- **`robots`**: `deny` or `allow` serves a generated `/robots.txt`, as
  `ROBOTS_TXT_*` does; `none` (the default) serves none. A route that covers
  `/robots.txt` wins.
- **`default`**, for every other request: `redirect` to `location` with
  `status` 301, 302 (default), 307 or 308, adding the request's path and query
  when `keep_path` is true; `status`, a bare status 200-299 or 400-599;
  `placeholder`, a `200` with the empty page `<!doctype html><title></title>`;
  or `upstream`, everything to one of the client's upstreams. Without a
  `default` the site answers `404`.
- **`hsts`** (default false) adds `Strict-Transport-Security` with
  `HSTS_MAX_AGE`, or a year when that is not set. `OCSP_STAPLING`,
  `CLIENT_MAX_BODY_SIZE`, `PROXY_RESOLVER` and the proxy timeouts apply as to
  the sites from the environment. Allow lists, basic auth and HTTP/3 are not
  available for managed sites.
- **`tls`**: `key_type` and `reuse_key` as `CERT_KEY_TYPE` and
  `REUSE_CERT_KEYS`; `export` (needs `CERT_EXPORT_DIR`) exports the
  certificate as `CERT_EXPORT_SITES` does. A new site starts with a
  self-signed certificate covering its names; the API then obtains one from the
  CA (`202`, then `certificate.issued` or `certificate.failed` events) and
  renews it like any other.

A definition is checked strictly: unknown fields, a name that is a site or
alias from the environment or belongs to another managed site, and an upstream
the client may not use are refused, and nothing changes. The generated
configuration is tested with `nginx -t` before it replaces the old one, and
the reload is confirmed before the call returns. A client that takes the name
of another client's removed site starts afresh: the kept certificate is
purged, not handed over.

Managed sites use port 443, so the API cannot be turned on while a
`TLS_TERMINATOR_PROXY` site listens on 443.

Managed sites are stored in `/ssl/managed-sites` and restored at every start,
before nginx starts. A stored site that no longer fits the environment (its
name now belongs to a site from the environment, or its upstream was taken off
`PROXY_API_UPSTREAMS`) is left out and reported: `GET /v1/sites/{host}` shows
`"active": false` with the `problem`, and the client can fix it with a new
`PUT` or remove it. With the API off, managed sites are not served, but their
records and certificates stay for when it is turned on again.

`DELETE /v1/sites/{host}` stops serving the site at once. Its certificate is
kept for `PROXY_API_DELETE_GRACE_DAYS` (default 30), so that putting the site
back within that time needs no new order from the CA; then it is deleted.
`?purge=true` deletes it right away. Certificates are never revoked.

## PHP-Enabled Sites

The `:-php` image variant adds `php-fpm` so a subset of static sites can execute `.php` files.

```yaml
services:
  nginx:
    image: timorinne/nginx-auto-tls-proxy:latest-php
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ssl_certs:/ssl
      - ./blog-content:/sites/blog.example.com
    environment:
      STATIC_PHP_SITES: "blog.example.com"
      LETSENCRYPT_EMAIL: "admin@example.com"

volumes:
  ssl_certs:
```

### Behavior parity with `STATIC_SITES`

A site in `STATIC_PHP_SITES` is identical to a `STATIC_SITES` entry in every other respect: aliases, `STATIC_SITE_ROOTS`, `BASIC_AUTH_FILES`, ACME, HTTP-to-HTTPS redirects, and `DEFAULT_SITE` all work the same way. The **only** difference is that `*.php` files are executed via php-fpm instead of served as text.

**Aliases inherit their primary's type.** `SITE_ALIASES=blog.example.com:www.blog.example.com` with `blog.example.com` in `STATIC_PHP_SITES` makes `www.blog.example.com` execute PHP too — exactly as you'd expect.

**Mutual exclusivity.** A primary hostname may appear in exactly one of `STATIC_SITES`, `STATIC_PHP_SITES`, or `PROXY_SITES`. The entrypoint fails fast if a hostname is listed in two of them.

### Bundled PHP version

This image ships **PHP 8.5.x** from the Alpine `php85` track. Use it to match `composer.json` `php` constraints and plugin compatibility against `>=8.5`.

Operators who need a different track can rebuild from source with `--build-arg PHP_TRACK=84`. We may bump the default track in a future minor release; that is always a changelog-worthy event.

The build also enforces a **minimum PHP version**. `ARG PHP_MIN_VERSION` (currently `8.5.13`) is applied as an apk version constraint on `php85` and `php85-fpm`, so a base image whose package repositories still carry an older PHP fails the build instead of producing an image with a known-vulnerable interpreter. The floor is raised with every PHP security release, each raise ships as a patch release of this image, and it is never lowered. When overriding `PHP_TRACK`, pass a floor from that series as well, for example `--build-arg PHP_TRACK=84 --build-arg PHP_MIN_VERSION=8.4.27`.

### Curated extension set

The image bundles these PHP extensions (in addition to PHP's built-in `json`, `Reflection`, `SPL`, `Core`, and `Zend OPcache`):

```
mbstring  intl  curl   xml      dom     xmlreader  xmlwriter  simplexml
gd        zip   fileinfo  session  tokenizer  pdo  pdo_mysql  pdo_pgsql
pdo_sqlite  mysqli  iconv  phar  ctype  bcmath  sodium  openssl
```

This covers WordPress, Drupal, Nextcloud, MediaWiki, phpBB, and most Composer-based PHP projects.

For extensions outside this set (`imap`, `ldap`, `redis`, `memcached`, `imagick`, `xdebug`, etc.), build a downstream image:

```dockerfile
FROM timorinne/nginx-auto-tls-proxy:1.x-php
RUN apk add --no-cache php85-pecl-imap php85-pecl-redis
```

### `PHP_FPM_PROFILE` — pool sizing

One env var, five profiles, no per-setting knobs. Default `M` should fit almost every personal or small-team deployment.

| Profile | `pm` | `max_children` | `start_servers` | `min_spare` | `max_spare` | `max_requests` | Peak RAM¹ | Realistic target |
|---|---|---|---|---|---|---|---|---|
| `S`       | `ondemand` |   5 | — | — | —  |  500 | ~250 MB  | 512 MB VPS, mostly-idle personal site |
| **`M`**¹  | `dynamic`  |  20 | 2 | 1 |  4 |  500 | ~1 GB    | 2 GB VPS, personal/small-team blog or WP |
| `L`       | `dynamic`  |  50 | 4 | 2 | 10 |  500 | ~2.5 GB  | 4–8 GB box, busy small-business site |
| `XL`      | `dynamic`  | 100 | 8 | 4 | 20 |  500 | ~5 GB    | 8–16 GB box, real traffic |
| `XXL`     | `static`   | 200 | — | — | —  | 1000 | ~10 GB   | 16+ GB dedicated, predictable peak |

¹ **Default.** `M` is sized so the typical operator never sets this variable.

² **Memory math caveat.** `~50 MB/process` is the average for a php-fpm worker with our curated extension set after opcache hits warm. WordPress with plugins trends higher (~80 MB); micro-frameworks lower (~30 MB). For accurate host sizing, multiply `max_children` by your *measured* per-worker RSS rather than the table's average.

Values are case-insensitive — `PHP_FPM_PROFILE=m` and `PHP_FPM_PROFILE=M` behave the same. An unknown value fails fast at startup with the list of accepted values.

### Timeout coordination

Three timeout layers fire in order so the lowest layer terminates the request cleanly before the higher layers declare the upstream dead:

| Layer | Value | Source |
|---|---|---|
| PHP `max_execution_time`        | `PHP_MAX_EXECUTION_TIME` (default `30`) | env var |
| FPM `request_terminate_timeout` | `PHP_MAX_EXECUTION_TIME + 5`            | derived |
| nginx `fastcgi_read_timeout`    | `PHP_MAX_EXECUTION_TIME + 30`           | derived |

All three move together when you bump `PHP_MAX_EXECUTION_TIME`. There's no separate "read timeout for PHP" knob because the only correct ordering is the one we derive.

### File-ownership contract (important)

Both nginx and php-fpm run as the `nginx` user, **UID 101 / GID 101**, in the container.

- Files mounted into `/sites/<domain>/` must be **readable** by UID 101.
- Any subdirectory PHP needs to **write** (WordPress `wp-content/uploads/`, Nextcloud `data/`, plugin caches) must be writable by UID 101.

On a typical Linux host:

```bash
sudo chown -R 101:101 ./blog-content
```

Or set ownership in a Dockerfile that builds the volume content.

There is no `PUID`/`PGID` runtime user-rewriting — the contract is intentionally simple. If your host filesystem can't accommodate `101:101`, run a one-shot init container that re-chowns the directory before the proxy starts.

### Stable image paths for overrides

```
/etc/nginx-auto-tls-proxy/php/conf.d/<file>.ini       # php.ini drop-ins
/etc/nginx-auto-tls-proxy/php/php-fpm.d/<file>.conf   # FPM pool overrides
```

These paths are **stable across PHP track bumps** (a symlink inside the image points them at the current Alpine `/etc/php<NN>/` tree). When we eventually move to track 86, your mounted overrides keep loading without changes.

**Mount individual files, not the directory.** Bind-mounting the whole `conf.d/` would shadow the project's baked `zz-defaults.ini` and break the hardening defaults.

Example override that disables opcache timestamp validation (production-mode opcache, edits require a php-fpm reload):

```yaml
volumes:
  - ./zz-prod.ini:/etc/nginx-auto-tls-proxy/php/conf.d/zz-prod.ini:ro
```

```ini
; zz-prod.ini
opcache.validate_timestamps = 0
```

### Strict routing — `.php` exists or 404

The proxy executes `*.php` files **only when the file actually exists on disk**. Non-existent paths return 404, never a fallthrough to `/index.php`. This is intentional: a front-controller rewrite that's correct for WordPress is wrong for Symfony, which is wrong for Drupal — there is no single default that gets all of them right.

Framework-specific rewrites go in `/etc/nginx/site-conf.d/<domain>/*.conf`.

#### Worked example — WordPress (end-to-end)

`docker-compose.yaml`:

```yaml
services:
  proxy:
    image: timorinne/nginx-auto-tls-proxy:latest-php
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ssl_certs:/ssl
      - ./wp-content:/sites/blog.example.com
      - ./nginx-wp.conf:/etc/nginx/site-conf.d/blog.example.com/wp.conf:ro
    environment:
      STATIC_PHP_SITES: "blog.example.com"
      SITE_ALIASES:     "blog.example.com:www.blog.example.com"
      LETSENCRYPT_EMAIL: "admin@example.com"
      CLIENT_MAX_BODY_SIZE: "64m"
      PHP_MEMORY_LIMIT: "256M"
      PHP_FPM_PROFILE:  "M"
    restart: unless-stopped
    depends_on:
      - db

  db:
    image: mariadb:11
    volumes:
      - db_data:/var/lib/mysql
    environment:
      MARIADB_DATABASE: wordpress
      MARIADB_USER: wp
      MARIADB_PASSWORD: change-me
      MARIADB_RANDOM_ROOT_PASSWORD: "1"
    restart: unless-stopped

volumes:
  ssl_certs:
  db_data:
```

`nginx-wp.conf` (mounted into the site-snippet directory):

```nginx
# WordPress pretty permalinks: non-existent paths fall through to /index.php.
# Placed in site-conf.d so it loads inside the HTTPS server block, before
# the strict location / { try_files $uri $uri/ =404; } the proxy generates.
location / {
    try_files $uri $uri/ /index.php?$args;
}
```

Initial setup (one-time):

```bash
sudo chown -R 101:101 ./wp-content     # so php-fpm can write wp-content/uploads
docker compose up -d
```

WordPress's installer will reach `db` over the Compose network. Point `WP_HOME` and `WP_SITEURL` at `https://blog.example.com`.

#### Worked example — Symfony (rewrite snippet)

Symfony's front controller lives at `public/index.php` and expects URLs to rewrite onto `/index.php/<request>` (with `$is_args$args` so query strings survive):

```nginx
# site-conf.d/api.example.com/symfony.conf
location / {
    try_files $uri /index.php$is_args$args;
}
```

The rewrite shape differs from WordPress (`/index.php$is_args$args` versus `/index.php?$args`) — that's why we don't ship a built-in default. Drupal, Laravel, and CodeIgniter follow the same pattern with their own variations; see each framework's docs.

### Security hardening (what's baked in)

The `:-php` image ships with defense-in-depth defaults so you don't have to know to set them:

- **Three-layer block on PHP execution outside intended paths.** nginx `try_files $uri =404`; php.ini `cgi.fix_pathinfo=0`; FPM pool `security.limit_extensions = .php`. A misconfiguration in any single layer doesn't yield code execution.
- **Production-mode php.ini defaults.** `expose_php=Off`, `display_errors=Off`, `log_errors=On`, `error_reporting=E_ALL & ~E_DEPRECATED & ~E_STRICT`, `session.cookie_httponly=On`, `session.cookie_secure=On`, `session.use_strict_mode=On`, `opcache.jit=Off`.
- **Curated sensitive-path denylist on every PHP site.** Returns 404 for `/.git/`, `/.env`, `/composer.json`, `/composer.lock`, `/package.json`, `/yarn.lock`, `*.bak`, `*.swp`, `*.orig`, `*~`, and any `.php` under `/vendor/` or `/node_modules/`.
- **HTTPS-only PHP.** PHP runs only over HTTPS — the port-80 server block only handles ACME challenges and 302-redirects everything else. `.php` requests on plain HTTP are 302'd to HTTPS before any FPM hand-off, so session cookies (`session.cookie_secure=On`) can't be exposed in clear.
- **Logs to stderr.** php-fpm error log and PHP `error_log` are symlinked to `/dev/stderr`, so `docker logs <container>` shows nginx + PHP errors interleaved.

If your app genuinely needs a denied path served (rare), override with a higher-priority `location` in `/etc/nginx/site-conf.d/<domain>/*.conf`.

### Failure mode: wrong image tag

If you set `STATIC_PHP_SITES` on the plain (non-`-php`) image, the container exits with:

```
[nginx-auto-tls-proxy] ERROR: STATIC_PHP_SITES is set but this image was built without PHP support; use the nginx-auto-tls-proxy:<ver>-php tag
```

Switch to the `-php` tag.

### Out of scope: databases

This image is responsible only for serving HTTP/HTTPS, TLS termination and renewal, and PHP execution against files in `/sites/`. PHP apps that need MySQL/MariaDB/Postgres bring their own — typically as a sibling service in `docker-compose.yaml` (as shown in the WordPress example) or as an external managed database. Persistent application state lives wherever the operator puts it (DB service, mounted volumes, external services).

## Custom nginx Snippets

Advanced per-site snippets can be mounted under:

```text
/etc/nginx/site-conf.d/<site>/*.conf
```

Generated config files are named `/etc/nginx/conf.d/nginx-auto-tls-proxy-*.conf`, and `/etc/nginx/stream.d/nginx-auto-tls-proxy-*.conf` for `TLS_TERMINATOR_PROXY` sites; other mounted `.conf` files are not removed on startup.

## Running In Production

### Pre-flight checklist

Before the first start with `LETSENCRYPT_EMAIL` set:

- [ ] **Every primary hostname and alias resolves publicly to this container.**
      Certificate issuance fails otherwise, and failures count against Let's
      Encrypt rate limits.
- [ ] **Port 80 is reachable from the internet.** HTTP-01 challenges arrive
      there. It stays open even for sites behind `SITE_ALLOWED_IPS`, precisely
      so renewal keeps working.
- [ ] **`/ssl` is persisted** as a named volume or bind mount. Without it every
      restart discards certificates and re-requests them.
- [ ] **`/sites` is persisted** if you serve static content from the default root.
- [ ] **Every port you configure is published**, including `443:443/udp` for
      `HTTP3_SITES`, each `HTTPS_PORT_OVERRIDE` port, and each
      `TLS_TERMINATOR_PROXY` listen port.
- [ ] **`restart: unless-stopped`** is set.
- [ ] **Dry-run first:** `DRY_RUN=1` prints the site plan and runs `nginx -t`
      without starting anything or touching Let's Encrypt.

Then read the startup log once. The site plan lists every site with its mode,
aliases, target, certificate source and active features — the fastest way to
catch a hostname that silently fell into the wrong mode.

### What to back up

**`/ssl`, and nothing else is nearly as important.** It holds the per-site
certificates *and* certbot's own state under `/ssl/letsencrypt`. Losing it means
every certificate is re-requested from scratch, which risks running into Let's
Encrypt rate limits at exactly the moment your site is down.

`/sites` matters if it is the source of truth for your content rather than a
mount of something you already deploy elsewhere. Generated nginx configuration
needs no backup — it is rebuilt from environment variables on every start —
and neither does a `CERT_EXPORT_DIR`, which is rebuilt from `/ssl`.

### Health and supervision

The container healthcheck asserts three things: the nginx master process is
alive, port 80 answers with an HTTP status line, and — only on `-php` images
with FPM running — that php-fpm replies `pong` on its FastCGI `/ping` endpoint.

If either supervised process exits, the entrypoint stops the other and the
container exits, so `restart: unless-stopped` gives you a clean restart rather
than a half-running container serving errors.

### Reading the logs

The access log carries the served hostname and the protocol, so one line tells
you which site answered and over what:

```
1.2.3.4 - - [31/Aug/2026:10:50:40 +0000] admin.example.com "GET /app.js HTTP/3.0" 200 595 "..." "..." "-"
                                         ^ $host                              ^ protocol
```

To see the protocol mix at a glance — the quickest check that HTTP/3 is really
being used:

```bash
docker compose logs proxy | grep -oE 'HTTP/[0-9]\.[0-9]"' | sort | uniq -c
```

`TLS_TERMINATOR_PROXY` sites log separately to `/var/log/nginx/stream-access.log`,
since layer-4 connections have no HTTP request line to record.

### Certificate renewal

With `LETSENCRYPT_EMAIL` set, a background loop runs `certbot renew` every
`LETSENCRYPT_RENEW_INTERVAL_SECONDS` (default 12 hours). Certificates are
renewed once they are within `LE_RENEW_BEFORE_DAYS` (default 30) of expiry. On
success a deploy hook copies the result to `/ssl/<domain>/` and reloads nginx —
no restart, no dropped connections — and, with `CERT_EXPORT_SITES`, exports
it as a new generation.

Nothing needs scheduling on the host.

## Troubleshooting

### HTTP/3 is advertised but never used

Almost always the UDP port. `- "443:443"` in Compose publishes **TCP only**, and
the failure is silent: browsers try once, get nothing, and stay on HTTP/2.

```bash
# Is UDP published? Note the flag -- "443/udp" as a positional argument is a
# parse error, not a "no" answer.
docker compose port --protocol udp proxy 443

# Does HTTP/3 work from inside, bypassing publishing and any firewall? The
# image's own curl has no HTTP/3, so borrow Debian's in a throwaway container
# that shares the proxy's network namespace (127.0.0.1 is then nginx itself).
docker run --rm --network "container:$(docker compose ps -q proxy)" debian:trixie-slim \
  sh -c 'apt-get update -qq >/dev/null && apt-get install -y -qq curl >/dev/null \
         && curl --http3-only -ksS -o /dev/null -w "%{http_version}\n" \
              --resolve example.com:443:127.0.0.1 https://example.com/'
```

If the inside test prints `3` but an outside test times out, the packets are
being dropped between the internet and the container: either the port is not
published, or a firewall is blocking inbound UDP 443. Cloud security groups
routinely allow TCP 443 while leaving UDP closed, since nothing needed it before
QUIC.

Most system `curl` builds have no HTTP/3 support, and neither does the curl
inside this image: Alpine builds its curl package without it as of curl 8.21.
Check any client with `curl -V | grep HTTP3`. Debian's curl has it, which is
why the inside test above borrows one rather than using `docker compose exec`.

### A site is still on a self-signed certificate

Check, in order: `LETSENCRYPT_EMAIL` is set and `LETSENCRYPT_DISABLE` is not
`1`; the hostname and all its aliases resolve publicly to this container; port
80 reaches it from the internet. Certbot output goes to the container log, and
its own logs persist under `/ssl/letsencrypt/logs`.

Use `LETSENCRYPT_STAGING=1` while debugging. Staging certificates are not
trusted by browsers, but the staging rate limits are far more forgiving.

### A proxy site returns 502

The upstream name is resolved at request time through `PROXY_RESOLVER`. A 502
usually means the upstream container is down or its name does not resolve — with
Compose, the service must share a network with the proxy. Confirm from inside:

```bash
docker compose exec proxy curl -sS -o /dev/null -w '%{http_code}\n' http://app:3000/
```

If you set `PROXY_RESOLVER=default`, nginx resolves once at startup instead, so
a backend that changed address needs this container restarted.

### Connection refused for a bare IP address or an unknown hostname

That is `STRICT_SNI`, which defaults to `1` and rejects connections whose SNI
matches no configured site. Use a configured hostname, or set `STRICT_SNI=0` to
restore the older behaviour. See [Unknown Hostnames](#unknown-hostnames-strict_sni).

### nginx refuses to start after adding `PROXY_STREAM_PATHS`

A mounted snippet under `/etc/nginx/site-conf.d/<site>/` already defines the same
location, and nginx rejects duplicates. The variable replaces that workaround —
remove the snippet.

### A site returns 403 to clients that should be allowed

`SITE_ALLOWED_IPS` matches the connecting address. Behind a load balancer that
is the balancer's address, not the client's — set `REAL_IP_FROM` to the trusted
proxy range so the forwarded address is used instead.

### A `.php` file downloads instead of executing

The plain image tag is running. `STATIC_PHP_SITES` requires `:<version>-php`;
the plain image refuses that variable at startup with an explicit message.

## Upgrading

Pull the new tag and recreate the container. Configuration is regenerated from
environment variables at every start, `/ssl` carries the certificates forward,
and nothing needs migrating.

```bash
docker compose pull && docker compose up -d
```

Note that a `ports:` change needs `docker compose up -d` to recreate the
container — `docker compose restart` will not pick it up.

**1.5.1 → 1.5.2** stops the management API from logging tracebacks when a
client hangs up before its answer is written, as during a long poll when the
client restarts. Pull and recreate as above.

**1.5.0 → 1.5.1** fixes how certificate exports fail and recover, and three
details of the management API: a failed export is retried and reported
(`export_in_sync`, `certificate.export_failed`), an export is checked on the
copy it writes from, `renew` before the first certificate obtains it, and
`renewal.ari` reflects the bundled certbot. Pull and recreate as above.

**1.4.0 → 1.5.0** adds [managed sites](#managed-sites) to the management
API (`PUT` and `DELETE /v1/sites/{host}`, `PROXY_API_UPSTREAMS`,
`PROXY_API_DELETE_GRACE_DAYS`). With the API off nothing changes, and the
generated configuration is still identical to 1.2.3's. With it on, the
default server on port 443 is always there, as managed sites use that port,
and a `TLS_TERMINATOR_PROXY` site on port 443 is refused. It is also a
security update for both tags: nginx moves from 1.31.10 to 1.31.11, fixing a
worker crash on TLS 1.3 keepalive connections (CVE-2026-141128) that every
HTTPS site was exposed to, and five other flaws (see the changelog). Pull and
recreate as above.

**1.3.0 → 1.4.0** adds the optional [management API](#management-api)
(`PROXY_API_*`). Nothing changes unless `PROXY_API_ENABLE=1`: no process, no
socket, and the generated configuration is still identical to 1.2.3's. Other
`PROXY_API_*` settings without it only log that they are ignored. Pull and
recreate as above.

**1.2.3 → 1.3.0** adds key reuse across renewals (`REUSE_CERT_KEYS`), a
choice of key type (`CERT_KEY_TYPE`), certificate export for other containers
(`CERT_EXPORT_DIR`, `CERT_EXPORT_SITES`, `CERT_EXPORT_GID`) and other ACME
servers (`LETSENCRYPT_SERVER`); see
[Certificate Keys And Export](#certificate-keys-and-export). Nothing changes
unless you set them: the generated configuration is identical to 1.2.3's. The
startup site plan now says `cert=ca` instead of `cert=self-signed` for a
certificate from a CA other than Let's Encrypt. Pull and recreate as above.

**1.2.2 → 1.2.3** is a security update for both tags with no code changes:
the images are rebuilt with Alpine's latest OpenSSL (3.5.10, five fixes that
OpenSSL rates low; the two in its own QUIC implementation do not affect
nginx's HTTP/3) and xz (5.8.5). nginx and PHP are unchanged. Pull and
recreate as above. No configuration changes.

**1.2.1 → 1.2.2** is a security fix for proxy sites: a client's own
`X-Real-IP`, `X-Forwarded-Host` and `Forwarded` headers no longer reach the
upstream. `X-Real-IP` is now always the client address as the proxy sees it,
`X-Forwarded-Host` equals `Host`, and `Forwarded` is removed (see
[Reverse Proxy Sites](#reverse-proxy-sites)). `X-Forwarded-For` is unchanged.
Pull and recreate as above. No configuration changes; an upstream that relied
on a `Forwarded` or `X-Forwarded-Host` set by a load balancer in front of this
proxy no longer gets it.

**1.2.0 → 1.2.1** only improves one startup error: `SITE_ALLOWED_IPS` groups
separated by commas instead of semicolons now say so. Pull and recreate as
above. No configuration changes.

**1.1.1 → 1.2.0** adds generated `/robots.txt` files
(`ROBOTS_TXT_DENY_HOSTS`, `ROBOTS_TXT_ALLOW_HOSTS`, see
[Generated robots.txt](#generated-robotstxt)). Nothing changes unless you set
them. Pull and recreate as above.

**1.1.0 → 1.1.1** fixes nginx refusing to start with long hostnames: from 38
characters for proxy sites, 39 for TLS terminators and 47 for any site or
alias, and above 64 because of the self-signed certificate. About 20 or more
proxy sites no longer log a `variables_hash` warning at every start. Pull and
recreate as above. No configuration changes.

**1.0.4 → 1.1.0** ignores whitespace around values and lets list variables
span several lines: whitespace and line breaks around their separators are
ignored (see [Long values on several lines](#long-values-on-several-lines)).
It also fixes 1.0.x reading only the first line of a multi-line value and
silently ignoring the rest, which for `SITE_ALLOWED_IPS` dropped the allow
lists on later lines, and taking `DRY_RUN`, `LETSENCRYPT_DISABLE` or
`LETSENCRYPT_STAGING` with a stray space as off. One-line, unpadded values
behave exactly as before. If any of your values already
contains line breaks, its later lines now take effect, so check the site plan
with `DRY_RUN=1` first. Pull and recreate as above.

**1.0.3 → 1.0.4** is a security update for both tags with no code changes:
the images are rebuilt with Alpine's latest libxml2 (2.13.9-r5, fixing five
high-rated overflows among others, reachable through PHP's XML extensions on
the `-php` tag) and expat (2.11.0). nginx and PHP are unchanged. Pull and
recreate as above. No configuration changes.

**1.0.2 → 1.0.3** is a security update for both tags: nginx moves from
1.31.9 to 1.31.10, fixing CVE-2026-132779 (CPU exhaustion, only reachable when
a custom snippet turns on `ssl_early_data`) and excessive CPU use with
`https://` upstreams on proxy sites. The base image's Alpine packages are now
upgraded at build time, which brings zlib 1.4 (CVE-2026-85091) among others,
and libxml2 moves to 2.13.9-r3 (CVE-2026-86144, reachable through PHP's XML
extensions on the `-php` tag). The `-php` tag keeps PHP 8.5.13, which
1.0.2-php already had; its build floor now requires it. Pull and recreate as
above. No configuration changes.

**1.0.1 → 1.0.2** is a security update for both tags: nginx moves from
1.31.8 to 1.31.9, fixing CVE-2026-123007, an unauthenticated remote code
execution flaw in HTTP/2 with a published exploit, plus three use-after-free
bugs in HTTP/2, HTTP/3 and the resolver. HTTP/2 is enabled on every static,
PHP, proxy and redirect site, so nearly every deployment is exposed. Pull and recreate as above. Running `apk upgrade`
inside an older container does not fix it, because nginx comes from the base
image. Deployments still on 1.0.0 skip straight to 1.0.2 and pick up the PHP fix
below as well. No configuration changes.

**1.0.0 → 1.0.1** is a security update for the `-php` tag: PHP moves from
8.5.9 to 8.5.12, fixing CVE-2026-109618 and CVE-2026-109619, two
unauthenticated remote code execution flaws reported as exploited in the wild.
Pull and recreate as above; recreating restarts php-fpm, which the fix
requires. The plain tag only picks up the current nginx and Alpine base. No
configuration changes.

**0.9.x → 0.10.0** changed one default. `STRICT_SNI=1` extends unknown-SNI
rejection to `HTTPS_PORT_OVERRIDE` ports, which previously served whichever site
sorted first. If you reach such a port by bare IP address, that now fails; set
`STRICT_SNI=0` to keep the old behaviour. Deployments without
`HTTPS_PORT_OVERRIDE` are unaffected.

## Versioning And Compatibility

This project follows [Semantic Versioning](https://semver.org/). From 1.0.0
onward, within the 1.x line:

- **Environment variable grammar is stable.** Existing variables keep their
  meaning and accepted syntax. New capabilities arrive as new variables, or as
  optional fields appended to an existing one.
- **Defaults do not change** in a way that alters observable behaviour. A change
  like 0.10.0's `STRICT_SNI` would require a major version.
- **Generated nginx configuration may change freely.** It is an implementation
  detail; only the behaviour it produces is a contract.
- **The `-php` variant tracks its PHP series.** A PHP major or minor bump is a
  breaking change for that tag and will not happen silently within 1.x.

Patch releases carry fixes and documentation. Minor releases add features and
remain backwards compatible. Both image variants are always released together
from one git revision.

## Build

Local image (plain):

```bash
docker build --pull -t nginx-auto-tls-proxy:local nginx-auto-tls-proxy
```

Local `:-php` image:

```bash
docker build --pull --build-arg WITH_PHP=1 -t nginx-auto-tls-proxy:local-php nginx-auto-tls-proxy
```

`--pull` makes Docker resolve `nginx:alpine` from the registry instead of a locally cached copy, which can be months old. A stale base does not produce a stale image silently. The build fails on one of two version floors, which is the intended outcome:

- `NGINX_MIN_VERSION` (currently `1.31.11`) is checked against the base image's `nginx` binary in the first build step, for both variants.
- `PHP_MIN_VERSION` (currently `8.5.13`) applies to the `-php` variant, as described under [Bundled PHP version](#bundled-php-version).

Both floors are raised with every security release of their component and never lowered.

The build then runs `apk upgrade`, so the Alpine packages that come with the base image (zlib and the like) carry Alpine's current fixes even when `nginx:alpine` itself has not been rebuilt for a while. nginx and its modules are pinned to exact versions in the base image, so this never changes the nginx build.

When building from another nginx branch, pass a floor from that branch as well:

```bash
docker build --pull \
  --build-arg NGINX_IMAGE=nginx:stable-alpine \
  --build-arg NGINX_MIN_VERSION=1.30.7 \
  -t nginx-auto-tls-proxy:local-stable nginx-auto-tls-proxy
```

Dry-run generated config:

```bash
docker run --rm \
  -e STATIC_SITES=example.local \
  -e DRY_RUN=1 \
  nginx-auto-tls-proxy:local
```

## Test

Three smoke scripts, a configuration comparison and unit tests. The plain-image smoke verifies static hosting, custom roots, proxying, TLS fallback, redirects, ACME challenge serving, healthcheck, WebSocket proxy config, and the "plain image rejects `STATIC_PHP_SITES`" failure mode. The `-php` smoke reruns the static/proxy assertions on the `-php` image and adds PHP execution, version, FastCGI `/ping`, the "no PHP execution on plain `STATIC_SITES`" negative, and the hardening defaults.

```bash
tests/smoke.sh
tests/smoke-php.sh
tests/smoke-acme.sh
tests/compare-config.sh
tests/unit.sh
```

`tests/smoke-acme.sh` issues and renews real certificates from
[Pebble](https://github.com/letsencrypt/pebble), Let's Encrypt's test CA, with
HTTP-01 validation over the compose network. It covers key reuse and rotation,
key types, and the export: generations, permissions, `meta.json`, pruning, a
reader that must never see a mismatched key and certificate while renewals
run, and that restarts and self-signed certificates export nothing. On the
same stack it then checks that the management API is off by default, and
with it on: socket permissions, authentication, grants, status, forced
renewal and key rotation through events, the rate limit, the ACME account,
long polling, and events surviving a restart. Managed sites follow: routes to
an upstream container, every default action, robots.txt, HTTP-01 issuance,
export and renewal, ownership and refusals, an invalid update that leaves the
site as it was, restoring after a restart (and leaving out a stored site that
no longer fits), removal and purge. `tests/unit.sh` runs the API daemon's unit
tests in the built image.

`tests/compare-config.sh [version]` runs a set of configurations that use none
of the settings added since a baseline release (default 1.2.3) through
`DRY_RUN` in this build and in the released images, and fails unless the
generated nginx and PHP configuration is byte for byte the same: the check
that new features change nothing unless configured.

`scripts/publish.sh` runs the three smoke tests and the unit tests before
publishing; CI runs all five.

The HTTP/3 assertions run from a small Debian-based curl sidecar built from `tests/h3client/` and reach the proxy over the compose network, so no UDP port needs publishing. Alpine's curl package, and therefore the one inside the image under test, is built without HTTP/3 as of curl 8.21, and host curl builds rarely have it either.

## Publish To Docker Hub

Releases are cut by hand with `scripts/publish.sh`. The script runs the smoke tests, then builds two multi-arch images (`linux/amd64`, `linux/arm64`) — one with `WITH_PHP=1`, one without — and publishes four tags from one git revision:

| Tag | When |
|---|---|
| `:<version>`       | always |
| `:<version>-php`   | always |
| `:latest`          | unless `--no-latest` |
| `:latest-php`      | unless `--no-latest` |

```bash
docker login
scripts/publish.sh 0.1.0
```

The script is **ordered, not truly atomic**, by design. `docker buildx build --push` couples build and push for multi-arch manifests, so the two variants ship sequentially:

1. Pre-flight: registry check that neither `:<version>` nor `:<version>-php` already exists upstream.
2. Pull the current `nginx:alpine`, then smoke tests (plain, `-php` and ACME).
3. Build & push `:<version>-php` (riskier — extra packages, more failure surface).
4. Build & push `:<version>` (plain).
5. Promote moving tags `:latest` and `:latest-php` via `buildx imagetools create` (manifest-only, no rebuild).
6. `git tag v<version>` unless it already marks HEAD, then push the tag.

Both builds pass `--pull` and `--no-cache`, so the published images always start from the registry's current `nginx:alpine`, never a cached copy, and their packages are installed and upgraded afresh rather than taken from an earlier build's layers.

The moving tags only flip when **both** versioned tags successfully pushed. If a build fails partway, the script's `--help` documents the recovery paths.

Useful flags:

- `--no-latest` — push only the versioned tags (use for back-port releases that must not move `latest` / `latest-php`).
- `--force` — skip the clean-tree, `main`-branch, and upstream-tag-presence guards (use sparingly).
- `--retag-latest-only` — re-promote `:latest` / `:latest-php` from existing versioned tags without rebuilding (recovery path for failed step 5). Requires `--force`.

Useful environment overrides:

- `IMAGE` — Docker Hub image name (default `timorinne/nginx-auto-tls-proxy`).
- `PLATFORMS` — buildx target platforms (default `linux/amd64,linux/arm64`).

When nginx or PHP publishes a security release, raise `NGINX_MIN_VERSION` or `PHP_MIN_VERSION` in the Dockerfile to the fixed version, record the CVEs in the changelog, and cut a patch release. The floor makes the build fail loudly if the base image or its repositories have not caught up yet, so a release can never ship below it. For nginx, wait until `nginx:alpine` on Docker Hub carries the fixed version; the official image usually follows an nginx release within a day.

The script accepts a `v<version>` git tag created beforehand, as long as it marks HEAD, and pushes it at the end. A tag on any other commit is refused unless `--force` is given.

The CI workflow at `.github/workflows/ci.yml` only runs the smoke tests and the configuration comparison on pushes and pull requests; it does not publish to Docker Hub.

## Repository Layout

```text
.github/workflows/         smoke-test CI workflow
dc/                        example docker-compose.yaml
dc/try/                    local demo stack
nginx-auto-tls-proxy/      Docker build context and runtime scripts
nginx-auto-tls-proxy/php/  baked php.ini and FPM master config (only used when WITH_PHP=1)
scripts/publish.sh         manual Docker Hub release helper
tests/smoke.sh             end-to-end Docker smoke test (plain image)
tests/smoke-php.sh         end-to-end Docker smoke test (-php image)
tests/smoke-acme.sh        issuance, key reuse, export, the management API and managed sites against Pebble
tests/compare-config.sh    generated configuration against a baseline release
tests/unit.sh, tests/unit/ unit tests of the management API daemon
tests/h3client/            Debian curl sidecar with HTTP/3 for the smoke tests' QUIC probes
CHANGELOG.md               release notes
ROADMAP.md                 (local-only) design and maintenance notes
```

## License

MIT
