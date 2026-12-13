#!/usr/bin/env python3
"""nginx-auto-tls-proxy management API.

An optional, local HTTP/1.1 + JSON API on a Unix domain socket, started by the
entrypoint only with PROXY_API_ENABLE=1. Never bound to TCP. Clients
authenticate with bearer tokens read from files. While it runs, this daemon is
the proxy's certificate scheduler: it issues missing certificates at startup,
checks for renewals, retries failures, runs forced renewals and key
rotations, and records what happened as events that clients can follow.

It also manages "managed sites": sites that clients create and remove through
the API (PUT/DELETE /v1/sites/{host}), each with its own nginx configuration
file, stored on the state volume and restored at startup before nginx starts
(`proxy_api.py --restore <config>`, run by the entrypoint).

Standard library only. Certificates are handled by natp-certbot (certbot) and
exported by the deploy hook (natp-cert-export); this daemon only schedules
them and reports.
"""

import base64
import collections
import datetime
import hashlib
import hmac
import importlib.metadata
import http.server
import json
import os
import re
import signal
import socket
import socketserver
import subprocess
import sys
import threading
import time
import urllib.parse

NATP_CERTBOT = "/usr/local/bin/natp-certbot"
NATP_CERT_EXPORT = "/usr/local/bin/natp-cert-export"
CERTBOT_CONFIG_DIR = "/ssl/letsencrypt/config"
SSL_DIR = "/ssl"
NGINX_PID_FILE = "/var/run/nginx.pid"

MANAGED_DIR = "/ssl/managed-sites"
CONF_DIR = "/etc/nginx/conf.d"
# Hostnames cannot contain '_', so no site from the environment
# (nginx-auto-tls-proxy-<site>.conf) can share a name with a managed one, and
# the entrypoint's cleanup pattern still removes them at startup.
MANAGED_CONF_PREFIX = "nginx-auto-tls-proxy-managed_"
NGINX_CONF = "/etc/nginx/nginx.conf"
STAGING_DIR = "/run/natp-managed-staging"
CERT_SETTINGS_DIR = "/etc/nginx-auto-tls-proxy/certs/sites"
KEY_TYPES = ("ecdsa-p256", "ecdsa-p384", "rsa-2048", "rsa-3072", "rsa-4096")
MAX_MANAGED_SITES = 1000
MAX_ALIASES = 20
MAX_ROUTES = 50
PLACEHOLDER_PAGE = "<!doctype html><title></title>"

MAX_BODY = 64 * 1024
MAX_CONNECTIONS = 64
MAX_WAIT = 300
EVENTS_KEEP_COUNT = 1000
EVENTS_KEEP_SECONDS = 7 * 86400
EXPIRING_SECONDS = 7 * 86400
JOB_TIMEOUT = 900
RETRY_FIRST = 3600
RETRY_MAX = 86400

LE_DIRECTORIES = {
    "production": "https://acme-v02.api.letsencrypt.org/directory",
    "staging": "https://acme-staging-v02.api.letsencrypt.org/directory",
}

_log_lock = threading.Lock()


def log(msg):
    with _log_lock:
        sys.stdout.write("[proxy-api] %s\n" % msg)
        sys.stdout.flush()


def now():
    return time.time()


def iso(ts):
    if ts is None:
        return None
    return datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_iso(value):
    """Parse '2026-12-10T08:00:00Z' or '2026-12-10 08:00:00Z' to a timestamp."""
    value = value.strip().replace(" ", "T")
    if value.endswith("Z"):
        value = value[:-1] + "+00:00"
    return datetime.datetime.fromisoformat(value).timestamp()


# --------------------------------------------------------------------------
# Certificates


def run_openssl(args, data=None):
    proc = subprocess.run(["openssl"] + args, input=data, capture_output=True, timeout=30)
    if proc.returncode != 0:
        raise ValueError(proc.stderr.decode("utf-8", "replace").strip() or "openssl failed")
    return proc.stdout


def spki_der_from_pem(pem):
    """DER SubjectPublicKeyInfo from a PEM 'PUBLIC KEY' block."""
    m = re.search(rb"-----BEGIN PUBLIC KEY-----(.*?)-----END PUBLIC KEY-----", pem, re.S)
    if not m:
        raise ValueError("no public key")
    return base64.b64decode(b"".join(m.group(1).split()))


def key_type_from_text(text):
    if "prime256v1" in text or "P-256" in text:
        return "ecdsa-p256"
    if "secp384r1" in text or "P-384" in text:
        return "ecdsa-p384"
    m = re.search(r"\((\d+) bit", text)
    if m and m.group(1) in ("2048", "3072", "4096") and ("Modulus" in text or "RSA" in text):
        return "rsa-" + m.group(1)
    return None


_cert_cache = {}
_cert_cache_lock = threading.Lock()


def cert_info(path):
    """What the API reports about the first certificate in a PEM file, or None.

    Cached per file identity (inode, size, mtime)."""
    try:
        st = os.stat(path)
    except OSError:
        return None
    ident = (path, st.st_ino, st.st_size, st.st_mtime_ns)
    with _cert_cache_lock:
        if ident in _cert_cache:
            return _cert_cache[ident]
    try:
        out = run_openssl(["x509", "-in", path, "-noout", "-dateopt", "iso_8601",
                           "-subject", "-issuer", "-serial", "-startdate", "-enddate"]).decode("utf-8", "replace")
        fields = {}
        for line in out.splitlines():
            k, _, v = line.partition("=")
            fields[k.strip()] = v.strip()
        san = run_openssl(["x509", "-in", path, "-noout", "-ext", "subjectAltName"]).decode("utf-8", "replace")
        names = re.findall(r"DNS:([^,\s]+)", san)
        pub_pem = run_openssl(["x509", "-in", path, "-noout", "-pubkey"])
        spki = spki_der_from_pem(pub_pem)
        key_text = run_openssl(["pkey", "-pubin", "-noout", "-text"], data=pub_pem).decode("utf-8", "replace")
        serial = fields.get("serial", "").lower()
        if len(serial) % 2:
            serial = "0" + serial
        info = {
            "names": names,
            "serial": ":".join(serial[i:i + 2] for i in range(0, len(serial), 2)),
            "not_before": iso(parse_iso(fields["notBefore"])),
            "not_after": iso(parse_iso(fields["notAfter"])),
            "not_after_ts": parse_iso(fields["notAfter"]),
            "key_type": key_type_from_text(key_text),
            "spki_sha256": hashlib.sha256(spki).hexdigest(),
            "issuer": fields.get("issuer", ""),
            "self_signed": fields.get("subject", "") == fields.get("issuer", ""),
        }
    except (ValueError, KeyError, subprocess.SubprocessError, OSError):
        return None
    with _cert_cache_lock:
        if len(_cert_cache) > 512:
            _cert_cache.clear()
        _cert_cache[ident] = info
    return info


# certbot follows the CA's ACME Renewal Information (RFC 9773) from 4.1.0 on.
CERTBOT_ARI_SINCE = (4, 1, 0)


def certbot_version():
    """The installed certbot's version as a tuple, or None."""
    try:
        text = importlib.metadata.version("certbot")
    except (importlib.metadata.PackageNotFoundError, ValueError):
        return None
    m = re.match(r"^(\d+)\.(\d+)\.(\d+)", text)
    return tuple(int(x) for x in m.groups()) if m else None


def file_digest(path):
    try:
        with open(path, "rb") as f:
            return hashlib.sha256(f.read()).hexdigest()
    except OSError:
        return None


# Problems certbot reports, as "urn:ietf:params:acme:error:<type> :: ...".
_ACME_ERROR = re.compile(r"urn:ietf:params:acme:error:([A-Za-z]+)[^\n]*")
_RETRY_AFTER = re.compile(r"retry after (\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2})(?:\s*UTC|Z)?", re.I)
_RATE_LIMIT_TEXT = re.compile(r"too many (certificates|failed authori[sz]ations|new orders|requests|registrations)", re.I)


def parse_certbot_failure(output):
    """(error text, error type, rate limited, retry-after timestamp or None)."""
    error_type = None
    error = None
    m = _ACME_ERROR.search(output)
    t = re.search(r"^\s*Type:\s*(\S+)\s*$", output, re.M)
    if m:
        error_type = m.group(1)
        error = m.group(0).strip()
    elif t:
        # A failed authorization, as certbot reports it:
        #   Identifier: example.com / Type: connection / Detail: ...
        error_type = t.group(1)
        ident = re.search(r"^\s*Identifier:\s*(.+?)\s*$", output, re.M)
        detail = re.search(r"^\s*Detail:\s*(.+?)\s*$", output, re.M)
        error = "%s: %s%s" % (ident.group(1) if ident else "authorization", error_type,
                              " :: " + detail.group(1) if detail else "")
    else:
        lines = [l.strip() for l in output.splitlines() if l.strip()]
        for line in reversed(lines):
            if re.search(r"error|fail|unable|could not|refus", line, re.I) and "letsencrypt.log" not in line:
                error = line
                break
        if error is None and lines:
            error = lines[-1]
    rate_limited = error_type == "rateLimited" or bool(_RATE_LIMIT_TEXT.search(output))
    retry_at = None
    r = _RETRY_AFTER.search(output)
    if r:
        try:
            retry_at = parse_iso(r.group(1) + "Z")
        except ValueError:
            retry_at = None
    return ((error or "certbot failed")[:500], error_type, rate_limited, retry_at)


