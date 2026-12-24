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
import time
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import bindery_abs_verify
import bindery_reconcile as r

T0 = datetime.datetime(2026, 12, 1, 12, 0, tzinfo=datetime.timezone.utc)
HEALTHY = {"indexers": [{"indexerId": 1, "enabled": True, "resultCount": 1}]}
SEGMENT = "segment numbers are not contiguous"
OK = {}
RATE_LIMITED = {"error": "search: indexer error 429: Indexer is disabled till 12/25/2026 1:59:40 AM due to recent failures."}
COOLING = {"skipped": True, "skipReason": "rate limited, retrying later"}
DISABLED = {"enabled": False, "skipped": True, "skipReason": "disabled"}
CATEGORIES = {"ebook": [7020, 7050], "audiobook": [3030]}


def leg(media, *outcomes, **extra):
    out = []
    for n, outcome in enumerate(outcomes, 1):
        entry = {"indexerId": n, "indexerName": "Indexer %d" % n, "enabled": True, "resultCount": 0, "durationMs": 5}
        if not outcome.get("skipped"):
            entry["categories"] = CATEGORIES[media]
        entry.update(outcome, **extra)
        out.append(entry)
    return out


def pool(answered, *bad, media="ebook"):
    return {"query": {"mediaType": media}, "indexers": leg(media, *[OK] * answered, *bad)}


def dual(ebook, audiobook):
    return {"query": {"mediaType": "both"}, "indexers": leg("ebook", *ebook) + leg("audiobook", *audiobook)}


def iso(t):
    return r.iso(t)


def read_bytes(path):
    with open(path, "rb") as fh:
        return fh.read()


class Clock:
    def __init__(self, t=T0):
        self.t = t

    def __call__(self):
        return self.t

    def advance(self, **kw):
        self.t += datetime.timedelta(**kw)


def res(guid, title, proto="usenet", indexer=1, size=100, approved=True, seeders=None, mediaType=None, pack=None):
    out = {"guid": guid, "title": title, "protocol": proto, "indexerId": indexer, "size": size, "approved": approved, "nzbUrl": "http://x/" + guid}
    if seeders is not None:
        out["seeders"] = seeders
    if mediaType is not None:
        out["mediaType"] = mediaType
    if pack:
        out["pack"] = pack
    return out


class World:
    def __init__(self, clock):
        self.clock = clock
        self.calls = []
        self.requests = []
        self.request_total_shift = []
        self.books = {}
        self.missing_books = set()
        self.history = {}
        self.queue = []
        self.partial = False
        self.author_books = {}
        self.settings = {}
        self.search = {}
        self.search_delay = 0
        self.search_hook = None
        self.grab_status = {}
        self.bulk = None
        self.runs = {}
        self.breaker = []
        self.repair_status = 200
        self.ntfy_status = 200
        self.ntfy_hook = None
        self.ntfy = []
        self.fail = {}
        self.queue_reads = 0
        self.queue_override = None
        self.next_id = 500

    def record(self, method, path, query, body):
        self.calls.append((method, path, query, body))

    def handle(self, method, path, query, body, headers):
        self.record(method, path, query, body)
        q = {k: v[0] for k, v in query.items()}
        for (m, prefix), status in list(self.fail.items()):
            if m == method and path.startswith(prefix):
                if callable(status):
                    out = status()
                    if out is not None:
                        return out
                else:
                    return status, {"error": "boom"}
        if path.startswith("/ntfy/"):
            if self.ntfy_hook:
                self.ntfy_hook()
            self.ntfy.append((path, headers.get("Title"), body))
            return self.ntfy_status, {}
        if path == "/api/repair/status":
            if self.repair_status != 200:
                return self.repair_status, {}
            return 200, {"enabled": True, "breaker": self.breaker}
        if not path.startswith("/api/v1"):
            return 404, {}
        p = path[len("/api/v1"):]
        if method == "GET" and p == "/requests/queue":
            items = [x for x in self.requests if x.get("status", "approved") == "approved"]
            limit, offset = int(q.get("limit", 50)), int(q.get("offset", 0))
            total = len(items)
            if self.request_total_shift and offset > 0:
                total += self.request_total_shift.pop(0)
            return 200, {"items": items[offset:offset + limit], "total": total, "limit": limit, "offset": offset}
        if method == "GET" and p == "/queue":
            self.queue_reads += 1
            if self.queue_override:
                out = self.queue_override(self.queue_reads)
                if out is not None:
                    return 200, out
            return 200, {"items": self.queue, "partial": self.partial}
        if method == "GET" and p.startswith("/book/"):
            bid = int(p.split("/")[2])
            if bid in self.missing_books or bid not in self.books:
                return 404, {"error": "book not found"}
            return 200, self.books[bid]
        if method == "GET" and p == "/book":
            items = self.author_books.get(int(q["authorId"]), [])
            limit, offset = int(q.get("limit", 50)), int(q.get("offset", 0))
            return 200, {"items": items[offset:offset + limit], "total": len(items), "limit": limit, "offset": offset}
        if method == "GET" and p == "/history":
            items = self.history.get(int(q["bookId"]), [])
            if q.get("eventType"):
                items = [e for e in items if e["eventType"] == q["eventType"]]
            return 200, {"items": items, "total": len(items)}
        if method == "GET" and p.startswith("/setting/"):
            key = p.split("/", 2)[2]
            if key not in self.settings:
                return 404, {"error": "not found"}
            return 200, {"key": key, "value": self.settings[key]}
        if method == "POST" and p.startswith("/book/") and p.endswith("/search"):
            bid = int(p.split("/")[2])
            if self.search_hook:
                self.search_hook()
            if self.search_delay:
                time.sleep(self.search_delay)
            out = self.search.get(bid, {"results": [], "debug": HEALTHY})
            if callable(out):
                out = out()
            if isinstance(out, tuple):
                return out
            return 200, out
        if method == "POST" and p == "/queue/grab":
            status = self.grab_status.get(body["guid"], 202)
            if status != 202:
                return status, {"error": "nope"}
            self.next_id += 1
            row = {"id": self.next_id, "guid": body["guid"], "title": body["title"], "size": body["size"], "indexerId": body["indexerId"],
                   "protocol": body["protocol"], "bookId": body["bookId"], "status": "grabbed", "addedAt": iso(self.clock()), "errorMessage": ""}
            self.queue.append(row)
            return 202, row
        if method == "POST" and p == "/wanted/bulk":
            out = self.bulk(body) if callable(self.bulk) else self.bulk
            if isinstance(out, tuple):
                return out
            return 200, out
        if method == "GET" and p.startswith("/search/runs/"):
            rid = p.split("/")[3]
            if rid not in self.runs:
                return 404, {"error": "search run not found"}
            return 200, self.runs[rid]
        if method == "DELETE" and p.startswith("/queue/"):
            qid = int(p.split("/")[2])
            self.queue = [x for x in self.queue if x["id"] != qid]
            return 200, {}
        if method == "POST" and p.endswith("/retry-import"):
            return 200, {}
        if method == "POST" and p.startswith("/history/") and p.endswith("/blocklist"):
            return 200, {}
        return 404, {}

    def posts(self, suffix):
        return [c for c in self.calls if c[0] == "POST" and c[1].endswith(suffix)]

    def calls_to(self, method, contains):
        return [c for c in self.calls if c[0] == method and contains in c[1]]


def serve(world):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def dispatch(self, method):
            parsed = urllib.parse.urlparse(self.path)
            length = int(self.headers.get("Content-Length") or 0)
            raw = self.rfile.read(length) if length else b""
            body = None
            if raw:
                try:
                    body = json.loads(raw)
                except ValueError:
                    body = raw.decode()
            status, data = world.handle(method, parsed.path, urllib.parse.parse_qs(parsed.query), body, self.headers)
            payload = json.dumps(data).encode() if data is not None else b""
            try:
                self.send_response(status)
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
            except OSError:
                pass

        def do_GET(self):
            self.dispatch("GET")

        def do_POST(self):
            self.dispatch("POST")

        def do_DELETE(self):
            self.dispatch("DELETE")

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()
    return server


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.books = os.path.join(self.tmp, "books")
        for d in ("ebooks", "audiobooks"):
            os.makedirs(os.path.join(self.books, d))
        self.state_dir = os.path.join(self.tmp, "state")
        self.verify_dir = os.path.join(self.tmp, "verify")
        os.makedirs(self.state_dir)
        os.makedirs(self.verify_dir)
        self.ready = os.path.join(self.tmp, "ready")
        open(self.ready, "w").close()
        for name, value in (("key", "API-KEY-SECRET"), ("tok", "DECYPHARR-SECRET"), ("ntfy", "NTFY-SECRET")):
            with open(os.path.join(self.tmp, name), "w") as fh:
                fh.write(value)
        self.clock = Clock()
        self.world = World(self.clock)
        self.server = serve(self.world)
        base = "http://127.0.0.1:%d" % self.server.server_address[1]
        self.env = {
            "MODE": "enforce",
            "BINDERY_URL": base,
            "API_KEY_FILE": os.path.join(self.tmp, "key"),
            "DECYPHARR_URL": base,
            "DECYPHARR_TOKEN_FILE": os.path.join(self.tmp, "tok"),
            "NTFY_URL": base + "/ntfy",
            "NTFY_TOPIC": "books-requests",
            "NTFY_USER": "bindery",
            "NTFY_PASSWORD_FILE": os.path.join(self.tmp, "ntfy"),
            "READY_FILE": self.ready,
            "STATE_DIR": self.state_dir,
            "VERIFY_DIR": self.verify_dir,
            "BOOKS_ROOT": self.books,
            "OWNER_REVIEW": "{}",
            "HTTP_TIMEOUT": "5",
            "SEARCH_TIMEOUT": "5",
            "NTFY_TIMEOUT": "5",
        }
        self.saved = {"BOOK_PAGE": r.BOOK_PAGE, "REQUEST_PAGE": r.REQUEST_PAGE}
        self.world.bulk = lambda body: {"results": {str(i): {"ok": True, "searchSkipped": "no_searcher"} for i in body["ids"]}}
        self.signal = signal.getsignal(signal.SIGTERM)

    def reset(self):
        self.tearDown()
        self.setUp()

    def tearDown(self):
        signal.signal(signal.SIGTERM, self.signal)
        r.BOOK_PAGE = self.saved["BOOK_PAGE"]
        r.REQUEST_PAGE = self.saved["REQUEST_PAGE"]
        self.server.shutdown()
        self.server.server_close()
        shutil.rmtree(self.tmp)

    def run_pass(self, mode=None, **env):
        e = dict(self.env)
        if mode:
            e["MODE"] = mode
        e.update(env)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = r.Reconciler(e, clock=self.clock).run()
        text = out.getvalue()
        for secret in ("API-KEY-SECRET", "DECYPHARR-SECRET", "NTFY-SECRET", "http://", "g-", "guid"):
            self.assertNotIn(secret, text)
        return rc, text

    def run_main(self):
        out = io.StringIO()
        saved = dict(os.environ)
        os.environ.update(self.env)
        try:
            with contextlib.redirect_stdout(out):
                rc = r.main()
        finally:
            os.environ.clear()
            os.environ.update(saved)
        return rc, out.getvalue()

    def state(self):
        with open(os.path.join(self.state_dir, "state.json")) as fh:
            return json.load(fh)

    def key(self, k):
        return self.state()["keys"][k]

    def request(self, rid, bid=None, kind="book", media="ebook", age_days=1, **extra):
        created = iso(self.clock() - datetime.timedelta(days=age_days))
        req = {"id": rid, "kind": kind, "status": "approved", "mediaType": media, "createdAt": created, "decidedAt": created, "title": "t", "authorName": "Author A"}
        if bid is not None:
            req["resultBookId"] = bid
        req.update(extra)
        self.world.requests.append(req)
        return req

    def book(self, bid, title="Book", media="ebook", author="Author A", files=(), monitored=True, status="wanted"):
        book = {"id": bid, "title": title, "mediaType": media, "monitored": monitored, "status": status,
                "author": {"id": 1, "authorName": author}, "bookFiles": []}
        for fmt, name in files:
            root = os.path.join(self.books, r.ROOT_DIRS[fmt])
            d = os.path.join(root, author, title)
            os.makedirs(d, exist_ok=True)
            p = os.path.join(d, name)
            with open(p, "wb") as fh:
                fh.write(b"data")
            book["bookFiles"].append({"id": len(book["bookFiles"]) + 1, "bookId": bid, "format": fmt, "path": p})
        self.world.books[bid] = book
        self.world.history.setdefault(bid, [])
        return book

    def book_dir(self, bid, fmt):
        return os.path.dirname(next(f["path"] for f in self.world.books[bid]["bookFiles"] if f["format"] == fmt))

    def abs(self, paths, generation=1, ok=True, finished=None, status_gen=None, inv_ok=True, schema=1):
        if finished is None:
            finished = self.clock() - datetime.timedelta(minutes=1)
        started = self.clock() - datetime.timedelta(minutes=2)
        with open(os.path.join(self.verify_dir, "inventory.json"), "w") as fh:
            json.dump({"schema": schema, "generation": generation, "ok": inv_ok, "libraries": {}, "paths": paths}, fh)
        status = {"schema": 1, "startedAt": iso(started), "finishedAt": iso(finished) if finished is not False else None, "ok": ok,
                  "generation": generation if status_gen is None else status_gen}
        with open(os.path.join(self.verify_dir, "run_status.json"), "w") as fh:
            json.dump(status, fh)

    def indexed(self, bid, fmt, title=None, author="Author A", subtitle=None, state="indexed", **extra):
        item = {"title": title or self.world.books[bid]["title"], "authorName": author, "isMissing": False, "isInvalid": False,
                "numAudioFiles": 1 if fmt == "audiobook" else 0, "ebookFormat": "epub" if fmt == "ebook" else ""}
        if subtitle:
            item["subtitle"] = subtitle
        item.update(extra)
        return {self.book_dir(bid, fmt): {"library": "x", "state": state, "item": item, "scanTriggeredAt": None}}

    def key_seed(self, bid, fmt, rids, source="book", **extra):
        ks = {"bookId": bid, "format": fmt, "requestIds": rids, "source": source, "phase": "acquiring", "reason": None, "firstSeenAt": iso(T0),
              "lastProgressAt": None, "nextAttemptAt": None, "transientStreak": 0, "unknownSince": None, "unknownReason": None, "bulk": {"closed": True},
              "search": {"lastAt": None, "healthyEmpty": [], "exhaustedAt": None, "recheckAt": None}, "gens": {}, "grabs": {},
              "candidateAttempts": {}, "exclusions": [], "cooldowns": [], "hold": None}
        ks.update(extra)
        return ks

    def seed_state(self, keys, requests=None, notifications=None):
        state = {"version": 2, "intents": [], "keys": keys, "requests": requests or {}, "dedupe": {}, "notifications": notifications or [], "genMeta": {}}
        with open(os.path.join(self.state_dir, "state.json"), "w") as fh:
            json.dump(state, fh)

    def searches(self):
        return [c for c in self.world.calls if c[0] == "POST" and c[1].endswith("/search")]

    def grabs(self):
        return [c[3] for c in self.world.posts("/queue/grab")]


