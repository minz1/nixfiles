import contextlib
import io
import json
import os
import tempfile
import unittest
from unittest import mock

import broker_cert_watch as w

NOW = 1800000000
OURS = "a" * 64
THEIRS = "b" * 64
LOST = "c" * 64
CONFIG = {
    "ct_url": "https://ct.example/issuances",
    "doh_url": "https://doh.example/dns-query",
    "fqdn": "broker.example.com",
    "issuer_unit": "acme-order-renew-broker.example.com.service",
    "loki_url": "http://127.0.0.1:3100",
    "ordered_keys": [LOST],
    "records": [
        {"name": "broker.example.com", "type": "A", "values": ["10.0.0.1"]},
        {"name": "_acme-challenge.broker.example.com", "type": "CNAME", "values": ["_acme-challenge.zone.example.com"]},
        {"name": "zone.example.com", "type": "NS", "values": ["ns1.dns.example", "ns2.dns.example"]},
        {"name": "zone.example.com", "type": "DS", "values": ["1 13 2 ab"]},
        {"name": "broker.example.com", "type": "CAA", "values": ['0 issuewild ";"', '0 issue "ca.example"']},
    ],
    "tenant": "broker-host",
}


def certificate(key, *names, start="2026-12-01T00:00:00Z", number="1"):
    return {"id": number, "dns_names": list(names), "issuer": {"name": "CN=CA"}, "not_before": start, "pubkey_sha256": key}


class Services:
    def __init__(self, dns=None, pages=(), logged=(OURS,)):
        self.dns = dns or {
            "A": [(1, "10.0.0.1")],
            "CNAME": [(5, "_acme-challenge.zone.example.com.")],
            "NS": [(2, "NS2.dns.example."), (2, "ns1.dns.example.")],
            "DS": [(43, "1 13 2 AB"), (46, "signature")],
            "CAA": [(257, '0 issue "ca.example"'), (257, '0 issuewild ";"')],
        }
        self.pages = [*pages, []]
        self.logged = logged
        self.calls = []

    def __call__(self, url, params, headers=None):
        self.calls.append((url, params, headers))
        if url == CONFIG["doh_url"]:
            answers = self.dns[params["type"]]
            if isinstance(answers, int):
                return {"Status": answers}
            if answers is None:
                return {"Status": 0, "Answer": None}
            return {
                "Status": 0,
                "Answer": [{"type": kind, "data": data, "name": owner[0] if owner else params["name"].upper() + "."} for kind, data, *owner in answers],
            }
        if url == CONFIG["ct_url"]:
            return self.pages.pop(0)
        lines = [["0", "broker-cert-issued pubkey_sha256=" + key] for key in self.logged]
        return {"data": {"result": [{"values": lines}]}}