# --------------------------------------------------------------------------
# Managed sites: validation and nginx configuration


class ValidationError(Exception):
    pass


HOST_RE = re.compile(r"^(?=.{1,253}$)[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$")
ROUTE_PATH_RE = re.compile(r"^/[A-Za-z0-9._~/-]{0,255}$")
REDIRECT_RE = re.compile(r"^https?://[^\s\"'`$\\{};]+$")
UPSTREAM_RE = re.compile(r"^(https?)://([a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?)(:[0-9]{1,5})?/?$")


def valid_host(name):
    """A hostname with at least two labels; not an IP address."""
    return bool(HOST_RE.match(name)) and not re.match(r"^[0-9.]+$", name)


def normalize_upstream(url):
    """scheme://host[:port] in lower case, or None when it is not one."""
    if not isinstance(url, str):
        return None
    m = UPSTREAM_RE.match(url.strip().lower())
    if not m:
        return None
    port = m.group(4) or ""
    if port:
        if not 0 < int(port[1:]) < 65536:
            return None
        port = ":%d" % int(port[1:])
    return "%s://%s%s" % (m.group(1), m.group(2), port)


def _check_keys(obj, allowed, where):
    if not isinstance(obj, dict):
        raise ValidationError("%s must be an object" % where)
    extra = sorted(set(obj) - set(allowed))
    if extra:
        raise ValidationError("%s: unknown field(s): %s" % (where, ", ".join(extra)))


def _bool(obj, key, default, where):
    v = obj.get(key, default)
    if not isinstance(v, bool):
        raise ValidationError("%s.%s must be true or false" % (where, key))
    return v


def _route_path(path, where):
    if (not isinstance(path, str) or not ROUTE_PATH_RE.match(path)
            or "/../" in path + "/" or "/./" in path + "/"):
        raise ValidationError("%s must be an absolute path of letters, digits and . _ ~ / -" % where)
    return path


def validate_site(host, body, allowed_upstreams, export_available):
    """The normalized definition of a managed site, or ValidationError.

    allowed_upstreams: the normalized upstream URLs the owner may use."""
    if not valid_host(host):
        raise ValidationError("invalid hostname: %s" % host)
    _check_keys(body, ("aliases", "tls", "http"), "site")
    aliases = body.get("aliases", [])
    if not isinstance(aliases, list) or len(aliases) > MAX_ALIASES:
        raise ValidationError("aliases must be a list of at most %d hostnames" % MAX_ALIASES)
    norm_aliases = []
    for a in aliases:
        if not isinstance(a, str) or not valid_host(a.strip().lower()):
            raise ValidationError("invalid alias: %r" % (a,))
        a = a.strip().lower()
        if a == host or a in norm_aliases:
            raise ValidationError("alias listed twice or equal to the site: %s" % a)
        norm_aliases.append(a)

    tls = body.get("tls", {})
    _check_keys(tls, ("key_type", "reuse_key", "export"), "tls")
    key_type = tls.get("key_type")
    if key_type is not None and key_type not in KEY_TYPES:
        raise ValidationError("tls.key_type must be one of %s, or null" % ", ".join(KEY_TYPES))
    export = _bool(tls, "export", False, "tls")
    if export and not export_available:
        raise ValidationError("tls.export needs CERT_EXPORT_DIR, which is not set")
    norm_tls = {"key_type": key_type, "reuse_key": _bool(tls, "reuse_key", False, "tls"), "export": export}

    http = body.get("http", {})
    _check_keys(http, ("routes", "default", "robots", "hsts"), "http")

    def upstream(value, where):
        u = normalize_upstream(value)
        if u is None:
            raise ValidationError("%s must look like http://host:port" % where)
        if u not in allowed_upstreams:
            raise ValidationError("%s %s is not among this client's upstreams (PROXY_API_UPSTREAMS)" % (where, u))
        return u

    routes = http.get("routes", [])
    if not isinstance(routes, list) or len(routes) > MAX_ROUTES:
        raise ValidationError("http.routes must be a list of at most %d routes" % MAX_ROUTES)
    norm_routes = []
    seen = set()
    for i, r in enumerate(routes):
        where = "http.routes[%d]" % i
        _check_keys(r, ("path", "match", "upstream"), where)
        path = _route_path(r.get("path"), where + ".path")
        match = r.get("match", "prefix")
        if match not in ("exact", "prefix"):
            raise ValidationError("%s.match must be exact or prefix" % where)
        if match == "prefix" and path == "/":
            raise ValidationError("%s: a prefix route for / would take every request; use the default action upstream" % where)
        if (match, path) in seen:
            raise ValidationError("%s: %s %s is routed twice" % (where, match, path))
        seen.add((match, path))
        norm_routes.append({"path": path, "match": match, "upstream": upstream(r.get("upstream"), where + ".upstream")})

    default = http.get("default", {"action": "status", "status": 404})
    if not isinstance(default, dict):
        raise ValidationError("http.default must be an object")
    action = default.get("action")
    if action == "redirect":
        _check_keys(default, ("action", "location", "status", "keep_path"), "http.default")
        loc = default.get("location")
        if (not isinstance(loc, str) or len(loc) > 2048 or not REDIRECT_RE.match(loc)
                or not urllib.parse.urlsplit(loc).netloc):
            raise ValidationError("http.default.location must be an absolute http(s) URL without spaces, quotes or $")
        status = default.get("status", 302)
        if status not in (301, 302, 307, 308) or isinstance(status, bool):
            raise ValidationError("http.default.status for a redirect must be 301, 302, 307 or 308")
        norm_default = {"action": "redirect", "location": loc, "status": status,
                        "keep_path": _bool(default, "keep_path", False, "http.default")}
    elif action == "status":
        _check_keys(default, ("action", "status"), "http.default")
        status = default.get("status")
        if (not isinstance(status, int) or isinstance(status, bool)
                or not (200 <= status <= 299 or 400 <= status <= 599)):
            raise ValidationError("http.default.status must be 200-299 or 400-599")
        norm_default = {"action": "status", "status": status}
    elif action == "placeholder":
        _check_keys(default, ("action",), "http.default")
        norm_default = {"action": "placeholder"}
    elif action == "upstream":
        _check_keys(default, ("action", "upstream"), "http.default")
        norm_default = {"action": "upstream", "upstream": upstream(default.get("upstream"), "http.default.upstream")}
    else:
        raise ValidationError("http.default.action must be redirect, status, placeholder or upstream")

    robots = http.get("robots", "none")
    if robots not in ("deny", "allow", "none"):
        raise ValidationError("http.robots must be deny, allow or none")
    return {
        "aliases": norm_aliases,
        "tls": norm_tls,
        "http": {"routes": norm_routes, "default": norm_default, "robots": robots,
                 "hsts": _bool(http, "hsts", False, "http")},
    }


PROXY_HEADERS = """        proxy_http_version 1.1;
        proxy_set_header Host              $http_host;
        proxy_set_header X-Real-IP         $remote_addr;
        proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Host  $http_host;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-Port  $server_port;
        proxy_set_header Upgrade           $http_upgrade;
        proxy_set_header Connection        $connection_upgrade;
        proxy_set_header Forwarded         "";
"""


def proxy_block(url, nginx):
    """The body of a proxying location, as the environment's proxy sites have it."""
    if nginx["resolver"] != "default":
        lines = ("        resolver %s valid=%s;\n        resolver_timeout 3s;\n"
                 "        set $natp_upstream %s;\n        proxy_pass $natp_upstream$request_uri;\n"
                 % (nginx["resolver"], nginx["resolver_valid"], url))
    else:
        lines = "        proxy_pass %s;\n" % url
    return (lines + PROXY_HEADERS
            + "        proxy_read_timeout                 %s;\n" % nginx["read_timeout"]
            + "        proxy_send_timeout                 %s;\n" % nginx["send_timeout"])


def route_covers(route, path):
    return route["path"] == path if route["match"] == "exact" else path.startswith(route["path"])


