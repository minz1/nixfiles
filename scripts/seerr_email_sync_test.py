import contextlib
import http.server
import io
import json
import os
import tempfile
import threading
import unittest
from unittest import mock

import seerr_email_sync as s

GROUP = "cn=jellyfin-users,ou=groups,dc=x"
API_KEY = "test-api-key"


def entry(cn, mail, groups=(GROUP,)):
    attrs = {"cn": [cn], "memberOf": list(groups)}
    return attrs if mail is None else dict(attrs, mail=[mail])


class FakeSeerr(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def handle_any(self):
        srv = self.server
        if self.headers.get("X-Api-Key") != API_KEY:
            return self.reply(403, {})
        path = self.path.split("?")[0]
        if path == "/api/v1/user":
            query = dict(p.split("=") for p in self.path.split("?")[1].split("&"))
            skip = int(query["skip"])
            users = [dict(u) for u in srv.users]
            return self.reply(200, {"pageInfo": {"results": len(users)}, "results": users[skip:skip + srv.page]})
        uid = int(path.split("/")[4])
        user = next(u for u in srv.users if u["id"] == uid)
        if self.command == "GET":
            return self.reply(200, dict(srv.settings.get(uid, {}), email=user["email"]))
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        srv.posts.append((uid, self.headers.get("X-API-User"), body))
        if uid in srv.broken:
            return self.reply(400, {"message": "request/body/locale must be string"})
        if any(u["email"] == body["email"].lower() and u["id"] != uid for u in srv.users):
            return self.reply(400, {"message": "INVALID_EMAIL"})
        user["email"] = body["email"].lower()
        return self.reply(200, {"email": user["email"]})

    do_GET = do_POST = handle_any


class SyncTests(unittest.TestCase):
    def setUp(self):
        self.srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), FakeSeerr)
        self.srv.page = 200
        self.srv.posts = []
        self.srv.broken = set()
        self.srv.settings = {}
        self.srv.users = [
            {"id": 1, "userType": 3, "jellyfinUsername": "admin", "email": "owner@example.com"},
            {"id": 2, "userType": 3, "jellyfinUsername": "Alice", "email": "alice"},
        ]
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.addCleanup(self.srv.server_close)
        self.addCleanup(self.srv.shutdown)
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def user(self, uid, name, email=None, kind=3):
        self.srv.users.append({"id": uid, "userType": kind, "jellyfinUsername": name, "email": email or (name or "x").lower()})

    def run_main(self, entries):
        password = os.path.join(self.tmp.name, "password")
        settings = os.path.join(self.tmp.name, "settings.json")
        with open(password, "w") as fh:
            fh.write("test-bind-password\n")
        with open(settings, "w") as fh:
            json.dump({"main": {"apiKey": API_KEY}}, fh)
        env = {
            "LDAP_PASSWORD_FILE": password, "SEERR_SETTINGS_FILE": settings, "LDAP_HOST": "ldap.test", "LDAP_PORT": "6636",
            "LDAP_CA_FILE": "ca", "LDAP_BIND_DN": "cn=b", "LDAP_BASE_DN": "ou=users", "LDAP_GROUP_DN": GROUP,
            "SEERR_URL": "http://127.0.0.1:%d" % self.srv.server_port,
        }
        out = io.StringIO()
        with mock.patch.object(s, "read_directory", return_value=entries) as rd, contextlib.redirect_stdout(out):
            rc = s.main(env)
        self.assertEqual(rd.call_args.args[4], "test-bind-password")
        text = out.getvalue()
        for secret in ("@", "test-bind-password", API_KEY):
            self.assertNotIn(secret, text)
        return rc, text

    def email(self, uid):
        return next(u["email"] for u in self.srv.users if u["id"] == uid)

    def test_updates_then_idempotent(self):
        self.srv.settings[2] = {"username": None, "locale": "en", "movieQuotaLimit": 5, "tvQuotaDays": 3}
        rc, out = self.run_main([entry("Alice", "Alice@Example.com")])
        self.assertEqual(rc, 0)
        self.assertIn("updated=1", out)
        self.assertEqual(self.srv.posts, [(2, "2", {"username": None, "locale": "en", "movieQuotaLimit": 5, "tvQuotaDays": 3, "email": "Alice@Example.com"})])
        rc, out = self.run_main([entry("Alice", "Alice@Example.com")])
        self.assertEqual(rc, 0)
        self.assertIn("updated=0 unchanged=1", out)
        self.assertEqual(len(self.srv.posts), 1)

    def test_changed_address_followed(self):
        self.srv.users[1]["email"] = "old@example.com"
        self.run_main([entry("Alice", "new@example.com")])
        self.assertEqual(self.email(2), "new@example.com")

    def test_owner_and_other_types_untouched(self):
        self.user(3, "Local", kind=2)
        self.user(4, None, kind=1)
        self.run_main([entry("admin", "x@example.com"), entry("Local", "l@example.com"), entry("Zed", "z@example.com")])
        self.assertEqual(self.srv.posts, [])

    def test_case_and_unicode_matching(self):
        self.user(3, "Elia\u0301n")
        self.run_main([entry("aLICE", "a@example.com"), entry("Eli\u00e1n", "e@example.com")])
        self.assertEqual((self.email(2), self.email(3)), ("a@example.com", "e@example.com"))

    def test_ambiguous_name_skipped_exact_preferred(self):
        self.user(3, "BOB")
        self.run_main([entry("alice", "a1@example.com"), entry("ALICE", "a2@example.com"), entry("bob", "b1@example.com"), entry("BOB", "b2@example.com")])
        self.assertEqual((self.email(2), self.email(3)), ("alice", "b2@example.com"))

    def test_exact_user_without_usable_mail_never_takes_a_case_variant(self):
        for mail in (None, "", "alice"):
            with self.subTest(mail=mail):
                entries = [entry("Alice", mail), entry("alice", "other@example.com")]
                people = s.directory(entries, GROUP)
                self.assertIsNone(s.find_mail(people, "Alice"))
                self.assertEqual(s.find_mail(people, "alice"), "other@example.com")
                self.assertIsNone(s.find_mail(people, "ALICE"))
                rc, out = self.run_main(entries)
                self.assertEqual(rc, 0)
                self.assertIn("unmatched=1", out)
                self.assertEqual((self.email(2), self.srv.posts), ("alice", []))

    def test_duplicate_exact_names_are_ambiguous(self):
        people = s.directory([entry("Alice", "a1@example.com"), entry("Alice", "a2@example.com")], GROUP)
        self.assertIsNone(s.find_mail(people, "Alice"))

    def test_single_case_variant_without_mail(self):
        self.assertIsNone(s.find_mail(s.directory([entry("alice", None)], GROUP), "Alice"))

    def test_search_returns_members_without_mail(self):
        with mock.patch.object(s.ldap3, "Tls"), mock.patch.object(s.ldap3, "Server"), mock.patch.object(s.ldap3, "Connection") as conn:
            search = conn.return_value.__enter__.return_value
            search.response = []
            s.read_directory("ldap.test", 6636, "ca", "cn=b", "p", "ou=users")
        self.assertEqual(search.search.call_args.args[1], "(cn=*)")

    def test_no_usable_address_at_all_fails(self):
        rc, _ = self.run_main([entry("Alice", None)])
        self.assertEqual(rc, 1)
        self.assertEqual(self.srv.posts, [])

    def test_non_member_and_bad_mail_ignored(self):
        self.user(3, "Carol")
        rc, out = self.run_main([entry("Alice", "a@example.com", groups=["cn=other,ou=groups,dc=x"]), entry("Carol", "carol"), entry("Dan", "d@example.com")])
        self.assertEqual(rc, 0)
        self.assertIn("unmatched=2", out)
        self.assertEqual(self.srv.posts, [])

    def test_non_member_exact_match_blocks_case_variant_fallback(self):
        entries = [entry("Alice", "a@example.com", groups=["cn=other,ou=groups,dc=x"]), entry("alice", "other@example.com")]
        people = s.directory(entries, GROUP)
        self.assertIsNone(s.find_mail(people, "Alice"))
        self.assertEqual(s.find_mail(people, "alice"), "other@example.com")
        self.assertIsNone(s.find_mail(people, "ALICE"))
        rc, out = self.run_main(entries)
        self.assertEqual(rc, 0)
        self.assertIn("unmatched=1", out)
        self.assertEqual((self.email(2), self.srv.posts), ("alice", []))

    def test_conflict_is_not_a_failure(self):
        rc, out = self.run_main([entry("Alice", "owner@example.com")])
        self.assertEqual(rc, 0)
        self.assertIn("conflict=1", out)
        self.assertEqual(self.email(2), "alice")

    def test_failed_update_continues_and_fails(self):
        self.user(3, "Bob")
        self.srv.broken.add(2)
        rc, out = self.run_main([entry("Alice", "a@example.com"), entry("Bob", "b@example.com")])
        self.assertEqual(rc, 1)
        self.assertIn("updated=1", out)
        self.assertIn("failed=1", out)
        self.assertEqual(self.email(3), "b@example.com")

    def test_paging(self):
        self.srv.page = 1
        self.user(3, "Bob")
        self.run_main([entry("Alice", "a@example.com"), entry("Bob", "b@example.com")])
        self.assertEqual((self.email(2), self.email(3)), ("a@example.com", "b@example.com"))

    def test_empty_directory_fails(self):
        rc, _ = self.run_main([])
        self.assertEqual(rc, 1)
        self.assertEqual(self.srv.posts, [])


if __name__ == "__main__":
    unittest.main()
