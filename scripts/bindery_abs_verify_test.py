import contextlib
import datetime
import io
import json
import os
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import bindery_abs_verify as v

T0 = datetime.datetime(2026, 12, 1, 12, 0, tzinfo=datetime.timezone.utc)


class Clock:
    def __init__(self, t=T0):
        self.t = t

    def __call__(self):
        return self.t


class FakeAbs:
    def __init__(self):
        self.calls = []
        self.libraries = []
        self.items = {}
        self.login_status = 200
        self.fail = {}
        self.total_shift = {}
        self.page_size = None
        self.hook = None
        self.password_seen = None

    def handle(self, method, path, query, body):
        self.calls.append((method, path, body))
        if self.hook:
            self.hook(method, path)
        for prefix, status in self.fail.items():
            if path.startswith(prefix):
                return status, {}
        if path == "/login":
            self.password_seen = (body or {}).get("password")
            if self.login_status != 200:
                return self.login_status, {}
            return 200, {"user": {"accessToken": "tok-123"}}
        if path == "/api/libraries":
            return 200, {"libraries": self.libraries}
        if path.startswith("/api/libraries/") and path.endswith("/items"):
            lid = path.split("/")[3]
            items = self.items.get(lid, [])
            limit = self.page_size or int(query.get("limit", ["200"])[0])
            page = int(query.get("page", ["0"])[0])
            total = len(items) + self.total_shift.get(page, 0)
            return 200, {"results": items[page * limit:(page + 1) * limit], "total": total}
        if path == "/api/watcher/update" or (path.startswith("/api/libraries/") and path.endswith("/scan")):
            return 200, None
        return 404, {}


def serve(world):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def dispatch(self, method):
            parsed = urllib.parse.urlparse(self.path)
            length = int(self.headers.get("Content-Length") or 0)
            raw = self.rfile.read(length) if length else b""
            body = json.loads(raw) if raw else None
            status, data = world.handle(method, parsed.path, urllib.parse.parse_qs(parsed.query), body)
            payload = json.dumps(data).encode() if data is not None else b""
            self.send_response(status)
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def do_GET(self):
            self.dispatch("GET")

        def do_POST(self):
            self.dispatch("POST")

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
    thread.start()
    return server


def item(path, title, numAudio=0, ebook="", missing=False, invalid=False, subtitle=None, series=None, author="Author A"):
    meta = {"title": title, "authorName": author}
    if subtitle:
        meta["subtitle"] = subtitle
    if series:
        meta["seriesName"] = series
    return {"id": "li-" + title, "path": path, "isMissing": missing, "isInvalid": invalid,
            "media": {"metadata": meta, "numAudioFiles": numAudio, "ebookFormat": ebook or None}}


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.books = os.path.join(self.tmp, "books")
        self.state = os.path.join(self.tmp, "state")
        os.makedirs(self.state)
        self.ebooks = os.path.join(self.books, "ebooks")
        self.audio = os.path.join(self.books, "audiobooks")
        os.makedirs(self.ebooks)
        os.makedirs(self.audio)
        self.ready = os.path.join(self.tmp, "ready")
        open(self.ready, "w").close()
        self.pw = os.path.join(self.tmp, "pw")
        with open(self.pw, "w") as fh:
            fh.write("s3cret-PW\n")
        self.world = FakeAbs()
        self.world.libraries = [
            {"id": "lib-e", "folders": [{"fullPath": self.ebooks}]},
            {"id": "lib-a", "folders": [{"fullPath": self.audio}]},
        ]
        self.server = serve(self.world)
        self.env = {
            "MODE": "enforce",
            "ABS_URL": "http://127.0.0.1:%d" % self.server.server_address[1],
            "PASSWORD_FILE": self.pw,
            "READY_FILE": self.ready,
            "STATE_DIR": self.state,
            "BOOKS_ROOT": self.books,
            "HTTP_TIMEOUT": "5",
        }
        self.clock = Clock()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        shutil.rmtree(self.tmp)

    def book(self, root, rel, name, data=b"x"):
        d = os.path.join(root, rel)
        os.makedirs(d, exist_ok=True)
        p = os.path.join(d, name)
        with open(p, "wb") as fh:
            fh.write(data)
        return d

    def run_verifier(self, mode=None):
        env = dict(self.env)
        if mode:
            env["MODE"] = mode
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = v.Verifier(env, clock=self.clock).run()
        return rc, out.getvalue()

    def status(self):
        with open(os.path.join(self.state, "run_status.json")) as fh:
            return json.load(fh)

    def inventory(self):
        with open(os.path.join(self.state, "inventory.json")) as fh:
            return json.load(fh)

    def inv_bytes(self):
        with open(os.path.join(self.state, "inventory.json"), "rb") as fh:
            return fh.read()

    def mode_of(self, name):
        return stat.S_IMODE(os.stat(os.path.join(self.state, name)).st_mode)

    def posts(self, suffix):
        return [c for c in self.world.calls if c[0] == "POST" and c[1].endswith(suffix)]