def render_site(host, owner, site, nginx, robots_dir):
    """The nginx configuration of a managed site."""
    names = " ".join([host] + site["aliases"])
    http = site["http"]
    out = ["# Managed site %s, owned by API client %s. Written by the management API;" % (host, owner),
           "# changes here are lost.",
           "server {",
           "    listen 80;",
           "    server_name %s;" % names,
           "",
           "    location /.well-known/acme-challenge/ {",
           "        root /var/www/acme;",
           "        try_files $uri =404;",
           "    }",
           "",
           "    location / {",
           "        return 302 https://%s$request_uri;" % host,
           "    }",
           "}",
           "",
           "server {",
           "    listen 443 ssl;",
           "    http2 on;",
           "    server_name %s;" % names,
           "",
           "    ssl_certificate     /ssl/%s/ssl.crt;" % host,
           "    ssl_certificate_key /ssl/%s/ssl.key;" % host,
           "    client_max_body_size %s;" % nginx["client_max_body_size"]]
    if nginx.get("ocsp_stapling"):
        out += ["    ssl_trusted_certificate /ssl/%s/chain.crt;" % host,
                "    ssl_stapling on;",
                "    ssl_stapling_verify on;",
                "    resolver 1.1.1.1 1.0.0.1 valid=300s;",
                "    resolver_timeout 5s;"]
    if http["hsts"]:
        out.append('    add_header Strict-Transport-Security "max-age=%d" always;' % (int(nginx.get("hsts_max_age") or 0) or 31536000))
    # Routes come first: a route covering /robots.txt wins over the generated file.
    if http["robots"] != "none" and not any(route_covers(r, "/robots.txt") for r in http["routes"]):
        out += ["    rewrite ^/robots\\.txt$ /robots.txt break;",
                "    location = /robots.txt {",
                "        root %s/%s;" % (robots_dir, http["robots"]),
                "    }"]
    for r in http["routes"]:
        out += ["", "    location %s %s {" % ("=" if r["match"] == "exact" else "^~", r["path"]),
                proxy_block(r["upstream"], nginx).rstrip("\n"), "    }"]
    d = http["default"]
    out += ["", "    location / {"]
    if d["action"] == "redirect":
        loc = d["location"]
        if d["keep_path"]:
            loc = loc.rstrip("/") + "$request_uri"
        out.append("        return %d %s;" % (d["status"], loc))
    elif d["action"] == "status":
        out.append("        return %d;" % d["status"])
    elif d["action"] == "placeholder":
        out += ["        default_type text/html;", "        return 200 '%s';" % PLACEHOLDER_PAGE]
    else:
        out.append(proxy_block(d["upstream"], nginx).rstrip("\n"))
    out += ["    }", "}", ""]
    return "\n".join(out)


def conf_name(host):
    return MANAGED_CONF_PREFIX + host + ".conf"


def write_atomic(path, data, mode=0o644):
    tmp = os.path.join(os.path.dirname(path), "." + os.path.basename(path) + ".tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def write_robots(robots_dir):
    """The robots.txt files of managed sites, readable by nginx's workers."""
    for kind, body in (("deny", "User-agent: *\nDisallow: /\n"), ("allow", "User-agent: *\nDisallow:\n")):
        d = os.path.join(robots_dir, kind)
        os.makedirs(d, exist_ok=True)
        os.chmod(robots_dir, 0o755)
        os.chmod(d, 0o755)
        write_atomic(os.path.join(d, "robots.txt"), body)


def write_cert_settings(host, owner, site):
    os.makedirs(CERT_SETTINGS_DIR, exist_ok=True)
    tls = site["tls"]
    write_atomic(os.path.join(CERT_SETTINGS_DIR, host), "".join([
        "domains=%s\n" % " ".join([host] + site["aliases"]),
        "key_type=%s\n" % (tls["key_type"] or ""),
        "reuse_key=%d\n" % (1 if tls["reuse_key"] else 0),
        "reuse_explicit=1\n",
        "export=%d\n" % (1 if tls["export"] else 0),
        "source=managed\n",
        "owner=%s\n" % owner,
    ]))


def ensure_placeholder_cert(host, names):
    """A self-signed certificate for a managed site that has none, or whose
    self-signed one does not cover its names. True when one was created."""
    d = os.path.join(SSL_DIR, host)
    crt = os.path.join(d, "ssl.crt")
    info = cert_info(crt)
    if info and os.path.isfile(os.path.join(d, "ssl.key")):
        if not info["self_signed"] or set(names) <= set(info["names"]):
            return False
    os.makedirs(d, exist_ok=True)
    subject = "/CN=" + (host if len(host) <= 64 else "nginx-auto-tls-proxy")
    key_tmp, crt_tmp = os.path.join(d, ".ssl.key.tmp"), os.path.join(d, ".ssl.crt.tmp")
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-keyout", key_tmp, "-out", crt_tmp,
                    "-days", "365", "-nodes", "-subj", subject,
                    "-addext", "subjectAltName=" + ",".join("DNS:" + n for n in names)],
                   check=True, capture_output=True, timeout=60)
    os.chmod(key_tmp, 0o600)
    with open(crt_tmp, "rb") as f:
        pem = f.read()
    with open(os.path.join(d, ".chain.crt.tmp"), "wb") as f:
        f.write(pem)
    os.replace(key_tmp, os.path.join(d, "ssl.key"))
    os.replace(crt_tmp, crt)
    os.replace(os.path.join(d, ".chain.crt.tmp"), os.path.join(d, "chain.crt"))
    log("self-signed placeholder certificate created for %s" % host)
    return True


def nginx_test(changes):
    """`nginx -t` of the live configuration with some conf.d files replaced
    (content) or left out (None), without touching the live files.
    Returns (ok, message)."""
    conf_d = os.path.join(STAGING_DIR, "conf.d")
    subprocess.run(["rm", "-rf", STAGING_DIR], check=True)
    os.makedirs(conf_d, mode=0o700)
    for name in sorted(os.listdir(CONF_DIR)):
        if name.endswith(".conf") and name not in changes:
            os.symlink(os.path.join(CONF_DIR, name), os.path.join(conf_d, name))
    for name, content in changes.items():
        if content is not None:
            with open(os.path.join(conf_d, name), "w", encoding="utf-8") as f:
                f.write(content)
    with open(NGINX_CONF, "r", encoding="utf-8") as f:
        main = f.read()
    live = "include /etc/nginx/conf.d/*.conf;"
    if live not in main:
        return False, "cannot stage the nginx configuration: %s lacks '%s'" % (NGINX_CONF, live)
    staged = os.path.join(STAGING_DIR, "nginx.conf")
    with open(staged, "w", encoding="utf-8") as f:
        f.write(main.replace(live, "include %s/*.conf;" % conf_d))
    proc = subprocess.run(["nginx", "-t", "-q", "-c", staged], capture_output=True, timeout=120)
    text = (proc.stderr + proc.stdout).decode("utf-8", "replace").replace(STAGING_DIR + "/conf.d", CONF_DIR)
    return proc.returncode == 0, "\n".join(l for l in text.splitlines() if l.strip())[:2000]


NGINX_PID_FILE = "/var/run/nginx.pid"


def nginx_workers():
    """{pid: process title} of the nginx master's worker processes."""
    with open(NGINX_PID_FILE, "r", encoding="ascii") as f:
        master = int(f.read().strip())
    out = {}
    for name in os.listdir("/proc"):
        if not name.isdigit():
            continue
        try:
            with open("/proc/%s/stat" % name, "r", encoding="utf-8", errors="replace") as f:
                ppid = int(f.read().rsplit(")", 1)[1].split()[1])
            if ppid != master:
                continue
            with open("/proc/%s/cmdline" % name, "rb") as f:
                title = f.read().replace(b"\0", b" ").decode("utf-8", "replace").strip()
        except (OSError, ValueError, IndexError):
            continue
        if title.startswith("nginx: worker process"):
            out[int(name)] = title
    return out


def nginx_reload(timeout=30):
    """Reload nginx and wait until the new configuration serves requests:
    `nginx -s reload` only signals the master, and until the old workers
    close their listening sockets they still take new connections."""
    try:
        before = set(nginx_workers())
    except (OSError, ValueError):
        before = None
    proc = subprocess.run(["nginx", "-s", "reload"], capture_output=True, timeout=60)
    if proc.returncode != 0:
        return False, (proc.stderr + proc.stdout).decode("utf-8", "replace").strip()[:2000]
    if before is None:
        return True, ""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            workers = nginx_workers()
        except (OSError, ValueError):
            workers = {}
        live = {p for p, t in workers.items() if "shutting down" not in t}
        if live and not live & before:
            time.sleep(0.1)
            return True, ""
        time.sleep(0.05)
    return False, "nginx did not start new worker processes within %d s; see its log" % timeout


class SiteStore:
    """Managed sites on the state volume: <dir>/<host>.json, and deleted ones
    in <dir>/deleted/<host>.json until their grace period ends."""

    def __init__(self, path):
        self.path = path
        self.deleted_path = os.path.join(path, "deleted")
        os.makedirs(self.deleted_path, mode=0o700, exist_ok=True)
        os.chmod(path, 0o700)

    def _load_dir(self, d):
        out = {}
        for name in sorted(os.listdir(d)):
            if not name.endswith(".json"):
                continue
            try:
                with open(os.path.join(d, name), "r", encoding="utf-8") as f:
                    rec = json.load(f)
            except (OSError, ValueError):
                log("ignoring unreadable managed site record %s" % os.path.join(d, name))
                continue
            if isinstance(rec, dict) and rec.get("host") == name[:-5]:
                out[rec["host"]] = rec
        return out

    def load(self):
        return self._load_dir(self.path)

    def load_deleted(self):
        return self._load_dir(self.deleted_path)

    def save(self, rec):
        write_atomic(os.path.join(self.path, rec["host"] + ".json"), json.dumps(rec, indent=2) + "\n", 0o600)
        try:
            os.unlink(os.path.join(self.deleted_path, rec["host"] + ".json"))
        except FileNotFoundError:
            pass

    def mark_deleted(self, rec):
        write_atomic(os.path.join(self.deleted_path, rec["host"] + ".json"), json.dumps(rec, indent=2) + "\n", 0o600)
        try:
            os.unlink(os.path.join(self.path, rec["host"] + ".json"))
        except FileNotFoundError:
            pass

    def forget(self, host):
        for d in (self.path, self.deleted_path):
            try:
                os.unlink(os.path.join(d, host + ".json"))
            except FileNotFoundError:
                pass