class PureTests(unittest.TestCase):
    def test_media_ext_equal(self):
        self.assertEqual(r.MEDIA_EXT, bindery_abs_verify.MEDIA_EXT)
        self.assertEqual(r.ROOT_DIRS, bindery_abs_verify.ROOT_DIRS)

    def test_volume_regex_table(self):
        cases = {
            "Space Saga #1": {1.0}, "Space Saga #2": {2.0}, "Book #2": {2.0}, "(#3)": {3.0}, "Saga, #4": {4.0},
            "Mistborn #2.5": {2.5}, "C# Programming": set(), "foo#2": set(), "Learn C#3 Today": set(),
            "Saga Book 1": {1.0}, "Vol 12": {12.0}, "Dune (40th Anniversary Edition)": set(), "1984": set(),
            "Mistborn Book Two": {2.0}, "Part IV": {4.0}, "The Way of Kings": set(),
        }
        for text, want in cases.items():
            self.assertEqual(r.volumes(text), want, text)

    def test_identity_rules(self):
        def item(title, subtitle=None, author="Brandon Sanderson"):
            out = {"title": title, "authorName": author}
            if subtitle:
                out["subtitle"] = subtitle
            return out

        self.assertEqual(r.identity_rule("Saga Book 1", "Ann Author", item("Saga Book 2", author="Ann Author")), "volume_conflict")
        self.assertEqual(r.identity_rule("Space Saga #1", "Ann Author", item("Space Saga #2", author="Ann Author")), "volume_conflict")
        self.assertIsNone(r.identity_rule("Astrophysics for People in a Hurry", "Neil deGrasse Tyson", item("Astrophysics for People in a Hurry", author="Neil deGrasse Tyson")))
        self.assertIsNone(r.identity_rule("Sapiens", "Yuval Noah Harari", item("Sapiens", "A Brief History of Humankind", author="Yuval Noah Harari")))
        self.assertIsNone(r.identity_rule("Mistborn: The Final Empire", "Brandon Sanderson", item("The Final Empire")))
        self.assertIsNone(r.identity_rule("The Well of Ascension", "Brandon Sanderson", item("The Well of Ascension", "Mistborn Book Two")))
        self.assertIsNone(r.identity_rule("Dune", "Frank Herbert", item("Dune (40th Anniversary Edition)", author="Frank Herbert")))
        self.assertEqual(r.identity_rule("Frankenstein", "Mary Shelley", item("Gardening for Beginners", author="Mary Shelley")), "title_mismatch")
        self.assertEqual(r.identity_rule("It", "Stephen King", item("Little Women", author="Stephen King")), "title_mismatch")
        self.assertEqual(r.identity_rule("Dune", "Frank Herbert", item("Dune", author="Someone Else")), "author_mismatch")
        self.assertIsNone(r.identity_rule("Pokémon Café", "Zoë Ãuthor", item("Pokemon Cafe", author="Zoe Author")))

    def test_classify_blocked(self):
        cases = [
            ("import retry limit reached (5 attempts) — no files", None, ("recoverable", "import_exhausted", 2)),
            ("incomplete download: 3 of 5 parts. Bindery stopped waiting after 5 import attempts. Use Retry import", None, ("recoverable", "import_exhausted", 2)),
            ("incomplete download: 3 of 5 parts. Bindery stopped waiting after 120 checks. Use Retry import", None, ("recoverable", "import_exhausted", 2)),
            ("download source no longer available in the client — gone", None, ("recoverable", "source_gone", 1)),
            ("audiobook source unavailable: missing", None, ("recoverable", "source_gone", 1)),
            ("the download client still reports this download as complete, but none of its files are on this host — checked 120 times at /x and found nothing to import. ", None, ("recoverable", "source_absent", 1)),
            ("this download holds only an archive (x.rar), and nothing extracted it in the 120 checks", None, ("recoverable", "archive_only", 1)),
            ("this download holds only an archive (x.zip, ZIP), and it was not extracted in the 120 checks", None, ("recoverable", "archive_only", 1)),
            ("download looks like video content", None, ("release_bad", "release_bad", 0)),
            ("pdf is not an allowed format. Not imported. Use manual import to override, or allow the format in the quality profile.", None, ("release_bad", "release_bad", 0)),
            ("release is titled Saga 1-3", None, ("release_bad", "release_bad", 0)),
            ("audio files declare French, expected English", None, ("release_bad", "release_bad", 0)),
            ("audio files declare French, but this profile allows only English. Not imported, and the release was blocklisted so the next search picks another.", None, ("release_bad", "release_bad", 0)),
            ("no library directory configured", None, ("config", "import_blocked", 0)),
            ("something nobody has seen", None, ("unclassified", "import_blocked", 0)),
            ("no library directory configured", "mismatch", ("release_bad", "content_check", 0)),
        ]
        for msg, content, want in cases:
            self.assertEqual(r.classify_blocked(msg, content), want, msg)

    def test_pool_health(self):
        cases = [
            (HEALTHY, "healthy"),
            (pool(6), "healthy"),
            (pool(5, RATE_LIMITED), "healthy"),
            (pool(5, COOLING), "healthy"),
            (pool(4, RATE_LIMITED, COOLING), "healthy"),
            (pool(2, RATE_LIMITED), "healthy"),
            (pool(1, DISABLED), "healthy"),
            (pool(2, RATE_LIMITED, DISABLED, DISABLED), "healthy"),
            (pool(3, RATE_LIMITED, RATE_LIMITED, COOLING), "partial"),
            (pool(1, RATE_LIMITED), "partial"),
            (pool(1, COOLING), "partial"),
            (pool(1, RATE_LIMITED, DISABLED, DISABLED), "partial"),
            (pool(0, RATE_LIMITED, COOLING), "unhealthy"),
            (pool(0, DISABLED), "unhealthy"),
            (pool(0), "unhealthy"),
            ({}, "unhealthy"),
            (None, "unhealthy"),
        ]
        for debug, want in cases:
            self.assertEqual(r.pool_health(debug, "ebook"), want, debug)

    def test_pool_health_scoped_to_format(self):
        cases = [
            (dual([OK, OK, OK], [OK, OK, OK]), "healthy", "healthy"),
            (dual([OK, OK, OK], [OK, RATE_LIMITED, RATE_LIMITED]), "healthy", "partial"),
            (dual([OK, RATE_LIMITED, RATE_LIMITED], [OK, OK, OK]), "partial", "healthy"),
            (dual([OK, OK, OK], [RATE_LIMITED] * 3), "healthy", "unhealthy"),
            (dual([OK, OK, OK], [OK, COOLING, COOLING]), "healthy", "partial"),
            (dual([OK, OK, COOLING], [OK, OK, COOLING]), "healthy", "healthy"),
            (dual([OK, COOLING, COOLING], [OK, COOLING, COOLING]), "partial", "partial"),
            (dual([OK, OK, RATE_LIMITED], [OK, OK, COOLING]), "healthy", "healthy"),
            (dual([OK, OK, OK], []), "healthy", "unhealthy"),
        ]
        for debug, ebook, audiobook in cases:
            self.assertEqual((r.pool_health(debug, "ebook"), r.pool_health(debug, "audiobook")), (ebook, audiobook), debug)
            debug["indexers"].reverse()
            self.assertEqual((r.pool_health(debug, "ebook"), r.pool_health(debug, "audiobook")), (ebook, audiobook), debug)

    def test_pool_health_untyped_categories_fail_closed(self):
        for cats in ([8010], [100101], [7020, 100101], [3030, 7020], []):
            answered = leg("ebook", OK, OK, categories=cats)
            limited = leg("ebook", RATE_LIMITED, RATE_LIMITED, categories=cats)
            for fmt in r.FORMATS:
                self.assertEqual(r.pool_health({"indexers": answered + answered}, fmt), "healthy", cats)
                self.assertEqual(r.pool_health({"indexers": answered + limited}, fmt), "unhealthy", cats)

    def test_pool_health_rejects_other_format_query(self):
        for searched, wanted in (("ebook", "audiobook"), ("audiobook", "ebook")):
            for cats in ([8010], [100101], []):
                entries = leg(searched, OK, OK, OK, categories=cats)
                for media in (searched, searched.upper()):
                    debug = {"query": {"mediaType": media}, "indexers": entries}
                    self.assertEqual(r.pool_health(debug, wanted), "unhealthy", debug)
                    self.assertEqual(r.pool_health(debug, searched), "healthy", debug)
                for query in ({"mediaType": "both"}, {"mediaType": ""}, {}, None, "ebook", ["ebook"], 1, True):
                    debug = {"query": query, "indexers": entries}
                    self.assertEqual(r.pool_health(debug, wanted), "healthy", debug)

    def test_result_format(self):
        self.assertEqual(r.result_format({"mediaType": "audiobook", "title": "X epub"}, {"mediaType": "ebook"}), "audiobook")
        self.assertEqual(r.result_format({"title": "X m4b"}, {"mediaType": "ebook"}), "ebook")
        self.assertEqual(r.result_format({"title": "X m4b"}, {"mediaType": "both"}), "audiobook")
        self.assertEqual(r.result_format({"title": "X epub"}, {"mediaType": "both"}), "ebook")
        self.assertIsNone(r.result_format({"title": "X"}, {"mediaType": "both"}))
        self.assertIsNone(r.result_format({"title": "X m4b"}, {"mediaType": ""}))

    def test_prune_92_candidates_over_90_days(self):
        now = T0
        attempts = {}
        ids = ["i:%d" % n for n in range(1, 93)]
        attempts["i:1"] = {"count": 1, "lastAt": iso(now), "lastSeenAt": iso(now), "guidHash": "g:1"}
        for day in range(1, 92):
            now = T0 + datetime.timedelta(days=day)
            r.prune_attempts(attempts, set(ids), set(), now)
            if 2 <= day + 1 <= 91:
                attempts["i:%d" % (day + 1)] = {"count": 1, "lastAt": iso(now), "lastSeenAt": iso(now), "guidHash": "g:%d" % (day + 1)}
        self.assertIn("i:1", attempts)
        self.assertEqual(attempts["i:1"]["count"], 1)
        order = sorted(ids, key=lambda i: ((attempts.get(i) or {}).get("count", 0), (attempts.get(i) or {}).get("lastAt") or "", ids.index(i)))
        self.assertEqual(order[0], "i:92")
        self.assertEqual(order[1], "i:1")
        control = {"i:1": {"count": 1, "lastAt": iso(T0), "lastSeenAt": iso(T0), "guidHash": "g:1"}}
        r.prune_attempts(control, {"i:2"}, set(), T0 + datetime.timedelta(days=90, hours=1))
        self.assertNotIn("i:1", control)

    def test_prune_soft_cap(self):
        now = T0 + datetime.timedelta(days=30)
        attempts = {}
        for n in range(260):
            attempts["i:%03d" % n] = {"count": 1 + n % 3, "lastAt": iso(T0), "lastSeenAt": iso(T0 + datetime.timedelta(minutes=n)), "guidHash": "g:%d" % n}
        current = {"i:%03d" % n for n in range(240, 260)}
        before = {k: dict(v) for k, v in attempts.items()}
        r.prune_attempts(attempts, current, set(), now)
        self.assertEqual(len(attempts), 200)
        for k in current:
            self.assertEqual(attempts[k]["count"], before[k]["count"])
        evicted = set(before) - set(attempts)
        self.assertEqual(evicted, {"i:%03d" % n for n in range(60)})
        attempts = {k: dict(v) for k, v in before.items()}
        big = {"i:%03d" % n for n in range(50, 260)}
        r.prune_attempts(attempts, big, set(), now)
        self.assertEqual(set(attempts), big)

    def test_prune_matches_guid_hash(self):
        attempts = {"i:old": {"count": 2, "lastAt": iso(T0), "lastSeenAt": iso(T0), "guidHash": "g:same"}}
        r.prune_attempts(attempts, set(), {"g:same"}, T0 + datetime.timedelta(days=100))
        self.assertIn("i:old", attempts)
        self.assertEqual(attempts["i:old"]["lastSeenAt"], iso(T0 + datetime.timedelta(days=100)))