class SuccessTests(Base):
    def test_success_writes_inventory_then_status(self):
        e = self.book(self.ebooks, "Author A/Book One", "one.epub")
        a = self.book(self.audio, "Author A/Book Two", "two.m4b")
        self.world.items = {
            "lib-e": [item(e, "Book One", ebook="epub", subtitle="A Tale", series="Saga #1")],
            "lib-a": [item(a, "Book Two", numAudio=3)],
        }
        order = []
        real = v.atomic_write

        def spy(path, data, mode):
            order.append((os.path.basename(path), data.get("errorClass"), data.get("ok")))
            real(path, data, mode)

        v.atomic_write = spy
        try:
            rc, out = self.run_verifier()
        finally:
            v.atomic_write = real
        self.assertEqual(rc, 0)
        self.assertEqual(order[0], ("run_status.json", "in_progress", False))
        self.assertEqual(order[1][0], "inventory.json")
        self.assertEqual(order[2], ("run_status.json", None, True))
        inv = self.inventory()
        st = self.status()
        self.assertEqual(inv["generation"], 1)
        self.assertEqual(st["generation"], 1)
        self.assertTrue(st["ok"])
        self.assertIsNotNone(st["finishedAt"])
        self.assertEqual(self.mode_of("inventory.json"), 0o640)
        self.assertEqual(self.mode_of("run_status.json"), 0o640)
        self.assertEqual(inv["paths"][e]["state"], "indexed")
        self.assertEqual(inv["paths"][a]["state"], "indexed")
        ei = inv["paths"][e]["item"]
        self.assertEqual(ei["subtitle"], "A Tale")
        self.assertEqual(ei["seriesName"], "Saga #1")
        self.assertEqual(ei["title"], "Book One")
        ai = inv["paths"][a]["item"]
        self.assertNotIn("subtitle", ai)
        self.assertNotIn("seriesName", ai)
        self.assertEqual(ai["numAudioFiles"], 3)
        self.assertEqual(ai["authorName"], "Author A")
        self.assertNotIn("s3cret", out)
        self.assertEqual(self.world.password_seen, "s3cret-PW")

    def test_marker_precedes_every_request(self):
        self.book(self.ebooks, "A/B", "b.epub")
        with open(os.path.join(self.state, "inventory.json"), "w") as fh:
            json.dump({"schema": 1, "generation": 4, "ok": True, "paths": {}, "libraries": {}}, fh)
        seen = []

        def hook(method, path):
            if not seen:
                seen.append(self.status())

        self.world.hook = hook
        rc, _ = self.run_verifier()
        self.assertEqual(rc, 0)
        self.assertEqual(seen[0]["errorClass"], "in_progress")
        self.assertIsNone(seen[0]["finishedAt"])
        self.assertFalse(seen[0]["ok"])
        self.assertEqual(seen[0]["generation"], 4)
        self.assertEqual(self.inventory()["generation"], 5)

    def test_marker_null_generation_without_inventory(self):
        seen = []
        self.world.hook = lambda m, p: seen or seen.append(self.status())
        self.run_verifier()
        self.assertIsNone(seen[0]["generation"])

    def test_cover_only_and_empty_files_ignored(self):
        self.book(self.ebooks, "A/Cover Only", "cover.jpg")
        self.book(self.ebooks, "A/Empty", "empty.epub", data=b"")
        self.book(self.audio, "A/WrongExt", "notes.txt")
        rc, _ = self.run_verifier()
        self.assertEqual(rc, 0)
        self.assertEqual(self.inventory()["paths"], {})

    def test_symlink_escape_rejected(self):
        outside = os.path.join(self.tmp, "outside")
        os.makedirs(outside)
        with open(os.path.join(outside, "evil.epub"), "wb") as fh:
            fh.write(b"x")
        d = os.path.join(self.ebooks, "A", "Link")
        os.makedirs(d)
        os.symlink(os.path.join(outside, "evil.epub"), os.path.join(d, "evil.epub"))
        os.symlink(outside, os.path.join(self.ebooks, "A", "DirLink"))
        rc, _ = self.run_verifier()
        self.assertEqual(rc, 0)
        self.assertEqual(self.inventory()["paths"], {})

    def test_paging_across_pages(self):
        dirs = [self.book(self.ebooks, "A/B%d" % i, "b.epub") for i in range(5)]
        self.world.items = {"lib-e": [item(d, os.path.basename(d), ebook="epub") for d in dirs]}
        self.world.page_size = 2
        rc, _ = self.run_verifier()
        self.assertEqual(rc, 0)
        self.assertTrue(all(self.inventory()["paths"][d]["state"] == "indexed" for d in dirs))