def config_upstreams(config):
    """{client: set of normalized upstream URLs} from the configuration."""
    return {c: {normalize_upstream(u) for u in urls} - {None} for c, urls in config.get("upstreams", {}).items()}


def restore(config_path):
    """Write the nginx configuration of every stored managed site, before
    nginx starts. A site that collides with the environment, uses an upstream
    its owner may no longer use, or fails nginx's test is left out and
    reported; the others are kept. Writes the outcome for the daemon."""
    with open(config_path, "r", encoding="utf-8") as f:
        config = json.load(f)
    store = SiteStore(MANAGED_DIR)
    robots_dir = config["robots_dir"]
    write_robots(robots_dir)
    env_names = set()
    for s in config["sites"]:
        env_names.add(s["host"])
        env_names.update(s.get("aliases", []))
    upstreams = config_upstreams(config)
    outcome = {}
    taken = {}
    written = []
    records = sorted(store.load().values(), key=lambda r: (r.get("created_at") or 0, r["host"]))
    for rec in records:
        host, owner = rec["host"], rec.get("owner")
        try:
            site = validate_site(host, rec.get("site", {}), upstreams.get(owner, set()), bool(config.get("export_dir")))
            names = [host] + site["aliases"]
            for n in names:
                if n in env_names:
                    raise ValidationError("%s is now a site or alias from the environment" % n)
                if n in taken:
                    raise ValidationError("%s also belongs to managed site %s" % (n, taken[n]))
        except ValidationError as e:
            outcome[host] = {"active": False, "problem": str(e)}
            log("managed site %s not restored: %s" % (host, e))
            continue
        try:
            ensure_placeholder_cert(host, names)
        except (OSError, subprocess.SubprocessError) as e:
            outcome[host] = {"active": False, "problem": "no certificate: %s" % e}
            log("managed site %s not restored: no certificate: %s" % (host, e))
            continue
        for n in names:
            taken[n] = host
        write_cert_settings(host, owner, site)
        write_atomic(os.path.join(CONF_DIR, conf_name(host)), render_site(host, owner, site, config["nginx"], robots_dir))
        written.append(host)
        outcome[host] = {"active": True, "problem": None}
    if written:
        ok, msg = nginx_test({})
        if not ok:
            # Find the sites nginx refuses, one at a time.
            for host in written:
                os.unlink(os.path.join(CONF_DIR, conf_name(host)))
            for host in written:
                rec = store.load().get(host)
                site = validate_site(host, rec["site"], upstreams.get(rec.get("owner"), set()), bool(config.get("export_dir")))
                content = render_site(host, rec.get("owner"), site, config["nginx"], robots_dir)
                ok, msg = nginx_test({conf_name(host): content})
                if ok:
                    write_atomic(os.path.join(CONF_DIR, conf_name(host)), content)
                else:
                    outcome[host] = {"active": False, "problem": "nginx refused it: " + msg}
                    log("managed site %s not restored: nginx refused it: %s" % (host, msg))
    with open(os.path.join(os.path.dirname(config_path), "restored.json"), "w", encoding="utf-8") as f:
        json.dump(outcome, f)
    active = sum(1 for o in outcome.values() if o["active"])
    log("restored %d managed site(s)%s" % (active, ", %d left out" % (len(outcome) - active) if len(outcome) > active else ""))


# --------------------------------------------------------------------------
# Events


class EventStore:
    """Append-only event log with long-poll waiting, kept on the state volume.

    Events are kept for at least EVENTS_KEEP_SECONDS or the last
    EVENTS_KEEP_COUNT, whichever keeps more. Ids increase across restarts."""

    def __init__(self, path):
        self.path = path
        self.cond = threading.Condition()
        self.events = collections.deque()
        self.next_id = 1
        self._load()

    def _load(self):
        try:
            with open(self.path, "r", encoding="utf-8") as f:
                for line in f:
                    try:
                        ev = json.loads(line)
                    except ValueError:
                        continue
                    if isinstance(ev, dict) and isinstance(ev.get("id"), int):
                        self.events.append(ev)
        except FileNotFoundError:
            pass
        if self.events:
            self.next_id = max(ev["id"] for ev in self.events) + 1
        self._prune(rewrite=True)

    def _prune(self, rewrite=False):
        cutoff = now() - EVENTS_KEEP_SECONDS
        dropped = False
        while len(self.events) > EVENTS_KEEP_COUNT and self.events[0].get("ts", 0) < cutoff:
            self.events.popleft()
            dropped = True
        if dropped or rewrite:
            tmp = self.path + ".tmp"
            with open(tmp, "w", encoding="utf-8") as f:
                for ev in self.events:
                    f.write(json.dumps(ev, separators=(",", ":")) + "\n")
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp, self.path)

    def append(self, etype, data):
        with self.cond:
            ts = now()
            ev = {"id": self.next_id, "time": iso(ts), "ts": ts, "type": etype, "data": data}
            self.next_id += 1
            self.events.append(ev)
            with open(self.path, "a", encoding="utf-8") as f:
                f.write(json.dumps(ev, separators=(",", ":")) + "\n")
                f.flush()
                os.fsync(f.fileno())
            if len(self.events) > EVENTS_KEEP_COUNT + 100:
                self._prune()
            self.cond.notify_all()
        log("event %d %s %s" % (ev["id"], etype, json.dumps(data, sort_keys=True)))
        return ev

    @staticmethod
    def public(ev):
        return {k: ev[k] for k in ("id", "time", "type", "data")}

    def since(self, after, limit=EVENTS_KEEP_COUNT):
        with self.cond:
            out = [self.public(ev) for ev in self.events if ev["id"] > after]
            return out[:limit], self.next_id - 1

    def wait(self, after, timeout):
        with self.cond:
            self.cond.wait_for(lambda: self.next_id - 1 > after, timeout=timeout)


# --------------------------------------------------------------------------
# State


class CertState:
    """What the scheduler knows about one certificate (lineage)."""

    PERSISTED = ("last_attempt_at", "last_success_at", "last_error", "last_error_type",
                 "retry_at", "fail_count", "rate_limited", "last_forced_at", "expiring_notified_at",
                 "export_error", "export_failed_notified_at")

    def __init__(self, host):
        self.host = host
        self.job = None              # (kind, "queued"|"running")
        self.next_check_at = None
        self.last_attempt_at = None
        self.last_success_at = None
        self.last_error = None
        self.last_error_type = None
        self.retry_at = None
        self.fail_count = 0
        self.rate_limited = False
        self.last_forced_at = None
        self.expiring_notified_at = None
        self.export_error = None
        self.export_failed_notified_at = None

    def dump(self):
        return {k: getattr(self, k) for k in self.PERSISTED}

    def restore(self, data):
        for k in self.PERSISTED:
            if k in data:
                setattr(self, k, data[k])