class GateAndInventoryTests(Base):
    def seed_outbox(self, created=None):
        state = {"version": 2, "intents": [], "keys": {}, "requests": {}, "dedupe": {"x": iso(T0)},
                 "notifications": [{"id": "n1", "dedupeKey": "x", "createdAt": iso(created or self.clock()), "attempts": 0, "nextAt": None,
                                    "lastClass": None, "title": "T", "message": "M", "priority": 3}]}
        with open(os.path.join(self.state_dir, "state.json"), "w") as fh:
            json.dump(state, fh)

    def test_not_ready_flushes_then_skips(self):
        self.seed_outbox()
        os.unlink(self.ready)
        rc, out = self.run_pass()
        self.assertEqual(rc, 0)
        self.assertEqual(len(self.world.ntfy), 1)
        self.assertIn("skipped, bindery not ready", out)
        self.assertNotIn("pass complete", out)
        self.assertEqual(self.state()["notifications"], [])
        self.assertEqual([c for c in self.world.calls if c[1].startswith("/api/v1")], [])

    def test_inventory_failure_after_flush(self):
        self.seed_outbox()
        self.world.fail[("GET", "/api/v1/queue")] = 500
        rc, out = self.run_pass()
        self.assertEqual(rc, 1)
        self.assertEqual(len(self.world.ntfy), 1)
        self.assertIn("inventory failed class=http_5xx", out)
        self.assertNotIn("pass complete", out)
        first = next(i for i, c in enumerate(self.world.calls) if c[1].startswith("/ntfy"))
        api = next(i for i, c in enumerate(self.world.calls) if c[1].startswith("/api/v1"))
        self.assertLess(first, api)

    def test_requests_failure_aborts(self):
        self.world.fail[("GET", "/api/v1/requests/queue")] = 503
        rc, out = self.run_pass()
        self.assertEqual(rc, 1)
        self.assertIn("inventory failed class=http_5xx", out)

    def test_requests_paging_restarts_once(self):
        r.REQUEST_PAGE = 2
        for n in range(1, 6):
            self.book(100 + n)
            self.request(n, 100 + n)
        self.world.request_total_shift = [1]
        rc, out = self.run_pass("dry-run")
        self.assertEqual(rc, 0)
        self.assertIn("pass complete requests=5", out)
        self.world.request_total_shift = [1, 1]
        rc, out = self.run_pass("dry-run")
        self.assertEqual(rc, 1)
        self.assertIn("inventory failed class=requests_changed", out)

    def test_empty_media_type_chain(self):
        self.book(1, media="")
        self.request(1, 1, media="")
        self.run_pass()
        self.assertIn("1:ebook", self.state()["keys"])
        self.world.settings["default.media_type"] = "audiobook"
        self.run_pass()
        self.assertEqual(set(self.state()["keys"]), {"1:audiobook"})
        self.book(1, media="both")
        self.run_pass()
        self.assertEqual(set(self.state()["keys"]), {"1:ebook", "1:audiobook"})
        self.book(1, media="")
        self.world.fail[("GET", "/api/v1/setting/default.media_type")] = 500
        rc, out = self.run_pass()
        self.assertIn("request needs owner req=1 reason=ambiguous_format", out)
        self.assertIn("pass complete", out)

    def test_book_removal_ignored(self):
        self.request(1, 1, kind="book_removal")
        rc, out = self.run_pass()
        self.assertIn("book removal requests ignored count=1", out)
        self.assertEqual(self.state()["keys"], {})

    def test_book_404_and_5xx(self):
        self.request(1, 9)
        rc, out = self.run_pass()
        self.assertIn("request needs owner req=1 reason=book_missing", out)
        self.assertIn("pass complete", out)
        self.book(9)
        self.world.fail[("GET", "/api/v1/book/9")] = 502
        rc, out = self.run_pass()
        self.assertIn("pass complete requests=1 keys=0 resolved=0 unknown=1", out)
        self.assertNotIn("stuck request", out)
        since = self.state()["requests"]["1"]["unknownSince"]
        self.clock.advance(hours=25)
        rc, out = self.run_pass()
        self.assertIn("stuck request req=1 book=9 format=ebook phase=unknown reason=book_fetch_5xx hours=25", out)
        self.assertEqual(self.state()["requests"]["1"]["unknownSince"], since)
        del self.world.fail[("GET", "/api/v1/book/9")]
        rc, out = self.run_pass()
        self.assertNotIn("phase=unknown", out)
        self.assertIsNone(self.state()["requests"]["1"]["unknownSince"])

    def test_history_unknown_for_25h(self):
        self.book(5)
        self.request(1, 5, age_days=0)
        self.world.fail[("GET", "/api/v1/history")] = 500
        rc, out = self.run_pass()
        since = self.key("5:ebook")["unknownSince"]
        self.assertEqual(since, iso(T0))
        self.assertNotIn("stuck request", out)
        self.assertEqual(self.searches(), [])
        for _ in range(4):
            self.clock.advance(hours=6)
            rc, out = self.run_pass()
            self.assertEqual(self.key("5:ebook")["unknownSince"], since)
        self.clock.advance(hours=1)
        rc, out = self.run_pass()
        self.assertIn("stuck request req=1 book=5 format=ebook phase=unknown reason=history_fetch_5xx hours=25", out)
        self.assertIn("pass complete", out)
        self.assertEqual(self.searches(), [])
        del self.world.fail[("GET", "/api/v1/history")]
        rc, out = self.run_pass()
        self.assertNotIn("phase=unknown", out)
        self.assertIsNone(self.key("5:ebook")["unknownSince"])

    def test_dry_run_unknown_persists(self):
        self.book(5)
        self.request(1, 5, age_days=0)
        self.world.fail[("GET", "/api/v1/history")] = 500
        self.run_pass("dry-run")
        self.assertFalse(os.path.exists(os.path.join(self.state_dir, "state.json")))
        with open(os.path.join(self.state_dir, "dryrun.json")) as fh:
            self.assertEqual(json.load(fh)["unknown"]["key:5:ebook"]["since"], iso(T0))
        self.clock.advance(hours=25)
        rc, out = self.run_pass("dry-run")
        self.assertIn("phase=unknown reason=history_fetch_5xx hours=25", out)

    def test_author_paging_and_aggregated_line(self):
        r.BOOK_PAGE = 2
        books = [self.book(20 + n, title="B%d" % n) for n in range(4)]
        books[3]["status"] = "skipped"
        self.world.author_books[7] = books + [dict(self.book(30, title="Unmon"), monitored=False)]
        self.request(4, None, kind="author", media="ebook", age_days=3, resultAuthorId=7)
        self.world.search = {b["id"]: {"results": [], "debug": pool(1, RATE_LIMITED)} for b in books}
        rc, out = self.run_pass()
        self.assertEqual(set(self.state()["keys"]), {"20:ebook", "21:ebook", "22:ebook"})
        self.assertIn("stuck request req=4 kind=author unresolved=3", out)
        self.assertEqual(len([c for c in self.world.calls if c[1] == "/api/v1/book" and c[0] == "GET"]), 3)

    def test_author_books_failure_unknown(self):
        self.request(4, None, kind="author", age_days=3, resultAuthorId=7)
        self.world.fail[("GET", "/api/v1/book")] = 500
        rc, out = self.run_pass()
        self.assertEqual(self.state()["requests"]["4"]["unknownReason"], "author_books_fetch_5xx")
        self.clock.advance(hours=25)
        rc, out = self.run_pass()
        self.assertIn("stuck request req=4 book=- format=ebook phase=unknown reason=author_books_fetch_5xx", out)

    def test_backoff_exponents_capped(self):
        rec = r.Reconciler(dict(self.env), clock=self.clock)
        rec.load()
        ks = {"transientStreak": 50}
        rec.backoff(ks, "x")
        self.assertEqual(ks["transientStreak"], 51)
        self.assertEqual(ks["nextAttemptAt"], iso(T0 + datetime.timedelta(hours=24)))
        note = {"id": "n1", "dedupeKey": "x", "createdAt": iso(T0), "attempts": 50, "nextAt": None,
                "lastClass": None, "title": "T", "message": "M", "priority": 3}
        self.seed_state({}, notifications=[note])
        self.world.ntfy_status = 500
        rc, out = self.run_pass()
        self.assertEqual(rc, 0)
        self.assertIn("pass complete", out)
        entry = self.state()["notifications"][0]
        self.assertEqual(entry["attempts"], 51)
        self.assertEqual(entry["nextAt"], iso(T0 + datetime.timedelta(hours=6)))

    def test_transient_lookups_keep_durable_state(self):
        self.book(5, title="Solo")
        self.book(6, title="Shelf")
        self.request(1, 5, age_days=0)
        self.request(2, None, kind="author", age_days=0, resultAuthorId=7)
        self.world.author_books[7] = [self.world.books[6]]
        self.world.bulk = lambda body: {"results": {str(i): {"ok": True, "queued": True, "runId": "r-%d" % i} for i in body["ids"]}}
        bad5, bad6 = res("g-bad5", "Bad Five"), res("g-bad6", "Bad Six")
        i5, h5 = r.release_identity(bad5)
        i6, h6 = r.release_identity(bad6)
        keys = {
            "5:ebook": self.key_seed(5, "ebook", [1], exclusions=[{"identity": i5, "guidHash": h5, "hint": "Bad Five", "reason": "corrupt", "until": iso(T0 + datetime.timedelta(days=20))}],
                                     candidateAttempts={i5: {"count": 2, "lastAt": iso(T0), "lastSeenAt": iso(T0), "guidHash": h5, "hint": "Bad Five"}}),
            "6:ebook": self.key_seed(6, "ebook", [2], source="author", cooldowns=[{"identity": i6, "guidHash": h6, "reason": "grab_rejected", "until": iso(T0 + datetime.timedelta(hours=20))}],
                                     candidateAttempts={i6: {"count": 1, "lastAt": iso(T0), "lastSeenAt": iso(T0), "guidHash": h6, "hint": "Bad Six"}}),
        }
        requests = {"1": {"keys": ["5:ebook"], "resolvedAt": None, "unknownSince": None, "unknownReason": None},
                    "2": {"keys": ["6:ebook"], "resolvedAt": None, "unknownSince": None, "unknownReason": None}}
        self.seed_state(keys, requests)
        before = self.state()["keys"]
        self.world.fail[("GET", "/api/v1/book")] = 503
        for _ in range(2):
            rc, out = self.run_pass()
            self.assertIn("pass complete", out)
            st = self.state()
            self.assertEqual(st["requests"]["1"]["keys"], ["5:ebook"])
            self.assertEqual(st["requests"]["2"]["keys"], ["6:ebook"])
            self.assertEqual(st["requests"]["1"]["unknownReason"], "book_fetch_5xx")
            self.assertEqual(st["requests"]["2"]["unknownReason"], "author_books_fetch_5xx")
            for k in ("5:ebook", "6:ebook"):
                for field in ("exclusions", "cooldowns", "candidateAttempts"):
                    self.assertEqual(st["keys"][k][field], before[k][field], (k, field))
            self.clock.advance(hours=1)
        self.assertEqual(self.searches(), [])
        self.assertEqual(self.grabs(), [])
        self.assertEqual(self.world.posts("/wanted/bulk"), [])
        del self.world.fail[("GET", "/api/v1/book")]
        self.world.search[5] = {"results": [bad5, res("g-ok5", "Good Five")], "debug": HEALTHY}
        self.world.search[6] = {"results": [bad6, res("g-ok6", "Good Six")], "debug": HEALTHY}
        rc, out = self.run_pass()
        self.assertEqual(self.world.posts("/wanted/bulk"), [])
        self.assertEqual(sorted(g["guid"] for g in self.grabs()), ["g-ok5", "g-ok6"])
        st = self.state()
        self.assertEqual(st["keys"]["5:ebook"]["exclusions"], before["5:ebook"]["exclusions"])
        self.assertEqual(st["keys"]["5:ebook"]["candidateAttempts"][i5]["count"], 2)
        self.assertEqual(st["keys"]["6:ebook"]["cooldowns"], before["6:ebook"]["cooldowns"])
        self.assertEqual(st["keys"]["6:ebook"]["candidateAttempts"][i6]["count"], 1)
        self.assertIsNone(st["requests"]["1"]["unknownSince"])
        self.assertIsNone(st["requests"]["2"]["unknownSince"])

    def test_no_author_ref(self):
        for rid, extra in ((11, {"resultAuthorId": None}), (12, {}), (13, {"resultAuthorId": 0})):
            self.request(rid, None, kind="author", **extra)
        for _ in range(3):
            rc, out = self.run_pass()
            for rid in (11, 12, 13):
                self.assertIn("request needs owner req=%d reason=no_author_ref" % rid, out)
            self.assertNotIn("stuck request", out)
        self.assertEqual(len(self.world.ntfy), 3)
        self.assertEqual(self.searches(), [])
        self.clock.advance(days=8)
        self.run_pass()
        self.assertEqual(len(self.world.ntfy), 6)
        self.assertTrue(any(":r" in k for k in self.state()["dedupe"]))
        self.world.requests[0]["resultAuthorId"] = 7
        self.world.author_books[7] = []
        rc, out = self.run_pass()
        self.assertNotIn("req=11 reason=no_author_ref", out)


