# Changelog

All notable changes to `nginx-auto-tls-proxy` are recorded here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.5.2] - 2026-12-13

A quieter log for the management API. Pull and recreate the container; nothing
to configure.

### Fixed

- An API client that hung up before its answer was written, typically when it restarted during a long poll of `GET /v1/events`, made the API log an "internal error", try to send a `500` to the closed connection, and print two Python tracebacks. A client that has gone away is now dropped without a word; other errors are logged as before.

## [1.5.1] - 2026-12-10

Fixes in the certificate export and the management API, from a problem report
by fiinu-mailer (found by reading the source). Pull and recreate the
container; nothing to configure.

### Fixed

- A failed export went unnoticed: nginx served the renewed certificate while the export kept the old one, and with the management API `certificate.issued` named the export's old generation. The API now checks after every certificate job that the export holds the served certificate and exports again if not; when that fails too, it sends a new `certificate.export_failed` event (at most once a day while it lasts), `certificate.issued` names no generation, and the certificate's status shows `"export_in_sync": false` with `export_error` and describes the served certificate instead of the export's. With the API off, the renewal loop retries the exports after every renewal check. An export also still runs at every start.
- The export could, in a narrow race, pair a key with another certificate: it checked the key against the files in `/ssl/<site>/` before taking its lock and copied them afterwards, so a deploy in between (a managed site's `PUT` exported outside the API's certbot serialization) could mix two certificates in one generation. It now takes the lock first, copies the files once, checks the key against the certificate and the chain against the certificate's issuer on that copy, and writes the generation from it; an export started by the API takes turns with certbot runs. A chain that does not start with the certificate's issuer is now refused.
- `POST /v1/certificates/{host}/renew` before a site's first certificate ran `certbot renew`, which failed for want of a lineage, counted against `PROXY_API_ORDERS_PER_HOUR` and started the back-off. It now obtains the first certificate, as the scheduled check does.
- `renewal.ari` in the certificate status only repeated whether ACME was on. It now says whether the bundled certbot follows ACME Renewal Information (4.1.0 and later), and the new `renewal.certbot_version` names the version.

## [1.5.0] - 2026-12-10

Managed sites in the management API, the third and last part of fiinu-mailer's
request: a co-located service creates and removes sites of its own, such as
the MTA-STS host of a mail domain, without restarting the proxy. Also a
security update: nginx 1.31.11. Pull and recreate the container; apart from
nginx, nothing changes unless `PROXY_API_ENABLE=1`.

### Added

- `PUT /v1/sites/{host}` creates or replaces a managed site from a JSON definition: aliases; `tls` with `key_type`, `reuse_key` and `export`; `http` with `routes` (exact or prefix paths, always proxied to an upstream with the usual forwarded headers), `robots` (`deny`, `allow`, `none`), `hsts`, and a `default` action for everything else (`redirect` with 301/302/307/308 and optional `keep_path`, a bare `status`, an empty `placeholder` page, or `upstream`). Port 80 serves ACME challenges and redirects to HTTPS, as for every site. A new site is served at once with a self-signed certificate; the API then obtains one from the CA (`202`, results as events) and renews it with the others.
- Definitions are checked strictly: unknown fields, names that belong to the environment's sites or aliases or to another managed site (`409`), and upstreams outside the client's `PROXY_API_UPSTREAMS` (`client:http://host:port|...`, no paths) are refused (`422`). The generated configuration is tested with `nginx -t` against a staged copy before it replaces the live one, and the call returns once nginx's new workers serve it. A refused definition leaves the site as it was (`site.apply_failed`).
- A managed site belongs to the client that created it: only that client may change, remove, renew or rotate it (`403` for others). A client that takes the name of another client's removed site starts afresh: the certificate kept for the grace period is purged, not handed over with its key.
- `DELETE /v1/sites/{host}` stops serving a site at once and keeps its certificate for `PROXY_API_DELETE_GRACE_DAYS` (default 30), so that putting it back needs no new order; `?purge=true` forgets the certificate right away. Nothing is revoked.
- Managed sites are stored in `/ssl/managed-sites` and restored before nginx starts. A stored site that no longer fits (its name now belongs to the environment, or its upstream was taken off the list) is left out, logged and shown with `"active": false` and the `problem`; the others start.
- Events `site.applied`, `site.removed`, `site.apply_failed` and `nginx.reload_failed`.
- `natp-certbot delete <site>` forgets a lineage; certbot runs of the API's jobs and purges take turns, as certbot refuses to run twice at once.
- `tests/smoke-acme.sh` runs managed sites against Pebble with an upstream container: routes, every default action, robots.txt, HTTP-01 issuance, export and renewal, forwarded headers, ownership and every refusal, an invalid update, a restart with a site that no longer fits, removal and purge. Unit tests cover the definition's validation, the generated configuration, upstream normalization and the site store; `tests/smoke.sh` the new settings' validation.

### Changed

- With the API on, the default server on port 443 is always generated, because managed sites use that port, and a `TLS_TERMINATOR_PROXY` site on port 443 is refused at startup. With the API off the generated configuration is unchanged, still identical to 1.2.3's.

### Security

- Both images ship **nginx 1.31.11** (released 2026-12-09; 1.2.3 carried 1.31.10), and `NGINX_MIN_VERSION` is raised to it:
  - CVE-2026-141128: a worker process could crash on a TLS 1.3 connection that switched to keepalive with a write still pending. Every HTTPS site was exposed.
  - CVE-2026-141135: use-after-free with HTTP/3 and OCSP stapling, reachable on sites with HTTP/3 when `OCSP_STAPLING=1`.
  - CVE-2026-137663: use-after-free when a subrequest is created while the request body is being discarded. The generated configuration makes no subrequests (no `auth_request`, SSI, slice or mirror), so only custom snippets that do were exposed.
  - CVE-2026-141132: buffer overflow when proxying a crafted request to FastCGI, SCGI or uwsgi with `underscores_in_headers on`. The image does not turn the directive on, so the `-php` tag's FastCGI was exposed only with a custom snippet that does.
  - CVE-2026-141133: worker memory disclosed through `$document_root` when `root` or `alias` contains variables. The generated `root` and `alias` paths contain none.
  - CVE-2026-141138: buffer overflow in the mp4 module, which the image does not use.

## [1.4.0] - 2026-12-10

An optional local management API, the second part of fiinu-mailer's request.
Pull and recreate the container; nothing changes unless
`PROXY_API_ENABLE=1`.

### Added

