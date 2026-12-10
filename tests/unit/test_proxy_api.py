"""Unit tests for the management API daemon (nginx-auto-tls-proxy/proxy_api.py).

Run inside the image, where the module and its tools live: tests/unit.sh.
"""

import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest

sys.path.insert(0, os.environ.get("PROXY_API_LIB", "/usr/local/lib/nginx-auto-tls-proxy"))
import proxy_api  # noqa: E402


class CertbotFailureTest(unittest.TestCase):
    def test_rate_limited_problem(self):
        out = ("An unexpected error occurred:\n"
               "urn:ietf:params:acme:error:rateLimited :: There were too many requests of a given type :: "
               "too many certificates (5) already issued for this exact set of identifiers in the last 168h0m0s, "
               "retry after 2026-12-11 10:00:00 UTC: see https://letsencrypt.org/docs/rate-limits/\n")
        error, etype, limited, retry_at = proxy_api.parse_certbot_failure(out)
        self.assertEqual(etype, "rateLimited")
        self.assertTrue(limited)
        self.assertTrue(error.startswith("urn:ietf:params:acme:error:rateLimited"))
        self.assertEqual(proxy_api.iso(retry_at), "2026-12-11T10:00:00Z")

    def test_rate_limit_text_without_problem_type(self):
        _, _, limited, retry_at = proxy_api.parse_certbot_failure(
            "Error creating new order :: too many failed authorizations recently\n")
        self.assertTrue(limited)
        self.assertIsNone(retry_at)

    def test_failed_authorization(self):
        out = ("Certbot failed to authenticate some domains (authenticator: webroot). "
               "The Certificate Authority reported these problems:\n"
               "  Identifier: d.test\n  Type:   connection\n"
               "  Detail: lookup d.test on 127.0.0.11:53: no such host\n\n"
               "Some challenges have failed.\n")
        error, etype, limited, _ = proxy_api.parse_certbot_failure(out)
        self.assertEqual(etype, "connection")
        self.assertFalse(limited)
        self.assertEqual(error, "d.test: connection :: lookup d.test on 127.0.0.11:53: no such host")

    def test_other_failure(self):
        error, etype, limited, _ = proxy_api.parse_certbot_failure(
            "Saving debug log to /ssl/letsencrypt/logs/letsencrypt.log\nCould not bind to port\n"
            "Ask for help... See the logfile /ssl/letsencrypt/logs/letsencrypt.log\n")
        self.assertEqual(error, "Could not bind to port")
        self.assertIsNone(etype)
        self.assertFalse(limited)
        self.assertEqual(proxy_api.parse_certbot_failure("")[0], "certbot failed")


class HelpersTest(unittest.TestCase):
    def test_key_types(self):
        self.assertEqual(proxy_api.key_type_from_text("Public-Key: (256 bit)\nASN1 OID: prime256v1\nNIST CURVE: P-256"), "ecdsa-p256")
        self.assertEqual(proxy_api.key_type_from_text("Public-Key: (384 bit)\nASN1 OID: secp384r1"), "ecdsa-p384")
        self.assertEqual(proxy_api.key_type_from_text("Public-Key: (3072 bit)\nModulus:\n    00:c1"), "rsa-3072")
        self.assertIsNone(proxy_api.key_type_from_text("Public-Key: (1024 bit)\nModulus:"))
        self.assertIsNone(proxy_api.key_type_from_text("ED25519 Public-Key:"))

    def test_iso_round_trip(self):
        ts = proxy_api.parse_iso("2026-12-10 19:06:28Z")
        self.assertEqual(proxy_api.iso(ts), "2026-12-10T19:06:28Z")
        self.assertIsNone(proxy_api.iso(None))

    def test_cert_info(self):
        with tempfile.TemporaryDirectory() as d:
            key, crt = os.path.join(d, "k"), os.path.join(d, "c")
            subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-384",
                            "-nodes", "-subj", "/CN=unit.test",
                            "-addext", "subjectAltName=DNS:unit.test,DNS:www.unit.test",
                            "-keyout", key, "-out", crt, "-days", "2"], check=True, capture_output=True)
            info = proxy_api.cert_info(crt)
            self.assertEqual(info["names"], ["unit.test", "www.unit.test"])
            self.assertEqual(info["key_type"], "ecdsa-p384")
            self.assertTrue(info["self_signed"])
            self.assertRegex(info["serial"], r"^[0-9a-f]{2}(:[0-9a-f]{2})+$")
            der = subprocess.run(["openssl", "pkey", "-in", key, "-pubout", "-outform", "DER"],
                                 check=True, capture_output=True).stdout
            spki = proxy_api.hashlib.sha256(der).hexdigest()
            self.assertEqual(info["spki_sha256"], spki)
            self.assertIsNone(proxy_api.cert_info(os.path.join(d, "missing")))