class ResolutionTests(Base):
    def test_resolves_on_valid_inventory(self):
        self.book(1, files=[("ebook", "b.epub")])
        self.request(1, 1)
        self.abs(self.indexed(1, "ebook"))
        rc, out = self.run_pass()
        self.assertIn("resolved key=1:ebook", out)
        self.assertIn("pass complete requests=1 keys=1 resolved=1 unknown=0", out)
        self.assertEqual(self.searches(), [])
        self.assertIsNotNone(self.state()["requests"]["1"]["resolvedAt"])

    def assert_verifying(self, reason="abs_inventory_stale"):
        rc, out = self.run_pass()
        ks = self.key("1:ebook")
        self.assertEqual((ks["phase"], ks["reason"]), ("verifying_abs", reason))
        self.assertEqual(self.searches(), [])

    def setup_disk(self):
        self.book(1, files=[("ebook", "b.epub")])
        self.request(1, 1)
        return self.indexed(1, "ebook")

    def test_stale_and_invalid_inventories(self):
        paths = self.setup_disk()
        self.abs(paths, finished=self.clock() - datetime.timedelta(minutes=30))
        self.assert_verifying()
        self.abs(paths, ok=False)
        self.assert_verifying()
        self.abs(paths, status_gen=2)
        self.assert_verifying()
        self.abs(paths, inv_ok=False)
        self.assert_verifying()
        self.abs(paths, schema=2)
        self.assert_verifying()
        self.abs(paths, finished=False)
        self.assert_verifying()
        os.unlink(os.path.join(self.verify_dir, "run_status.json"))
        self.assert_verifying()

    def test_freshness_boundaries(self):
        paths = self.setup_disk()
        self.abs(paths, finished=self.clock() - datetime.timedelta(minutes=15, seconds=1))
        self.assert_verifying()
        self.abs(paths, finished=self.clock() - datetime.timedelta(minutes=14, seconds=59))
        rc, out = self.run_pass()
        self.assertEqual(self.key("1:ebook")["phase"], "resolved")

    def test_failed_verifier_after_good_run(self):
        paths = self.setup_disk()
        self.abs(paths)
        self.run_pass()
        self.assertEqual(self.key("1:ebook")["phase"], "resolved")
        self.book(2, title="Other", files=[("ebook", "o.epub")])
        self.request(2, 2)
        paths.update(self.indexed(2, "ebook"))
        self.abs(paths, generation=1)
        with open(os.path.join(self.verify_dir, "run_status.json"), "w") as fh:
            json.dump({"schema": 1, "startedAt": iso(self.clock()), "finishedAt": iso(self.clock()), "ok": False, "generation": 1, "errorClass": "http_5xx"}, fh)
        self.clock.advance(minutes=1)
        self.run_pass()
        self.assertEqual((self.key("2:ebook")["phase"], self.key("2:ebook")["reason"]), ("verifying_abs", "abs_inventory_stale"))

    def test_never_started_verifier(self):
        paths = self.setup_disk()
        self.abs(paths, generation=5, finished=self.clock() - datetime.timedelta(minutes=30))
        self.assert_verifying()

    def test_killed_verifier_blocks(self):
        paths = self.setup_disk()
        self.abs(paths)
        before = read_bytes(os.path.join(self.verify_dir, "inventory.json"))
        code = (
            "import os, signal, sys\n"
            "sys.path.insert(0, %r)\n"
            "import bindery_abs_verify as v\n"
            "real = v.atomic_write\n"
            "def hooked(path, data, mode):\n"
            "    real(path, data, mode)\n"
            "    os.kill(os.getpid(), signal.SIGKILL)\n"
            "v.atomic_write = hooked\n"
            "sys.exit(v.main())\n"
        ) % os.path.dirname(os.path.abspath(r.__file__))
        env = dict(os.environ, ABS_URL="http://127.0.0.1:1", PASSWORD_FILE=os.path.join(self.tmp, "key"), READY_FILE=self.ready,
                   STATE_DIR=self.verify_dir, BOOKS_ROOT=self.books, MODE="dry-run")
        proc = subprocess.run([sys.executable, "-c", code], env=env, capture_output=True, timeout=60)
        self.assertEqual(proc.returncode, -signal.SIGKILL)
        self.assertEqual(read_bytes(os.path.join(self.verify_dir, "inventory.json")), before)
        with open(os.path.join(self.verify_dir, "run_status.json")) as fh:
            st = json.load(fh)
        self.assertEqual(st["errorClass"], "in_progress")
        self.assert_verifying()

    def test_cover_only_is_not_on_disk(self):
        book = self.book(1)
        d = os.path.join(self.books, "ebooks", "Author A", "Book")
        os.makedirs(d)
        with open(os.path.join(d, "cover.jpg"), "wb") as fh:
            fh.write(b"x")
        book["bookFiles"] = [{"format": "ebook", "path": os.path.join(d, "cover.jpg")}]
        self.request(1, 1)
        self.run_pass()
        self.assertEqual(self.key("1:ebook")["phase"], "acquiring")
        self.assertEqual(len(self.searches()), 1)

    def test_owner_review_holds_shared_key(self):
        self.book(1, files=[("audiobook", "a.m4b")], media="audiobook")
        self.request(3, 1, media="audiobook")
        self.request(4, 1, media="audiobook")
        self.abs(self.indexed(1, "audiobook"))
        for _ in range(2):
            rc, out = self.run_pass(OWNER_REVIEW=json.dumps({"3": "Legion does not match"}))
            self.assertIn("request needs owner req=3 book=1 format=audiobook reason=owner_review", out)
            self.assertNotIn("stuck request", out)
        ks = self.key("1:audiobook")
        self.assertEqual(ks["phase"], "owner_required")
        self.assertEqual(ks["requestIds"], [3, 4])
        self.assertEqual(len(self.world.ntfy), 1)
        self.assertEqual(self.searches(), [])
        self.assertEqual([c for c in self.world.calls if "reject-import" in c[1] or c[0] == "DELETE"], [])
        rc, out = self.run_pass()
        self.assertEqual(self.key("1:audiobook")["phase"], "resolved")

    def test_mismatch_held_until_new_generation(self):
        self.book(1, title="Space Saga #1", files=[("ebook", "s.epub")])
        self.request(1, 1)
        self.abs(self.indexed(1, "ebook", title="Space Saga #2"), generation=3)
        rc, out = self.run_pass()
        ks = self.key("1:ebook")
        self.assertEqual((ks["phase"], ks["reason"]), ("owner_required", "volume_conflict"))
        self.assertEqual(ks["hold"]["inventoryGeneration"], 3)
        self.abs(self.indexed(1, "ebook", title="Space Saga #1"), generation=3)
        self.run_pass()
        self.assertEqual(self.key("1:ebook")["phase"], "owner_required")
        self.abs(self.indexed(1, "ebook", title="Space Saga #1"), generation=4)
        self.run_pass()
        self.assertEqual(self.key("1:ebook")["phase"], "resolved")
        self.assertEqual(len(self.world.ntfy), 1)
        self.assertEqual(self.searches(), [])
        self.assertEqual([c for c in self.world.calls if "reject-import" in c[1] or c[0] == "DELETE"], [])

    def test_saga_book_volume_conflict(self):
        self.book(1, title="Saga Book 1", files=[("ebook", "s.epub")])
        self.request(1, 1)
        self.abs(self.indexed(1, "ebook", title="Saga Book 2"))
        self.run_pass()
        self.assertEqual(self.key("1:ebook")["reason"], "volume_conflict")

    def test_abs_missing_escalates(self):
        self.book(1, files=[("ebook", "b.epub")])
        self.request(1, 1)
        paths = self.indexed(1, "ebook", state="unindexed")
        entry = paths[self.book_dir(1, "ebook")]
        entry["scanTriggeredAt"] = iso(self.clock() - datetime.timedelta(hours=7))
        self.abs(paths)
        rc, out = self.run_pass()
        self.assertIn("reason=abs_missing", out)

    def multi_disc(self, title):
        book = self.book(1, media="audiobook", title=title)
        self.request(1, 1, media="audiobook")
        d = os.path.join(self.books, "audiobooks", "Author A", title)
        os.makedirs(d)
        return book, d

    def disc_item(self, title):
        return {"title": title, "authorName": "Author A", "isMissing": False, "isInvalid": False, "numAudioFiles": 2, "ebookFormat": ""}

    def test_multi_disc_audiobook_resolves(self):
        book, d = self.multi_disc("Long Book")
        for disc in ("CD1", "CD2"):
            os.makedirs(os.path.join(d, disc))
            with open(os.path.join(d, disc, "01.mp3"), "wb") as fh:
                fh.write(b"data")
        nested = {os.path.join(d, disc): {"library": "x", "state": "indexed", "item": self.disc_item("Long Book"), "scanTriggeredAt": None} for disc in ("CD1", "CD2")}
        cases = [
            (d, {d: {"library": "x", "state": "indexed", "item": self.disc_item("Long Book"), "scanTriggeredAt": None}}),
            (os.path.join(d, "CD1", "01.mp3"), {d: {"library": "x", "state": "indexed", "item": self.disc_item("Long Book"), "scanTriggeredAt": None}}),
            (d, nested),
        ]
        for path, paths in cases:
            book["bookFiles"] = [{"id": 1, "bookId": 1, "format": "audiobook", "path": path}]
            self.abs(paths)
            rc, out = self.run_pass()
            self.assertEqual(self.key("1:audiobook")["phase"], "resolved", path)
        self.assertEqual(self.searches(), [])
        self.assertEqual(self.world.posts("/wanted/bulk"), [])

    def test_multi_disc_symlinks_rejected(self):
        book, d = self.multi_disc("Linked Book")
        outside = os.path.join(self.tmp, "outside")
        os.makedirs(outside)
        with open(os.path.join(outside, "01.mp3"), "wb") as fh:
            fh.write(b"data")
        os.makedirs(os.path.join(d, "CD1"))
        os.symlink(os.path.join(outside, "01.mp3"), os.path.join(d, "CD1", "01.mp3"))
        os.symlink(outside, os.path.join(d, "CD2"))
        book["bookFiles"] = [{"id": 1, "bookId": 1, "format": "audiobook", "path": d}]
        self.abs({d: {"library": "x", "state": "indexed", "item": self.disc_item("Linked Book"), "scanTriggeredAt": None}})
        self.run_pass()
        self.assertEqual(self.key("1:audiobook")["phase"], "acquiring")
        self.assertEqual(len(self.searches()), 1)