class FailureTests(Base):
    def seed(self):
        d = self.book(self.ebooks, "A/B", "b.epub")
        self.world.items = {"lib-e": [item(d, "B", ebook="epub")]}
        self.assertEqual(self.run_verifier()[0], 0)
        self.clock.t += datetime.timedelta(minutes=30)
        return self.inv_bytes()

    def check_failure(self, cls):
        before = self.seed()
        rc, out = self.run_verifier()
        self.assertEqual(rc, 1)
        self.assertEqual(self.inv_bytes(), before)
        st = self.status()
        self.assertFalse(st["ok"])
        self.assertEqual(st["errorClass"], cls)
        self.assertEqual(st["generation"], 1)
        self.assertIsNotNone(st["finishedAt"])
        self.assertEqual(self.mode_of("run_status.json"), 0o640)
        self.assertIn("class=" + cls, out)

    def test_login_401(self):
        self.world.login_status = 200
        before = self.seed()
        self.world.login_status = 401
        rc, _ = self.run_verifier()
        self.assertEqual(rc, 1)
        self.assertEqual(self.inv_bytes(), before)
        self.assertEqual(self.status()["errorClass"], "login_401")

    def test_http_5xx(self):
        before = self.seed()
        self.world.fail = {"/api/libraries/lib-e/items": 503}
        rc, _ = self.run_verifier()
        self.assertEqual(rc, 1)
        self.assertEqual(self.inv_bytes(), before)
        self.assertEqual(self.status()["errorClass"], "http_5xx")
        self.assertEqual(self.status()["generation"], 1)

    def test_paging_error(self):
        dirs = [self.book(self.ebooks, "A/B%d" % i, "b.epub") for i in range(3)]
        self.world.items = {"lib-e": [item(d, os.path.basename(d), ebook="epub") for d in dirs]}
        self.assertEqual(self.run_verifier()[0], 0)
        before = self.inv_bytes()
        self.world.page_size = 2
        self.world.total_shift = {1: 1}
        rc, _ = self.run_verifier()
        self.assertEqual(rc, 1)
        self.assertEqual(self.inv_bytes(), before)
        self.assertEqual(self.status()["errorClass"], "paging")

    def test_exception(self):
        before = self.seed()
        real = v.Verifier.verify

        def boom(self, *a):
            raise RuntimeError("boom")

        v.Verifier.verify = boom
        try:
            rc, out = self.run_verifier()
        finally:
            v.Verifier.verify = real
        self.assertEqual(rc, 1)
        self.assertEqual(self.inv_bytes(), before)
        self.assertEqual(self.status()["errorClass"], "exception")
        self.assertNotIn("boom", out)

    def test_network(self):
        before = self.seed()
        self.env["ABS_URL"] = "http://127.0.0.1:1"
        rc, _ = self.run_verifier()
        self.assertEqual(rc, 1)
        self.assertEqual(self.inv_bytes(), before)
        self.assertEqual(self.status()["errorClass"], "network")

    def test_not_ready_skip(self):
        before = self.seed()
        os.unlink(self.ready)
        calls = len(self.world.calls)
        rc, out = self.run_verifier()
        self.assertEqual(rc, 0)
        self.assertEqual(len(self.world.calls), calls)
        self.assertEqual(self.inv_bytes(), before)
        st = self.status()
        self.assertEqual(st["errorClass"], "abs_not_ready")
        self.assertFalse(st["ok"])
        self.assertIsNotNone(st["finishedAt"])
        self.assertEqual(st["generation"], 1)
        self.assertIn("skipped", out)