- `PROXY_API_ENABLE=1` starts a management API: HTTP/1.1 with JSON on a Unix domain socket (`PROXY_API_SOCKET`, default `/run/proxy-api/api.sock`, mode `0660`, group `PROXY_API_GID`), never on TCP. Without it there is no API process and no socket; other `PROXY_API_*` settings then only log that they are ignored. The API is a small daemon in Python's standard library (certbot already brings Python into the image), supervised like nginx and php-fpm: if it exits, the container stops. It turns on only with clients configured.
- Clients and tokens: `PROXY_API_CLIENTS=name:/run/secrets/file,...`, bearer tokens of at least 32 characters read from files and compared in constant time. Every client sees every site; `PROXY_API_SITES=client:host|host` grants certificate operations on sites from the environment.
- Endpoints: `GET /v1/health`, `/v1/sites`, `/v1/sites/{host}`, `/v1/certificates`, `/v1/certificates/{host}` (state, the export's `meta.json` fields or the same description of the served certificate, last attempt and error, retry and next check times, ARI), `POST /v1/certificates/{host}/renew` and `/rotate-key` (`202`, results as events; one forced operation per certificate per `PROXY_API_FORCE_INTERVAL`, default an hour, else `429` with `Retry-After`), `GET /v1/events?after=&wait=` (long poll) and `GET /v1/acme/account` (directory, account URI and contact, with a CAA `accounturi` value for Let's Encrypt).
- Events `certificate.pending`, `certificate.issued` (with the export generation, `key_changed`, `issuer_changed`, `not_after`), `certificate.failed` (error, rate limiting, retry time) and `certificate.expiring`, kept in `/ssl/proxy-api` for at least 7 days or the last 1000, with ids that keep growing across restarts.
- With the API on, its scheduler does the certificate work the entrypoint and the bash renewal loop did, so that it knows each certificate's state: startup issuance, renewal checks every `LETSENCRYPT_RENEW_INTERVAL_SECONDS`, retries with a back-off from an hour up to a day (or at the time the CA names), and `PROXY_API_ORDERS_PER_HOUR` (default 20) as a ceiling on new orders. certbot still decides when a certificate is due. Certificates limited by the CA or the ceiling report `rate_limited`.
- `natp-certbot startup <site>` holds the startup decision (deploy a current certificate, or obtain one) that the entrypoint made itself, so the entrypoint and the API share it.
- `tests/unit.sh` runs the daemon's unit tests (certbot error parsing, the event store, tokens, certificate details) inside the built image. `tests/smoke-acme.sh` checks that the API is off by default and then exercises it against Pebble: socket permissions, a user outside the group, authentication, grants, status, renewal and rotation through events, the rate limit, the account, long polling and events across a restart. `tests/smoke.sh` checks the settings' validation in dry runs and that the API is off in the main stack. CI and `scripts/publish.sh` run the unit tests.

### Changed

- The healthcheck also fails when the management API was started and has exited.

## [1.3.0] - 2026-12-10

Certificate key reuse, key type choice and certificate export, the first part
of a feature request from fiinu-mailer, which uses the proxy as the single ACME
client of a mail server. Pull and recreate the container; nothing changes
unless the new variables are set.

### Added

- `REUSE_CERT_KEYS` keeps certificates' private keys across renewals: `1` or `*` for every site, or a list of hosts (aliases mean their site). Unset or `0` keeps certbot's new key at every renewal. A DANE `3 1 1` record pins the key, so with reuse a routine renewal needs no DNS change. An existing certificate picks the setting up at its next due renewal without being renewed early: the choice is written into certbot's renewal configuration at every start, because certbot itself records it only when it renews and `certbot reconfigure` cannot change it. Taking a site off the list turns reuse off again.
- `CERT_KEY_TYPE` chooses the key type: `ecdsa-p256`, `ecdsa-p384`, `rsa-2048`, `rsa-3072` or `rsa-4096`, as a default and as `host:type` entries. A certificate whose key has another type is issued again at the next start with a new key of the configured type. certbot notices a change between RSA and ECDSA by itself but not one of the curve or RSA size, so the proxy forces that renewal; with reuse on it passes `--new-key`, which certbot otherwise refuses.
- `CERT_EXPORT_DIR`, `CERT_EXPORT_SITES` and `CERT_EXPORT_GID` export the listed sites' CA-issued certificates to a directory for other containers: `<site>/gen-NNNNNN/` with `privkey.pem`, `cert.pem`, `chain.pem`, `fullchain.pem` and `meta.json`, and a `current` symlink. A generation is written in full under a temporary name, `meta.json` last, synced and renamed; `current` is then switched by renaming a new symlink over it, so a reader that resolves `current` once never gets a key and certificate from different generations. Generations are kept until they expire, and the last two always. Directories are `0750` and files `0640`, root with group `CERT_EXPORT_GID`. `meta.json` carries the names, serial, validity, key type, whether the key was reused, and the SHA-256 of the certificate's and the issuer's SubjectPublicKeyInfo, the data of TLSA `3 1 1` and `2 1 1` records. Self-signed placeholders are never exported, and an unchanged certificate (a restart) adds no generation.
- `LETSENCRYPT_SERVER` points certbot at another ACME directory, for another CA or for testing; with a private root, set `REQUESTS_CA_BUNDLE` too.
- `natp-certbot renew <site> [--force] [--new-key]` in the container renews one certificate by hand with its configured settings; `--force --new-key` rotates a kept key.
- `tests/smoke-acme.sh` issues and renews real certificates from Pebble, Let's Encrypt's test CA, with HTTP-01 validation over the compose network: key reuse across two renewals, rotation with reuse continuing, key types and a type change, the export's layout, permissions and `meta.json`, pruning of expired generations, a reader that never sees a mismatched pair during renewals, and no new generation on restart or for a self-signed certificate.
- `tests/compare-config.sh` checks that configurations without the new settings generate exactly the nginx and PHP configuration of 1.2.3 (six configurations, both image variants). CI runs both new tests, and `scripts/publish.sh` the ACME smoke test.

### Changed

- The deploy hook exports the certificate after reloading nginx when the site is exported; certbot runs through the new `natp-certbot` wrapper with the same options as before when none of the new settings is set.
- The startup site plan shows `key-type=`, `reuse-key=on` and `export=on` for the sites they apply to, and `cert=ca` for a certificate from a CA other than Let's Encrypt, which it used to call `cert=self-signed`.

## [1.2.3] - 2026-12-05

Security release for both tags, rebuilt with Alpine's latest package fixes.
Pull and recreate the container; there is nothing to configure.

### Security