class QueueTests(Base):
    def row(self, rid, status, bid=1, title="Rel A", pct=None, err="", proto="usenet", added=None):
        row = {"id": rid, "guid": "g-%d" % rid, "title": title, "size": 100, "indexerId": 1, "protocol": proto, "bookId": bid, "status": status,
               "addedAt": added or iso(T0), "errorMessage": err}
        if pct is not None:
            row["percentage"] = pct
        self.world.queue.append(row)
        return row

    def setup_key(self, media="ebook"):
        self.book(1, media=media)
        self.request(1, 1, media=media, age_days=0)

    def test_stall_delete_then_alternative(self):
        self.setup_key()
        row = self.row(95, "downloading", pct="12.5")
        self.world.search[1] = {"results": [res("g-alt", "Rel B")], "debug": HEALTHY}
        self.run_pass()
        self.assertIsNotNone(self.key("1:ebook")["lastProgressAt"])
        self.clock.advance(hours=3)
        self.run_pass()
        self.clock.advance(hours=3)
        rc, out = self.run_pass()
        deletes = self.world.calls_to("DELETE", "/queue/95")
        self.assertEqual(len(deletes), 1)
        self.assertEqual(deletes[0][2], {"removeFromClient": ["true"], "deleteFiles": ["false"]})
        self.assertIn("stalled download removed", out)
        self.assertEqual(self.key("1:ebook")["exclusions"][0]["reason"], "stalled")
        self.assertEqual(self.grabs()[0]["guid"], "g-alt")
        self.assertNotIn(row, self.world.queue)

    def test_no_percentage_never_deleted(self):
        self.setup_key()
        self.row(95, "downloading")
        for _ in range(5):
            self.run_pass()
            self.clock.advance(hours=3)
        self.assertEqual(self.world.calls_to("DELETE", "/queue"), [])

    def test_stall_reread_mismatch_keeps_row(self):
        self.setup_key()
        row = self.row(95, "downloading", pct="12.5")
        self.run_pass()
        self.clock.advance(hours=3)
        self.run_pass()
        self.clock.advance(hours=3)
        changed = dict(row, percentage="13.0")
        self.world.queue_override = lambda n: {"items": [changed]} if n > 1 else None
        self.world.queue_reads = 0
        self.run_pass()
        self.assertEqual(self.world.calls_to("DELETE", "/queue"), [])
        self.assertEqual(self.state()["intents"], [])

    def test_partial_queue_observe_only(self):
        self.setup_key()
        self.row(95, "failed", err="x")
        self.world.partial = True
        self.run_pass()
        self.assertEqual(self.key("1:ebook")["exclusions"], [])
        self.assertEqual(self.searches(), [])

    def run_recoverable(self, message, retries, status="importBlocked"):
        self.setup_key()
        self.row(95, status, err=message)
        self.world.search[1] = {"results": [res("g-alt", "Rel B")], "debug": HEALTHY}
        out_all = ""
        for _ in range(6):
            rc, out = self.run_pass()
            out_all += out
            self.clock.advance(minutes=40)
        posts = self.world.posts("/retry-import")
        self.assertEqual(len(posts), retries)
        self.assertNotIn("needs owner", out_all)
        self.assertEqual(self.grabs()[0]["guid"], "g-alt")
        return self.key("1:ebook")

    def test_retry_limit_two_retries(self):
        ks = self.run_recoverable("import retry limit reached (5 attempts) — whatever", 2)
        self.assertEqual(ks["exclusions"][0]["reason"], "import_exhausted")
        meta = self.state()["genMeta"]["1|95@" + iso(T0)]
        self.assertEqual(meta["retryImports"], 2)
        self.assertIsNotNone(meta["retryImportAt"])

    def test_retry_imports_at_least_one_hour_apart(self):
        self.setup_key()
        self.row(95, "importBlocked", err="import retry limit reached (5 attempts) — x")
        self.run_pass()
        self.clock.advance(minutes=30)
        self.run_pass()
        self.assertEqual(len(self.world.posts("/retry-import")), 1)
        self.clock.advance(minutes=31)
        self.run_pass()
        self.assertEqual(len(self.world.posts("/retry-import")), 2)

    def test_stopped_waiting_120_checks(self):
        self.run_recoverable("incomplete download: 2 of 4. Bindery stopped waiting after 120 checks. Use Retry import", 2)

    def test_source_absent_one_retry(self):
        ks = self.run_recoverable("the download client still reports this download as complete, but none of its files are on this host — checked 120 times at /x and found nothing to import. ", 1)
        self.assertEqual(ks["exclusions"][0]["reason"], "source_absent")

    def test_archive_only_both_endings(self):
        ks = self.run_recoverable("this download holds only an archive (x.rar), and nothing extracted it in the 120 checks", 1)
        self.assertEqual(ks["exclusions"][0]["reason"], "archive_only")

    def test_archive_only_zip(self):
        ks = self.run_recoverable("this download holds only an archive (x.zip, ZIP), and it was not extracted in the 120 checks", 1)
        self.assertEqual(ks["exclusions"][0]["reason"], "archive_only")

    def test_source_gone_one_retry(self):
        self.run_recoverable("download source no longer available in the client — gone", 1)

    def test_release_bad_no_retry(self):
        self.setup_key()
        self.row(95, "importBlocked", err="download looks like video content")
        self.world.search[1] = {"results": [res("g-alt", "Rel B")], "debug": HEALTHY}
        self.run_pass()
        self.assertEqual(self.world.posts("/retry-import"), [])
        self.assertEqual(self.key("1:ebook")["exclusions"][0]["reason"], "release_bad")
        self.assertEqual(self.grabs()[0]["guid"], "g-alt")

    def test_content_check_history_wins(self):
        self.setup_key()
        self.row(95, "importBlocked", err="no library directory configured")
        self.world.history[1] = [{"id": 1, "bookId": 1, "eventType": "importFailed", "sourceTitle": "Rel A", "data": json.dumps({"contentCheck": "mismatch"}), "createdAt": iso(T0)}]
        rc, out = self.run_pass()
        self.assertNotIn("needs owner", out)
        self.assertEqual(self.key("1:ebook")["exclusions"][0]["reason"], "content_check")

    def test_config_and_unclassified_owner(self):
        for n, msg in enumerate(("no library directory configured", "an error nobody expected")):
            if n:
                self.reset()
            self.setup_key()
            self.row(95, "importBlocked", err=msg)
            rc, out = self.run_pass()
            self.assertIn("reason=import_blocked", out)
            self.assertNotIn(msg, out)
            self.assertEqual(self.searches(), [])
            self.assertEqual(self.world.posts("/retry-import"), [])

    def test_import_held_owner(self):
        self.setup_key()
        self.row(95, "importHeld")
        rc, out = self.run_pass()
        self.assertIn("reason=importHeld", out)

    def test_import_failed_two_hours_recoverable(self):
        self.setup_key()
        self.row(95, "importFailed", err="x")
        self.run_pass()
        self.clock.advance(hours=1)
        self.run_pass()
        self.assertEqual(self.world.posts("/retry-import"), [])
        self.clock.advance(hours=1, minutes=1)
        self.run_pass()
        self.assertEqual(len(self.world.posts("/retry-import")), 1)

    def test_import_failed_archive_only_immediate(self):
        self.setup_key()
        self.row(95, "importFailed", err="this download holds only an archive (x.rar), and nothing extracted it in the 120 checks")
        rc, out = self.run_pass()
        self.assertEqual(len(self.world.posts("/retry-import")), 1)
        self.assertIn("class=archive_only", out)
        meta = self.state()["genMeta"]["1|95@" + iso(T0)]
        self.assertEqual((meta["recoverReason"], meta["budget"], meta["retryImports"]), ("archive_only", 1, 1))

    def test_import_failed_archive_only_one_retry_then_alternative(self):
        ks = self.run_recoverable("this download holds only an archive (x.rar), and nothing extracted it in the 120 checks", 1, status="importFailed")
        self.assertEqual(ks["exclusions"][0]["reason"], "archive_only")

    def test_import_failed_archive_only_then_other_message_same_generation(self):
        self.setup_key()
        row = self.row(95, "importFailed", err="this download holds only an archive (x.rar), and nothing extracted it in the 120 checks")
        self.world.search[1] = {"results": [res("g-alt", "Rel B")], "debug": HEALTHY}
        self.run_pass()
        self.assertEqual(len(self.world.posts("/retry-import")), 1)
        row["errorMessage"] = "permission denied"
        self.clock.advance(hours=2, minutes=1)
        _, out = self.run_pass()
        self.assertIn("class=import_exhausted attempt=2", out)
        meta = self.state()["genMeta"]["1|95@" + iso(T0)]
        self.assertEqual((meta["recoverReason"], meta["budget"], meta["retryImports"]), ("import_exhausted", 2, 2))
        self.assertEqual(self.key("1:ebook")["exclusions"], [])
        self.clock.advance(hours=1, minutes=1)
        self.run_pass()
        self.assertEqual(len(self.world.posts("/retry-import")), 2)
        self.assertEqual(self.key("1:ebook")["exclusions"][0]["reason"], "import_exhausted")

    def test_import_failed_other_message_waits_with_budget_two(self):
        self.setup_key()
        self.row(95, "importFailed", err="permission denied")
        self.world.search[1] = {"results": [res("g-alt", "Rel B")], "debug": HEALTHY}
        self.run_pass()
        self.clock.advance(hours=1, minutes=59)
        self.run_pass()
        self.assertEqual(self.world.posts("/retry-import"), [])
        self.clock.advance(minutes=2)
        self.run_pass()
        meta = self.state()["genMeta"]["1|95@" + iso(T0)]
        self.assertEqual((meta["recoverReason"], meta["budget"], meta["retryImports"]), ("import_exhausted", 2, 1))
        for _ in range(2):
            self.clock.advance(hours=1, minutes=1)
            self.run_pass()
        self.assertEqual(len(self.world.posts("/retry-import")), 2)
        self.assertEqual(self.key("1:ebook")["exclusions"][0]["reason"], "import_exhausted")

    def test_import_stalled_owner(self):
        self.setup_key()
        self.row(95, "completed")
        self.run_pass()
        self.clock.advance(hours=6, minutes=1)
        rc, out = self.run_pass()
        self.assertIn("reason=import_stalled", out)

    def test_430_transient_under_breaker(self):
        self.setup_key()
        self.world.breaker = [{"provider": "news", "state": "open", "since": iso(T0 - datetime.timedelta(hours=2))}]
        self.row(95, "failed", err="430 ARTICLE_NOT_FOUND")
        self.run_pass()
        ks = self.key("1:ebook")
        self.assertEqual(ks["exclusions"], [])
        self.assertEqual(ks["cooldowns"][0]["reason"], "transient_failure")
        self.assertEqual(ks["phase"], "backoff")
        self.assertEqual(self.world.posts("/blocklist"), [])

    def test_broken_restart_bracket_is_transient(self):
        self.setup_key()
        row = self.row(95, "failed", err="client said no", proto="torrent")
        gen = "95@" + iso(T0)
        state = {"version": 2, "intents": [], "requests": {}, "dedupe": {}, "notifications": [], "keys": {"1:ebook": {
            "bookId": 1, "format": "ebook", "requestIds": [1], "source": "book", "phase": "in_flight", "reason": None, "firstSeenAt": iso(T0),
            "lastProgressAt": None, "nextAttemptAt": None, "transientStreak": 0, "unknownSince": None, "unknownReason": None, "bulk": {},
            "search": {"lastAt": None, "healthyEmpty": [], "exhaustedAt": None, "recheckAt": None}, "gens": {},
            "grabs": {gen: {"identity": r.release_identity(row)[0], "guidHash": r.release_identity(row)[1], "at": iso(T0), "bracketOk": False, "format": "ebook"}},
            "candidateAttempts": {}, "exclusions": [], "cooldowns": [], "hold": None}}}
        with open(os.path.join(self.state_dir, "state.json"), "w") as fh:
            json.dump(state, fh)
        self.run_pass()
        ks = self.key("1:ebook")
        self.assertEqual(ks["exclusions"], [])
        self.assertEqual(ks["cooldowns"][0]["reason"], "transient_failure")

    def test_unexpected_exception_logs_class_only(self):
        self.setup_key()
        self.world.books[1]["title"] = "SECRETVALUE"
        self.world.books[1]["bookFiles"] = [{"format": "ebook", "path": 12345}]
        rc, out = self.run_main()
        self.assertEqual(rc, 1)
        self.assertIn("pass failed class=exception", out)
        self.assertNotIn("SECRETVALUE", out)

    def test_430_healthy_release_failed(self):
        self.setup_key()
        self.row(95, "failed", err="430 ARTICLE_NOT_FOUND")
        self.run_pass()
        self.assertEqual(self.key("1:ebook")["exclusions"][0]["reason"], "release_failed")
        self.assertEqual(self.world.posts("/blocklist"), [])

    def corrupt(self, extra_events, row_marker):
        self.setup_key()
        self.row(206, "failed", err=SEGMENT if row_marker else "failed", added=iso(T0 - datetime.timedelta(hours=2)))
        events = [{"id": 10, "bookId": 1, "eventType": "grabbed", "sourceTitle": "Rel A", "data": "{}", "createdAt": iso(T0 - datetime.timedelta(hours=3))},
                  {"id": 11, "bookId": 1, "eventType": "downloadFailed", "sourceTitle": "Rel A", "data": json.dumps({"guid": "g-206", "message": SEGMENT}), "createdAt": iso(T0 - datetime.timedelta(hours=1))}]
        self.world.history[1] = events + extra_events
        self.run_pass()

    def test_corrupt_corroborated_blocklisted(self):
        self.corrupt([], True)
        posts = self.world.posts("/blocklist")
        self.assertEqual([p[1] for p in posts], ["/api/v1/history/11/blocklist"])
        self.assertEqual(self.key("1:ebook")["exclusions"][0]["reason"], "corrupt")

    def test_corrupt_two_events_blocklisted(self):
        extra = [{"id": 12, "bookId": 1, "eventType": "downloadFailed", "sourceTitle": "Rel A", "data": json.dumps({"guid": "g-206", "message": SEGMENT}), "createdAt": iso(T0 - datetime.timedelta(minutes=30))}]
        self.corrupt(extra, False)
        self.assertEqual([p[1] for p in self.world.posts("/blocklist")], ["/api/v1/history/12/blocklist"])

    def test_corrupt_uncorroborated_local_only(self):
        self.corrupt([], False)
        self.assertEqual(self.world.posts("/blocklist"), [])
        self.assertEqual(self.key("1:ebook")["exclusions"][0]["reason"], "corrupt")

    def test_corrupt_ignores_events_without_matching_int_book_id(self):
        stray = []
        for eid, bid in ((12, "1"), (13, None), (14, True), (15, 2)):
            ev = {"id": eid, "eventType": "downloadFailed", "sourceTitle": "Rel A", "data": json.dumps({"guid": "g-206", "message": SEGMENT}), "createdAt": iso(T0 - datetime.timedelta(minutes=30))}
            if bid is not None:
                ev["bookId"] = bid
            stray.append(ev)
        self.corrupt(stray, False)
        self.assertEqual(self.world.posts("/blocklist"), [])
        self.assertEqual(self.key("1:ebook")["exclusions"][0]["reason"], "corrupt")

    def test_row_events_strict_book_id_and_subsecond_order(self):
        base = (T0 - datetime.timedelta(minutes=30)).strftime("%Y-%m-%dT%H:%M:%S")
        row = {"id": 206, "guid": "g-206", "title": "Rel A", "bookId": 1, "addedAt": iso(T0 - datetime.timedelta(hours=2))}

        def ev(eid, at, **extra):
            e = {"id": eid, "eventType": "downloadFailed", "sourceTitle": "Rel A", "data": json.dumps({"guid": "g-206"}), "createdAt": base + at}
            e.update(extra)
            return e
        hist = [ev(13, ".100Z", bookId=1), ev(12, ".900Z", bookId=1), ev(14, ".950Z", bookId="1"), ev(15, ".960Z"), ev(16, ".970Z", bookId=None), ev(17, ".980Z", bookId=True), ev(18, ".990Z", bookId=2)]
        events = r.Reconciler(self.env, clock=self.clock).row_events(row, hist, "downloadFailed")
        self.assertEqual([e["id"] for e in events], [12, 13])

    def test_corrupt_without_grab_local_only(self):
        self.setup_key()
        self.row(206, "failed", err=SEGMENT)
        self.world.history[1] = [{"id": 11, "bookId": 1, "eventType": "downloadFailed", "sourceTitle": "Rel A", "data": json.dumps({"guid": "g-206", "message": SEGMENT}), "createdAt": iso(T0)}]
        self.run_pass()
        self.assertEqual(self.world.posts("/blocklist"), [])

    def failure(self, eid, guid, message, at):
        return {"id": eid, "bookId": 1, "eventType": "downloadFailed", "sourceTitle": "Rel A", "data": json.dumps({"guid": guid, "message": message}), "createdAt": iso(at)}

    def test_other_release_corrupt_event_does_not_poison_430(self):
        self.setup_key()
        self.world.breaker = [{"provider": "news", "state": "open", "since": iso(T0 - datetime.timedelta(hours=2))}]
        self.row(95, "failed", err="430 ARTICLE_NOT_FOUND", added=iso(T0 - datetime.timedelta(hours=1)))
        self.world.history[1] = [
            self.failure(22, "g-95", "430 ARTICLE_NOT_FOUND", T0 - datetime.timedelta(minutes=10)),
            self.failure(21, "g-other", SEGMENT, T0 - datetime.timedelta(minutes=20)),
            self.failure(20, "g-95", SEGMENT, T0 - datetime.timedelta(days=3)),
        ]
        self.run_pass()
        ks = self.key("1:ebook")
        self.assertEqual(ks["exclusions"], [])
        self.assertEqual(ks["cooldowns"][0]["reason"], "transient_failure")
        self.assertEqual(ks["phase"], "backoff")
        self.assertEqual(self.world.posts("/blocklist"), [])

    def test_newest_failure_event_used_for_breaker_window(self):
        self.setup_key()
        self.world.breaker = [{"provider": "news", "state": "open", "since": iso(T0 - datetime.timedelta(hours=2))}]
        self.row(95, "failed", err="", added=iso(T0 - datetime.timedelta(hours=6)))
        self.world.history[1] = [
            self.failure(31, "g-95", "430 ARTICLE_NOT_FOUND", T0 - datetime.timedelta(minutes=10)),
            self.failure(30, "g-95", "430 ARTICLE_NOT_FOUND", T0 - datetime.timedelta(hours=5)),
        ]
        self.run_pass()
        ks = self.key("1:ebook")
        self.assertEqual(ks["exclusions"], [])
        self.assertEqual(ks["cooldowns"][0]["reason"], "transient_failure")

    def test_corrupt_events_with_different_guids_not_blocklisted(self):
        self.setup_key()
        self.row(206, "failed", err="failed", added=iso(T0 - datetime.timedelta(hours=2)))
        self.world.history[1] = [
            self.failure(12, "g-other", SEGMENT, T0 - datetime.timedelta(minutes=30)),
            self.failure(11, "g-206", SEGMENT, T0 - datetime.timedelta(hours=1)),
            {"id": 10, "bookId": 1, "eventType": "grabbed", "sourceTitle": "Rel A", "data": "{}", "createdAt": iso(T0 - datetime.timedelta(hours=3))},
        ]
        rc, out = self.run_pass()
        self.assertEqual(self.key("1:ebook")["exclusions"][0]["reason"], "corrupt")
        self.assertEqual(self.world.posts("/blocklist"), [])
        self.assertIn("blocklist skipped key=1:ebook class=uncorroborated", out)

    def test_dual_format_ambiguous_row_one_retry_per_generation(self):
        self.setup_key(media="both")
        self.row(95, "importBlocked", err="download source no longer available in the client — gone")
        self.run_pass()
        self.assertEqual(len(self.world.posts("/retry-import")), 1)
        for _ in range(5):
            self.clock.advance(minutes=40)
            self.run_pass()
        self.assertEqual(len(self.world.posts("/retry-import")), 1)
        st = self.state()
        for fmt in ("ebook", "audiobook"):
            ks = st["keys"]["1:" + fmt]
            self.assertEqual([e["reason"] for e in ks["exclusions"]], ["source_gone"], fmt)
        self.assertEqual(st["genMeta"]["1|95@" + iso(T0)]["retryImports"], 1)

    def test_dual_format_ambiguous_stall_deleted_once(self):
        self.setup_key(media="both")
        self.row(95, "downloading", pct="12.5")
        self.run_pass()
        self.clock.advance(hours=3)
        self.run_pass()
        self.clock.advance(hours=3)
        self.run_pass()
        self.assertEqual(len(self.world.calls_to("DELETE", "/queue/95")), 1)
        st = self.state()
        for fmt in ("ebook", "audiobook"):
            self.assertEqual([e["reason"] for e in st["keys"]["1:" + fmt]["exclusions"]], ["stalled"], fmt)

    def test_audio_language_rejection_is_release_bad(self):
        self.setup_key(media="audiobook")
        self.row(95, "importBlocked", err="audio files declare French, expected English")
        self.world.search[1] = {"results": [res("g-alt", "Rel B m4b")], "debug": HEALTHY}
        rc, out = self.run_pass()
        self.assertNotIn("needs owner", out)
        self.assertEqual(self.world.posts("/retry-import"), [])
        ks = self.key("1:audiobook")
        self.assertEqual(ks["exclusions"][0]["reason"], "release_bad")
        self.assertEqual(self.grabs()[0]["guid"], "g-alt")
        self.assertEqual(self.grabs()[0]["mediaType"], "audiobook")

    def test_progress_events(self):
        self.setup_key()
        row = self.row(95, "downloading", pct="0")
        self.run_pass()
        self.assertIsNone(self.key("1:ebook")["lastProgressAt"])
        self.clock.advance(hours=1)
        row["percentage"] = "5"
        self.run_pass()
        self.assertEqual(self.key("1:ebook")["lastProgressAt"], iso(self.clock()))
        self.clock.advance(hours=1)
        row["status"] = "completed"
        self.run_pass()
        self.assertEqual(self.key("1:ebook")["lastProgressAt"], iso(self.clock()))

    def test_stuck_line_and_14d_safeguard(self):
        self.book(1)
        self.request(1, 1, age_days=2)
        row = self.row(95, "downloading", pct="10")
        rc, out = self.run_pass()
        self.assertNotIn("stuck request", out)
        self.clock.advance(hours=25)
        rc, out = self.run_pass()
        self.assertIn("stuck request req=1 book=1 format=ebook phase=in_flight reason=downloading hours=25", out)
        row["percentage"] = "20"
        rc, out = self.run_pass()
        self.assertNotIn("stuck request", out)
        self.clock.advance(days=13)
        for _ in range(3):
            row["percentage"] = str(float(row["percentage"]) + 1)
            self.clock.advance(minutes=30)
            rc, out = self.run_pass()
        self.assertIn("stuck request req=1", out)
        self.assertIn("age_days=16", out)