class Api:
    def __init__(self, config):
        self.config = config
        self.lock = threading.RLock()
        # certbot refuses to run twice at once: the worker's jobs and purges
        # take turns.
        self.certbot_lock = threading.Lock()
        self.state_dir = config["state_dir"]
        os.makedirs(self.state_dir, mode=0o700, exist_ok=True)
        os.chmod(self.state_dir, 0o700)
        self.events = EventStore(os.path.join(self.state_dir, "events.jsonl"))
        self.clients = self._load_clients(config["clients"])
        self.grants = {name: set(hosts) for name, hosts in config.get("site_grants", {}).items()}
        self.env_sites = {s["host"]: s for s in config["sites"]}
        self.server_names = {}
        for s in config["sites"]:
            self.server_names[s["host"]] = s["host"]
            for a in s.get("aliases", []):
                self.server_names[a] = s["host"]
        self.certs = {h: CertState(h) for h in self.env_sites}
        self.certbot_version = certbot_version()
        self.upstreams = config_upstreams(config)
        self.robots_dir = config["robots_dir"]
        self.apply_lock = threading.Lock()
        self.store = SiteStore(MANAGED_DIR)
        self.managed = {}
        self.managed_names = {}
        self._load_managed()
        self.order_times = []
        self.queue = collections.deque()
        self.queue_cond = threading.Condition(self.lock)
        self.worker_alive = False
        self.scheduler_alive = False
        self.stopping = False
        self._load_state()

    def _load_managed(self):
        try:
            with open(os.path.join(os.path.dirname(self.config["config_path"]), "restored.json"), "r", encoding="utf-8") as f:
                outcome = json.load(f)
        except (OSError, ValueError, KeyError):
            outcome = {}
        for host, rec in self.store.load().items():
            o = outcome.get(host, {"active": False, "problem": "not restored at startup"})
            # The views and checks need the normalized definition. A record
            # that was left out may not be one, but is still shown and can be
            # replaced or removed by its owner.
            site = rec.get("site") if isinstance(rec.get("site"), dict) else {}
            owner = rec.get("owner") if isinstance(rec.get("owner"), str) else ""
            if o["active"]:
                try:
                    site = validate_site(host, site, self.upstreams.get(owner, set()), bool(self.config.get("export_dir")))
                except ValidationError as e:
                    o = {"active": False, "problem": str(e)}
            if not o["active"]:
                aliases = site.get("aliases")
                site = dict(site, aliases=[a for a in aliases if isinstance(a, str)] if isinstance(aliases, list) else [])
            rec = dict(rec, owner=owner, site=site, active=o["active"], problem=o["problem"])
            self.managed[host] = rec
            if rec["active"]:
                self.certs[host] = CertState(host)
                for n in [host] + rec["site"]["aliases"]:
                    self.managed_names[n] = host

    # -- configuration ----------------------------------------------------

    @staticmethod
    def _load_clients(clients):
        out = {}
        for name, path in clients.items():
            with open(path, "r", encoding="utf-8") as f:
                token = f.read().strip()
            if len(token) < 32 or not re.fullmatch(r"[\x21-\x7e]+", token):
                raise ValueError("the token of API client %s (%s) must be at least 32 printable "
                                 "characters without spaces" % (name, path))
            out[name] = token.encode("ascii")
        return out

    def authenticate(self, header):
        """The client name for an 'Authorization: Bearer <token>' header, or None.

        Every token is compared, in constant time, whatever matches."""
        if not header or not header.startswith("Bearer "):
            return None
        given = header[7:].strip().encode("ascii", "replace")
        found = None
        for name, token in self.clients.items():
            if hmac.compare_digest(token, given):
                found = name
        return found

    # -- persistence ------------------------------------------------------

    def _state_path(self):
        return os.path.join(self.state_dir, "state.json")

    def _load_state(self):
        try:
            with open(self._state_path(), "r", encoding="utf-8") as f:
                data = json.load(f)
        except (OSError, ValueError):
            return
        for host, entry in data.get("certificates", {}).items():
            if host in self.certs and isinstance(entry, dict):
                self.certs[host].restore(entry)
        self.order_times = [t for t in data.get("order_times", []) if isinstance(t, (int, float))]

    def save_state(self):
        with self.lock:
            data = {"certificates": {h: c.dump() for h, c in self.certs.items()},
                    "order_times": self.order_times}
        tmp = self._state_path() + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(data, f)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, self._state_path())

    # -- sites and certificates -------------------------------------------

    def cert_paths(self, host):
        d = os.path.join(SSL_DIR, host)
        return os.path.join(d, "ssl.crt"), os.path.join(d, "chain.crt")

    def lineage_exists(self, host):
        return os.path.isfile(os.path.join(CERTBOT_CONFIG_DIR, "renewal", host + ".conf"))

    def export_meta(self, host):
        export_dir = self.config.get("export_dir")
        if not export_dir:
            return None
        try:
            with open(os.path.join(export_dir, host, "current", "meta.json"), "r", encoding="utf-8") as f:
                return json.load(f)
        except (OSError, ValueError):
            return None

    def cert_exported(self, host):
        if host in self.managed:
            return self.managed[host]["site"]["tls"]["export"]
        return host in self.config.get("export_sites", [])

    def export_in_sync(self, host):
        """Whether the export's current generation holds the certificate
        nginx serves: None when there is nothing to export (the site is not
        exported, or its certificate is missing or self-signed)."""
        if not self.cert_exported(host) or not self.config.get("export_dir"):
            return None
        crt, _ = self.cert_paths(host)
        info = cert_info(crt)
        if not info or info["self_signed"]:
            return None
        exported = os.path.join(self.config["export_dir"], host, "current", "fullchain.pem")
        return file_digest(crt) == file_digest(exported)

    def run_export(self, host):
        """Export the served certificate (a no-op when the export already
        holds it). Returns None when the export is in step afterwards, else
        the reason. certbot runs, whose deploy hook also exports, take turns
        with it."""
        with self.certbot_lock:
            try:
                proc = subprocess.run([NATP_CERT_EXPORT, host], capture_output=True, timeout=120, check=False)
                text = (proc.stderr + proc.stdout).decode("utf-8", "replace").strip()
            except subprocess.SubprocessError as e:
                text = str(e)
        for line in text.splitlines():
            if line.strip():
                log("  %s: %s" % (host, line))
        if self.export_in_sync(host) is not False:
            return None
        errors = [l for l in text.splitlines() if "ERROR" in l or "WARNING" in l]
        reason = (errors[-1] if errors else text.splitlines()[-1] if text else "")
        reason = re.sub(r"^\[[^]]*\] (ERROR|WARNING): ", "", reason)
        return reason or "the export does not hold the served certificate"

    def certificate_status(self, host):
        c = self.certs[host]
        crt, chain = self.cert_paths(host)
        info = cert_info(crt)
        ca_issued = bool(info and not info["self_signed"])
        with self.lock:
            job = c.job
            if job and ((job[1] == "running" and job[0] in ("issue", "force", "rotate")) or
                        (job[1] == "running" and job[0] == "startup" and not ca_issued)):
                state = "renewing" if ca_issued else "pending"
            elif job and not ca_issued:
                state = "pending"
            elif c.rate_limited:
                state = "rate_limited"
            elif c.last_error:
                state = "failed"
            elif ca_issued:
                state = "valid"
            else:
                state = "self-signed"
            out = {
                "host": host,
                "state": state,
                "acme": self.config["acme_enabled"],
                "exported": self.cert_exported(host),
                "last_attempt_at": iso(c.last_attempt_at),
                "last_success_at": iso(c.last_success_at),
                "last_error": c.last_error,
                "last_error_type": c.last_error_type,
                "retry_at": iso(c.retry_at),
                "next_check_at": iso(c.next_check_at) if self.config["acme_enabled"] else None,
                "job": {"kind": job[0], "status": job[1]} if job else None,
                "export_in_sync": None,
                "export_error": c.export_error,
                "renewal": {
                    "ari": bool(self.config["acme_enabled"] and self.certbot_version
                                and self.certbot_version >= CERTBOT_ARI_SINCE),
                    "certbot_version": ".".join(map(str, self.certbot_version)) if self.certbot_version else None,
                    "renew_before_days": self.config["renew_before_days"],
                    "check_interval_seconds": self.config["renew_interval"],
                },
            }
        in_sync = self.export_in_sync(host)
        out["export_in_sync"] = in_sync
        if in_sync is not False:
            out["export_error"] = None
        # The export's description only while it holds the served certificate.
        meta = self.export_meta(host) if in_sync else None
        if meta:
            cert = dict(meta)
        elif info:
            cert = {k: info[k] for k in ("names", "serial", "not_before", "not_after", "key_type", "spki_sha256", "issuer")}
            ci = cert_info(chain) if ca_issued else None
            cert["issuer_spki_sha256"] = ci["spki_sha256"] if ci else None
            cert["self_signed"] = info["self_signed"]
        else:
            cert = None
        out["certificate"] = cert
        return out

    def site_view(self, host, brief=False):
        if host in self.managed:
            return self.managed_view(host, brief)
        s = self.env_sites[host]
        status = self.certificate_status(host)
        cert = status["certificate"] or {}
        view = {
            "host": host,
            "source": "env",
            "owner": None,
            "mode": s["mode"],
            "aliases": s.get("aliases", []),
            "certificate": {"state": status["state"], "not_after": cert.get("not_after")},
        }
        if not brief:
            view["target"] = s.get("target")
            view["https_port"] = s.get("https_port")
        return view

    def managed_view(self, host, brief=False):
        rec = self.managed[host]
        if rec["active"] and host in self.certs:
            status = self.certificate_status(host)
            cert = {"state": status["state"], "not_after": (status["certificate"] or {}).get("not_after")}
        else:
            cert = None
        view = {
            "host": host,
            "source": "managed",
            "owner": rec["owner"],
            "mode": "managed",
            "aliases": rec["site"]["aliases"],
            "active": rec["active"],
            "problem": rec["problem"],
            "certificate": cert,
        }
        if not brief:
            view["site"] = rec["site"]
            view["created_at"] = iso(rec.get("created_at"))
            view["updated_at"] = iso(rec.get("updated_at"))
        return view

    def may_operate(self, client, host):
        if host in self.managed:
            return self.managed[host]["owner"] == client
        return host in self.grants.get(client, set())

    # -- managed sites ----------------------------------------------------

    def needs_certificate(self, host, site):
        """Whether the served certificate falls short of the definition."""
        info = cert_info(os.path.join(SSL_DIR, host, "ssl.crt"))
        if not info or info["self_signed"]:
            return True
        if not set([host] + site["aliases"]) <= set(info["names"]):
            return True
        want = site["tls"]["key_type"]
        return bool(want and info["key_type"] != want)

    def put_site(self, client, host, body):
        """Create or replace a managed site. Returns (status, view)."""
        if host in self.env_sites or host in self.server_names:
            raise ApiError(409, "conflict", "%s is a site or alias from the environment, read-only through the API" % host)
        with self.apply_lock:
            existing = self.managed.get(host)
            if existing and existing["owner"] != client:
                raise ApiError(403, "forbidden", "%s belongs to client %s" % (host, existing["owner"]))
            if not existing and len(self.managed) >= MAX_MANAGED_SITES:
                raise ApiError(409, "too_many_sites", "at most %d managed sites" % MAX_MANAGED_SITES)
            try:
                site = validate_site(host, body, self.upstreams.get(client, set()), bool(self.config.get("export_dir")))
            except ValidationError as e:
                raise ApiError(422, "invalid_site", str(e))
            names = [host] + site["aliases"]
            for n in names:
                if n in self.server_names:
                    raise ApiError(409, "conflict", "%s is a site or alias from the environment" % n)
                other = self.managed_names.get(n)
                if other is not None and other != host:
                    raise ApiError(409, "conflict", "%s belongs to managed site %s" % (n, other))
            for other_host, other in self.managed.items():
                clash = set(names) & set([other_host] + other["site"]["aliases"])
                if other_host != host and clash:
                    raise ApiError(409, "conflict", "%s belongs to managed site %s" % (sorted(clash)[0], other_host))
            # A certificate kept from another client's removed site of this
            # name is not handed over: with export on, its key would be.
            removed = self.store.load_deleted().get(host)
            if not existing and removed and removed.get("owner") != client:
                self.purge(host)
            created_ssl = not os.path.exists(os.path.join(SSL_DIR, host))
            try:
                ensure_placeholder_cert(host, names)
            except (subprocess.SubprocessError, OSError) as e:
                raise ApiError(500, "internal", "could not create a placeholder certificate: %s" % e)
            name = conf_name(host)
            path = os.path.join(CONF_DIR, name)
            content = render_site(host, client, site, self.config["nginx"], self.robots_dir)
            try:
                with open(path, "r", encoding="utf-8") as f:
                    old = f.read()
            except FileNotFoundError:
                old = None
            if content != old:
                ok, msg = nginx_test({name: content})
                if not ok:
                    if created_ssl:
                        subprocess.run(["rm", "-rf", os.path.join(SSL_DIR, host)], check=False)
                    self.events.append("site.apply_failed", {"host": host, "owner": client, "error": msg})
                    raise ApiError(422, "invalid_configuration", "nginx refused the configuration: " + msg)
                write_atomic(path, content)
                ok, msg = nginx_reload()
                if not ok:
                    if old is None:
                        os.unlink(path)
                    else:
                        write_atomic(path, old)
                    self.events.append("nginx.reload_failed", {"error": msg})
                    raise ApiError(500, "reload_failed", "nginx could not reload: " + msg)
            t = now()
            rec = {"host": host, "owner": client, "site": site,
                   "created_at": existing.get("created_at", t) if existing else t, "updated_at": t}
            self.store.save(rec)
            write_cert_settings(host, client, site)
            with self.lock:
                if existing:
                    for n in [host] + existing["site"]["aliases"]:
                        self.managed_names.pop(n, None)
                self.managed[host] = dict(rec, active=True, problem=None)
                for n in names:
                    self.managed_names[n] = host
                self.certs.setdefault(host, CertState(host))
        log("client %s %s managed site %s" % (client, "updated" if existing else "created", host))
        self.events.append("site.applied", {"host": host, "owner": client})
        queued = False
        if self.config["acme_enabled"] and self.needs_certificate(host, site):
            queued = self.enqueue(host, "issue") or bool(self.certs[host].job)
        elif site["tls"]["export"] and self.export_in_sync(host) is False:
            error = self.run_export(host)
            with self.lock:
                self.certs[host].export_error = error
        return (202 if queued else (200 if existing else 201)), self.managed_view(host)

    def delete_site(self, client, host, purge):
        with self.apply_lock:
            rec = self.managed.get(host)
            if rec is None:
                if purge and client and host in self.store.load_deleted():
                    if self.store.load_deleted()[host].get("owner") != client:
                        raise ApiError(403, "forbidden", "%s belonged to another client" % host)
                    self.purge(host)
                    return 200, {"host": host, "purged": True}
                raise ApiError(404, "not_found", "no such managed site: %s" % host)
            if rec["owner"] != client:
                raise ApiError(403, "forbidden", "%s belongs to client %s" % (host, rec["owner"]))
            path = os.path.join(CONF_DIR, conf_name(host))
            if os.path.exists(path):
                os.unlink(path)
                ok, msg = nginx_reload()
                if not ok:
                    self.events.append("nginx.reload_failed", {"error": msg})
            deleted = {k: rec.get(k) for k in ("host", "owner", "site", "created_at", "updated_at")}
            deleted["deleted_at"] = now()
            self.store.mark_deleted(deleted)
            try:
                os.unlink(os.path.join(CERT_SETTINGS_DIR, host))
            except FileNotFoundError:
                pass
            with self.lock:
                for n in [host] + rec["site"]["aliases"]:
                    if self.managed_names.get(n) == host:
                        self.managed_names.pop(n, None)
                del self.managed[host]
                c = self.certs.pop(host, None)
                if c is not None:
                    self.queue = collections.deque(j for j in self.queue if j[0] != host)
            if purge:
                self.purge(host)
        log("client %s removed managed site %s%s" % (client, host, " and purged its certificate" if purge else ""))
        self.events.append("site.removed", {"host": host, "owner": client, "purged": purge})
        self.save_state()
        return 200, {"host": host, "removed": True, "purged": purge}

    def purge(self, host):
        """Forget a removed managed site's certificate: the lineage, the
        served files and the export. Nothing is revoked."""
        if self.lineage_exists(host):
            with self.certbot_lock:
                proc = subprocess.run(["/usr/local/bin/natp-certbot", "delete", host],
                                      capture_output=True, timeout=300, check=False)
            if proc.returncode != 0:
                log("deleting the certificate lineage of %s failed: %s"
                    % (host, (proc.stderr + proc.stdout).decode("utf-8", "replace").strip()[-2000:]))
        subprocess.run(["rm", "-rf", os.path.join(SSL_DIR, host)], check=False)
        if self.config.get("export_dir"):
            subprocess.run(["rm", "-rf", os.path.join(self.config["export_dir"], host)], check=False)
        self.store.forget(host)
        log("purged the certificate of removed managed site %s" % host)

    def purge_expired_deletions(self):
        grace = self.config["delete_grace_days"] * 86400
        for host, rec in self.store.load_deleted().items():
            if host in self.managed:
                continue
            if now() - (rec.get("deleted_at") or 0) >= grace:
                with self.apply_lock:
                    if host not in self.managed:
                        self.purge(host)

    # -- the job queue ----------------------------------------------------

    def enqueue(self, host, kind, front=False):
        """Queue a certificate job unless one is already queued or running."""
        with self.lock:
            c = self.certs[host]
            if c.job:
                # A forced job replaces a queued routine check.
                if c.job[1] == "queued" and kind in ("force", "rotate") and c.job[0] in ("check", "startup"):
                    c.job = (kind, "queued")
                    for i, (h, _k) in enumerate(self.queue):
                        if h == host:
                            self.queue[i] = (host, kind)
                    return True
                return False
            c.job = (kind, "queued")
            if front:
                self.queue.appendleft((host, kind))
            else:
                self.queue.append((host, kind))
            self.queue_cond.notify_all()
        crt, _ = self.cert_paths(host)
        info = cert_info(crt)
        if not info or info["self_signed"]:
            self.events.append("certificate.pending", {"host": host})
        return True

    def orders_in_window(self):
        cutoff = now() - 3600
        with self.lock:
            self.order_times = [t for t in self.order_times if t > cutoff]
            return len(self.order_times)

    def worker(self):
        self.worker_alive = True
        try:
            while not self.stopping:
                with self.lock:
                    while not self.queue and not self.stopping:
                        self.queue_cond.wait(timeout=5)
                    if self.stopping:
                        return
                    host, kind = self.queue.popleft()
                    ceiling = self.config["orders_per_hour"]
                    if kind in ("issue", "force", "rotate") and self.orders_in_window() >= ceiling:
                        # The local ceiling on new orders: try again when the
                        # oldest order in the window leaves it.
                        c = self.certs[host]
                        c.job = None
                        c.rate_limited = True
                        c.retry_at = min(self.order_times) + 3600 + 1
                        c.last_error = "local ceiling of %d new orders per hour reached (PROXY_API_ORDERS_PER_HOUR)" % ceiling
                        c.last_error_type = "localRateLimit"
                        c.next_check_at = c.retry_at
                        self.save_state()
                        continue
                    self.certs[host].job = (kind, "running")
                self.run_job(host, kind)
        finally:
            self.worker_alive = False

    def run_job(self, host, kind):
        c = self.certs.get(host)
        if c is None:
            return
        crt, _ = self.cert_paths(host)
        before_digest = file_digest(crt)
        before = cert_info(crt)
        had_lineage = self.lineage_exists(host)
        if kind == "startup":
            cmd = [NATP_CERTBOT, "startup", host]
        elif kind == "check":
            cmd = [NATP_CERTBOT, "renew", host] if self.lineage_exists(host) else [NATP_CERTBOT, "issue", host]
        elif kind == "issue":
            cmd = [NATP_CERTBOT, "issue", host]
        elif kind == "force":
            # Before the first certificate, a renewal is its issue.
            cmd = [NATP_CERTBOT, "renew", host, "--force"] if had_lineage else [NATP_CERTBOT, "issue", host]
        elif kind == "rotate":
            cmd = [NATP_CERTBOT, "renew", host, "--force", "--new-key"]
        else:
            raise ValueError(kind)
        log("certificate job %s for %s: %s" % (kind, host, " ".join(cmd[1:])))
        started = now()
        try:
            with self.certbot_lock:
                proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=JOB_TIMEOUT)
            output = proc.stdout.decode("utf-8", "replace")
            rc = proc.returncode
        except subprocess.TimeoutExpired as e:
            output = (e.stdout or b"").decode("utf-8", "replace") + "\ncertbot did not finish within %ds" % JOB_TIMEOUT
            rc = -1
        for line in output.splitlines():
            if line.strip():
                log("  %s: %s" % (host, line))
        after_digest = file_digest(crt)
        after = cert_info(crt)
        changed = after_digest != before_digest and after is not None and not after["self_signed"]
        with self.lock:
            c.job = None
            c.last_attempt_at = started
            # New orders, as far as can be told from outside certbot: every
            # explicit issue, renewal or rotation, every change of the served
            # certificate, and failed attempts for a site without a lineage.
            if kind in ("issue", "force", "rotate") or changed or (rc != 0 and not had_lineage):
                self.order_times.append(started)
            if rc == 0:
                c.last_success_at = now()
                c.last_error = None
                c.last_error_type = None
                c.retry_at = None
                c.fail_count = 0
                c.rate_limited = False
                c.next_check_at = now() + self.config["renew_interval"]
            else:
                error, etype, limited, retry_at = parse_certbot_failure(output)
                c.fail_count += 1
                c.last_error = error
                c.last_error_type = etype
                c.rate_limited = limited
                if retry_at is None:
                    retry_at = now() + min(RETRY_FIRST * (2 ** (c.fail_count - 1)), RETRY_MAX)
                c.retry_at = retry_at
                c.next_check_at = retry_at
        export_error = None
        if rc == 0 and self.export_in_sync(host) is False:
            # The deploy hook's export failed, or an earlier one did: the
            # export consumers still have an older certificate. Try again.
            export_error = self.run_export(host)
        with self.lock:
            previous_error = c.export_error
            c.export_error = export_error if rc == 0 else c.export_error
        if rc == 0 and changed:
            meta = self.export_meta(host) if self.export_in_sync(host) else None
            self.events.append("certificate.issued", {
                "host": host,
                "generation": meta.get("generation") if meta else None,
                "key_changed": not (before and before["spki_sha256"] == after["spki_sha256"]),
                "issuer_changed": not (before and not before["self_signed"] and before["issuer"] == after["issuer"]),
                "not_after": after["not_after"],
            })
        if export_error and (changed or previous_error is None
                             or now() - (c.export_failed_notified_at or 0) > 86400):
            c.export_failed_notified_at = now()
            meta = self.export_meta(host)
            self.events.append("certificate.export_failed", {
                "host": host, "error": export_error, "generation": meta.get("generation") if meta else None})
        if rc != 0:
            self.events.append("certificate.failed", {
                "host": host, "error": c.last_error, "rate_limited": c.rate_limited, "retry_at": iso(c.retry_at)})
            info = after or before
            if info and not info["self_signed"] and info["not_after_ts"] - now() < EXPIRING_SECONDS:
                last = c.expiring_notified_at or 0
                if now() - last > 86400:
                    c.expiring_notified_at = now()
                    self.events.append("certificate.expiring", {"host": host, "not_after": info["not_after"]})
        self.save_state()

    def scheduler(self):
        """Queue routine checks and retries when they are due, and purge
        removed managed sites whose grace period is over."""
        self.scheduler_alive = True
        last_purge = 0
        try:
            while not self.stopping:
                t = now()
                if t - last_purge > 3600:
                    last_purge = t
                    try:
                        self.purge_expired_deletions()
                    except OSError as e:
                        log("purging removed managed sites failed: %s" % e)
                with self.lock:
                    due = [h for h, c in self.certs.items()
                           if not c.job and c.next_check_at is not None and c.next_check_at <= t]
                for host in due:
                    self.enqueue(host, "check")
                for _ in range(30):
                    if self.stopping:
                        return
                    time.sleep(1)
        finally:
            self.scheduler_alive = False

    def start(self):
        if self.config["acme_enabled"]:
            for host in list(self.env_sites) + [h for h, r in self.managed.items() if r["active"]]:
                self.enqueue(host, "startup")
            threading.Thread(target=self.worker, name="worker", daemon=True).start()
            threading.Thread(target=self.scheduler, name="scheduler", daemon=True).start()

    def nginx_alive(self):
        try:
            with open(NGINX_PID_FILE, "r", encoding="ascii") as f:
                os.kill(int(f.read().strip()), 0)
            return True
        except (OSError, ValueError):
            return False

    def acme_account(self):
        server = self.config["acme_server"]
        url = urllib.parse.urlsplit(server)
        base = os.path.join(CERTBOT_CONFIG_DIR, "accounts", url.netloc, url.path.lstrip("/"))
        account_id = None
        renewal_dir = os.path.join(CERTBOT_CONFIG_DIR, "renewal")
        try:
            ids = sorted(e for e in os.listdir(base) if os.path.isdir(os.path.join(base, e)))
        except OSError:
            ids = []
        if not ids:
            return None
        # The account the renewal configurations use, else the only one.
        try:
            for name in sorted(os.listdir(renewal_dir)):
                with open(os.path.join(renewal_dir, name), "r", encoding="utf-8") as f:
                    for line in f:
                        m = re.match(r"\s*account\s*=\s*(\S+)", line)
                        if m and m.group(1) in ids:
                            account_id = m.group(1)
                            break
                if account_id:
                    break
        except OSError:
            pass
        account_id = account_id or ids[0]
        try:
            with open(os.path.join(base, account_id, "regr.json"), "r", encoding="utf-8") as f:
                regr = json.load(f)
        except (OSError, ValueError):
            return None
        uri = regr.get("uri")
        out = {
            "directory": server,
            "account_uri": uri,
            "contact": ["mailto:" + self.config["email"]] if self.config.get("email") else [],
        }
        if server in LE_DIRECTORIES.values() and uri:
            out["caa"] = '0 issue "letsencrypt.org; accounturi=%s"' % uri
        return out