class NudgeTests(Base):
    def test_nudges_and_scan_rate_limit(self):
        d1 = self.book(self.audio, "A/Missing", "a.m4b")
        d2 = self.book(self.audio, "A/Invalid", "b.mp3")
        d3 = self.book(self.audio, "A/Wrong", "c.m4b")
        d4 = self.book(self.audio, "A/Unindexed", "d.m4b")
        self.world.items = {"lib-a": [
            item(d1, "Missing", numAudio=1, missing=True),
            item(d2, "Invalid", numAudio=1, invalid=True),
            item(d3, "Wrong", ebook="epub"),
        ]}
        self.run_verifier()
        inv = self.inventory()
        self.assertEqual({p: inv["paths"][p]["state"] for p in (d1, d2, d3, d4)},
                         {d1: "missing", d2: "invalid", d3: "wrong_format", d4: "unindexed"})
        self.assertEqual(self.posts("/api/watcher/update"), [])
        self.clock.t += datetime.timedelta(minutes=16)
        self.run_verifier()
        nudges = self.posts("/api/watcher/update")
        self.assertEqual(len(nudges), 4)
        self.assertEqual({n[2]["path"] for n in nudges}, {os.path.join(d1, "a.m4b"), os.path.join(d2, "b.mp3"), os.path.join(d3, "c.m4b"), os.path.join(d4, "d.m4b")})
        self.assertTrue(all(n[2]["type"] == "add" and n[2]["libraryId"] == "lib-a" for n in nudges))
        self.assertEqual(self.posts("/scan"), [])
        self.clock.t += datetime.timedelta(minutes=46)
        self.run_verifier()
        self.assertEqual(len(self.posts("/scan")), 1)
        self.assertEqual(len(self.posts("/api/watcher/update")), 4)
        inv = self.inventory()
        self.assertTrue(all(inv["paths"][p]["scanTriggeredAt"] for p in (d1, d2, d3, d4)))
        d5 = self.book(self.audio, "A/Later", "e.m4b")
        for _ in range(4):
            self.clock.t += datetime.timedelta(minutes=30)
            self.run_verifier()
        self.assertEqual(len(self.posts("/scan")), 1)
        self.assertIsNotNone(self.inventory()["paths"][d5]["lastNudgeAt"])
        self.clock.t += datetime.timedelta(hours=4)
        self.run_verifier()
        self.assertEqual(len(self.posts("/scan")), 2)
        self.assertNotIn("force", self.posts("/scan")[0][1])

    def test_bookkeeping_carries_and_resets(self):
        d = self.book(self.ebooks, "A/B", "b.epub")
        self.run_verifier()
        first = self.inventory()["paths"][d]["firstUnindexedAt"]
        self.clock.t += datetime.timedelta(minutes=20)
        self.run_verifier()
        inv = self.inventory()
        self.assertEqual(inv["generation"], 2)
        self.assertEqual(inv["paths"][d]["firstUnindexedAt"], first)
        self.assertIsNotNone(inv["paths"][d]["lastNudgeAt"])
        self.world.items = {"lib-e": [item(d, "B", ebook="epub")]}
        self.clock.t += datetime.timedelta(minutes=20)
        self.run_verifier()
        inv = self.inventory()
        self.assertEqual(inv["paths"][d]["state"], "indexed")
        self.assertIsNone(inv["paths"][d]["firstUnindexedAt"])
        self.assertIsNone(inv["paths"][d]["lastNudgeAt"])

    def test_dry_run_only_logs(self):
        d = self.book(self.ebooks, "A/B", "b.epub")
        self.run_verifier("dry-run")
        self.clock.t += datetime.timedelta(minutes=20)
        rc, out = self.run_verifier("dry-run")
        self.assertEqual(rc, 0)
        self.assertIn("would nudge", out)
        self.assertEqual(self.posts("/api/watcher/update"), [])
        self.assertEqual(self.posts("/scan"), [])
        self.assertEqual(len(self.posts("/login")), 2)
        self.assertIsNone(self.inventory()["paths"][d]["lastNudgeAt"])
        self.assertTrue(self.status()["ok"])