class AcquireTests(Base):
    def setup_key(self, media="ebook", bid=1):
        self.book(bid, media=media, title="Book %d" % bid)
        self.request(bid, bid, media=media, age_days=0)

    def test_rotation_five_candidates(self):
        self.setup_key()
        cands = [res("g-c%d" % n, "Cand %d" % n) for n in range(1, 6)]
        self.world.search[1] = {"results": cands, "debug": HEALTHY}
        self.world.grab_status = {"g-c1": 400, "g-c2": 400, "g-c3": 502, "g-c4": 502}
        for _ in range(12):
            if len(self.grabs()) >= 5:
                break
            self.run_pass()
            self.clock.advance(hours=25)
        self.assertEqual([g["guid"] for g in self.grabs()], ["g-c1", "g-c2", "g-c3", "g-c4", "g-c5"])
        self.assertEqual(self.key("1:ebook")["phase"], "in_flight")
        attempts = self.key("1:ebook")["candidateAttempts"]
        self.assertEqual(sorted(e["count"] for e in attempts.values()), [1, 1, 1, 1, 1])

    def test_rotation_three_at_max_backoff(self):
        self.setup_key()
        self.world.search[1] = {"results": [res("g-c%d" % n, "Cand %d" % n) for n in range(1, 4)], "debug": HEALTHY}
        self.world.grab_status = {"g-c1": 400, "g-c2": 400, "g-c3": 400}
        for _ in range(7):
            self.run_pass()
            self.clock.advance(hours=24, minutes=1)
        self.assertEqual([g["guid"] for g in self.grabs()], ["g-c1", "g-c2", "g-c3", "g-c1", "g-c2", "g-c3", "g-c1"])

    def test_rotation_at_six_hour_cadence(self):
        self.setup_key()
        self.world.search[1] = {"results": [res("g-c%d" % n, "Cand %d" % n) for n in range(1, 4)], "debug": HEALTHY}
        self.world.grab_status = {"g-c1": 400, "g-c2": 400, "g-c3": 400}
        for _ in range(4):
            self.run_pass()
            self.clock.advance(hours=6, minutes=1)
        self.assertEqual([g["guid"] for g in self.grabs()], ["g-c1", "g-c2", "g-c3"])
        for _ in range(4):
            self.run_pass()
            self.clock.advance(hours=6, minutes=1)
        self.assertEqual([g["guid"] for g in self.grabs()][:4], ["g-c1", "g-c2", "g-c3", "g-c1"])

    def test_attempts_dropped_on_resolve(self):
        self.setup_key()
        self.world.search[1] = {"results": [res("g-c1", "Cand 1")], "debug": HEALTHY}
        self.world.grab_status = {"g-c1": 400}
        self.run_pass()
        self.assertEqual(len(self.key("1:ebook")["candidateAttempts"]), 1)
        self.book(1, title="Book 1", files=[("ebook", "b.epub")])
        self.abs(self.indexed(1, "ebook"))
        self.run_pass()
        self.assertEqual(self.key("1:ebook")["candidateAttempts"], {})

    def test_last_seen_updated_for_excluded_and_checkpointed_before_grab(self):
        self.setup_key()
        excluded = res("g-x", "Excluded")
        ident, gh = r.release_identity(excluded)
        old = iso(T0 - datetime.timedelta(days=80))
        state = {"version": 2, "intents": [], "requests": {}, "dedupe": {}, "notifications": [], "keys": {"1:ebook": {
            "bookId": 1, "format": "ebook", "requestIds": [1], "source": "book", "phase": "acquiring", "reason": None, "firstSeenAt": old,
            "lastProgressAt": None, "nextAttemptAt": None, "transientStreak": 0, "unknownSince": None, "unknownReason": None, "bulk": {"closed": True},
            "search": {"lastAt": None, "healthyEmpty": [], "exhaustedAt": None, "recheckAt": None}, "gens": {}, "grabs": {},
            "candidateAttempts": {ident: {"count": 3, "lastAt": old, "lastSeenAt": old, "guidHash": gh, "hint": "Excluded"}},
            "exclusions": [{"identity": ident, "guidHash": gh, "hint": "Excluded", "reason": "stalled", "until": iso(T0 + datetime.timedelta(days=5))}],
            "cooldowns": [], "hold": None}}}
        with open(os.path.join(self.state_dir, "state.json"), "w") as fh:
            json.dump(state, fh)
        self.world.search[1] = {"results": [excluded, res("g-ok", "Fine")], "debug": HEALTHY}
        seen = []

        def grab_check():
            seen.append(self.state()["keys"]["1:ebook"]["candidateAttempts"][ident]["lastSeenAt"])

        self.world.fail[("POST", "/api/v1/queue/grab")] = lambda: grab_check()
        self.run_pass()
        self.assertEqual(seen, [iso(T0)])
        self.assertEqual(self.grabs()[0]["guid"], "g-ok")

    def test_seeders_soulseek_and_order(self):
        self.setup_key()
        self.world.search[1] = {"results": [
            res("g-dead", "Dead", proto="torrent", seeders=0),
            res("g-slsk", "Peer", proto="soulseek"),
            res("g-unk", "Unknown seeds", proto="torrent"),
            res("g-live", "Live seeds", proto="torrent", seeders=4),
            res("g-pack", "Pack", pack="1-3"),
            res("g-no", "Not approved", approved=False),
        ], "debug": HEALTHY}
        self.world.grab_status = {"g-live": 400, "g-unk": 400}
        self.run_pass()
        self.clock.advance(hours=25)
        self.run_pass()
        self.clock.advance(hours=25)
        self.run_pass()
        self.assertEqual([g["guid"] for g in self.grabs()], ["g-live", "g-unk", "g-live"])

    def test_grab_body_concrete_and_no_progress(self):
        self.setup_key(media="both")
        self.world.requests[0]["mediaType"] = "audiobook"
        self.world.search[1] = {"results": [res("g-a", "Book 1 m4b")], "debug": HEALTHY}
        self.run_pass()
        body = self.grabs()[0]
        self.assertEqual(body["mediaType"], "audiobook")
        self.assertNotIn("force", body)
        ks = self.key("1:audiobook")
        self.assertIsNone(ks["lastProgressAt"])
        gen, grab = next(iter(ks["grabs"].items()))
        self.assertEqual(grab["format"], "audiobook")
        self.assertTrue(gen.startswith("501@"))

    def test_grab_409_and_404(self):
        self.setup_key()
        self.world.search[1] = {"results": [res("g-a", "A")], "debug": HEALTHY}
        self.world.grab_status = {"g-a": 409}
        self.run_pass()
        self.assertEqual(self.key("1:ebook")["exclusions"][0]["reason"], "held_elsewhere")
        self.reset()
        self.setup_key()
        self.world.search[1] = {"results": [res("g-a", "A")], "debug": HEALTHY}
        self.world.grab_status = {"g-a": 404}
        rc, out = self.run_pass()
        self.assertIn("reason=book_missing", out)

    def test_ambiguous_grab_adopted_next_pass(self):
        self.setup_key()
        cand = res("g-a", "A")
        self.world.search[1] = {"results": [cand], "debug": HEALTHY}

        def landed():
            self.world.queue.append({"id": 77, "guid": "g-a", "title": "A", "size": 100, "indexerId": 1, "protocol": "usenet", "bookId": 1,
                                     "status": "grabbed", "addedAt": iso(self.clock()), "errorMessage": ""})
            return 502, {"error": "bad gateway"}

        self.world.fail[("POST", "/api/v1/queue/grab")] = landed
        self.run_pass()
        self.assertEqual(len(self.state()["intents"]), 1)
        del self.world.fail[("POST", "/api/v1/queue/grab")]
        self.clock.advance(minutes=30)
        rc, out = self.run_pass()
        self.assertIn("intent adopted", out)
        ks = self.key("1:ebook")
        self.assertIn("77@" + iso(T0), ks["grabs"])
        self.assertEqual(ks["cooldowns"], [])
        self.assertEqual(self.state()["intents"], [])

    def test_ambiguous_grab_not_landed_cooldown(self):
        self.setup_key()
        self.world.search[1] = {"results": [res("g-a", "A"), res("g-b", "B")], "debug": HEALTHY}
        self.world.grab_status = {"g-a": 502}
        self.run_pass()
        self.clock.advance(minutes=30)
        rc, out = self.run_pass()
        self.assertIn("class=grab_ambiguous", out)
        ks = self.key("1:ebook")
        self.assertEqual(ks["cooldowns"][0]["reason"], "grab_ambiguous")
        self.assertEqual(ks["phase"], "backoff")

    def test_search_timeout_dedicated(self):
        self.setup_key()
        self.world.search[1] = {"results": [res("g-a", "A")], "debug": HEALTHY}
        self.world.search_delay = 0.6
        self.run_pass(HTTP_TIMEOUT="0.3", SEARCH_TIMEOUT="2")
        self.assertEqual(len(self.grabs()), 1)
        time.sleep(0.4)
        self.reset()
        self.setup_key()
        self.world.search[1] = {"results": [], "debug": HEALTHY}
        self.world.search_delay = 1.0
        rc, out = self.run_pass(SEARCH_TIMEOUT="0.4")
        self.assertIn("class=search_timeout", out)
        ks = self.key("1:ebook")
        self.assertEqual((ks["phase"], ks["reason"]), ("backoff", "search_timeout"))
        self.assertEqual(ks["search"]["healthyEmpty"], [])
        time.sleep(0.7)

    def test_sigterm_during_search(self):
        self.setup_key()
        self.world.search[1] = {"results": [res("g-a", "A")], "debug": HEALTHY}
        self.world.search_hook = lambda: os.kill(os.getpid(), signal.SIGTERM)
        self.world.search_delay = 0.3
        previous = signal.getsignal(signal.SIGTERM)
        try:
            rc, out = self.run_pass()
        finally:
            signal.signal(signal.SIGTERM, previous)
        self.assertEqual(rc, 0)
        self.assertIn("interrupted, state checkpointed", out)
        self.assertNotIn("pass complete", out)
        self.assertEqual(self.grabs(), [])
        self.assertEqual(self.key("1:ebook")["search"]["lastAt"], iso(T0))

    def test_sigterm_before_mutation_leaves_no_intent(self):
        self.setup_key()
        rec = r.Reconciler(dict(self.env), clock=self.clock)
        rec.stop = True
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = rec.run()
        self.assertEqual(rc, 0)
        self.assertIn("interrupted", out.getvalue())
        self.assertEqual(self.searches(), [])
        self.assertEqual(self.state()["intents"], [])

    def test_exhaustion_needs_two_healthy_searches(self):
        self.setup_key()
        self.world.search[1] = {"results": [], "debug": pool(1, COOLING)}
        self.run_pass()
        self.assertEqual(self.key("1:ebook")["reason"], "pool_partial")
        self.clock.advance(hours=7)
        self.world.search[1] = {"results": [], "debug": HEALTHY}
        self.run_pass()
        self.assertEqual(self.key("1:ebook")["phase"], "acquiring")
        self.clock.advance(hours=6, minutes=1)
        rc, out = self.run_pass()
        self.assertEqual(self.key("1:ebook")["phase"], "exhausted")
        self.assertIn("exhausted key=1:ebook", out)
        self.assertEqual(len(self.world.ntfy), 1)
        self.assertNotIn("stuck request", out)
        n = len(self.searches())
        self.clock.advance(days=3)
        self.run_pass()
        self.assertEqual(len(self.searches()), n)
        self.clock.advance(days=5)
        self.run_pass()
        self.assertEqual(len(self.searches()), n + 1)

    def test_minority_unavailable_exhausts_after_two_spaced_searches(self):
        for bad in (RATE_LIMITED, COOLING):
            with self.subTest(bad=bad):
                self.reset()
                self.setup_key()
                self.world.search[1] = {"results": [], "debug": pool(5, bad)}
                self.run_pass()
                ks = self.key("1:ebook")
                self.assertEqual((ks["phase"], ks["reason"]), ("acquiring", "search_empty"))
                self.assertEqual(len(ks["search"]["healthyEmpty"]), 1)
                self.clock.advance(hours=5, minutes=59)
                self.run_pass()
                self.assertEqual(len(self.searches()), 1)
                self.assertNotEqual(self.key("1:ebook")["phase"], "exhausted")
                self.clock.advance(minutes=2)
                rc, out = self.run_pass()
                self.assertEqual(len(self.searches()), 2)
                self.assertEqual(self.key("1:ebook")["phase"], "exhausted")
                self.assertIn("exhausted key=1:ebook", out)
                self.clock.advance(hours=25)
                rc, out = self.run_pass()
                self.assertNotIn("stuck request", out)

    def test_dual_format_exhausts_only_the_answered_format(self):
        self.setup_key(media="both")
        self.world.search[1] = {"results": [], "debug": dual([OK, OK, OK], [OK, RATE_LIMITED, RATE_LIMITED])}
        for _ in range(3):
            self.run_pass()
            ks = self.key("1:audiobook")
            self.assertEqual((ks["phase"], ks["reason"]), ("backoff", "pool_partial"))
            self.assertEqual(ks["search"]["healthyEmpty"], [])
            self.assertIsNone(ks["search"]["exhaustedAt"])
            self.clock.advance(hours=25)
        self.assertEqual(self.key("1:ebook")["phase"], "exhausted")
        self.world.search[1] = {"results": [], "debug": dual([OK, OK, OK], [OK, OK, RATE_LIMITED])}
        for _ in range(2):
            self.run_pass()
            self.clock.advance(hours=7)
        self.assertEqual(self.key("1:audiobook")["phase"], "exhausted")

    def test_unsearched_format_never_exhausts(self):
        for searched, wanted in (("ebook", "audiobook"), ("audiobook", "ebook")):
            with self.subTest(searched=searched):
                self.reset()
                self.book(1, media=searched)
                self.request(1, 1, media=wanted)
                debug = {"query": {"mediaType": searched}, "indexers": leg(searched, OK, OK, OK, categories=[8010])}
                self.world.search[1] = {"results": [], "debug": debug}
                for _ in range(3):
                    self.run_pass()
                    ks = self.key("1:" + wanted)
                    self.assertEqual((ks["phase"], ks["reason"]), ("backoff", "pool_unhealthy"))
                    self.assertEqual(ks["search"]["healthyEmpty"], [])
                    self.clock.advance(hours=25)

    def test_answered_empty_search_resets_transient_streak(self):
        self.setup_key()
        self.world.search[1] = {"results": [], "debug": pool(1, RATE_LIMITED)}
        for _ in range(3):
            self.run_pass()
            self.clock.advance(hours=25)
        self.assertEqual(self.key("1:ebook")["transientStreak"], 3)
        self.world.search[1] = {"results": [], "debug": pool(5, RATE_LIMITED)}
        self.run_pass()
        self.assertEqual(self.key("1:ebook")["transientStreak"], 0)

    def test_confirming_search_is_not_stuck(self):
        self.setup_key()
        self.world.search[1] = {"results": [], "debug": pool(6)}
        self.run_pass()
        self.clock.advance(hours=7)
        self.run_pass()
        self.assertEqual(self.key("1:ebook")["phase"], "exhausted")
        self.clock.advance(days=20)
        rc, out = self.run_pass()
        self.assertEqual(self.key("1:ebook")["reason"], "search_empty")
        self.assertNotIn("stuck request", out)
        self.clock.advance(hours=1)
        rc, out = self.run_pass()
        self.assertEqual((self.key("1:ebook")["phase"], self.key("1:ebook")["reason"]), ("backoff", "search_empty"))
        self.assertNotIn("stuck request", out)
        self.world.search[1] = {"results": [], "debug": pool(1, RATE_LIMITED)}
        self.clock.advance(hours=6)
        rc, out = self.run_pass()
        self.assertIn("stuck request req=1 book=1 format=ebook phase=backoff reason=pool_partial", out)

    def test_history_outage_keeps_confirmation_pending(self):
        self.setup_key()
        self.world.search[1] = {"results": [], "debug": pool(6)}
        self.run_pass()
        self.clock.advance(hours=7)
        self.run_pass()
        self.clock.advance(days=20)
        self.run_pass()
        self.world.fail[("GET", "/api/v1/history")] = 503
        self.clock.advance(hours=1)
        self.run_pass()
        self.assertEqual(self.key("1:ebook")["phase"], "unknown")
        del self.world.fail[("GET", "/api/v1/history")]
        self.clock.advance(hours=1)
        rc, out = self.run_pass()
        self.assertEqual((self.key("1:ebook")["phase"], self.key("1:ebook")["reason"]), ("backoff", "search_empty"))
        self.assertNotIn("stuck request", out)
        self.world.search[1] = {"results": [], "debug": pool(1, RATE_LIMITED)}
        self.clock.advance(hours=5)
        rc, out = self.run_pass()
        self.assertIn("phase=backoff reason=pool_partial", out)
        self.world.fail[("GET", "/api/v1/history")] = 503
        self.clock.advance(minutes=10)
        self.run_pass()
        del self.world.fail[("GET", "/api/v1/history")]
        self.clock.advance(minutes=10)
        rc, out = self.run_pass()
        self.assertEqual(self.key("1:ebook")["phase"], "backoff")
        self.assertIn("stuck request req=1", out)

    def test_majority_or_all_unavailable_never_exhausts(self):
        cases = [
            (pool(3, RATE_LIMITED, RATE_LIMITED, COOLING), "pool_partial"),
            (pool(1, RATE_LIMITED, RATE_LIMITED, COOLING), "pool_partial"),
            (pool(0, RATE_LIMITED, COOLING), "pool_unhealthy"),
        ]
        for debug, reason in cases:
            with self.subTest(debug=debug):
                self.reset()
                self.setup_key()
                self.world.search[1] = {"results": [], "debug": debug}
                for n in range(1, 4):
                    rc, out = self.run_pass()
                    ks = self.key("1:ebook")
                    self.assertEqual((ks["phase"], ks["reason"]), ("backoff", reason))
                    self.assertEqual(ks["search"]["healthyEmpty"], [])
                    self.assertIsNone(ks["search"]["exhaustedAt"])
                    self.assertEqual(len(self.searches()), n)
                    self.clock.advance(hours=25)
                self.assertIn("stuck request req=1", out)

    def test_majority_outage_between_searches_does_not_count(self):
        self.setup_key()
        self.world.search[1] = {"results": [], "debug": pool(5, RATE_LIMITED)}
        self.run_pass()
        self.clock.advance(hours=7)
        self.world.search[1] = {"results": [], "debug": pool(1, RATE_LIMITED, COOLING)}
        self.run_pass()
        ks = self.key("1:ebook")
        self.assertEqual((ks["phase"], ks["reason"]), ("backoff", "pool_partial"))
        self.assertEqual(len(ks["search"]["healthyEmpty"]), 1)
        self.clock.advance(hours=7)
        self.world.search[1] = {"results": [], "debug": pool(5, RATE_LIMITED)}
        self.run_pass()
        self.assertEqual(self.key("1:ebook")["phase"], "exhausted")

    def test_minority_unavailable_with_candidate_grabs_and_clears_empty(self):
        self.setup_key()
        self.world.search[1] = {"results": [], "debug": pool(5, RATE_LIMITED)}
        self.run_pass()
        self.assertEqual(len(self.key("1:ebook")["search"]["healthyEmpty"]), 1)
        self.clock.advance(hours=7)
        self.world.search[1] = {"results": [res("g-a", "A")], "debug": pool(5, RATE_LIMITED)}
        self.run_pass()
        ks = self.key("1:ebook")
        self.assertEqual((ks["phase"], ks["reason"]), ("in_flight", "grabbed"))
        self.assertEqual(ks["search"]["healthyEmpty"], [])
        self.assertEqual(len(self.grabs()), 1)

    def test_minority_unavailable_with_held_candidates_does_not_exhaust(self):
        self.setup_key()
        self.world.breaker = [{"provider": "news", "state": "open", "since": iso(T0)}]
        self.world.search[1] = {"results": [res("g-a", "A")], "debug": pool(5, RATE_LIMITED)}
        for _ in range(3):
            self.run_pass()
            ks = self.key("1:ebook")
            self.assertEqual((ks["phase"], ks["reason"]), ("backoff", "candidates_held"))
            self.assertEqual(ks["search"]["healthyEmpty"], [])
            self.clock.advance(hours=25)

    def test_held_candidates_do_not_exhaust(self):
        self.setup_key()
        self.world.breaker = [{"provider": "news", "state": "open", "since": iso(T0)}]
        self.world.search[1] = {"results": [res("g-a", "A")], "debug": HEALTHY}
        for _ in range(3):
            self.run_pass()
            self.clock.advance(hours=25)
        self.assertNotEqual(self.key("1:ebook")["phase"], "exhausted")
        self.assertEqual(self.grabs(), [])

    def test_bulk_used_when_clean(self):
        self.world.breaker = []
        self.setup_key()
        self.world.bulk = {"results": {"1": {"ok": True, "queued": True, "runId": "r-1"}}}
        self.run_pass()
        self.assertEqual(self.world.posts("/wanted/bulk")[0][3], {"ids": [1], "action": "search"})
        self.assertEqual(self.searches(), [])
        self.assertEqual(self.key("1:ebook")["bulk"]["runId"], "r-1")

    def test_bulk_disallowed_conditions(self):
        self.setup_key()
        self.world.repair_status = 500
        self.run_pass()
        self.assertEqual(self.world.posts("/wanted/bulk"), [])
        self.assertEqual(len(self.searches()), 1)
        self.reset()
        self.setup_key(media="both")
        self.world.requests[0]["mediaType"] = "ebook"
        self.run_pass()
        self.assertEqual(self.world.posts("/wanted/bulk"), [])

    def split_formats(self):
        self.world.breaker = []
        self.book(1, media="both", title="Book 1")
        self.request(1, 1, media="ebook", age_days=0)
        self.request(2, 1, media="audiobook", age_days=0)
        self.world.bulk = lambda body: {"results": {str(i): {"ok": True, "queued": True, "runId": "r-%d" % i} for i in body["ids"]}}
        self.world.search[1] = {"results": [res("g-e", "Book 1 epub"), res("g-a", "Book 1 m4b")], "debug": HEALTHY}

    def assert_ebook_interactive(self):
        self.assertEqual(self.world.posts("/wanted/bulk"), [])
        self.assertEqual([c[1] for c in self.searches()], ["/api/v1/book/1/search"])
        self.assertEqual([(g["guid"], g["mediaType"]) for g in self.grabs()], [("g-e", "ebook")])

    def test_bulk_blocked_by_held_sibling_format(self):
        self.split_formats()
        rc, out = self.run_pass(OWNER_REVIEW=json.dumps({"2": "narrator mismatch"}))
        self.assertEqual(self.key("1:audiobook")["phase"], "owner_required")
        self.assert_ebook_interactive()
        self.reset()
        self.split_formats()
        requests = {"1": {"keys": ["1:ebook"], "resolvedAt": None, "unknownSince": None, "unknownReason": None},
                    "2": {"keys": ["1:audiobook"], "resolvedAt": None, "unknownSince": None, "unknownReason": None}}
        self.seed_state({"1:ebook": self.key_seed(1, "ebook", [1], bulk={}),
                         "1:audiobook": self.key_seed(1, "audiobook", [2], bulk={}, nextAttemptAt=iso(T0 + datetime.timedelta(hours=5)))}, requests)
        self.run_pass()
        self.assertEqual(self.key("1:audiobook")["phase"], "backoff")
        self.assert_ebook_interactive()
        self.reset()
        self.split_formats()
        self.run_pass()
        self.assertEqual(self.world.posts("/wanted/bulk")[0][3], {"ids": [1], "action": "search"})
        self.assertEqual(self.searches(), [])

    def test_bulk_immediate_outcomes(self):
        for bid in (186, 187, 188, 189, 190):
            self.setup_key(bid=bid)
        self.world.bulk = {"results": {
            "186": {"ok": True, "searchSkipped": "no_format_needed"},
            "187": {"ok": True, "queued": True, "runId": "r-187"},
            "188": {"ok": True, "queued": True},
            "189": {"ok": False, "error": "book not found"},
            "190": {"ok": True, "searchSkipped": "no_searcher"}}}
        orig = self.world.handle

        def handle(method, path, query, body, headers):
            if method == "GET" and path == "/api/v1/book/189" and self.world.posts("/wanted/bulk"):
                self.world.record(method, path, query, body)
                return 404, {"error": "book not found"}
            return orig(method, path, query, body, headers)

        self.world.handle = handle
        rc, out = self.run_pass()
        self.assertEqual(sorted(self.world.posts("/wanted/bulk")[0][3]["ids"]), [186, 187, 188, 189, 190])
        k = {b: self.key("%d:ebook" % b) for b in (186, 187, 188, 189, 190)}
        self.assertEqual((k[186]["phase"], k[186]["reason"]), ("owner_required", "bindery_disk_disagree"))
        self.assertTrue(k[186]["bulk"]["closed"])
        self.assertEqual(k[187]["bulk"]["runId"], "r-187")
        self.assertIsNone(k[188]["bulk"]["runId"])
        self.assertEqual(k[188]["bulk"]["at"], iso(T0))
        self.assertEqual((k[189]["phase"], k[189]["reason"]), ("owner_required", "book_missing"))
        self.assertTrue(k[190]["bulk"]["closed"])
        self.assertIn("bulk skipped key=190:ebook class=no_searcher", out)
        self.assertEqual([c[1] for c in self.searches()], ["/api/v1/book/190/search"])
        self.assertEqual(len([n for n in self.world.ntfy]), 2)

    def test_bulk_book_not_found_but_present_is_transient(self):
        self.setup_key()
        self.world.bulk = {"results": {"1": {"ok": False, "error": "book not found"}}}
        self.run_pass()
        ks = self.key("1:ebook")
        self.assertEqual((ks["phase"], ks["reason"]), ("backoff", "bulk_error"))
        self.assertTrue(ks["bulk"]["closed"])

    def test_bulk_no_format_needed_with_disk_resolves_path(self):
        self.book(1, files=[("ebook", "b.epub")])
        self.request(1, 1)
        self.abs({}, generation=1)
        self.run_pass()
        self.assertEqual(self.world.posts("/wanted/bulk"), [])
        self.assertEqual(self.key("1:ebook")["phase"], "verifying_abs")

    def test_bulk_unexpected_shapes(self):
        shapes = {"1": {"ok": True, "searchSkipped": "nothing_wanted"}, "2": {"ok": True, "searchSkipped": "auto_grab_disabled"},
                  "3": {"ok": True, "searchSkipped": "weird"}, "4": {"ok": True}}
        for bid in (1, 2, 3, 4, 5):
            self.setup_key(bid=bid)
        self.world.bulk = {"results": shapes}
        rc, out = self.run_pass()
        for bid in (1, 2, 3, 4, 5):
            self.assertTrue(self.key("%d:ebook" % bid)["bulk"]["closed"], bid)
        self.assertIn("key=1:ebook class=unexpected_skip", out)
        self.assertIn("key=4:ebook class=unexpected_ok", out)
        self.assertIn("key=5:ebook class=bulk_result_missing", out)
        self.assertEqual(len(self.searches()), 3)

    def test_bulk_whole_request_failure(self):
        self.setup_key()
        self.world.bulk = (500, {"error": "x"})
        self.run_pass()
        ks = self.key("1:ebook")
        self.assertTrue(ks["bulk"]["ambiguous"])
        self.assertTrue(ks["bulk"]["closed"])
        self.assertEqual(ks["phase"], "backoff")

    def test_bulk_auto_grab_disabled(self):
        self.setup_key(bid=1)
        self.setup_key(bid=2)
        self.world.bulk = {"results": {"1": {"ok": False, "code": "auto_grab_disabled", "error": "automatic grabbing is disabled, x"},
                                       "2": {"ok": True, "searchSkipped": "no_searcher"}}}
        rc, out = self.run_pass()
        self.assertEqual(self.searches(), [])
        self.assertEqual(self.grabs(), [])
        self.assertIn("reason=auto_grab_disabled", out)
        self.assertEqual(len(self.world.ntfy), 1)

    def test_bulk_follow_up(self):
        self.setup_key(bid=1)
        self.setup_key(bid=2)
        self.world.bulk = {"results": {"1": {"ok": True, "queued": True, "runId": "r-1"}, "2": {"ok": True, "queued": True}}}
        self.world.runs["r-1"] = {"id": "r-1", "state": "running", "bookId": 1}
        self.run_pass()
        self.clock.advance(minutes=30)
        self.run_pass()
        self.assertEqual(self.key("1:ebook")["reason"], "bulk_pending")
        self.assertEqual(self.key("2:ebook")["reason"], "bulk_pending")
        self.clock.advance(hours=2)
        self.world.runs["r-1"] = {"id": "r-1", "state": "finished", "bookId": 1, "outcome": "nothing approved"}
        self.run_pass()
        self.assertTrue(self.key("2:ebook")["bulk"]["noRow"])
        self.assertTrue(self.key("1:ebook")["bulk"]["closed"])
        self.assertEqual(sorted(c[1] for c in self.searches()), ["/api/v1/book/1/search", "/api/v1/book/2/search"])

    def test_dry_run_budget_and_no_mutation(self):
        for bid in range(1, 6):
            self.setup_key(bid=bid)
            self.world.search[bid] = {"results": [res("g-%d" % bid, "R %d" % bid, proto="torrent", seeders=3)], "debug": HEALTHY}
        self.world.repair_status = 500
        rc, out = self.run_pass("dry-run")
        self.assertEqual(len(self.searches()), 3)
        self.assertIn("would grab key=1:ebook candidate=\"R 1\"", out)
        self.clock.advance(hours=1)
        self.run_pass("dry-run")
        self.assertEqual(len(self.searches()), 5)
        self.clock.advance(hours=1)
        self.run_pass("dry-run")
        self.assertEqual(len(self.searches()), 5)
        self.clock.advance(hours=23)
        self.run_pass("dry-run")
        self.assertEqual(len(self.searches()), 8)
        mutations = [c for c in self.world.calls if c[0] in ("POST", "DELETE") and not c[1].endswith("/search")]
        self.assertEqual(mutations, [])
        self.assertFalse(os.path.exists(os.path.join(self.state_dir, "state.json")))
        self.assertEqual(self.world.ntfy, [])