# --------------------------------------------------------------------------
# HTTP


class ApiError(Exception):
    def __init__(self, status, code, message, headers=None):
        super().__init__(message)
        self.status = status
        self.code = code
        self.message = message
        self.headers = headers or {}


# A client that went away before its answer was written: a restart, or its own
# timeout during a long poll. Nothing to answer and nothing wrong.
CLIENT_GONE = (BrokenPipeError, ConnectionResetError, ConnectionAbortedError)


class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True
    request_queue_size = 64

    def __init__(self, path, handler, api):
        self.api = api
        self.slots = threading.BoundedSemaphore(MAX_CONNECTIONS)
        super().__init__(path, handler)

    def process_request(self, request, client_address):
        if not self.slots.acquire(blocking=False):
            try:
                request.sendall(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            except OSError:
                pass
            self.shutdown_request(request)
            return
        super().process_request(request, client_address)

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.slots.release()

    def handle_error(self, request, client_address):
        # socketserver prints a traceback for every exception that leaves a
        # handler; a client hanging up (also while its request is read) is
        # not one worth printing.
        if isinstance(sys.exc_info()[1], CLIENT_GONE):
            return
        super().handle_error(request, client_address)


ROUTES = [
    ("GET", re.compile(r"^/v1/health$"), "health"),
    ("GET", re.compile(r"^/v1/sites$"), "list_sites"),
    ("GET", re.compile(r"^/v1/sites/(?P<host>[^/]+)$"), "get_site"),
    ("PUT", re.compile(r"^/v1/sites/(?P<host>[^/]+)$"), "put_site"),
    ("DELETE", re.compile(r"^/v1/sites/(?P<host>[^/]+)$"), "delete_site"),
    ("GET", re.compile(r"^/v1/certificates$"), "list_certificates"),
    ("GET", re.compile(r"^/v1/certificates/(?P<host>[^/]+)$"), "get_certificate"),
    ("POST", re.compile(r"^/v1/certificates/(?P<host>[^/]+)/renew$"), "renew"),
    ("POST", re.compile(r"^/v1/certificates/(?P<host>[^/]+)/rotate-key$"), "rotate_key"),
    ("GET", re.compile(r"^/v1/events$"), "events"),
    ("GET", re.compile(r"^/v1/acme/account$"), "acme_account"),
]


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "nginx-auto-tls-proxy-api"
    sys_version = ""
    timeout = 30

    def address_string(self):
        return "unix"

    def log_message(self, fmt, *args):
        pass

    @property
    def api(self):
        return self.server.api

    def send_json(self, status, obj, headers=None):
        body = (json.dumps(obj, indent=2, sort_keys=False) + "\n").encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def read_body(self):
        if "chunked" in (self.headers.get("Transfer-Encoding") or "").lower():
            raise ApiError(411, "length_required", "send the body with Content-Length")
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            raise ApiError(400, "bad_request", "invalid Content-Length")
        if length < 0:
            raise ApiError(400, "bad_request", "invalid Content-Length")
        if length > MAX_BODY:
            self.close_connection = True
            raise ApiError(413, "body_too_large", "request bodies are limited to %d bytes" % MAX_BODY)
        return self.rfile.read(length) if length else b""

    def dispatch(self):
        try:
            self._dispatch()
        except CLIENT_GONE:
            self.close_connection = True

    def _dispatch(self):
        try:
            url = urllib.parse.urlsplit(self.path)
            query = urllib.parse.parse_qs(url.query, keep_blank_values=True)
            client = self.api.authenticate(self.headers.get("Authorization"))
            if client is None:
                # Drain any body so the connection stays usable.
                try:
                    self.read_body()
                except ApiError:
                    pass
                raise ApiError(401, "unauthorized", "a valid bearer token is required",
                               {"WWW-Authenticate": 'Bearer realm="nginx-auto-tls-proxy"'})
            self.client_name = client
            body = self.read_body()
            path_matched = False
            for method, pattern, name in ROUTES:
                m = pattern.match(url.path)
                if not m:
                    continue
                path_matched = True
                if method != self.command:
                    continue
                params = {k: urllib.parse.unquote(v).lower() for k, v in m.groupdict().items()}
                status, obj, headers = getattr(self, "h_" + name)(params, query, body)
                self.send_json(status, obj, headers)
                return
            if path_matched:
                raise ApiError(405, "method_not_allowed", "method not allowed for %s" % url.path)
            raise ApiError(404, "not_found", "no such endpoint: %s" % url.path)
        except ApiError as e:
            self.send_json(e.status, {"error": e.code, "message": e.message}, e.headers)
        except CLIENT_GONE:
            raise
        except Exception as e:  # pylint: disable=broad-except
            log("internal error on %s %s: %r" % (self.command, self.path, e))
            self.send_json(500, {"error": "internal", "message": "internal error"})

    do_GET = dispatch
    do_POST = dispatch
    do_PUT = dispatch
    do_DELETE = dispatch

    # -- helpers ----------------------------------------------------------

    def cert_host(self, host):
        """The certificate (primary site) for a host or alias."""
        owner = self.api.server_names.get(host) or self.api.managed_names.get(host)
        if owner is None or owner not in self.api.certs:
            raise ApiError(404, "not_found", "no such site: %s" % host)
        return owner

    # -- endpoints --------------------------------------------------------

    def h_health(self, params, query, body):
        api = self.api
        nginx = api.nginx_alive()
        acme = api.config["acme_enabled"]
        ok = nginx and (not acme or (api.worker_alive and api.scheduler_alive))
        return (200 if ok else 503), {
            "status": "ok" if ok else "degraded",
            "nginx": nginx,
            "acme": acme,
            "certificate_worker": api.worker_alive if acme else None,
            "scheduler": api.scheduler_alive if acme else None,
            "client": self.client_name,
        }, None

    def h_list_sites(self, params, query, body):
        hosts = sorted(self.api.env_sites) + sorted(self.api.managed)
        return 200, {"sites": [self.api.site_view(h, brief=True) for h in hosts]}, None

    def h_get_site(self, params, query, body):
        host = params["host"]
        if host in self.api.managed:
            return 200, self.api.managed_view(host), None
        if host in self.api.managed_names:
            raise ApiError(404, "not_found", "%s is an alias of %s" % (host, self.api.managed_names[host]))
        if host not in self.api.env_sites:
            if host in self.api.server_names:
                raise ApiError(404, "not_found", "%s is an alias of %s" % (host, self.api.server_names[host]))
            raise ApiError(404, "not_found", "no such site: %s" % host)
        return 200, self.api.site_view(host), None

    def h_put_site(self, params, query, body):
        try:
            data = json.loads(body.decode("utf-8")) if body else None
        except (UnicodeDecodeError, ValueError):
            raise ApiError(400, "bad_request", "the body must be JSON")
        if not isinstance(data, dict):
            raise ApiError(400, "bad_request", "the body must be a JSON object")
        status, view = self.api.put_site(self.client_name, params["host"], data)
        return status, view, None

    def h_delete_site(self, params, query, body):
        purge = (query.get("purge") or ["false"])[0].lower() in ("1", "true", "yes")
        status, out = self.api.delete_site(self.client_name, params["host"], purge)
        return status, out, None

    def h_list_certificates(self, params, query, body):
        return 200, {"certificates": [self.api.certificate_status(h) for h in sorted(self.api.certs)]}, None

    def h_get_certificate(self, params, query, body):
        return 200, self.api.certificate_status(self.cert_host(params["host"])), None

    def _force(self, params, kind):
        api = self.api
        host = self.cert_host(params["host"])
        if not api.may_operate(self.client_name, host):
            raise ApiError(403, "forbidden", "client %s may not operate on the certificate of %s" % (self.client_name, host))
        if not api.config["acme_enabled"]:
            raise ApiError(409, "acme_disabled", "Let's Encrypt is not enabled (LETSENCRYPT_EMAIL, LETSENCRYPT_DISABLE)")
        if kind == "rotate" and not api.lineage_exists(host):
            raise ApiError(409, "no_certificate", "%s has no certificate from the CA yet" % host)
        c = api.certs[host]
        with api.lock:
            interval = api.config["force_interval"]
            if c.last_forced_at and now() - c.last_forced_at < interval:
                retry = int(c.last_forced_at + interval - now()) + 1
                raise ApiError(429, "too_many_requests",
                               "forced operations on %s are limited to one per %ds (PROXY_API_FORCE_INTERVAL)" % (host, interval),
                               {"Retry-After": str(retry)})
            if c.job and c.job[1] == "running":
                raise ApiError(409, "busy", "a certificate job for %s is running" % host)
            c.last_forced_at = now()
        api.enqueue(host, kind)
        api.save_state()
        log("client %s requested %s for %s" % (self.client_name, "key rotation" if kind == "rotate" else "renewal", host))
        return 202, {"host": host, "queued": "rotate-key" if kind == "rotate" else "renew"}, None

    def h_renew(self, params, query, body):
        return self._force(params, "force")

    def h_rotate_key(self, params, query, body):
        return self._force(params, "rotate")

    def h_events(self, params, query, body):
        try:
            after = int((query.get("after") or ["0"])[0] or 0)
            wait = float((query.get("wait") or ["0"])[0] or 0)
        except ValueError:
            raise ApiError(400, "bad_request", "after and wait must be numbers")
        wait = max(0.0, min(wait, MAX_WAIT))
        events, last = self.api.events.since(after)
        if not events and wait > 0:
            self.api.events.wait(after, wait)
            events, last = self.api.events.since(after)
        return 200, {"events": events, "last_id": last}, None

    def h_acme_account(self, params, query, body):
        if not self.api.config["acme_enabled"]:
            raise ApiError(409, "acme_disabled", "Let's Encrypt is not enabled")
        account = self.api.acme_account()
        if account is None:
            raise ApiError(404, "no_account", "no ACME account has been registered yet")
        return 200, account, None


def serve(config_path):
    with open(config_path, "r", encoding="utf-8") as f:
        config = json.load(f)
    config["config_path"] = config_path
    api = Api(config)
    path = config["socket"]
    gid = int(config.get("gid", 0))
    sock_dir = os.path.dirname(path)
    if not os.path.isdir(sock_dir):
        os.makedirs(sock_dir, mode=0o750)
        os.chown(sock_dir, 0, gid)
        os.chmod(sock_dir, 0o750)
    try:
        import stat
        if stat.S_ISSOCK(os.lstat(path).st_mode):
            os.unlink(path)
        else:
            raise SystemExit("PROXY_API_SOCKET %s exists and is not a socket" % path)
    except FileNotFoundError:
        pass
    old_umask = os.umask(0o117)
    try:
        server = Server(path, Handler, api)
    finally:
        os.umask(old_umask)
    os.chown(path, 0, gid)
    os.chmod(path, 0o660)

    def stop(signum, frame):
        api.stopping = True
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    api.start()
    log("listening on %s (mode 0660, group %d); clients: %s" % (path, gid, ", ".join(sorted(api.clients)) or "none"))
    try:
        server.serve_forever(poll_interval=0.5)
    finally:
        server.server_close()
        try:
            os.unlink(path)
        except OSError:
            pass
    log("stopped")


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--restore":
        try:
            restore(sys.argv[2])
        except (OSError, ValueError, KeyError, subprocess.SubprocessError) as e:
            sys.stderr.write("[proxy-api] ERROR: restoring managed sites failed: %s\n" % e)
            sys.exit(1)
        sys.exit(0)
    if len(sys.argv) != 2:
        sys.stderr.write("usage: proxy_api.py <config.json> | --restore <config.json>\n")
        sys.exit(2)
    try:
        serve(sys.argv[1])
    except (OSError, ValueError, KeyError) as e:
        sys.stderr.write("[proxy-api] ERROR: %s\n" % e)
        sys.exit(1)