- Both images ship **OpenSSL 3.5.10** (1.2.2 carried 3.5.9), fixing five flaws that OpenSSL rates low. Two are memory exhaustion in OpenSSL's own QUIC implementation, one from retransmitted NEW_CONNECTION_ID frames (CVE-2026-107494, which some scanners report as high) and one from many small out-of-order stream fragments (CVE-2026-84785). nginx's HTTP/3 uses OpenSSL only for the TLS handshake and handles QUIC itself, so the proxy is not exposed to either. The other three are a crash in DANE-enabled TLS clients (CVE-2026-84786), additional authenticated data passed to AES-SIV after the plaintext being left unauthenticated (CVE-2026-120666), and excessive CPU use when verifying crafted CMS or PKCS#7 SignedData with CRL checking enabled (CVE-2026-121482). nginx, certbot and the image's own scripts use none of these. A PHP application on the `-php` tag that uses AES-SIV or verifies CMS or PKCS#7 signatures itself benefits from the update.
- Both images ship **xz 5.8.5** (1.2.2 carried 5.8.4), released on 2026-12-03 with security fixes in liblzma. They mostly affect compression: the LZMA2 encoder could write a corrupt file and, with dictionaries under 64 KiB, read a few bytes before an array; the x86 BCJ filter could corrupt data or deadlock with buffers over 4 GiB; and reinitializing the multithreaded encoder could overflow a buffer. In these images liblzma is used by libxml2, by certbot's Python and, on the `-php` tag, by PHP's zip extension; nginx does not use it to handle client traffic.

### Changed

- No changes to the code or configuration. nginx stays at 1.31.10 and the `-php` image at PHP 8.5.13; OpenSSL and xz are the only packages that differ from 1.2.2.

## [1.2.2] - 2026-12-01

A security fix for proxy sites. Pull and recreate the container; there is
nothing to configure.

### Security