class OutboxTests(Base):
    def test_outbox_durable_and_failure_line(self):
        self.request(11, None, kind="author")
        self.world.ntfy_status = 500
        rc, out = self.run_pass()
        st = self.state()
        self.assertEqual(len(st["notifications"]), 1)
        self.assertEqual(st["notifications"][0]["attempts"], 1)
        self.assertEqual(st["notifications"][0]["lastClass"], "http_5xx")
        self.assertNotIn("notification delivery failing", out)
        self.world.ntfy_status = 403
        for _ in range(10):
            self.clock.advance(hours=3)
            rc, out = self.run_pass()
        st = self.state()
        self.assertEqual(len(st["notifications"]), 1)
        self.assertIn("notification delivery failing pending=1 oldest_hours=30 last_class=http_4xx", out)
        self.world.ntfy_status = 200
        self.clock.advance(hours=7)
        rc, out = self.run_pass()
        self.assertEqual(self.state()["notifications"], [])
        self.assertNotIn("delivery failing", out)
        self.assertIn("pending_notifications=0", out)

    def test_enqueue_checkpoint_before_post(self):
        self.request(11, None, kind="author")
        seen = []
        self.world.ntfy_hook = lambda: seen.append(len(self.state()["notifications"]))
        self.run_pass()
        self.assertEqual(seen, [1])
        self.assertEqual(len(self.world.ntfy), 1)
        path, title, body = self.world.ntfy[0]
        self.assertEqual(path, "/ntfy/books-requests")
        self.assertIn("no_author_ref", body)

    def test_flush_on_sigterm_path_and_inventory_abort(self):
        self.request(11, None, kind="author")
        self.world.ntfy_status = 500
        self.run_pass()
        self.world.ntfy_status = 200
        self.clock.advance(hours=1)
        self.world.fail[("GET", "/api/v1/requests/queue")] = 500
        rc, out = self.run_pass()
        self.assertEqual(rc, 1)
        self.assertEqual(self.state()["notifications"], [])

    def test_state_mode(self):
        self.request(11, None, kind="author")
        self.run_pass()
        self.assertEqual(stat.S_IMODE(os.stat(os.path.join(self.state_dir, "state.json")).st_mode), 0o600)


if __name__ == "__main__":
    unittest.main()