class WatchTest(unittest.TestCase):
    def run_check(self, check, services):
        with mock.patch.object(w, "fetch", services), contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
            return check(CONFIG, NOW)

    def dns(self, **changes):
        services = Services()
        services.dns.update(changes)
        return [line[-1] for line in self.run_check(w.check_dns, services)]

    def ct(self, *pages, logged=(OURS,)):
        return self.run_check(w.check_certificates, Services(pages=pages, logged=logged))

    def assert_only_wrong(self, kind, answers):
        with self.subTest(kind=kind, answers=answers):
            self.assertEqual(self.dns(**{kind: answers}), ["0" if record["type"] == kind else "1" for record in CONFIG["records"]])

    def test_dns_matches(self):
        self.assertEqual(self.dns(), ["1"] * 5)

    def test_dns_differences(self):
        self.assert_only_wrong("A", [(1, "10.0.0.2")])
        self.assert_only_wrong("A", [(1, "10.0.0.1"), (1, "10.0.0.2")])
        self.assert_only_wrong("CNAME", 3)
        self.assert_only_wrong("CNAME", None)
        self.assert_only_wrong("NS", [(2, "ns1.dns.example.")])
        self.assert_only_wrong("NS", [(2, "ns1.dns.example."), (2, "ns1.evil.example.")])
        self.assert_only_wrong("DS", 3)
        self.assert_only_wrong("DS", [(43, "2 13 2 ab")])
        self.assert_only_wrong("DS", [(43, "1 13 2 ab"), (43, "2 13 2 cd")])
        self.assert_only_wrong("CAA", [(257, '0 issue "ca.example"')])
        self.assert_only_wrong("CAA", 0)

    def test_cname_to_an_address_that_matches(self):
        self.assert_only_wrong("A", [(5, "evil.example."), (1, "10.0.0.1", "evil.example.")])

    def test_cname_beside_a_matching_answer(self):
        self.assert_only_wrong("A", [(5, "evil.example."), (1, "10.0.0.1")])

    def test_answer_for_another_name(self):
        self.assert_only_wrong("A", [(1, "10.0.0.1", "evil.example.")])
        self.assert_only_wrong("CNAME", [(5, "_acme-challenge.zone.example.com.", "evil.example.")])

    def test_cname_hides_missing_caa(self):
        services = Services()
        services.dns["CAA"] = [(5, "evil.example.")]
        config = {**CONFIG, "records": [{"name": "broker.example.com", "type": "CAA", "values": []}]}
        with mock.patch.object(w, "fetch", services), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(w.check_dns(config, NOW)[0][-1], "0")

    def test_dns_server_failure_is_not_a_result(self):
        with self.assertRaises(w.WatchError):
            self.dns(A=2)

    def test_ordered_certificate(self):
        self.assertEqual(self.ct([certificate(OURS, "broker.example.com")])[0], "broker_ct_unexpected_certificates 0")

    def test_certificate_nobody_ordered(self):
        pages = [certificate(OURS, "broker.example.com")], [certificate(THEIRS, "Broker.example.com", "*.example.com", number="2")]
        self.assertEqual(self.ct(*pages)[0], "broker_ct_unexpected_certificates 1")

    def test_ordered_key_without_a_log_line(self):
        page = [certificate(LOST, "broker.example.com"), certificate(THEIRS, "broker.example.com", number="2")]
        self.assertEqual(self.ct(page, logged=())[0], "broker_ct_unexpected_certificates 1")

    def test_missing_log_lines_count_as_unexpected(self):
        self.assertEqual(self.ct([certificate(OURS, "broker.example.com")], logged=())[0], "broker_ct_unexpected_certificates 1")

    def test_wildcards_report_the_newest(self):
        page = [certificate(THEIRS, "*.example.com", start=start) for start in ("2026-12-22T00:00:00Z", "2026-12-01T00:00:00Z")]
        self.assertEqual(self.ct(page), ["broker_ct_unexpected_certificates 0", "broker_ct_newest_wildcard_timestamp_seconds 1797897600"])

    def test_pages_follow_the_last_id(self):
        services = Services(pages=([certificate(OURS, "broker.example.com", number="7")],))
        self.run_check(w.check_certificates, services)
        self.assertEqual([params.get("after") for url, params, _ in services.calls if url == CONFIG["ct_url"]], [None, "7"])

    def test_loki_windows_are_contiguous(self):
        services = Services()
        self.run_check(w.check_certificates, services)
        calls = [(params["start"], params["end"], headers) for url, params, headers in services.calls if url.startswith(CONFIG["loki_url"])]
        self.assertEqual(calls[0][1], NOW)
        self.assertGreater(NOW - calls[-1][0], 90 * w.DAY)
        for newer, older in zip(calls, calls[1:]):
            self.assertEqual(newer[0], older[1])
        self.assertTrue(all(headers == {"X-Scope-OrgID": "broker-host"} for _, _, headers in calls))

    def test_malformed_certificate_reply(self):
        for page in ({"code": "rate_limited"}, [{"id": "1"}]):
            with self.subTest(page=page), self.assertRaises(w.WatchError):
                self.ct(page)


class MainTest(unittest.TestCase):
    def run_main(self, directory, services):
        path = os.path.join(directory, "config.json")
        with open(path, "w") as handle:
            json.dump(CONFIG, handle)
        with mock.patch.object(w, "fetch", services), contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
            return w.main(path, directory)

    def test_one_failure_keeps_the_other_result(self):
        with tempfile.TemporaryDirectory() as directory:
            services = Services()
            services.dns["A"] = 2
            self.assertEqual(self.run_main(directory, services), 1)
            with open(os.path.join(directory, "broker-cert-watch-dns.prom")) as handle:
                self.assertEqual(handle.read(), 'broker_cert_watch_last_success_timestamp_seconds{check="dns"} 0\n')
            self.assertEqual(self.run_main(directory, Services()), 0)
            with open(os.path.join(directory, "broker-cert-watch-dns.prom")) as handle:
                content = handle.read()
            self.assertIn('broker_dns_record_ok{name="broker.example.com",type="A"} 1\n', content)
            self.assertIn('broker_cert_watch_last_success_timestamp_seconds{check="dns"}', content)
            services.dns["A"] = 2
            services.pages = [[]]
            self.assertEqual(self.run_main(directory, services), 1)
            with open(os.path.join(directory, "broker-cert-watch-dns.prom")) as handle:
                self.assertEqual(handle.read(), content)
            self.assertEqual(os.stat(os.path.join(directory, "broker-cert-watch-dns.prom")).st_mode & 0o777, 0o644)


if __name__ == "__main__":
    unittest.main()