- Proxy sites passed a client's own `X-Real-IP` header to the upstream unchanged, so an upstream that reads it, as many applications and frameworks do, took an address of the client's choosing for its IP allow lists, rate limits and logs. `X-Real-IP` is now always set to the client address as the proxy sees it: the connecting address, or with `REAL_IP_FROM` the address resolved from the trusted header. Reported by tr-jw (Timo's JOSE and key-vault agent), present since at least 0.8.0.
- For the same reason, a client's own `X-Forwarded-Host` is replaced with the `Host` header, and a client's own `Forwarded` header (RFC 7239), which the proxy does not build, is removed. An upstream that relied on either being set by a load balancer in front of this proxy no longer gets it.

### Changed

- `X-Forwarded-For` is unchanged: the client's entries are kept and the client address as the proxy sees it is appended, so the rightmost entry is the one the proxy vouches for. The README now lists every header the proxy sends and what it contains.
- `tests/smoke.sh` sends forged `X-Real-IP`, `X-Forwarded-Host` and `Forwarded` headers through a proxy site and checks what the upstream receives, and that `X-Real-IP` follows `REAL_IP_FROM`.

## [1.2.1] - 2026-11-29

A clearer startup error for a common `SITE_ALLOWED_IPS` mistake. Pull and
recreate the container; there is nothing to configure.

### Fixed

- `SITE_ALLOWED_IPS` groups written with commas between them, as in `a.example.com:10.0.0.1, b.example.com:10.0.0.2`, stopped the container with "Invalid IP/CIDR ... (IPv6 must be bracketed)", which pointed at the wrong problem: the second group was read as an address of the first. The error now says that groups are separated by `;`, not `,`, and shows the corrected form. Other invalid addresses, including unbracketed IPv6, keep the old message. Valid values behave exactly as before.

## [1.2.0] - 2026-11-28

Generated robots.txt. Pull and recreate the container; nothing changes unless
the new variables are set.

### Added

- `ROBOTS_TXT_DENY_HOSTS` and `ROBOTS_TXT_ALLOW_HOSTS` make the proxy answer `/robots.txt` itself, as `text/plain`: `User-agent: *` with `Disallow: /` for denied sites and an empty `Disallow:` for allowed ones. Each takes hostnames or aliases, or `*` for every site with an HTTP layer (static, PHP, proxy and redirect sites; TLS terminators are skipped, and naming one is an error). A site in both lists is denied, except that an explicit `ROBOTS_TXT_ALLOW_HOSTS` entry beats `ROBOTS_TXT_DENY_HOSTS="*"`. Sites in neither list are unchanged. The generated file is not proxied, redirected or captured by `SITE_REWRITES`, and basic auth does not apply to it; `SITE_ALLOWED_IPS` does. The startup site plan shows `robots=deny` or `robots=allow`. See the README section "Generated robots.txt".

### Changed

- Both smoke tests check the generated files live (exact body and `Content-Type`; alias, proxy, redirect, PHP and IP-locked sites; a `SITE_REWRITES` rule for `/robots.txt` that must not win; a site in neither list that serves its own file), and `tests/smoke.sh` checks the precedence rules and the error cases in dry runs.

## [1.1.1] - 2026-11-28

Long hostnames and many proxy sites no longer stop nginx from starting. Pull
and recreate the container; there is nothing to configure.

### Fixed

- nginx refused to start (`[emerg] could not build variables_hash`) when a `PROXY_SITES` hostname had 38 or more characters, or a `TLS_TERMINATOR_PROXY` hostname 39 or more, even as the only site. With the default `PROXY_RESOLVER`, every proxy and TLS terminator site had its own nginx variable named after its hostname (`$upstream_<host>`, `$backend_<host>`), and nginx keeps variable names in a hash with 64-byte buckets. From about 20 proxy sites with shorter names, nginx also warned at every start that it "could not build optimal variables_hash". All sites now share one variable name (`$natp_upstream` for proxy sites, `$natp_backend` for TLS terminators); `set` assigns it per request in each site's own block, so routing is unchanged.
- nginx refused to start (`[emerg] could not build server_names_hash`) when any site or alias name had 47 or more characters, because the default `server_names_hash_bucket_size` of 64 is too small for it. It is now 512, which fits any valid hostname (up to 253 characters).
- A site name of more than 64 characters stopped the container, because the self-signed fallback certificate put it in the certificate's common name, which X.509 limits to 64 characters. Such names now go only into the subject alternative name, which is what clients check; the common name is `nginx-auto-tls-proxy`. Shorter names keep their common name.

### Changed

- `tests/smoke.sh` checks a dry run with a 253-character static site, 68-to-72-character proxy, static, alias, redirect, TLS terminator and stream-path names, and 100 more proxy sites, and fails on any nginx hash warning.

## [1.1.0] - 2026-11-28

Whitespace around values is ignored, and list variables may span several
lines. Pull and recreate the container; before upgrading, check any value
that already contains line breaks (see Changed).

### Added

- Whitespace around the separators of every list variable is ignored, and line breaks count as whitespace: the `,` between entries, the `;` between `SITE_ALLOWED_IPS` groups, and the `:` between the fields of an entry. Long values can be written one entry per line, for example as a YAML block scalar (`PROXY_SITES: |`) in compose. Commas are still required between entries; a line break alone is not a separator. Only separators are trimmed: where only the first `:` of an entry separates (`PROXY_SITES`, `STATIC_SITE_ROOTS`, `BASIC_AUTH_FILES`, `HTTPS_PORT_OVERRIDE`, the host of `SITE_ALLOWED_IPS` and `PROXY_STREAM_PATHS`), the colons of the value, such as those of an upstream URL, are part of it, and whitespace inside a value is still invalid. The README has a new section, "Long values on several lines".
- Whitespace around the value of every other setting is ignored too, line breaks included. `HSTS_MAX_AGE=" 31536000"` or `CLIENT_MAX_BODY_SIZE` written as a YAML block scalar, which ends in a line break, used to stop the container with a validation error; a value of only whitespace now means the default, as an empty one always did.
- `DRY_RUN`, `LETSENCRYPT_DISABLE` and `LETSENCRYPT_STAGING` log a warning when they are set to anything but `0`, `1` or empty. They are switched on only by `1`, and a value such as `true` has always meant off without saying so.

### Fixed

- Every list variable except `SITE_REWRITES` was read only up to its first line break, and the rest of the value was silently ignored. A value that started with a line break, as in `PROXY_SITES: |` followed by indented entries, configured no sites at all, without an error. For `SITE_ALLOWED_IPS` this failed open: the allow list of any group after the first line was dropped, so those sites accepted every client. The whole value is now read, so all 13 list variables (`STATIC_SITES`, `STATIC_PHP_SITES`, `PROXY_SITES`, `SITE_REDIRECTS`, `TLS_TERMINATOR_PROXY`, `SITE_ALIASES`, `STATIC_SITE_ROOTS`, `BASIC_AUTH_FILES`, `SITE_ALLOWED_IPS`, `HTTPS_PORT_OVERRIDE`, `PROXY_STREAM_PATHS`, `HTTP3_SITES`, `REAL_IP_FROM`) see every entry. Values on one line generate exactly the same configuration as in 1.0.4.
- `DRY_RUN`, `LETSENCRYPT_DISABLE` and `LETSENCRYPT_STAGING` were off unless their value was exactly `1`, so a stray space switched them off silently: `DRY_RUN=" 1"` started nginx and certbot for real, `LETSENCRYPT_DISABLE=" 1"` left Let's Encrypt on, and `LETSENCRYPT_STAGING=" 1"` used the production ACME server and its rate limits. They are now trimmed like every other setting.

### Changed

- A value that contains line breaks is now read in full. If such a value worked under 1.0.x only because its later lines were ignored, those lines now take effect, or stop the container with an error if they are malformed (for example, entries on separate lines without a comma between them). Run the new image once with `DRY_RUN=1` to see the site plan before switching.
- `tests/smoke.sh` writes several of its list values as YAML block scalars. It checks that a multi-line value generates the same configuration as its one-line form, that a missing comma between lines is rejected, that settings with surrounding whitespace (including `DRY_RUN=" 1"`) behave like their bare values, and that `LETSENCRYPT_DISABLE=true` warns.

## [1.0.4] - 2026-11-27

Security release for both tags, rebuilt with Alpine's latest package fixes.
Pull and recreate the container; there is nothing to configure.

### Security

- Both images ship **libxml2 2.13.9-r5** (1.0.3 carried 2.13.9-r3). Alpine fixed twelve flaws in it after 1.0.3 was built. Five of them are rated high: heap and stack buffer overflows that can lead to code execution when parsing crafted XML (CVE-2026-86138, CVE-2026-86140), an integer overflow in `xmlURIEscapeStr` (CVE-2026-86139), a heap overflow in XPointer evaluation (CVE-2026-86142), and an integer overflow in the output write callbacks (CVE-2026-86143). The others are denial-of-service bugs in XML catalogs, RelaxNG includes and regular expression parsing. As with 1.0.3, nginx does not load its XML modules here, so the plain image is not known to be exposed. The `-php` image's DOM, SimpleXML, XMLReader and XMLWriter extensions use libxml2, so PHP applications that handle XML from users were. CVE-2026-11979 and CVE-2026-1757 are in the `xmlcatalog` and `xmllint` tools, which the images do not contain.
- Both images ship **expat 2.11.0** (1.0.3 carried 2.10.0), fixing an out-of-bounds read in the unknown-encoding decoder (CVE-2026-124317) and improper handling of malformed UTF-16 (CVE-2026-134703), both rated medium. In these images expat is used by certbot's Python and by fontconfig, neither of which parses XML from clients. CVE-2026-128241 is in the `xmlwf` tool, which the images do not contain.

### Changed

- No changes to the code or configuration. nginx stays at 1.31.10 and the `-php` image at PHP 8.5.13; libxml2 and expat are the only packages that differ from 1.0.3.

## [1.0.3] - 2026-11-24

Security release for both tags. Pull and recreate the container; there is
nothing to configure.

### Security

- Both images ship **nginx 1.31.10** (released 2026-11-23; 1.0.2 carried 1.31.9):
  - CVE-2026-132779: a client could cause excessive CPU usage when the `ssl_early_data` directive is on. The image never turns it on, and nginx leaves it (and with it TLS 1.3 and QUIC 0-RTT) off by default, so only deployments that enable it in a custom snippet were exposed.
  - nginx could also hog CPU when it used SSL connections to backends, which `PROXY_SITES` entries with an `https://` upstream do.
- The Alpine packages that come with the base image are now brought up to date during the build. 1.0.2 shipped them as `nginx:alpine` had them, including **zlib 1.3.2**, which is affected by CVE-2026-85091 (heap overflow in non-blocking `gzwrite()`) and the other flaws fixed in zlib 1.4. None of the image's components is known to use zlib's affected gzip file functions (nginx compresses with the stream API), so this is a precaution rather than a known exposure. Both images now ship zlib 1.4 and zstd 1.6.0.
- Both images ship **libxml2 2.13.9-r3**, fixing CVE-2026-86144 (information disclosure, SSRF or denial of service when parsing untrusted XML; rated high). 1.0.2 carried 2.13.9-r2. nginx does not load its XML module here, but the `-php` image's DOM, SimpleXML and XMLReader extensions parse with libxml2, so PHP applications that read XML from users were exposed.
- The `-php` image's floor is raised to **PHP 8.5.13** (released 2026-11-19). 1.0.2-php already shipped 8.5.13, because Alpine had it on the day of the build, but its floor still allowed 8.5.12, so a rebuild from a lagging mirror could have gone back. 8.5.13 fixes eighteen vulnerabilities, among them in the components this image runs: PHP-FPM request smuggling through an unread request body (CVE-2026-129289) and an epoll use-after-free (CVE-2026-129291), remote code execution through sessions (CVE-2026-126714, CVE-2026-115560), and use-after-free flaws in the engine and in `ext/date` that can lead to remote code execution (CVE-2026-129474, CVE-2026-129496).

### Changed

- The Dockerfile runs `apk upgrade` before installing its own packages, so Alpine's security fixes reach the image with every build instead of waiting for the next rebuild of `nginx:alpine`. The base image pins nginx and its modules to exact versions, so the nginx.org build is never replaced by Alpine's own `nginx` package.
- `scripts/publish.sh` builds with `--no-cache` as well as `--pull`. When the base image had not changed since the previous release, cached layers would otherwise have reused that release's packages.
- `NGINX_MIN_VERSION` defaults to `1.31.10` and `PHP_MIN_VERSION` to `8.5.13`.
- CI uses `actions/checkout@v7`; v4 ran on the deprecated Node.js 20.

### Fixed

- Both smoke tests failed on Linux after every assertion had passed. The proxy writes its certificates into the tests' bind-mounted directories as root, the cleanup could not remove them as the invoking user, and under `set -e` that ended the script with status 1 and left a `.tmp-smoke.*` directory behind. This is why CI had never passed; Docker Desktop on macOS maps file ownership to the user and hides the problem. The cleanup now hands the files back through a short-lived container before removing them.

## [1.0.2] - 2026-11-20

Security release for both tags. Pull and recreate the container; there is
nothing to configure.

### Security

- Both images ship **nginx 1.31.9**, fixing four flaws that affect every earlier 1.31.x build, including the nginx 1.31.4 in 1.0.0 and the 1.31.8 in 1.0.1:
  - CVE-2026-123007 ("nginx2root"): memory corruption in HTTP/2 flow control that lets an unauthenticated client execute code. nginx rates it major, public reports rate it CVSS 9.2, and a working exploit has been published. Only HTTP/2 needs to be enabled, and this image enables it on every static, static-php, proxy and redirect site. Layer 4 `TLS_TERMINATOR_PROXY` sites do not speak HTTP/2.
  - CVE-2026-123633: use-after-free in HTTP/2.
  - CVE-2026-121810: use-after-free in HTTP/3, reachable on sites listed in `HTTP3_SITES`.
  - CVE-2026-123634: use-after-free in the resolver, reachable on proxy sites using the default `PROXY_RESOLVER`.
- nginx's suggested interim mitigation, disabling HTTP/2, is not available here, because the image has no setting for it. Updating is the fix. Running `apk upgrade` inside an older container does not help, because nginx comes from the base image rather than from Alpine's repositories.

### Added

- `ARG NGINX_MIN_VERSION` (default `1.31.9`) in the Dockerfile. The first build step reads the version from the base image's `nginx` binary and fails the build when it is lower, so a stale cached `nginx:alpine` can no longer produce an image with a known-vulnerable nginx. It complements `PHP_MIN_VERSION`: nginx is not installed through apk, so an apk constraint cannot guard it. The floor is raised with every nginx security release and never lowered. Builds overriding `NGINX_IMAGE` with another branch, such as `nginx:stable-alpine`, pass a floor from that branch, for example `1.30.7`.

### Changed

- `scripts/publish.sh` accepts a git tag `v<version>` that already exists, as long as it marks HEAD, so a release commit can be prepared and tagged before publishing. A tag on any other commit is still refused without `--force`. The script now pushes the tag at the end in both cases. Previously a pre-existing tag was refused, and with `--force` it was never pushed.
- Both images are built from the current `nginx:alpine` (Alpine 3.24 with nginx 1.31.9 at release time). No behaviour or configuration changes.

## [1.0.1] - 2026-10-22

Security release for the `-php` tag. Pull and recreate the container; there is
nothing to configure.

### Security

- The `-php` image ships **PHP 8.5.12**, fixing CVE-2026-109618 and CVE-2026-109619 ("php2shell"): two unauthenticated remote code execution flaws in PHP's request handling, rated CVSS 9.2 by the PHP security team and reported as exploited in the wild. 1.0.0-php carried PHP 8.5.9. Every PHP SAPI is affected, including php-fpm, so this image's nginx-side hardening does not mitigate them and updating is the only fix. Recreating the container restarts php-fpm, which the fix requires.

### Added

- `ARG PHP_MIN_VERSION` (default `8.5.12`) in the Dockerfile. `php85` and `php85-fpm` are now installed with an apk `>=` constraint, so a build against a base image whose repositories still carry an older PHP fails instead of silently producing a vulnerable image. Alpine's stable branches picked up the fixed package within a day of PHP's release, but not simultaneously: for some hours Alpine 3.23 still served php85 8.5.6 while 3.24 already had 8.5.12, so a build from a cached `nginx:alpine` on the older branch would have produced a vulnerable image without any warning. The floor is raised with every PHP security release and never lowered; operators overriding `PHP_TRACK` pass a matching `PHP_MIN_VERSION`.

### Changed

- `scripts/publish.sh` pulls `nginx:alpine` before running the smoke tests and passes `--pull` to both buildx invocations, so the tested and the published images always start from the registry's current base rather than a cached one. The README's local build commands gain `--pull` for the same reason.
- Both images are built from the current `nginx:alpine` (Alpine 3.24 with nginx 1.31.8 at release time; 1.0.0 was Alpine 3.24.1 with nginx 1.31.4). No behaviour or configuration changes.

### Fixed

- The smoke tests' HTTP/3 assertions ran the image's own curl, and Alpine's curl package (8.21 by August 2026) is built without HTTP/3. Both suites kept passing only because release builds tested against a months-old cached `nginx:alpine`; against a current base they fail at the first HTTP/3 probe. The probes now run from a Debian-based curl sidecar built from `tests/h3client/` and reach the proxy over the compose network, so the suites exercise the base that actually gets published.
- The README's HTTP/3 troubleshooting advice ran the inside test with the image's curl and stated that it supports HTTP/3. It now borrows a Debian curl in a throwaway container sharing the proxy's network namespace, and the HTTP/3 section says the image's curl cannot be used as a client.

## [1.0.0] - 2026-08-31

First stable release. **The image itself is unchanged from 0.10.0** — no runtime
file differs, so upgrading changes no behaviour. What 1.0.0 adds is a
compatibility commitment, verified documentation, and wider test coverage.

### Added

- A stated compatibility contract for the 1.x line: environment variable grammar stays stable, defaults do not change in ways that alter observable behaviour, generated nginx configuration remains an implementation detail, and the `-php` variant will not change its PHP series silently. A change like 0.10.0's `STRICT_SNI` default would now require a major version.
- Production documentation: a pre-flight checklist, what to back up and why (`/ssl` above all, since it holds certbot state as well as certificates), what the healthcheck actually asserts, how supervision and restart behave, how to read the access log including the protocol field, and how certificate renewal runs unattended.
- A symptom-oriented troubleshooting section covering HTTP/3 advertised but never used, certificates staying self-signed, proxy 502s, connections refused for bare IP addresses, `nginx` refusing to start after adopting `PROXY_STREAM_PATHS`, unexpected 403s behind a load balancer, and `.php` files downloading instead of executing.
- Upgrade notes, including the `STRICT_SNI` default change in 0.10.0 and the reminder that a `ports:` change needs `docker compose up -d` rather than `restart`.
- Smoke coverage for variables that previously had none: `DEFAULT_SITE`, `HSTS_MAX_AGE`, `STATIC_FALLBACK_PAGES`, `OCSP_STAPLING`, `REAL_IP_FROM`, `REAL_IP_HEADER` and `PROXY_RESOLVER_VALID`. `REAL_IP_FROM` is asserted behaviourally: the same request is refused without a forwarded address and served with one inside an allowed range, proving real-ip and `SITE_ALLOWED_IPS` interact correctly.
- A test exercising HTTP/3, a streaming path, basic auth and an IP allow list on a single site. Every feature was previously tested only in isolation.

### Fixed

- `dc/docker-compose.yaml`, the reference stack users copy, had drifted to roughly the 0.3.0 variable set — fourteen of the documented variables were missing, including every site type added since. It now lists all of them, grouped and commented, and publishes `443:443/udp` so HTTP/3 works when enabled.
- A README link pointed at a heading that does not exist, and two sections shared the heading "Scope and rules", making that anchor ambiguous.
- `STATIC_FALLBACK_PAGES` was the only boolean whose documented row did not state its default.

## [0.10.0] - 2026-08-29

### Added

- New `HTTP3_SITES` environment variable enabling **HTTP/3 (QUIC)** per site, alongside HTTP/2 rather than instead of it. Accepts a comma-separated host list, `*` for every eligible site, or an empty value which behaves exactly like the variable being absent. A host may be a primary or an alias and enables the owning server block.
- Each enabled site gains `listen <port> quic;`, `http3 on;`, and an `Alt-Svc: h3=":<port>"; ma=86400` response header — the advertisement without which no browser will ever attempt HTTP/3. The advertised port follows the port the site is actually served on, including under `HTTPS_PORT_OVERRIDE`.
- `*` skips `TLS_TERMINATOR_PROXY` sites silently, since they are layer 4 and have no HTTP layer; naming one explicitly is a startup error. Startup also rejects `*` combined with other entries, unknown hosts, and an nginx build without `--with-http_v3_module`.
- The single `reuseport` listener each port is allowed is placed on the generated catch-all. This is a correctness requirement, not a performance tweak: without it nginx's workers share one UDP socket, QUIC packets reach workers that do not hold the connection, and handshakes fail intermittently rather than outright.
- `tests/smoke.sh` gains a dedicated HTTP/3 stack asserting real behaviour — HTTP/3 actually negotiated on both port 443 and an override port, a site not listed refusing HTTP/3, `Alt-Svc` present with the correct port and absent where HTTP/3 is off, the UDP listener bound, and exactly one `reuseport` per port. HTTP/3 requests run inside the container because host curl builds frequently lack HTTP/3 support. `tests/smoke-php.sh` covers PHP executing over HTTP/3 on a `static-php` site.

### Changed

- **`STRICT_SNI`, new and defaulting to `1`, rejects connections whose SNI matches no configured site on every HTTPS port.** Port 443 has always done this. What changes is `HTTPS_PORT_OVERRIDE` ports, which previously had no catch-all at all: a request with an unknown hostname — or none, as when connecting to a bare IP address — was served by whichever site's config file sorted first, together with that site's certificate.
- **This can break bare-IP access to a site on an override port.** `https://<ip>:4444/` now fails the TLS handshake where it previously returned a site. Set `STRICT_SNI=0` to restore the previous behaviour exactly; deployments without `HTTPS_PORT_OVERRIDE` are unaffected.
- With `STRICT_SNI=0` and HTTP/3 both in use, an unknown hostname falls through to the first site over HTTP/2 but to the first HTTP/3-enabled site over HTTP/3, which may differ. Startup warns when this combination applies. The default has no such asymmetry.
- Generated configuration is byte-for-byte identical to 0.9.0 for any deployment that neither sets `HTTP3_SITES` nor uses `HTTPS_PORT_OVERRIDE`; with an override port the only difference is the added catch-all block.

## [0.9.0] - 2026-08-29

### Added

- New `PROXY_STREAM_PATHS` environment variable marking long-lived streaming endpoints — Server-Sent Events and anything else that must reach the client as it is produced — on reverse-proxy sites. Format: comma-separated `host:/path-prefix[:timeout]`, where the timeout is optional and defaults to `10m`. Each entry emits one `location ^~ <prefix>` on that site's HTTPS server block with `proxy_buffering off`, `proxy_cache off`, `gzip off`, and its own `proxy_read_timeout` / `proxy_send_timeout`.
- Without it, nginx's default `proxy_buffering on` holds the whole response until it ends — which for SSE is never — so the client sees nothing at all, and the global `PROXY_READ_TIMEOUT` cuts an idle stream after 60 seconds. Neither failure is visible from the application side.
- The opt-in is **per path, not per site**: ordinary responses on the same host keep their buffering and the global timeouts, so nothing else on the site pays for one streaming endpoint.
- The generated location repeats the site's `auth_basic` directives, because basic auth is emitted at location scope and would not otherwise apply — a streaming endpoint on a `BASIC_AUTH_FILES` site stays authenticated. `SITE_ALLOWED_IPS`, which is emitted at server scope, covers the new location automatically.
- A host may be a primary or an alias, resolving to the owning server block. Startup rejects non-proxy sites (static, static-php, redirect, TLS-terminator), unknown hosts, malformed timeouts, non-absolute paths, duplicate prefixes on one site, and `/` — which nginx would treat as a duplicate of `location /` and refuse to start on.
- `PROXY_STREAM_PATHS` is refused with a remediation message when `PROXY_RESOLVER=default` is combined with an upstream URL that carries a path of its own, a combination a prefix location cannot reproduce faithfully. Every other resolver and upstream combination is supported.
- The startup site plan reports a `stream-paths=<n>` count for each site carrying entries.
- `tests/smoke.sh` and `tests/smoke-php.sh` gain a dedicated streaming stack running with a deliberately short 2s global timeout and a 30s per-path override, asserting **behaviour** rather than config text: that the first event arrives within 2s (impossible with buffering on), that a later event past the global timeout still arrives, that an unlisted path on the same host still buffers and is still cut by the global timeout, and that a streaming endpoint on a basic-auth site returns 401 without credentials and streams with them. Config-shape and validation assertions accompany them, including a guard that no `proxy_buffering` or prefix location is emitted when the variable is unset.

### Changed

- Generated proxy server blocks are now written in two parts so the streaming locations can be appended after `location /`. Output is byte-for-byte identical to 0.8.0 when `PROXY_STREAM_PATHS` is unset, verified across every site type.

## [0.8.0] - 2026-06-30

### Added

- New `SITE_ALLOWED_IPS` environment variable for per-site IP allow lists enforced by nginx. Listed addresses get `allow` rules closed by `deny all`, so any client outside the list receives a plain `403 Forbidden`. Format is a **semicolon**-separated list of `host:ip[,ip...]` groups — the separators are deliberately inverted from the rest of the image so the comma can mean "another IP for the same site" without the next hostname reading as one more address.
- IPv4 addresses and CIDRs are written bare (`10.20.30.0/24`, `10.20.31.43`); IPv6 addresses and CIDRs must be bracketed (`[2001:db8::1]`, `[2001:db8::/32]`) so their colons never collide with the `host:ip` delimiter. Brackets are stripped before emission, since nginx's `allow` takes the bare address.
- Allow lists are emitted on the **HTTPS server block only**. Port 80 stays open so ACME (`/.well-known/acme-challenge/`) and the HTTP→HTTPS redirect keep working for a locked-down site and certificate renewal does not break.
- A rule may be written against a primary hostname or any of its aliases; groups accumulate on the owning server block. Static, static-php, proxy, and redirect sites are supported. TLS-terminator sites are rejected at startup because an L4 `stream` block has no HTTP layer with which to return a 403.
- Sites with no entry are unaffected — the default remains "all clients allowed" — so adding the variable is fully backwards-compatible.
- The startup site plan reports an `allowed-ips=<n>` count for each site carrying a list.
- `tests/smoke.sh` gains live 200/403 enforcement coverage, an assertion that a site without a list carries no `deny` directive, ACME and redirect passthrough on a locked site, and negative cases for an out-of-range CIDR, unbracketed IPv6, a malformed group, an empty IP list, an unknown host, and a TLS-terminator site. `tests/smoke-php.sh` asserts the same allow/deny emission on a static-php block.

## [0.7.0] - 2026-06-23

### Added

- New `SITE_REWRITES` environment variable for internal (server-side) URL rewrites. The client URL does not change — these are not 302 redirects. Rules are **newline-delimited**, one per line, as `<host> <regex> <replacement> [last|break]` separated by whitespace, so regex commas and colons and replacement slashes and query strings never collide with a delimiter.
- Each rule emits a quoted `rewrite "<regex>" "<replacement>" <flag>;` line at server scope, just before `location /`, on static and static-php server blocks. Quoting keeps regex metacharacters safe. The flag defaults to `last`.
- A rule may target a primary hostname or any of its aliases; it attaches to the owning server block and therefore covers the primary and every alias sharing it.
- Startup validation rejects the failure modes that would otherwise be silent: a replacement that is not a path starting with `/` (an `http(s)://` target would quietly become a 302 — `SITE_REDIRECTS` is the right tool for that), a host that is not a configured site or alias, a proxy / redirect / TLS-terminator target, an unknown flag, extra whitespace-separated fields, and fields containing a double quote or a trailing backslash.
- The startup site plan reports a `rewrites=<n>` count for each site carrying rules.
- `tests/smoke.sh` covers the emitted quoted rewrite line, a matching path served internally with a 200 (asserting no redirect), non-matching paths left untouched, alias-to-owner attachment with the `break` flag, and negatives for a non-path replacement, a proxy-site target, and an unknown host. `tests/smoke-php.sh` covers rewriting a pretty URL into a PHP script with the captured query string arriving intact.

## [0.6.0] - 2026-05-23

### Fixed

- Reverse-proxy sites resolved through `PROXY_RESOLVER` (the default path) dropped the request URI. The generated block emitted `proxy_pass $upstream_<site>;`, and because a `proxy_pass` given as a bare variable carries no URI component, every request reached the upstream at its root — `/api/users` was served as `/`. The generator now strips the trailing slash into the variable and appends the URI explicitly: `set $upstream_<site> <url>;` followed by `proxy_pass $upstream_<site>$request_uri;`. Deployments running `PROXY_RESOLVER=default` were never affected.

## [0.5.0] - 2026-05-23

### Added

- A dedicated `stream` log format and `/var/log/nginx/stream-access.log` for `TLS_TERMINATOR_PROXY` sites, recording the client address, `$ssl_server_name`, protocol, status, bytes in and out, session time, and upstream address. L4 traffic previously left no access-log trail at all.

### Changed

- The main `log_format` now includes `$host` between the timestamp and the request line. On a multi-site proxy the logs previously could not tell you which hostname served a request. Log parsers with fixed field positions need updating.

## [0.4.0] - 2026-05-23

### Added

- New `TLS_TERMINATOR_PROXY` environment variable for L4 TLS termination via the nginx `stream` module. Format: comma-separated `host:listen_port:backend_host:backend_port[:proxy_protocol]`. nginx terminates TLS and forwards the decrypted TCP stream to the backend with no HTTP parsing or buffering, which suits non-HTTP protocols and backends that must see a raw byte stream. The optional fifth field enables PROXY protocol so the backend still learns the client address.
- `nginx.conf` gains a `stream { include /etc/nginx/stream.d/*.conf; }` block and the image creates `/etc/nginx/stream.d/`. Generated stream configs follow the same `nginx-auto-tls-proxy-*.conf` naming, so mounted files are never removed on startup.
- Each TLS-terminator site needs a **unique** listen port: `stream` has no SNI-based virtual hosting, so ports cannot be shared the way HTTPS server blocks share 443. Startup rejects duplicate stream ports, collisions with `HTTPS_PORT_OVERRIDE`, and a stream site on 443 while any HTTP site also uses 443.
- TLS-terminator sites still get an HTTP server block in `conf.d/` so ACME challenges and the port-80 redirect keep working, and so certificates renew normally. They get no HTTPS block in `conf.d/`.
- New `HTTPS_PORT_OVERRIDE` environment variable, taking comma-separated `host:port` pairs, to serve specific hosts on a non-443 HTTPS port. Port 80 is forbidden and 443 is a no-op. Several hosts may share a port, and a host carrying an override is no longer served on 443. HTTP→HTTPS redirects and `SITE_REDIRECTS` destinations both carry the port through, and the `ssl_reject_handshake` catch-all on 443 is omitted entirely when no site uses that port.
- New `PROXY_RESOLVER` (default `127.0.0.11`, Docker's embedded DNS) and `PROXY_RESOLVER_VALID` (default `5s`) environment variables. Proxy upstreams are now emitted through a variable so nginx re-resolves them at request time with the given cache lifetime, instead of pinning the address at config load. A backend container that restarts with a new IP is picked up without restarting the proxy — previously it kept 502'ing until nginx was restarted. Setting `PROXY_RESOLVER=default` omits the resolver directive and restores nginx's built-in startup-time resolution.
- `tests/smoke.sh` gains DRY_RUN coverage for stream config generation (listen port, variable `proxy_pass`, `ssl_protocols`, the HTTP ACME block, alias handling, PROXY protocol, and the absence of an HTTPS block), for port overrides across static / proxy / redirect sites, for the omitted 443 catch-all, and for the resolver directives on proxy blocks — plus negatives for duplicate stream ports and a stream port colliding with `HTTPS_PORT_OVERRIDE`.

### Fixed

- `tests/smoke.sh` captured the built image ID after tearing down the compose stack, by which point compose state was gone and the DRY_RUN sub-checks ran against an empty image reference. The ID is now captured before teardown.
- DRY_RUN negative checks in `tests/smoke.sh` invoked the image's entrypoint directly, so the expected non-zero exit aborted the whole run under `set -e`. They now run via `--entrypoint bash` and assert on the error message instead.

## [0.3.0] - 2026-05-18

### Added

- New `SITE_REDIRECTS` environment variable for 302-redirect-only hostnames. Format: comma-separated `source:destination[:mode]` where `mode` is `no-deep` (default; always lands on `https://destination/`) or `deep` (preserves the original request URI). Redirect source hostnames still get their own SNI certs and serve ACME challenges normally so cert renewal keeps working.
- HTTP-side redirect for `SITE_REDIRECTS` sources is single-hop: requests on port 80 go directly to the final HTTPS destination instead of first 302'ing to `https://<self>/`.
- `tests/smoke.sh` gains positive coverage for both `no-deep` and `deep` redirect modes plus a single-hop HTTP-side assertion.

## [0.2.0] - 2026-05-18

### Added

- New `:-php` image variant bundling **PHP 8.5.x** (Alpine `php85` track) and a curated extension set (`mbstring`, `intl`, `curl`, `xml`, `dom`, `xmlreader`, `xmlwriter`, `simplexml`, `gd`, `zip`, `fileinfo`, `session`, `tokenizer`, `pdo`, `pdo_mysql`, `pdo_pgsql`, `pdo_sqlite`, `mysqli`, `iconv`, `phar`, `ctype`, `bcmath`, `sodium`, `openssl`; plus PHP-core `json` and built-in Zend `OPcache`).
- New `STATIC_PHP_SITES` environment variable for PHP-enabled static sites. Sites in `STATIC_PHP_SITES` behave identically to `STATIC_SITES` (aliases, custom roots, basic auth, ACME, redirects, `DEFAULT_SITE`) except that `*.php` files are executed via php-fpm.
- New `PHP_FPM_PROFILE` environment variable (`S` / `M` / `L` / `XL` / `XXL`, case-insensitive, default `M`) for FPM pool sizing.
- New `PHP_MEMORY_LIMIT` (default `128M`) and `PHP_MAX_EXECUTION_TIME` (default `30`) environment variables. The timeout drives derived values for FPM `request_terminate_timeout` and nginx `fastcgi_read_timeout` so the three layers stay in correct order.
- `CLIENT_MAX_BODY_SIZE` now also drives PHP `upload_max_filesize` and `post_max_size` on `-php` images, eliminating silent body truncation between the layers.
- Healthcheck probes php-fpm via `cgi-fcgi /ping` when FPM is running.
- New `scripts/publish.sh` four-tag matrix (`:<ver>`, `:<ver>-php`, `:latest`, `:latest-php`) with moving-tags-last failure model.
- New `tests/smoke-php.sh` covering PHP execution, version, FastCGI ping, hardening defaults, denylist, and the "no PHP execution on plain `STATIC_SITES`" negative.
- CI now runs both smoke scripts.

### Changed

- The Dockerfile gains `ARG WITH_PHP=0` and `ARG PHP_TRACK=85`. The plain image (`WITH_PHP=0`) is byte-identical in behavior to before.
- Stable image paths `/usr/local/sbin/php-fpm` and `/etc/nginx-auto-tls-proxy/php/` are created as symlinks on the `-php` image so user-mounted overrides survive future `PHP_TRACK` bumps.
- entrypoint.sh now supervises php-fpm alongside nginx when `STATIC_PHP_SITES` is non-empty; the container exits if either process dies (Docker `restart: unless-stopped` recovers cleanly).

### Security

- PHP execution on `-php` images is hardened with a three-layer chain: nginx `try_files $uri =404` + php.ini `cgi.fix_pathinfo=0` + FPM `security.limit_extensions=.php`. A misconfiguration in any single layer does not yield code execution.
- Curated denylist on every `STATIC_PHP_SITES` entry returns 404 for dotfiles, package manifests / lockfiles, `.env*`, editor backups, and any `.php` under `/vendor/` or `/node_modules/`.
- PHP runs only over HTTPS; `.php` requests on plain HTTP are 302-redirected to HTTPS before any FPM hand-off.

## [0.1.0] - 2026-05-18

Initial public release.