class EventStoreTest(unittest.TestCase):
    def test_ids_order_and_persistence(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "events.jsonl")
            store = proxy_api.EventStore(path)
            store.append("a", {"host": "x"})
            store.append("b", {"host": "y"})
            events, last = store.since(0)
            self.assertEqual([e["id"] for e in events], [1, 2])
            self.assertEqual(last, 2)
            self.assertEqual(set(events[0]), {"id", "time", "type", "data"})
            self.assertEqual(store.since(1)[0][0]["type"], "b")
            again = proxy_api.EventStore(path)
            self.assertEqual(again.since(0)[1], 2)
            again.append("c", {})
            self.assertEqual(again.since(2)[0][0]["id"], 3)

    def test_pruning_keeps_recent_or_last_count(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "events.jsonl")
            old = time.time() - proxy_api.EVENTS_KEEP_SECONDS - 10
            with open(path, "w", encoding="utf-8") as f:
                for i in range(1, proxy_api.EVENTS_KEEP_COUNT + 51):
                    f.write(json.dumps({"id": i, "time": "", "ts": old, "type": "t", "data": {}}) + "\n")
                f.write("not json\n")
            store = proxy_api.EventStore(path)
            events, last = store.since(0, limit=10 ** 6)
            self.assertEqual(len(events), proxy_api.EVENTS_KEEP_COUNT)
            self.assertEqual(events[0]["id"], 51)
            self.assertEqual(last, proxy_api.EVENTS_KEEP_COUNT + 50)
            # Recent events are kept beyond the count.
            fresh = os.path.join(d, "fresh.jsonl")
            with open(fresh, "w", encoding="utf-8") as f:
                for i in range(1, proxy_api.EVENTS_KEEP_COUNT + 51):
                    f.write(json.dumps({"id": i, "time": "", "ts": time.time(), "type": "t", "data": {}}) + "\n")
            self.assertEqual(len(proxy_api.EventStore(fresh).since(0, limit=10 ** 6)[0]), proxy_api.EVENTS_KEEP_COUNT + 50)

    def test_wait_wakes_on_append(self):
        with tempfile.TemporaryDirectory() as d:
            store = proxy_api.EventStore(os.path.join(d, "e.jsonl"))
            threading.Timer(0.2, store.append, args=("late", {})).start()
            t0 = time.time()
            store.wait(0, 5)
            self.assertLess(time.time() - t0, 3)
            self.assertEqual(store.since(0)[0][0]["type"], "late")
            t0 = time.time()
            store.wait(1, 0.3)
            self.assertGreaterEqual(time.time() - t0, 0.25)


class AuthTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        tokens = {}
        for name in ("mailer", "other"):
            path = os.path.join(self.dir.name, name)
            with open(path, "w", encoding="ascii") as f:
                f.write(name * 8 + "\n")
            tokens[name] = path
        self.clients = proxy_api.Api._load_clients(tokens)
        self.api = proxy_api.Api.__new__(proxy_api.Api)
        self.api.clients = self.clients

    def tearDown(self):
        self.dir.cleanup()

    def test_tokens(self):
        self.assertEqual(self.api.authenticate("Bearer " + "mailer" * 8), "mailer")
        self.assertEqual(self.api.authenticate("Bearer " + "other" * 8), "other")
        self.assertIsNone(self.api.authenticate("Bearer " + "mailer" * 8 + "x"))
        self.assertIsNone(self.api.authenticate("Bearer " + "mailer" * 7))
        self.assertIsNone(self.api.authenticate("Basic " + "mailer" * 8))
        self.assertIsNone(self.api.authenticate(""))
        self.assertIsNone(self.api.authenticate(None))
        self.assertIsNone(self.api.authenticate("Bearer ä" + "mailer" * 8))

    def test_short_token_refused(self):
        path = os.path.join(self.dir.name, "short")
        with open(path, "w", encoding="ascii") as f:
            f.write("too-short")
        with self.assertRaises(ValueError):
            proxy_api.Api._load_clients({"short": path})


if __name__ == "__main__":
    unittest.main(verbosity=2)
