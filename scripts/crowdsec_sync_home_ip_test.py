import contextlib
import io
import json
import os
import tempfile
import unittest
from unittest import mock

import crowdsec_sync_home_ip as c

HOME = "aG9tZQ="
OTHER = "b3RoZXI="
OLD = "104.13.214.179"
NEW = "8.8.4.4"


class ParseEndpointTest(unittest.TestCase):
    def test_accepts_global_addresses(self):
        for endpoint, address in (
            ("104.13.214.179:46991", "104.13.214.179"),
            ("104.13.214.179:1", "104.13.214.179"),
            ("104.13.214.179:65535", "104.13.214.179"),
            ("[2600:1700::1]:51820", "2600:1700::1"),
        ):
            with self.subTest(endpoint=endpoint):
                self.assertEqual(str(c.parse_endpoint(endpoint)), address)

    def test_rejects_everything_else(self):
        for endpoint in (
            "",
            "garbage",
            "104.13.214.179",
            "104.13.214.179:",
            "104.13.214.179:port",
            "104.13.214.179:0",
            "104.13.214.179:65536",
            "104.13.214.179:-1",
            "104.13.214.179/8:51820",
            "0104.13.214.179:51820",
            "[104.13.214.179]:51820",
            "2600:1700::1:51820",
            "[2600:1700::1]",
            "[2600:1700::1]:0",
            "[2600:1700::1]:65536",
            "[2600:1700::1:51820",
            "[2600:1700::1%eth0]:51820",
            "[2600:1700::1%1]:51820",
            "0.0.0.0:51820",
            "10.8.0.5:51820",
            "100.64.0.1:51820",
            "127.0.0.1:51820",
            "169.254.1.1:51820",
            "192.168.0.5:51820",
            "224.0.1.1:51820",
            "255.255.255.255:51820",
            "[::]:51820",
            "[::1]:51820",
            "[fd00::1]:51820",
            "[fe80::1%eth0]:51820",
            "[ff0e::1]:51820",
            "[4000::1]:51820",
            "--help:51820",
        ):
            with self.subTest(endpoint=endpoint), self.assertRaises(c.SyncError):
                c.parse_endpoint(endpoint)


class FindAddressTest(unittest.TestCase):
    def test_picks_the_home_peer(self):
        endpoints = "%s\t8.8.8.8:1\n%s\t104.13.214.179:2\n" % (OTHER, HOME)
        self.assertEqual(str(c.find_address(endpoints, HOME)), "104.13.214.179")

    def test_no_handshake(self):
        self.assertIsNone(c.find_address("%s\t(none)\n" % HOME, HOME))

    def test_missing_peer(self):
        for endpoints in ("", "%s\t8.8.8.8:1\n" % OTHER):
            with self.subTest(endpoints=endpoints), self.assertRaises(c.SyncError):
                c.find_address(endpoints, HOME)


class FakeCscli:
    def __init__(self):
        self.lists = {"someone-elses": ["1.1.1.1"]}
        self.banned = set()
        self.calls = []
        self.fail = None
        self.silent_add = False
        self.garbage = None

    def __call__(self, name, *args):
        assert name == "cscli"
        action = " ".join(args[:2])
        self.calls.append(action)
        if action == self.fail:
            raise c.SyncError("%s failed" % action)
        if action == self.garbage:
            return "null"
        return getattr(self, "%s_%s" % args[:2])(*args[2:])

    def allowlists_list(self, *flags):
        assert flags == ("-o", "json")
        return json.dumps([{"name": name, "items": []} for name in self.lists])

    def allowlists_create(self, name, flag, description):
        assert flag == "-d" and description and name not in self.lists
        self.lists[name] = []
        return ""

    def allowlists_inspect(self, name, *flags):
        assert flags == ("-o", "json")
        return json.dumps({"name": name, "items": [{"value": value} for value in self.lists[name]]})

    def allowlists_add(self, name, value, flag, comment):
        assert flag == "-d" and comment and value not in self.lists[name]
        if not self.silent_add:
            self.lists[name].append(value)
        return ""

    def allowlists_remove(self, name, *values):
        for value in values:
            self.lists[name].remove(value)
        return ""

    def decisions_delete(self, flag, address):
        assert flag == "--ip"
        self.banned.discard(address)
        return ""


READS = ["allowlists list", "allowlists inspect"]
CLEAR = "decisions delete"


class SyncTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = os.path.join(tmp.name, "endpoints")
        self.cscli = FakeCscli()

    def sync(self, endpoint):
        self.cscli.calls.clear()
        with open(self.path, "w", encoding="utf-8") as fh:
            fh.write("%s\t8.8.8.8:1\n%s\t%s\n" % (OTHER, HOME, endpoint))
        with (
            mock.patch.object(c, "run", self.cscli),
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(io.StringIO()),
        ):
            return c.main([self.path, HOME, "cscli"])

    def assert_values(self, *values):
        self.assertEqual(self.cscli.lists, {"someone-elses": ["1.1.1.1"], c.ALLOWLIST: list(values)})

    def test_first_run_creates_the_allowlist(self):
        self.cscli.banned = {OLD, NEW}
        self.assertEqual(self.sync(OLD + ":46991"), 0)
        self.assert_values(OLD)
        self.assertEqual(self.cscli.banned, {NEW})
        self.assertEqual(
            self.cscli.calls,
            ["allowlists list", "allowlists create", "allowlists inspect", "allowlists add", "allowlists inspect", CLEAR],
        )

    def test_unchanged_address_changes_nothing(self):
        self.sync(OLD + ":46991")
        self.assertEqual(self.sync(OLD + ":1024"), 0)
        self.assert_values(OLD)
        self.assertEqual(self.cscli.calls, READS + [CLEAR])

    def test_a_ban_that_outlived_the_add_is_cleared(self):
        self.sync(OLD + ":46991")
        self.cscli.banned = {OLD}
        self.assertEqual(self.sync(OLD + ":46991"), 0)
        self.assertEqual(self.cscli.banned, set())

    def test_new_address_is_added_before_the_old_one_is_removed(self):
        self.sync(OLD + ":46991")
        self.assertEqual(self.sync("[2600:1700::1]:51820"), 0)
        self.assert_values("2600:1700::1")
        self.assertEqual(
            self.cscli.calls,
            READS + ["allowlists add", "allowlists inspect", CLEAR, "allowlists remove"],
        )

    def test_every_stale_value_is_removed(self):
        self.cscli.lists[c.ALLOWLIST] = ["0.0.0.0/0", OLD, NEW]
        self.assertEqual(self.sync(NEW + ":1"), 0)
        self.assert_values(NEW)
        self.assertEqual(self.cscli.calls, READS + [CLEAR, "allowlists remove"])

    def test_no_handshake_preserves_the_allowlist(self):
        self.assertEqual(self.sync("(none)"), 0)
        self.assertNotIn(c.ALLOWLIST, self.cscli.lists)
        self.assertEqual(self.cscli.calls, [])
        self.sync(OLD + ":46991")
        self.assertEqual(self.sync("(none)"), 0)
        self.assert_values(OLD)
        self.assertEqual(self.cscli.calls, [])

    def test_bad_endpoint_preserves_the_allowlist(self):
        self.sync(OLD + ":46991")
        for endpoint in ("192.168.0.5:51820", NEW + ":0", NEW + ":65536", "[2600:1700::1%eth0]:51820"):
            with self.subTest(endpoint=endpoint):
                self.assertEqual(self.sync(endpoint), 1)
                self.assert_values(OLD)
                self.assertEqual(self.cscli.calls, [])

    def test_missing_endpoints_file_fails(self):
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(c.main([self.path, HOME, "cscli"]), 1)

    def test_every_cscli_failure_is_reported_and_retried(self):
        for action in (
            "allowlists list",
            "allowlists create",
            "allowlists inspect",
            "allowlists add",
            CLEAR,
            "allowlists remove",
        ):
            with self.subTest(action=action):
                self.cscli = FakeCscli()
                if action != "allowlists create":
                    self.sync(OLD + ":46991")
                self.cscli.banned = {NEW}
                self.cscli.fail = action
                self.assertEqual(self.sync(NEW + ":1"), 1)
                self.assertEqual(self.cscli.calls[-1], action)
                if action != "allowlists create":
                    self.assertIn(OLD, self.cscli.lists[c.ALLOWLIST])
                self.cscli.fail = None
                self.assertEqual(self.sync(NEW + ":1"), 0)
                self.assert_values(NEW)
                self.assertEqual(self.cscli.banned, set())

    def test_add_that_does_not_stick_keeps_the_old_address(self):
        self.sync(OLD + ":46991")
        self.cscli.silent_add = True
        self.assertEqual(self.sync(NEW + ":1"), 1)
        self.assert_values(OLD)
        self.cscli.silent_add = False
        self.assertEqual(self.sync(NEW + ":1"), 0)
        self.assert_values(NEW)

    def test_unexpected_inspect_output_fails(self):
        self.sync(OLD + ":46991")
        self.cscli.garbage = "allowlists inspect"
        self.assertEqual(self.sync(NEW + ":1"), 1)
        self.assert_values(OLD)


class RunTest(unittest.TestCase):
    def test_returns_stdout(self):
        self.assertEqual(c.run("echo", "hi"), "hi\n")

    def test_failures_become_sync_errors(self):
        for command in (("false",), ("/nonexistent/cscli",)):
            with self.subTest(command=command), self.assertRaises(c.SyncError):
                c.run(*command)


if __name__ == "__main__":
    unittest.main()