class MultiDiscTests(Base):
    def discs(self, title):
        d = os.path.join(self.audio, "Author A", title)
        for disc in ("CD1", "Disc 2"):
            self.book(self.audio, os.path.join("Author A", title, disc), "01.mp3")
        return d

    def test_multi_disc_indexed_as_one_book(self):
        d = self.discs("Long Book")
        self.world.items = {"lib-a": [item(d, "Long Book", numAudio=2)]}
        self.run_verifier()
        inv = self.inventory()
        self.assertEqual(set(inv["paths"]), {d})
        self.assertEqual(inv["paths"][d]["state"], "indexed")
        self.assertEqual(inv["paths"][d]["item"]["title"], "Long Book")
        self.clock.t += datetime.timedelta(minutes=16)
        self.run_verifier()
        self.assertEqual(self.posts("/api/watcher/update"), [])

    def test_unindexed_multi_disc_nudged_once(self):
        d = self.discs("Fresh Book")
        self.run_verifier()
        inv = self.inventory()
        self.assertEqual(set(inv["paths"]), {d})
        self.assertEqual(inv["paths"][d]["state"], "unindexed")
        self.clock.t += datetime.timedelta(minutes=16)
        self.run_verifier()
        nudges = self.posts("/api/watcher/update")
        self.assertEqual([n[2]["path"] for n in nudges], [os.path.join(d, "CD1", "01.mp3")])

    def test_disc_symlinks_rejected(self):
        outside = os.path.join(self.tmp, "outside")
        os.makedirs(outside)
        with open(os.path.join(outside, "01.mp3"), "wb") as fh:
            fh.write(b"x")
        d = os.path.join(self.audio, "Author A", "Linked")
        os.makedirs(os.path.join(d, "CD1"))
        os.symlink(os.path.join(outside, "01.mp3"), os.path.join(d, "CD1", "01.mp3"))
        os.symlink(outside, os.path.join(d, "CD2"))
        self.world.items = {"lib-a": [item(d, "Linked", numAudio=2)]}
        rc, _ = self.run_verifier()
        self.assertEqual(rc, 0)
        self.assertEqual(self.inventory()["paths"], {})

    def test_non_disc_subdirs_stay_separate_without_item(self):
        a = self.book(self.audio, "Author A/Series/One", "1.m4b")
        b = self.book(self.audio, "Author A/Series/Two", "2.m4b")
        self.run_verifier()
        self.assertEqual(set(self.inventory()["paths"]), {a, b})


class KillTests(Base):
    def run_killed(self, kill_after):
        code = (
            "import os, signal, sys\n"
            "sys.path.insert(0, %r)\n"
            "import bindery_abs_verify as v\n"
            "real = v.atomic_write\n"
            "def hooked(path, data, mode):\n"
            "    real(path, data, mode)\n"
            "    if os.path.basename(path) == %r and (data.get('errorClass') == 'in_progress' or %r == 'inventory.json'):\n"
            "        os.kill(os.getpid(), signal.SIGKILL)\n"
            "v.atomic_write = hooked\n"
            "sys.exit(v.main())\n"
        ) % (os.path.dirname(os.path.abspath(v.__file__)), kill_after, kill_after)
        env = dict(os.environ)
        env.update(self.env)
        return subprocess.run([sys.executable, "-c", code], env=env, capture_output=True, timeout=60)

    def seed(self):
        d = self.book(self.ebooks, "A/B", "b.epub")
        self.world.items = {"lib-e": [item(d, "B", ebook="epub")]}
        self.assertEqual(self.run_verifier()[0], 0)
        return self.inv_bytes()

    def test_sigkill_after_marker(self):
        before = self.seed()
        calls = len(self.world.calls)
        proc = self.run_killed("run_status.json")
        self.assertEqual(proc.returncode, -signal.SIGKILL)
        st = self.status()
        self.assertEqual(st["errorClass"], "in_progress")
        self.assertIsNone(st["finishedAt"])
        self.assertFalse(st["ok"])
        self.assertEqual(st["generation"], 1)
        self.assertEqual(self.inv_bytes(), before)
        self.assertEqual(len(self.world.calls), calls)

    def test_sigkill_after_inventory(self):
        self.seed()
        proc = self.run_killed("inventory.json")
        self.assertEqual(proc.returncode, -signal.SIGKILL)
        st = self.status()
        self.assertEqual(st["errorClass"], "in_progress")
        self.assertEqual(st["generation"], 1)
        self.assertEqual(self.inventory()["generation"], 2)


if __name__ == "__main__":
    unittest.main()
