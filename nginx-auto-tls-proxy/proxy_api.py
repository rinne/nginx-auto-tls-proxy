#!/usr/bin/env python3
"""nginx-auto-tls-proxy management API.

An optional, local HTTP/1.1 + JSON API on a Unix domain socket, started by the
entrypoint only with PROXY_API_ENABLE=1. Never bound to TCP. Clients
authenticate with bearer tokens read from files. While it runs, this daemon is
the proxy's certificate scheduler: it issues missing certificates at startup,
checks for renewals, retries failures, runs forced renewals and key
rotations, and records what happened as events that clients can follow.

Standard library only. Certificates are handled by natp-certbot (certbot) and
exported by the deploy hook (natp-cert-export); this daemon only schedules
them and reports.
"""

import base64
import collections
import datetime
import hashlib
import hmac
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
CERTBOT_CONFIG_DIR = "/ssl/letsencrypt/config"
SSL_DIR = "/ssl"
NGINX_PID_FILE = "/var/run/nginx.pid"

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
                 "retry_at", "fail_count", "rate_limited", "last_forced_at", "expiring_notified_at")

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
        self.order_times = []
        self.queue = collections.deque()
        self.queue_cond = threading.Condition(self.lock)
        self.worker_alive = False
        self.scheduler_alive = False
        self.stopping = False
        self._load_state()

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
        return host in self.config.get("export_sites", [])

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
                "renewal": {
                    "ari": self.config["acme_enabled"],
                    "renew_before_days": self.config["renew_before_days"],
                    "check_interval_seconds": self.config["renew_interval"],
                },
            }
        meta = self.export_meta(host) if self.cert_exported(host) else None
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

    def may_operate(self, client, host):
        return host in self.grants.get(client, set())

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
        c = self.certs[host]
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
            cmd = [NATP_CERTBOT, "renew", host, "--force"]
        elif kind == "rotate":
            cmd = [NATP_CERTBOT, "renew", host, "--force", "--new-key"]
        else:
            raise ValueError(kind)
        log("certificate job %s for %s: %s" % (kind, host, " ".join(cmd[1:])))
        started = now()
        try:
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
        if rc == 0 and changed:
            meta = self.export_meta(host) if self.cert_exported(host) else None
            self.events.append("certificate.issued", {
                "host": host,
                "generation": meta.get("generation") if meta else None,
                "key_changed": not (before and before["spki_sha256"] == after["spki_sha256"]),
                "issuer_changed": not (before and not before["self_signed"] and before["issuer"] == after["issuer"]),
                "not_after": after["not_after"],
            })
        elif rc != 0:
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
        """Queue routine checks and retries when they are due."""
        self.scheduler_alive = True
        try:
            while not self.stopping:
                t = now()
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
            for host in self.env_sites:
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


ROUTES = [
    ("GET", re.compile(r"^/v1/health$"), "health"),
    ("GET", re.compile(r"^/v1/sites$"), "list_sites"),
    ("GET", re.compile(r"^/v1/sites/(?P<host>[^/]+)$"), "get_site"),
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
        owner = self.api.server_names.get(host)
        if owner is None:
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
        return 200, {"sites": [self.api.site_view(h, brief=True) for h in sorted(self.api.env_sites)]}, None

    def h_get_site(self, params, query, body):
        host = params["host"]
        if host not in self.api.env_sites:
            if host in self.api.server_names:
                raise ApiError(404, "not_found", "%s is an alias of %s" % (host, self.api.server_names[host]))
            raise ApiError(404, "not_found", "no such site: %s" % host)
        return 200, self.api.site_view(host), None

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
    if len(sys.argv) != 2:
        sys.stderr.write("usage: proxy_api.py <config.json>\n")
        sys.exit(2)
    try:
        serve(sys.argv[1])
    except (OSError, ValueError, KeyError) as e:
        sys.stderr.write("[proxy-api] ERROR: %s\n" % e)
        sys.exit(1)
