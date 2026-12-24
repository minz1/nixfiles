import base64
import datetime
import hashlib
import json
import os
import re
import signal
import socket
import stat
import sys
import threading
import traceback
import unicodedata
import urllib.error
import urllib.parse
import urllib.request

MEDIA_EXT = {
    "ebook": (".epub", ".pdf", ".mobi", ".azw", ".azw3", ".kfx", ".fb2", ".djvu", ".cbz", ".cbr"),
    "audiobook": (".m4b", ".mp3", ".m4a", ".aac", ".flac", ".opus", ".ogg", ".oga", ".wma", ".wav", ".mka"),
}
ROOT_DIRS = {"ebook": "ebooks", "audiobook": "audiobooks"}
FORMATS = ("ebook", "audiobook")
CATEGORY_FORMATS = {7: "ebook", 3: "audiobook"}

H = datetime.timedelta(hours=1)
M = datetime.timedelta(minutes=1)
D = datetime.timedelta(days=1)

REQUEST_PAGE = 200
BOOK_PAGE = 500
BULK_MAX = 5
SEARCH_MAX = 3
SEARCH_CADENCE = 6 * H
DRY_SEARCH_CADENCE = 24 * H
STALL_SPAN = 6 * H
ATTEMPT_STALE = 90 * D
ATTEMPT_CAP = 200
NOTIFY_BUDGET = 60
ABS_FRESH = 15 * M

CORRUPT_MARKER = "segment numbers are not contiguous"

VOLUME_RE = re.compile(r"(?:\b(?:book|vol(?:ume)?|part|no\.?)|(?<!\w)#)\s*(\d{1,3}(?:\.\d+)?)\b", re.I)
NUMBER_WORDS = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty"]
ROMANS = ["i", "ii", "iii", "iv", "v", "vi", "vii", "viii", "ix", "x", "xi", "xii", "xiii", "xiv", "xv", "xvi", "xvii", "xviii", "xix", "xx"]
WORD_RE = re.compile(r"\b(?:book|volume|part)\s+(" + "|".join(NUMBER_WORDS) + r")\b", re.I)
ROMAN_RE = re.compile(r"\b(?:book|volume|part)\s+(" + "|".join(sorted(ROMANS, key=len, reverse=True)) + r")\b", re.I)
TRAILING_RE = re.compile(r"\s(\d{1,3})$")

RELEASE_BAD = (
    "download looks like video content",
    "Use manual import to override, or allow the format in the quality profile",
    "file declares ",
    "audio files declare ",
    "the file says it is ",
    "the files contain ",
    "release is titled ",
    "nothing was imported: the only ebook files",
    "soulseek",
)
CONFIG_UNSAFE = (
    "no library directory configured",
    "import refused:",
    "destination invalid",
    "audiobook import refused:",
    "refused:",
    "audiobook move refused:",
    "file(s) failed to import",
    "audiobook not imported:",
    "this book already has an audiobook",
    "collision",
    "naming",
)
ARCHIVE_ONLY = "this download holds only an archive"
RECOVERABLE = (
    ("import retry limit reached", "import_exhausted", 2),
    ("download source no longer available", "source_gone", 1),
    ("audiobook source unavailable", "source_gone", 1),
    ("the download client still reports this download as complete", "source_absent", 1),
    (ARCHIVE_ONLY, "archive_only", 1),
)

AUDIO_TOKENS = ("m4b", "mp3", "audiobook", "flac", "aac", "unabridged", "narrated")
EBOOK_TOKENS = ("epub", "mobi", "azw3", "azw", "pdf", "ebook", "kindle")


class Interrupted(Exception):
    pass


class InventoryError(Exception):
    def __init__(self, cls):
        super().__init__(cls)
        self.cls = cls


class Unknown(Exception):
    def __init__(self, reason):
        super().__init__(reason)
        self.reason = reason


class Missing(Exception):
    pass


class NetError(Exception):
    def __init__(self, cls):
        super().__init__(cls)
        self.cls = cls


def log(msg):
    print("bindery-reconcile: " + msg, flush=True)


def utcnow():
    return datetime.datetime.now(datetime.timezone.utc)


def iso(ts):
    if ts is None:
        return None
    return ts.astimezone(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_ts(value):
    if not isinstance(value, str) or not value:
        return None
    value = value.replace("Z", "+00:00")
    match = re.match(r"^(.*T\d\d:\d\d:\d\d)\.(\d+)(.*)$", value)
    if match:
        value = match.group(1) + "." + match.group(2)[:6].ljust(6, "0") + match.group(3)
    try:
        ts = datetime.datetime.fromisoformat(value)
    except ValueError:
        return None
    if ts.tzinfo is None:
        ts = ts.replace(tzinfo=datetime.timezone.utc)
    return ts


def atomic_write(path, data, mode):
    directory = os.path.dirname(path) or "."
    tmp = os.path.join(directory, "." + os.path.basename(path) + ".tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    try:
        os.fchmod(fd, mode)
        os.write(fd, json.dumps(data, indent=1, sort_keys=True).encode())
        os.fsync(fd)
    finally:
        os.close(fd)
    os.replace(tmp, path)


def load_json(path):
    try:
        with open(path) as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def read_secret(path):
    with open(path) as fh:
        return fh.read().strip()


def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()[:16]


def normalise(text):
    text = unicodedata.normalize("NFKD", text or "")
    text = "".join(c for c in text if not unicodedata.combining(c)).lower()
    text = re.sub(r"[^\w\s]|_", " ", text)
    text = re.sub(r"\s+", " ", text).strip()
    return re.sub(r"^(?:the|a|an) ", "", text)


def tokens(text):
    return set(normalise(text).split())


def release_identity(result):
    indexer = result.get("indexerId")
    title = normalise(result.get("title") or "")
    size = result.get("size") or 0
    return "i:" + sha("v1|%s|%s|%s" % (indexer, title, size)), "g:" + sha(result.get("guid") or "")


def hint(title):
    return (title or "")[:60]


def volumes(text):
    out = set()
    for match in VOLUME_RE.finditer(text or ""):
        out.add(float(match.group(1)))
    for match in WORD_RE.finditer(text or ""):
        out.add(float(NUMBER_WORDS.index(match.group(1).lower()) + 1))
    for match in ROMAN_RE.finditer(text or ""):
        out.add(float(ROMANS.index(match.group(1).lower()) + 1))
    match = TRAILING_RE.search((text or "").strip())
    if match:
        out.add(float(match.group(1)))
    return out


def variants(full):
    out = {"full": full}
    parts = re.split(r":| - ", full, maxsplit=1)
    out["main"] = parts[0]
    if len(parts) > 1 and len(tokens(parts[1])) >= 2:
        out["sub"] = parts[1]
    return out


def jaccard(a, b):
    if not a or not b:
        return 0.0
    return len(a & b) / len(a | b)


def title_similarity(expected, actual_title, actual_subtitle):
    actual_full = actual_title + (": " + actual_subtitle if actual_subtitle else "")
    ev = variants(expected)
    av = variants(actual_full)
    sim = 0.0
    for e in ev.values():
        for a in av.values():
            sim = max(sim, jaccard(tokens(e), tokens(a)))
    contains = False
    for e in (ev["full"], ev["main"]):
        for a in (av["full"], av["main"]):
            ne, na = " " + normalise(e) + " ", " " + normalise(a) + " "
            if ne.strip() and na.strip() and (ne in na or na in ne):
                contains = True
    return sim, contains


def identity_rule(expected_title, expected_author, item):
    actual_title = item.get("title") or ""
    subtitle = item.get("subtitle") or ""
    actual_full = actual_title + (": " + subtitle if subtitle else "")
    ve = volumes(expected_title)
    va = volumes(actual_full)
    if ve and va and not (ve & va):
        return "volume_conflict"
    sim, contains = title_similarity(expected_title, actual_title, subtitle)
    if sim < 0.34 and not contains:
        return "title_mismatch"
    ae = tokens(expected_author)
    aa = tokens(item.get("authorName") or "")
    if ae and aa and not (ae & aa):
        return "author_mismatch"
    return None


def classify_blocked(message, content_check):
    message = message or ""
    if content_check:
        return "release_bad", "content_check", 0
    for marker in RELEASE_BAD:
        if marker in message:
            return "release_bad", "release_bad", 0
    if message.startswith("incomplete download: ") and "Bindery stopped waiting after" in message:
        return "recoverable", "import_exhausted", 2
    for marker in CONFIG_UNSAFE:
        if marker in message:
            return "config", "import_blocked", 0
    for marker, reason, budget in RECOVERABLE:
        if marker in message:
            return "recoverable", reason, budget
    return "unclassified", "import_blocked", 0


def parse_pct(value):
    if value is None:
        return None
    try:
        return float(str(value).strip().rstrip("%"))
    except ValueError:
        return None


def is_media_file(path, root_real, fmt):
    if not path.lower().endswith(MEDIA_EXT[fmt]):
        return False
    try:
        st = os.lstat(path)
    except OSError:
        return False
    if not stat.S_ISREG(st.st_mode) or st.st_size <= 0:
        return False
    return os.path.realpath(path).startswith(root_real + os.sep)


def has_media(directory, root_real, fmt):
    if os.path.islink(directory):
        return False
    for dirpath, dirnames, names in os.walk(directory, followlinks=False):
        dirnames[:] = sorted(d for d in dirnames if not os.path.islink(os.path.join(dirpath, d)))
        if any(is_media_file(os.path.join(dirpath, n), root_real, fmt) for n in sorted(names)):
            return True
    return False


def same_book(event, bid):
    eb = event.get("bookId")
    return isinstance(eb, int) and not isinstance(eb, bool) and eb == bid


def history_data(event):
    data = event.get("data")
    if isinstance(data, str):
        try:
            data = json.loads(data)
        except ValueError:
            return {}
    return data if isinstance(data, dict) else {}


def result_format(result, book):
    rmt = result.get("mediaType") or ""
    if rmt in FORMATS:
        return rmt
    bmt = book.get("mediaType") or ""
    if bmt in FORMATS:
        return bmt
    if bmt == "both":
        words = set(re.split(r"[^a-z0-9]+", (result.get("title") or "").lower()))
        audio = any(t in words for t in AUDIO_TOKENS)
        ebook = any(t in words for t in EBOOK_TOKENS)
        if audio and not ebook:
            return "audiobook"
        if ebook and not audio:
            return "ebook"
    return None


def debug_format(entry):
    families = {c // 1000 for c in entry.get("categories") or []}
    return CATEGORY_FORMATS.get(families.pop()) if len(families) == 1 else None


def indexer_answered(entries, fmt):
    own = [e for e in entries if debug_format(e) == fmt] or [e for e in entries if debug_format(e) is None]
    return bool(own) and not any(e.get("skipped") or e.get("error") for e in own)


def pool_health(debug, fmt):
    indexers = (debug or {}).get("indexers") if isinstance(debug, dict) else None
    if not isinstance(indexers, list):
        return "unhealthy"
    query = debug.get("query")
    searched = str(query.get("mediaType")).lower() if isinstance(query, dict) else ""
    if searched in FORMATS and searched != fmt:
        return "unhealthy"
    enabled = {}
    for i in indexers:
        if isinstance(i, dict) and i.get("enabled"):
            enabled.setdefault(i.get("indexerId"), []).append(i)
    answered = sum(indexer_answered(entries, fmt) for entries in enabled.values())
    if not answered:
        return "unhealthy"
    if answered * 2 <= len(enabled):
        return "partial"
    return "healthy"


def prune_attempts(attempts, seen_ids, seen_hashes, now):
    def in_s(ident, entry):
        return ident in seen_ids or entry.get("guidHash") in seen_hashes

    for ident, entry in attempts.items():
        if in_s(ident, entry):
            entry["lastSeenAt"] = iso(now)
    for ident in list(attempts):
        entry = attempts[ident]
        if in_s(ident, entry):
            continue
        seen = parse_ts(entry.get("lastSeenAt"))
        if seen is None or now - seen > ATTEMPT_STALE:
            del attempts[ident]
    if len(attempts) > ATTEMPT_CAP:
        outside = sorted(
            (i for i, e in attempts.items() if not in_s(i, e)),
            key=lambda i: (attempts[i].get("lastSeenAt") or "", attempts[i].get("lastAt") or "", i),
        )
        for ident in outside:
            if len(attempts) <= ATTEMPT_CAP:
                break
            del attempts[ident]


def http_class(status):
    if status == 401:
        return "http_401"
    if status >= 500:
        return "http_5xx"
    return "http_4xx"


class Http:
    def __init__(self, headers):
        self.headers = headers

    def call(self, method, url, body=None, timeout=20, raw_body=None, extra=None):
        headers = dict(self.headers)
        headers["Accept"] = "application/json"
        if extra:
            headers.update(extra)
        data = raw_body
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(url, data=data, method=method, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                status, raw = resp.status, resp.read()
        except urllib.error.HTTPError as exc:
            status = exc.code
            try:
                raw = exc.read()
            except OSError:
                raw = b""
            finally:
                exc.close()
        except (socket.timeout, TimeoutError):
            raise NetError("timeout")
        except urllib.error.URLError as exc:
            if isinstance(exc.reason, (socket.timeout, TimeoutError)):
                raise NetError("timeout")
            raise NetError("network")
        except (OSError, ValueError):
            raise NetError("network")
        payload = None
        if raw:
            try:
                payload = json.loads(raw)
            except ValueError:
                payload = None
        return status, payload


class Reconciler:
    def __init__(self, env, clock=utcnow):
        self.env = env
        self.clock = clock
        self.mode = "enforce" if env.get("MODE") == "enforce" else "dry-run"
        self.bindery = env["BINDERY_URL"].rstrip("/") + "/api/v1"
        self.decypharr = env.get("DECYPHARR_URL", "").rstrip("/")
        self.ntfy_url = env.get("NTFY_URL", "").rstrip("/")
        self.ntfy_topic = env.get("NTFY_TOPIC", "books-requests")
        self.ntfy_user = env.get("NTFY_USER", "")
        self.ready_file = env["READY_FILE"]
        self.state_dir = env["STATE_DIR"]
        self.verify_dir = env["VERIFY_DIR"]
        self.books_root = env.get("BOOKS_ROOT", "/data/books")
        self.http_timeout = float(env.get("HTTP_TIMEOUT", 20))
        self.search_timeout = float(env.get("SEARCH_TIMEOUT", 90))
        self.ntfy_timeout = float(env.get("NTFY_TIMEOUT", 10))
        self.notify_budget = float(env.get("NOTIFY_BUDGET", NOTIFY_BUDGET))
        try:
            review = json.loads(env.get("OWNER_REVIEW") or "{}")
        except ValueError:
            review = {}
        self.owner_review = {str(k): str(v) for k, v in review.items()} if isinstance(review, dict) else {}
        self.api_key_file = env["API_KEY_FILE"]
        self.decypharr_token_file = env.get("DECYPHARR_TOKEN_FILE")
        self.ntfy_password_file = env.get("NTFY_PASSWORD_FILE")
        self.state_path = os.path.join(self.state_dir, "state.json")
        self.dry_path = os.path.join(self.state_dir, "dryrun.json")
        self.stop = False

    def request_stop(self, *_):
        self.stop = True

    def check_stop(self):
        if self.stop:
            raise Interrupted()

    @property
    def enforce(self):
        return self.mode == "enforce"

    def now(self):
        return self.clock()

    def load(self):
        state = load_json(self.state_path)
        if state is None and os.path.exists(self.state_path) and self.enforce:
            os.replace(self.state_path, self.state_path + ".corrupt-" + self.now().strftime("%Y%m%dT%H%M%S"))
        if not state or state.get("version") != 2:
            state = {}
        state.setdefault("version", 2)
        for name, default in (("intents", []), ("keys", {}), ("requests", {}), ("dedupe", {}), ("notifications", []), ("genMeta", {})):
            if not isinstance(state.get(name), type(default)):
                state[name] = default
        self.state = state
        dry = load_json(self.dry_path) or {}
        self.dry = {"searches": dict(dry.get("searches") or {}), "unknown": dict(dry.get("unknown") or {})}

    def save(self):
        if self.enforce:
            self.state["updatedAt"] = iso(self.now())
            atomic_write(self.state_path, self.state, 0o600)
            return
        unknown = {}
        for k, ks in self.state["keys"].items():
            if ks.get("unknownSince"):
                unknown["key:" + k] = {"since": ks["unknownSince"], "reason": ks.get("unknownReason")}
        for rid, rs in self.state["requests"].items():
            if rs.get("unknownSince"):
                unknown["req:" + rid] = {"since": rs["unknownSince"], "reason": rs.get("unknownReason")}
        self.dry["unknown"] = unknown
        atomic_write(self.dry_path, self.dry, 0o600)

    def mutate(self, what):
        if self.enforce:
            return True
        log("would " + what)
        return False

    def bapi(self, method, path, query=None, body=None, timeout=None):
        url = self.bindery + path
        if query:
            url += "?" + urllib.parse.urlencode(query)
        return self.bhttp.call(method, url, body=body, timeout=timeout or self.http_timeout)

    def get_json(self, path, query=None):
        try:
            status, data = self.bapi("GET", path, query)
        except NetError as exc:
            return None, exc.cls
        if status != 200:
            return status, http_class(status)
        return data, None

    def run(self):
        self.pass_start = self.now()
        self.load()
        if threading.current_thread() is threading.main_thread():
            signal.signal(signal.SIGTERM, self.request_stop)
        try:
            self.flush()
            try:
                self.bhttp = Http({"X-Api-Key": read_secret(self.api_key_file)})
            except OSError:
                log("inventory failed class=credentials")
                self.save()
                return 1
            if not os.path.exists(self.ready_file):
                log("skipped, bindery not ready")
                self.save()
                return 0
            try:
                self.inventory()
            except InventoryError as exc:
                log("inventory failed class=" + exc.cls)
                self.save()
                return 1
            self.resolve_intents()
            self.evaluate()
            self.acquire()
            self.report()
            self.prune_keys()
            self.save()
            self.flush()
            self.save()
            log("pass complete requests=%d keys=%d resolved=%d unknown=%d pending_notifications=%d" % (
                self.request_count, len(self.pass_keys), self.count_phase("resolved"), self.unknown_count, len(self.state["notifications"])))
            return 0
        except Interrupted:
            self.save()
            log("interrupted, state checkpointed")
            return 0

    def flush(self):
        pending = self.state["notifications"]
        if not self.enforce or not pending:
            self.failure_line()
            return
        start = self.now()
        deadline = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(seconds=self.notify_budget)
        try:
            password = read_secret(self.ntfy_password_file) if self.ntfy_password_file else ""
        except OSError:
            password = None
        for entry in list(pending):
            if self.stop:
                break
            if datetime.datetime.now(datetime.timezone.utc) >= deadline:
                break
            due = parse_ts(entry.get("nextAt"))
            if due is not None and due > start:
                continue
            cls = None
            if password is None:
                cls = "credentials"
            else:
                auth = base64.b64encode(("%s:%s" % (self.ntfy_user, password)).encode()).decode()
                http = Http({"Authorization": "Basic " + auth})
                headers = {"Title": entry.get("title") or "Bindery request", "Priority": str(entry.get("priority") or 3), "Tags": "books"}
                try:
                    status, _ = http.call("POST", self.ntfy_url + "/" + self.ntfy_topic, raw_body=(entry.get("message") or "").encode(), timeout=self.ntfy_timeout, extra=headers)
                    if not 200 <= status < 300:
                        cls = http_class(status)
                except NetError as exc:
                    cls = exc.cls
            if cls is None:
                pending.remove(entry)
            else:
                entry["attempts"] = int(entry.get("attempts") or 0) + 1
                entry["lastClass"] = cls
                delay = min(6 * H, 15 * M * (2 ** min(entry["attempts"], 5)))
                entry["nextAt"] = iso(self.now() + delay)
            self.save()
        self.failure_line()

    def failure_line(self):
        pending = self.state["notifications"]
        if not pending:
            return
        oldest = min((parse_ts(e.get("createdAt")) for e in pending if parse_ts(e.get("createdAt"))), default=None)
        if oldest is None:
            return
        hours = (self.now() - oldest).total_seconds() / 3600
        if hours > 24:
            last = [e.get("lastClass") for e in pending if e.get("lastClass")]
            log("notification delivery failing pending=%d oldest_hours=%d last_class=%s" % (len(pending), int(hours), last[-1] if last else "none"))

    def notify(self, dedupe_key, title, message, priority=3):
        dedupe = self.state["dedupe"]
        if dedupe_key in dedupe:
            return False
        if not self.enforce:
            log("would notify dedupe=" + dedupe_key)
            return False
        now = iso(self.now())
        dedupe[dedupe_key] = now
        self.state["notifications"].append({
            "id": sha(dedupe_key + now), "dedupeKey": dedupe_key, "createdAt": now, "attempts": 0,
            "nextAt": None, "lastClass": None, "title": title, "message": message, "priority": priority,
        })
        self.save()
        return True

    def notify_owner(self, dedupe_key, title, message):
        dedupe = self.state["dedupe"]
        first = parse_ts(dedupe.get(dedupe_key))
        if first is None:
            self.notify(dedupe_key, title, message, 4)
            return
        year, week, _ = self.now().isocalendar()
        fy, fw, _ = first.isocalendar()
        if (year, week) != (fy, fw):
            self.notify("%s:r%d-W%02d" % (dedupe_key, year, week), title, "Reminder: " + message, 3)

    def inventory(self):
        self.requests = self.fetch_requests()
        data, err = self.get_json("/queue")
        if err or not isinstance(data, dict) or not isinstance(data.get("items"), list):
            raise InventoryError(err if isinstance(err, str) else "queue_shape")
        self.queue = [x for x in data["items"] if isinstance(x, dict)]
        self.queue_partial = bool(data.get("partial") or data.get("staleClients"))
        self.books = {}
        self.histories = {}
        self.breaker = self.fetch_breaker()
        self.abs_valid, self.abs_inventory = self.load_abs()
        self.default_type = False
        self.default_type_failed = False

    def fetch_requests(self):
        restarted = False
        while True:
            out = []
            total = None
            offset = 0
            changed = False
            while True:
                data, err = self.get_json("/requests/queue", {"status": "approved", "limit": REQUEST_PAGE, "offset": offset})
                if err or not isinstance(data, dict) or not isinstance(data.get("items"), list):
                    raise InventoryError(err if isinstance(err, str) else "requests_shape")
                if total is None:
                    total = data.get("total")
                elif data.get("total") != total:
                    changed = True
                    break
                out.extend(x for x in data["items"] if isinstance(x, dict))
                offset += REQUEST_PAGE
                if not data["items"] or not isinstance(total, int) or len(out) >= total:
                    break
            if not changed:
                return out
            if restarted:
                raise InventoryError("requests_changed")
            restarted = True

    def fetch_breaker(self):
        if not self.decypharr:
            return {"state": "unknown"}
        try:
            token = read_secret(self.decypharr_token_file)
            status, data = Http({"Authorization": "Bearer " + token}).call("GET", self.decypharr + "/api/repair/status", timeout=self.http_timeout)
        except (OSError, NetError):
            return {"state": "unknown"}
        if status != 200 or not isinstance(data, dict):
            return {"state": "unknown"}
        buckets = data.get("breaker") or []
        if not isinstance(buckets, list):
            return {"state": "unknown"}
        if not buckets:
            return {"state": "healthy"}
        since = [parse_ts(b.get("since")) for b in buckets if isinstance(b, dict) and parse_ts(b.get("since"))]
        return {"state": "tripped", "since": min(since) if since else None}

    def load_abs(self):
        status = load_json(os.path.join(self.verify_dir, "run_status.json"))
        inv = load_json(os.path.join(self.verify_dir, "inventory.json"))
        if not status or not inv:
            return False, inv
        if status.get("schema") != 1 or status.get("ok") is not True:
            return False, inv
        finished = parse_ts(status.get("finishedAt"))
        if finished is None:
            return False, inv
        if self.now() - finished > ABS_FRESH or finished < self.pass_start - ABS_FRESH:
            return False, inv
        if not isinstance(status.get("generation"), int) or status.get("generation") != inv.get("generation"):
            return False, inv
        if inv.get("ok") is not True or inv.get("schema") != 1:
            return False, inv
        return True, inv

    def book(self, bid):
        if bid in self.books:
            result = self.books[bid]
        else:
            data, err = self.get_json("/book/%d" % bid)
            if err == "http_4xx" and data == 404:
                result = Missing()
            elif err:
                result = Unknown("book_fetch_" + ("5xx" if err == "http_5xx" else "network" if err in ("network", "timeout") else err.replace("http_", "")))
            elif not isinstance(data, dict):
                result = Unknown("book_fetch_shape")
            else:
                result = data
            self.books[bid] = result
        if isinstance(result, Exception):
            raise result
        return result

    def history(self, bid):
        if bid in self.histories:
            result = self.histories[bid]
        else:
            data, err = self.get_json("/history", {"bookId": bid, "limit": 500})
            if err:
                result = Unknown("history_fetch_" + ("5xx" if err == "http_5xx" else "network" if err in ("network", "timeout") else err.replace("http_", "")))
            elif not isinstance(data, dict) or not isinstance(data.get("items"), list):
                result = Unknown("history_fetch_shape")
            else:
                result = [x for x in data["items"] if isinstance(x, dict)]
            self.histories[bid] = result
        if isinstance(result, Exception):
            raise result
        return result

    def author_books(self, aid):
        out = []
        offset = 0
        while True:
            data, err = self.get_json("/book", {"authorId": aid, "limit": BOOK_PAGE, "offset": offset})
            if err or not isinstance(data, dict) or not isinstance(data.get("items"), list):
                cls = err if isinstance(err, str) else "shape"
                raise Unknown("author_books_fetch_" + ("5xx" if cls == "http_5xx" else "network" if cls in ("network", "timeout") else cls.replace("http_", "")))
            out.extend(x for x in data["items"] if isinstance(x, dict))
            offset += BOOK_PAGE
            total = data.get("total")
            if not data["items"] or not isinstance(total, int) or len(out) >= total:
                break
        return [b for b in out if b.get("monitored") is True and b.get("status") != "skipped" and isinstance(b.get("id"), int)]

    def default_media_type(self):
        if self.default_type is False:
            data, err = self.get_json("/setting/default.media_type")
            if err == "http_4xx" and data == 404:
                self.default_type = "ebook"
            elif err or not isinstance(data, dict):
                self.default_type = None
                self.default_type_failed = True
            else:
                value = data.get("value") or ""
                if value == "":
                    self.default_type = "ebook"
                elif value in FORMATS or value == "both":
                    self.default_type = value
                else:
                    self.default_type = None
        return self.default_type

    def formats(self, request, book):
        mt = request.get("mediaType") or ""
        if mt in FORMATS:
            return [mt]
        if mt == "both":
            return list(FORMATS)
        bmt = book.get("mediaType") or ""
        if bmt in FORMATS:
            return [bmt]
        if bmt == "both":
            return list(FORMATS)
        dmt = self.default_media_type()
        if dmt is None:
            return None
        return list(FORMATS) if dmt == "both" else [dmt]

    def req_state(self, rid):
        rs = self.state["requests"].setdefault(rid, {"keys": [], "resolvedAt": None, "unknownSince": None, "unknownReason": None})
        if not self.enforce and "dryLoaded" not in rs:
            rs["dryLoaded"] = True
            prev = self.dry["unknown"].get("req:" + rid)
            rs["unknownSince"] = prev.get("since") if prev else None
            rs["unknownReason"] = prev.get("reason") if prev else None
        return rs

    def key_state(self, key):
        ks = self.state["keys"].get(key)
        if ks is None:
            bid, fmt = key.split(":")
            ks = {
                "bookId": int(bid), "format": fmt, "requestIds": [], "source": "book", "phase": "acquiring", "reason": None,
                "firstSeenAt": iso(self.now()), "lastProgressAt": None, "nextAttemptAt": None, "transientStreak": 0,
                "unknownSince": None, "unknownReason": None, "bulk": {}, "search": {"lastAt": None, "healthyEmpty": [], "exhaustedAt": None, "recheckAt": None},
                "gens": {}, "grabs": {}, "candidateAttempts": {}, "exclusions": [], "cooldowns": [], "hold": None,
            }
            self.state["keys"][key] = ks
        if not self.enforce and "dryLoaded" not in ks:
            ks["dryLoaded"] = True
            prev = self.dry["unknown"].get("key:" + key)
            ks["unknownSince"] = prev.get("since") if prev else None
            ks["unknownReason"] = prev.get("reason") if prev else None
        return ks

    def mark_unknown(self, st, reason):
        if not st.get("unknownSince"):
            st["unknownSince"] = iso(self.now())
        st["unknownReason"] = reason
        st["phase"] = "unknown"
        st["reason"] = reason

    def clear_unknown(self, st):
        st["unknownSince"] = None
        st["unknownReason"] = None

    def set_owner(self, ks, key, reason, dedupe=None, message=None):
        ks["phase"] = "owner_required"
        ks["reason"] = reason
        book = self.books.get(ks["bookId"])
        title = book.get("title") if isinstance(book, dict) else "book %d" % ks["bookId"]
        self.notify_owner(dedupe or "owner:%s:%s" % (reason, key), "Book request needs attention", message or "%s (%s): %s" % (title, ks["format"], reason))

    def owner_request(self, rid, reason):
        rs = self.req_state(rid)
        rs["owner"] = reason
        self.notify_owner("owner:%s:%s" % (reason, rid), "Book request needs attention", "Request %s: %s" % (rid, reason))

    def progress(self, ks):
        ks["lastProgressAt"] = iso(self.now())
        ks["transientStreak"] = 0

    def backoff(self, ks, reason):
        ks["transientStreak"] = int(ks.get("transientStreak") or 0) + 1
        delay = min(24 * H, 30 * M * (2 ** min(ks["transientStreak"], 6)))
        ks["nextAttemptAt"] = iso(self.now() + delay)
        ks["phase"] = "backoff"
        ks["reason"] = reason

    def exclude(self, ks, ident, guid_hash, title, reason, days):
        ks["exclusions"].append({"identity": ident, "guidHash": guid_hash, "hint": hint(title), "reason": reason, "until": iso(self.now() + days * D)})
        if self.enforce:
            self.save()

    def cooldown(self, ks, ident, guid_hash, reason):
        ks["cooldowns"].append({"identity": ident, "guidHash": guid_hash, "reason": reason, "until": iso(self.now() + 24 * H)})
        if self.enforce:
            self.save()

    def listed(self, entries, ident, guid_hash):
        now = self.now()
        for e in entries:
            until = parse_ts(e.get("until"))
            if until is not None and until > now and (e.get("identity") == ident or e.get("guidHash") == guid_hash):
                return True
        return False

    def add_intent(self, action, key, target="", identity="", extra=None):
        intent = {"id": sha(action + key + iso(self.now()) + str(len(self.state["intents"]))), "action": action, "key": key, "target": target, "identity": identity, "at": iso(self.now())}
        if extra:
            intent.update(extra)
        self.state["intents"].append(intent)
        self.save()
        return intent

    def drop_intent(self, intent):
        if intent in self.state["intents"]:
            self.state["intents"].remove(intent)
        self.save()

    def resolve_intents(self):
        if not self.enforce:
            return
        for intent in list(self.state["intents"]):
            key = intent.get("key") or ""
            ks = self.state["keys"].get(key)
            action = intent.get("action")
            if ks is not None and action == "grab":
                self.resolve_grab_intent(ks, intent)
            elif ks is not None and action == "bulk":
                if not ks.get("bulk", {}).get("at"):
                    ks["bulk"] = {"runId": None, "at": intent.get("at"), "noRow": False, "closed": True, "ambiguous": True}
            self.state["intents"].remove(intent)
        self.save()

    def resolve_grab_intent(self, ks, intent):
        at = parse_ts(intent.get("at")) or self.now()
        bid = ks["bookId"]
        for row in self.queue:
            if row.get("bookId") != bid:
                continue
            ident, gh = release_identity(row)
            added = parse_ts(row.get("addedAt")) or parse_ts(row.get("grabbedAt"))
            if (ident == intent.get("identity") or gh == intent.get("target")) and (added is None or added >= at - M):
                gen = self.gen_id(row)
                ks["grabs"][gen] = {"identity": ident, "guidHash": gh, "at": intent.get("at"), "bracketOk": True, "format": ks["format"]}
                log("intent adopted key=%s" % self.key_name(ks))
                return
        try:
            hist = self.history(bid)
        except Unknown:
            hist = []
        for ev in hist:
            created = parse_ts(ev.get("createdAt"))
            if ev.get("eventType") == "grabbed" and created and created >= at - M and sha(normalise(ev.get("sourceTitle") or "")) == intent.get("titleHash"):
                log("intent adopted key=%s source=history" % self.key_name(ks))
                return
        self.cooldown(ks, intent.get("identity"), intent.get("target"), "grab_ambiguous")
        self.backoff(ks, "grab_ambiguous")
        log("intent unresolved key=%s class=grab_ambiguous" % self.key_name(ks))

    def key_name(self, ks):
        return "%d:%s" % (ks["bookId"], ks["format"])

    def gen_id(self, row):
        return "%s@%s" % (row.get("id"), row.get("addedAt") or row.get("grabbedAt") or "")

    def evaluate(self):
        self.pass_keys = {}
        self.request_count = 0
        self.unknown_count = 0
        self.removals = 0
        self.acquiring = []
        self.request_meta = {}
        self.preserve = set()
        self.acted_gens = set()
        ordered = sorted(self.requests, key=lambda r: (0 if r.get("kind") == "book" else 1, r.get("id") or 0))
        for request in ordered:
            self.check_stop()
            if not isinstance(request.get("id"), int):
                continue
            self.request_count += 1
            rid = str(request["id"])
            self.request_meta[rid] = request
            for key, source in self.map_request(request):
                entry = self.pass_keys.setdefault(key, {"requests": [], "source": source})
                entry["requests"].append(rid)
                if source == "book":
                    entry["source"] = "book"
        if self.removals:
            log("book removal requests ignored count=%d" % self.removals)
        for key in self.pass_keys:
            self.check_stop()
            entry = self.pass_keys[key]
            ks = self.key_state(key)
            ks["requestIds"] = sorted(int(r) for r in entry["requests"])
            ks["source"] = entry["source"]
            self.process_key(key, ks)
            if ks.get("phase") == "unknown":
                self.unknown_count += 1
        for rid in self.request_meta:
            rs = self.req_state(rid)
            current = {k for k, e in self.pass_keys.items() if rid in e["requests"]}
            if rid in self.preserve:
                current.update(k for k in rs.get("keys") or [] if k in self.state["keys"])
            rs["keys"] = sorted(current)
            if rs.get("unknownSince"):
                self.unknown_count += 1
            if rs["keys"] and all(self.state["keys"][k].get("phase") == "resolved" for k in rs["keys"]):
                rs["resolvedAt"] = rs.get("resolvedAt") or iso(self.now())
            else:
                rs["resolvedAt"] = None

    def map_request(self, request):
        rid = str(request["id"])
        rs = self.req_state(rid)
        rs["owner"] = None
        kind = request.get("kind")
        if kind == "book_removal":
            self.removals += 1
            self.clear_unknown(rs)
            return []
        if kind == "author":
            aid = request.get("resultAuthorId")
            if not isinstance(aid, int) or isinstance(aid, bool) or aid <= 0:
                self.clear_unknown(rs)
                self.owner_request(rid, "no_author_ref")
                return []
            try:
                books = self.author_books(aid)
            except Unknown as exc:
                self.mark_unknown(rs, exc.reason)
                self.preserve.add(rid)
                return []
            self.clear_unknown(rs)
            if not books:
                decided = parse_ts(request.get("decidedAt")) or parse_ts(request.get("createdAt")) or self.now()
                if self.now() - decided > 24 * H:
                    self.owner_request(rid, "author_empty")
                return []
            out = []
            for b in books:
                fmts = self.formats(request, b)
                if fmts is None:
                    if self.default_type_failed:
                        self.preserve.add(rid)
                    self.owner_request(rid, "ambiguous_format")
                    continue
                out.extend(("%d:%s" % (b["id"], f), "author") for f in fmts)
            return out
        bid = request.get("resultBookId")
        if not isinstance(bid, int) or isinstance(bid, bool) or bid <= 0:
            self.clear_unknown(rs)
            self.owner_request(rid, "no_book_ref")
            return []
        try:
            book = self.book(bid)
        except Missing:
            self.clear_unknown(rs)
            self.owner_request(rid, "book_missing")
            return []
        except Unknown as exc:
            self.mark_unknown(rs, exc.reason)
            self.preserve.add(rid)
            return []
        self.clear_unknown(rs)
        fmts = self.formats(request, book)
        if fmts is None:
            if self.default_type_failed:
                self.preserve.add(rid)
            self.owner_request(rid, "ambiguous_format")
            return []
        return [("%d:%s" % (bid, f), "book") for f in fmts]

    def disk_dir(self, book, fmt):
        root = os.path.join(self.books_root, ROOT_DIRS[fmt])
        root_real = os.path.realpath(root)
        for bf in book.get("bookFiles") or []:
            if not isinstance(bf, dict) or bf.get("format") != fmt or not bf.get("path"):
                continue
            path = os.path.normpath(bf["path"])
            if not os.path.realpath(path).startswith(root_real + os.sep):
                continue
            directory = path if os.path.isdir(path) and not os.path.islink(path) else os.path.dirname(path)
            if not os.path.realpath(directory).startswith(root_real + os.sep):
                continue
            if has_media(directory, root_real, fmt):
                return directory
        return None

    def abs_entry(self, directory, fmt):
        paths = (self.abs_inventory or {}).get("paths") or {}
        root = os.path.normpath(os.path.join(self.books_root, ROOT_DIRS[fmt]))
        probe = os.path.normpath(directory)
        while probe.startswith(root + os.sep):
            if probe in paths:
                return paths[probe]
            probe = os.path.dirname(probe)
        prefix = os.path.normpath(directory) + os.sep
        nested = [paths[p] for p in sorted(paths) if p.startswith(prefix) and isinstance(paths[p], dict)]
        if not nested:
            return None
        for entry in nested:
            if entry.get("state") != "indexed" or not entry.get("item"):
                return entry
        return nested[0]

    def held_by_review(self, ks):
        for rid in ks["requestIds"]:
            if str(rid) in self.owner_review:
                return str(rid)
        return None

    def process_key(self, key, ks):
        bid, fmt = ks["bookId"], ks["format"]
        try:
            book = self.book(bid)
        except Missing:
            self.clear_unknown(ks)
            self.set_owner(ks, key, "book_missing")
            return
        except Unknown as exc:
            self.mark_unknown(ks, exc.reason)
            return
        try:
            hist = self.history(bid)
        except Unknown as exc:
            self.mark_unknown(ks, exc.reason)
            return
        self.clear_unknown(ks)
        now = self.now()
        ks["exclusions"] = [e for e in ks["exclusions"] if (parse_ts(e.get("until")) or now) > now]
        ks["cooldowns"] = [e for e in ks["cooldowns"] if (parse_ts(e.get("until")) or now) > now]
        review = self.held_by_review(ks)
        if review is not None:
            ks["hold"] = {"kind": "owner_review", "rule": None, "since": (ks.get("hold") or {}).get("since") or iso(now), "inventoryGeneration": None}
            self.set_owner(ks, key, "mismatch", "mismatch:" + key, "%s (%s): held for owner review: %s" % (book.get("title"), fmt, self.owner_review[review]))
            ks["reason"] = "owner_review"
            return
        if (ks.get("hold") or {}).get("kind") == "owner_review":
            ks["hold"] = None
        directory = self.disk_dir(book, fmt)
        if directory is not None:
            self.on_disk(key, ks, book, directory)
            return
        ks["diskSeen"] = False
        sticky = ks.get("sticky")
        if sticky and (parse_ts(sticky.get("since")) or now) > now - 7 * D:
            self.set_owner(ks, key, sticky["reason"], sticky.get("dedupe"))
            return
        ks["sticky"] = None
        outcomes = self.process_rows(key, ks, book, hist)
        owners = [o for o in outcomes if o.startswith("owner:")]
        if owners:
            self.set_owner(ks, key, owners[0][6:])
            return
        if "live" in outcomes:
            self.settle_bulk(ks)
            if ks.get("phase") not in ("in_flight", "importing"):
                ks["phase"] = "in_flight"
            return
        if self.bulk_pending(ks, hist):
            return
        search = ks["search"]
        if search.get("exhaustedAt"):
            recheck = parse_ts(search.get("recheckAt"))
            if recheck is not None and now < recheck:
                ks["phase"] = "exhausted"
                ks["reason"] = "no_release"
                return
            search["exhaustedAt"] = None
            search["recheckAt"] = None
            search["healthyEmpty"] = []
        nxt = parse_ts(ks.get("nextAttemptAt"))
        if nxt is not None and now < nxt:
            if ks.get("phase") != "backoff":
                ks["phase"] = "backoff"
                if search["healthyEmpty"] and not ks["transientStreak"]:
                    ks["reason"] = "search_empty"
            return
        ks["phase"], ks["reason"] = "acquiring", "acquiring"
        self.acquiring.append(key)

    def on_disk(self, key, ks, book, directory):
        now = self.now()
        if not ks.get("diskSeen"):
            ks["diskSeen"] = True
            self.progress(ks)
        self.settle_bulk(ks)
        if not self.abs_valid:
            ks["phase"] = "verifying_abs"
            ks["reason"] = "abs_inventory_stale"
            return
        entry = self.abs_entry(directory, ks["format"])
        if entry is None or entry.get("state") != "indexed" or not entry.get("item"):
            ks["phase"] = "verifying_abs"
            ks["reason"] = "abs_" + (entry.get("state") if entry else "unindexed")
            scan = parse_ts((entry or {}).get("scanTriggeredAt"))
            if scan is not None and now - scan > 6 * H:
                self.set_owner(ks, key, "abs_missing")
            return
        generation = self.abs_inventory.get("generation")
        hold = ks.get("hold") or {}
        if hold.get("kind") == "metadata_mismatch" and hold.get("inventoryGeneration") == generation:
            self.set_owner(ks, key, "mismatch", "mismatch:" + key)
            ks["reason"] = hold.get("rule")
            return
        author = ((book.get("author") or {}).get("authorName") or (book.get("author") or {}).get("name") or "")
        if not author:
            for rid in ks["requestIds"]:
                author = (self.request_meta.get(str(rid)) or {}).get("authorName") or author
        rule = identity_rule(book.get("title") or "", author, entry["item"])
        if rule:
            ks["hold"] = {"kind": "metadata_mismatch", "rule": rule, "since": hold.get("since") or iso(now), "inventoryGeneration": generation}
            self.set_owner(ks, key, "mismatch", "mismatch:" + key, "%s (%s): the imported files look like a different book (%s)" % (book.get("title"), ks["format"], rule))
            ks["reason"] = rule
            return
        ks["hold"] = None
        if ks.get("phase") != "resolved":
            self.progress(ks)
            log("resolved key=%s" % key)
        ks["phase"] = "resolved"
        ks["reason"] = None
        ks["candidateAttempts"] = {}
        ks["search"]["healthyEmpty"] = []

    def settle_bulk(self, ks):
        bulk = ks.get("bulk") or {}
        ks["bulk"] = {k: True for k in ("closed", "noRow") if bulk.get(k)}

    def row_formats(self, row, book, hist):
        gen = self.gen_id(row)
        for fmt in FORMATS:
            ks = self.state["keys"].get("%d:%s" % (book["id"], fmt)) if isinstance(book.get("id"), int) else None
            if ks and gen in ks.get("grabs", {}):
                return [ks["grabs"][gen].get("format") or fmt]
        added = parse_ts(row.get("addedAt"))
        if added is not None:
            for ev in hist:
                if ev.get("eventType") != "grabbed" or ev.get("sourceTitle") != row.get("title"):
                    continue
                created = parse_ts(ev.get("createdAt"))
                if created is not None and abs((created - added).total_seconds()) <= 120:
                    mt = history_data(ev).get("mediaType")
                    if mt in FORMATS:
                        return [mt]
        bmt = book.get("mediaType") or ""
        if bmt in FORMATS:
            return [bmt]
        return list(FORMATS)

    def process_rows(self, key, ks, book, hist):
        outcomes = []
        bid = ks["bookId"]
        for row in self.queue:
            if row.get("bookId") != bid:
                continue
            if ks["format"] not in self.row_formats(row, dict(book, id=bid), hist):
                continue
            outcomes.append(self.handle_row(key, ks, row, hist))
        return outcomes

    def gen_meta(self, bid, gen):
        return self.state["genMeta"].setdefault("%d|%s" % (bid, gen), {"retryImports": 0, "retryImportAt": None, "handled": None})

    def settle_gen(self, ks, gs, gm, row, kind, reason):
        ident, gh = release_identity(row)
        if kind == "transient":
            self.cooldown(ks, ident, gh, reason)
            self.backoff(ks, reason)
        else:
            self.exclude(ks, ident, gh, row.get("title"), reason, 30)
        gs["handled"] = True
        gm["handled"] = {"kind": kind, "reason": reason}

    def row_events(self, row, hist, event_type):
        added = parse_ts(row.get("addedAt"))
        guid = row.get("guid") or ""
        bid = row.get("bookId")
        out = []
        for ev in hist:
            if ev.get("eventType") != event_type or ev.get("sourceTitle") != row.get("title"):
                continue
            if not same_book(ev, bid):
                continue
            ev_guid = history_data(ev).get("guid") or ""
            if guid and ev_guid and ev_guid != guid:
                continue
            created = parse_ts(ev.get("createdAt"))
            if added is not None and (created is None or created < added - 2 * M):
                continue
            out.append(ev)
        floor = datetime.datetime.min.replace(tzinfo=datetime.timezone.utc)
        out.sort(key=lambda e: parse_ts(e.get("createdAt")) or floor, reverse=True)
        return out

    def handle_row(self, key, ks, row, hist):
        now = self.now()
        gen = self.gen_id(row)
        status = row.get("status") or ""
        gm = self.gen_meta(ks["bookId"], gen)
        gs = ks["gens"].get(gen)
        new = gs is None
        if new:
            gs = {"status": status, "since": iso(now), "pct": [], "ours": gen in ks["grabs"], "handled": False}
            ks["gens"][gen] = gs
        if gs["status"] != status:
            gs["status"] = status
            gs["since"] = iso(now)
            if status in ("completed", "imported"):
                self.progress(ks)
        elif new and status in ("completed", "imported"):
            self.progress(ks)
        if gs.get("handled"):
            return "done"
        if gm.get("handled") and self.enforce:
            self.settle_gen(ks, gs, gm, row, gm["handled"].get("kind"), gm["handled"].get("reason"))
            return "done"
        since = parse_ts(gs["since"]) or now
        if self.queue_partial:
            gs["pct"] = []
            return "live"
        if status in ("grabbed", "downloading"):
            ks["phase"], ks["reason"] = "in_flight", status
            pct = parse_pct(row.get("percentage"))
            if pct is None:
                return "live"
            obs = gs["pct"]
            if not obs and new and pct > 0:
                self.progress(ks)
            elif obs and pct > obs[-1][1]:
                self.progress(ks)
            if obs and obs[-1][1] != pct:
                obs = []
            obs.append([iso(now), pct])
            gs["pct"] = obs[-20:]
            first = parse_ts(gs["pct"][0][0])
            if len(gs["pct"]) >= 3 and first is not None and now - first >= STALL_SPAN:
                return self.stall(key, ks, row, gs, gm)
            return "live"
        if status in ("completed", "importPending", "importing", "imported"):
            ks["phase"], ks["reason"] = "importing", status
            if now - since >= 6 * H:
                return "owner:import_stalled"
            return "live"
        if status == "importFailed":
            ks["phase"], ks["reason"] = "importing", status
            if ARCHIVE_ONLY in (row.get("errorMessage") or ""):
                gm["recoverReason"] = "archive_only"
                gm["budget"] = 1
                return self.recover(key, ks, row, gs, gm)
            if now - since >= 2 * H:
                gm["recoverReason"] = "import_exhausted"
                gm["budget"] = 2
                return self.recover(key, ks, row, gs, gm)
            return "live"
        if status == "importBlocked":
            content = None
            for ev in self.row_events(row, hist, "importFailed"):
                content = history_data(ev).get("contentCheck")
                if content:
                    break
            cls, reason, budget = classify_blocked(row.get("errorMessage"), content)
            if cls == "release_bad":
                if self.enforce:
                    self.settle_gen(ks, gs, gm, row, "exclude", reason)
                else:
                    log("would exclude key=%s class=%s" % (key, reason))
                return "done"
            if cls == "recoverable":
                gm["recoverReason"] = reason
                gm["budget"] = budget
                return self.recover(key, ks, row, gs, gm)
            return "owner:import_blocked"
        if status in ("importHeld", "importExternal"):
            return "owner:" + status
        if status == "failed":
            return self.failed(key, ks, row, gs, gm, hist)
        return "live"

    def gen_key(self, ks, row):
        return "%d|%s" % (ks["bookId"], self.gen_id(row))

    def recover(self, key, ks, row, gs, gm):
        now = self.now()
        gid = self.gen_key(ks, row)
        if gid in self.acted_gens:
            return "live"
        last = parse_ts(gm.get("retryImportAt"))
        if last is not None and now - last < H:
            return "live"
        reason = gm.get("recoverReason") or "import_exhausted"
        if gm["retryImports"] < gm.get("budget", 2):
            self.check_stop()
            self.acted_gens.add(gid)
            if not self.mutate("retry-import key=%s class=%s" % (key, reason)):
                return "live"
            intent = self.add_intent("retry_import", key, str(row.get("id")))
            try:
                status, _ = self.bapi("POST", "/queue/%s/retry-import" % row.get("id"))
            except NetError as exc:
                status = exc.cls
            gm["retryImports"] += 1
            gm["retryImportAt"] = iso(now)
            self.drop_intent(intent)
            log("retry-import key=%s class=%s attempt=%d result=%s" % (key, reason, gm["retryImports"], status))
            return "live"
        if self.enforce:
            self.settle_gen(ks, gs, gm, row, "exclude", reason)
        else:
            log("would exclude key=%s class=%s" % (key, reason))
        return "done"

    def stall(self, key, ks, row, gs, gm):
        gid = self.gen_key(ks, row)
        if gid in self.acted_gens:
            return "live"
        self.check_stop()
        self.acted_gens.add(gid)
        if not self.mutate("delete stalled download key=%s" % key):
            return "live"
        intent = self.add_intent("delete", key, str(row.get("id")))
        data, err = self.get_json("/queue")
        fresh = None
        if not err and isinstance(data, dict) and not data.get("partial") and not data.get("staleClients"):
            for r in data.get("items") or []:
                if r.get("id") == row.get("id"):
                    fresh = r
        same = fresh is not None and all(fresh.get(f) == row.get(f) for f in ("addedAt", "status")) and parse_pct(fresh.get("percentage")) == parse_pct(row.get("percentage"))
        if not same:
            self.drop_intent(intent)
            gs["pct"] = []
            return "live"
        try:
            status, _ = self.bapi("DELETE", "/queue/%s" % row.get("id"), {"removeFromClient": "true", "deleteFiles": "false"})
        except NetError:
            status = 0
        self.drop_intent(intent)
        if not 200 <= status < 300 and status != 404:
            log("stall delete failed key=%s class=%s" % (key, http_class(status) if status else "network"))
            return "live"
        self.settle_gen(ks, gs, gm, row, "exclude", "stalled")
        log("stalled download removed key=%s" % key)
        return "done"

    def failed(self, key, ks, row, gs, gm, hist):
        now = self.now()
        gen = self.gen_id(row)
        messages = [row.get("errorMessage") or ""]
        fail_at = None
        events = self.row_events(row, hist, "downloadFailed")
        if events:
            messages.append(history_data(events[0]).get("message") or "")
            fail_at = parse_ts(events[0].get("createdAt"))
        text = " ".join(messages)
        grab = ks["grabs"].get(gen) or {}
        breaker = self.breaker
        if CORRUPT_MARKER in text:
            cls = "corrupt"
        elif row.get("protocol") == "usenet" and ("430" in text or "ARTICLE_NOT_FOUND" in text.upper()):
            since = breaker.get("since")
            at = fail_at or now
            if breaker["state"] == "unknown" or (breaker["state"] == "tripped" and (since is None or at >= since - H)):
                cls = "transient"
            else:
                cls = "release_failed"
        elif grab and grab.get("bracketOk") is False:
            cls = "transient"
        else:
            cls = "release_failed"
        if not self.enforce:
            log("would handle failed download key=%s class=%s" % (key, cls))
            return "done"
        if cls == "transient":
            self.settle_gen(ks, gs, gm, row, "transient", "transient_failure")
            return "done"
        self.settle_gen(ks, gs, gm, row, "exclude", cls)
        gid = self.gen_key(ks, row)
        if cls == "corrupt" and gid not in self.acted_gens:
            self.acted_gens.add(gid)
            self.blocklist(key, ks, row, hist)
        return "done"

    def blocklist(self, key, ks, row, hist):
        if self.queue_partial:
            return
        bid = ks["bookId"]
        data, err = self.get_json("/history", {"bookId": bid, "eventType": "downloadFailed", "limit": 500})
        if err or not isinstance(data, dict):
            return
        title = row.get("title")
        guid = row.get("guid") or ""
        if not guid:
            log("blocklist skipped key=%s class=ambiguous_identity" % key)
            return
        events = [e for e in data.get("items") or [] if isinstance(e, dict) and e.get("eventType") == "downloadFailed" and e.get("sourceTitle") == title and CORRUPT_MARKER in (history_data(e).get("message") or "")]
        events = [e for e in events if same_book(e, bid) and history_data(e).get("guid") == guid]
        if not events:
            log("blocklist skipped key=%s class=uncorroborated" % key)
            return
        target = max(events, key=lambda e: parse_ts(e.get("createdAt")) or self.now())
        target_at = parse_ts(target.get("createdAt"))
        grabbed = any(
            h.get("eventType") == "grabbed" and h.get("sourceTitle") == title and (parse_ts(h.get("createdAt")) or self.now()) <= (target_at or self.now())
            for h in hist
        )
        indexer = history_data(target).get("indexerId")
        row_ok = CORRUPT_MARKER in (row.get("errorMessage") or "") and (indexer is None or indexer == row.get("indexerId"))
        if not grabbed or not (row_ok or len(events) >= 2):
            log("blocklist skipped key=%s class=uncorroborated" % key)
            return
        self.check_stop()
        intent = self.add_intent("blocklist", key, str(target.get("id")))
        try:
            status, _ = self.bapi("POST", "/history/%s/blocklist" % target.get("id"))
        except NetError:
            status = 0
        self.drop_intent(intent)
        if 200 <= status < 300 or status == 409:
            log("blocklisted key=%s" % key)
        else:
            log("blocklist failed key=%s class=%s" % (key, http_class(status) if status else "network"))

    def bulk_pending(self, ks, hist):
        bulk = ks.get("bulk") or {}
        if not bulk.get("at") or bulk.get("done"):
            return False
        now = self.now()
        at = parse_ts(bulk["at"]) or now
        if bulk.get("runId"):
            data, err = self.get_json("/search/runs/%s" % bulk["runId"])
            if err is None and isinstance(data, dict):
                state = data.get("state")
                if state in ("queued", "running") and now - at <= 2 * H:
                    ks["phase"], ks["reason"] = "acquiring", "bulk_pending"
                    return True
                if state == "finished" and not data.get("grabbed"):
                    bulk["done"] = True
                    outcome = (data.get("outcome") or "").lower()
                    if any(t in outcome for t in ("indexer", "download client", "downloader", "download record", "claimed")):
                        self.backoff(ks, "bulk_outcome")
                        return True
                    bulk["closed"] = True
                    return False
            elif err is not None and err != "http_4xx":
                ks["phase"], ks["reason"] = "acquiring", "bulk_pending"
                return True
        for ev in hist:
            created = parse_ts(ev.get("createdAt"))
            if ev.get("eventType") == "grabbed" and created is not None and created >= at - M:
                bulk["done"] = True
                return False
        if now - at >= 2 * H:
            bulk["noRow"] = True
            bulk["closed"] = True
            bulk["done"] = True
            return False
        ks["phase"], ks["reason"] = "acquiring", "bulk_pending"
        return True

    def bulk_ok(self, key, ks):
        if self.breaker["state"] != "healthy":
            return False
        if ks["exclusions"] or ks["cooldowns"]:
            return False
        bulk = ks.get("bulk") or {}
        if bulk.get("closed") or bulk.get("noRow"):
            return False
        bid = ks["bookId"]
        for fmt in FORMATS:
            sib_key = "%d:%s" % (bid, fmt)
            sib = self.state["keys"].get(sib_key)
            if sib and sib["exclusions"]:
                return False
            if sib_key == key or sib_key not in self.pass_keys or (sib or {}).get("phase") == "resolved":
                continue
            if sib_key not in self.acquiring or sib.get("phase") != "acquiring" or sib.get("hold") or sib["cooldowns"]:
                return False
            if self.held_by_review(sib) is not None:
                return False
            sib_bulk = sib.get("bulk") or {}
            if sib_bulk.get("closed") or sib_bulk.get("noRow"):
                return False
        for row in self.queue:
            if row.get("bookId") == bid and row.get("status") in ("failed", "importBlocked", "importFailed"):
                return False
        book = self.books.get(bid)
        if not isinstance(book, dict):
            return False
        bmt = book.get("mediaType") or ""
        wanted = {f for f in FORMATS if "%d:%s" % (bid, f) in self.pass_keys}
        if bmt in FORMATS:
            return wanted == {bmt}
        if bmt == "both":
            return wanted == set(FORMATS)
        return False

    def acquire(self):
        self.auto_grab_off = False
        if not self.acquiring:
            return
        keys = self.state["keys"]
        order = sorted(self.acquiring, key=lambda k: (0 if keys[k]["source"] == "book" else 1, min(keys[k]["requestIds"] or [0]), k))
        bulk_keys = [k for k in order if self.bulk_ok(k, keys[k])]
        interactive = [k for k in order if k not in bulk_keys]
        moved = self.run_bulk(bulk_keys)
        if self.auto_grab_off:
            for k in order:
                if keys[k]["phase"] == "acquiring":
                    self.set_owner(keys[k], k, "auto_grab_disabled", "owner:auto_grab_disabled")
            return
        searches = 0
        for k in interactive + moved:
            self.check_stop()
            if searches >= SEARCH_MAX:
                break
            if self.interactive(k, keys[k]):
                searches += 1

    def run_bulk(self, bulk_keys):
        moved = []
        if not bulk_keys:
            return moved
        keys = self.state["keys"]
        bids = []
        for k in bulk_keys:
            if keys[k]["bookId"] not in bids and len(bids) < BULK_MAX:
                bids.append(keys[k]["bookId"])
        chosen = [k for k in bulk_keys if keys[k]["bookId"] in bids]
        moved.extend(k for k in bulk_keys if k not in chosen)
        self.check_stop()
        if not self.mutate("bulk search books=%d" % len(bids)):
            return moved
        intents = [self.add_intent("bulk", k) for k in chosen]
        try:
            status, data = self.bapi("POST", "/wanted/bulk", body={"ids": bids, "action": "search"})
        except NetError:
            status, data = 0, None
        now = iso(self.now())
        if not 200 <= status < 300 or not isinstance(data, dict) or not isinstance(data.get("results"), dict):
            for k in chosen:
                keys[k]["bulk"] = {"runId": None, "at": now, "noRow": False, "closed": True, "ambiguous": True}
                self.backoff(keys[k], "bulk_error")
            for intent in intents:
                self.drop_intent(intent)
            log("bulk failed class=%s" % (http_class(status) if status else "network"))
            return moved
        results = data["results"]
        for k in chosen:
            ks = keys[k]
            res = results.get(str(ks["bookId"]))
            bulk = {"runId": None, "at": now, "noRow": False, "closed": False, "ambiguous": False}
            if not isinstance(res, dict):
                bulk["closed"] = True
                ks["bulk"] = bulk
                self.backoff(ks, "bulk_error")
                log("bulk skipped key=%s class=bulk_result_missing" % k)
            elif res.get("ok") is True and res.get("queued") is True:
                bulk["runId"] = res.get("runId") or None
                ks["bulk"] = bulk
                ks["phase"], ks["reason"] = "acquiring", "bulk_pending"
            elif res.get("ok") is True and res.get("searchSkipped") == "no_format_needed":
                bulk["closed"] = True
                bulk["done"] = True
                ks["bulk"] = bulk
                book = self.books.get(ks["bookId"])
                if not isinstance(book, dict) or self.disk_dir(book, ks["format"]) is None:
                    ks["sticky"] = {"reason": "bindery_disk_disagree", "since": now, "dedupe": "disk_disagree:" + k}
                    self.set_owner(ks, k, "bindery_disk_disagree", "disk_disagree:" + k)
            elif res.get("ok") is True:
                bulk["closed"] = True
                bulk["done"] = True
                ks["bulk"] = bulk
                skip = res.get("searchSkipped")
                cls = "no_searcher" if skip == "no_searcher" else "unexpected_skip" if skip else "unexpected_ok"
                log("bulk skipped key=%s class=%s" % (k, cls))
                moved.append(k)
            elif res.get("code") == "auto_grab_disabled":
                bulk["done"] = True
                ks["bulk"] = bulk
                self.auto_grab_off = True
            elif res.get("error") == "book not found" and not res.get("code"):
                bulk["closed"] = True
                bulk["done"] = True
                ks["bulk"] = bulk
                self.books.pop(ks["bookId"], None)
                try:
                    self.book(ks["bookId"])
                    self.backoff(ks, "bulk_error")
                except Missing:
                    self.set_owner(ks, k, "book_missing")
                except Unknown as exc:
                    self.mark_unknown(ks, exc.reason)
            else:
                bulk["closed"] = True
                bulk["done"] = True
                ks["bulk"] = bulk
                self.backoff(ks, "bulk_error")
                log("bulk skipped key=%s class=bulk_error" % k)
        for intent in intents:
            self.drop_intent(intent)
        return moved

    def interactive(self, key, ks):
        now = self.now()
        last = parse_ts(ks["search"].get("lastAt"))
        if self.enforce and last is not None and now - last < SEARCH_CADENCE:
            ks["phase"], ks["reason"] = "acquiring", "search_cadence"
            return False
        if not self.enforce:
            dry_last = parse_ts(self.dry["searches"].get(key))
            if dry_last is not None and now - dry_last < DRY_SEARCH_CADENCE:
                return False
        book = self.books.get(ks["bookId"])
        if not isinstance(book, dict):
            return False
        bid = ks["bookId"]
        self.check_stop()
        mtime_before = self.ready_mtime()
        try:
            status, data = self.bapi("POST", "/book/%d/search" % bid, timeout=self.search_timeout)
        except NetError as exc:
            status, data = exc.cls, None
        if self.enforce:
            ks["search"]["lastAt"] = iso(self.now())
        else:
            self.dry["searches"][key] = iso(self.now())
        if status == "timeout":
            self.backoff(ks, "search_timeout")
            self.save()
            log("search failed key=%s class=search_timeout" % key)
            self.check_stop()
            return True
        if not isinstance(status, int) or status != 200 or not isinstance(data, dict):
            self.backoff(ks, "search_error")
            self.save()
            log("search failed key=%s class=%s" % (key, http_class(status) if isinstance(status, int) else status))
            self.check_stop()
            return True
        results = [x for x in data.get("results") or [] if isinstance(x, dict)]
        seen_ids, seen_hashes = set(), set()
        for r in results:
            ident, gh = release_identity(r)
            seen_ids.add(ident)
            seen_hashes.add(gh)
        attempts = ks["candidateAttempts"]
        if self.enforce:
            prune_attempts(attempts, seen_ids, seen_hashes, self.now())
            self.save()
        self.check_stop()
        health = pool_health(data.get("debug"), ks["format"])
        cands = self.candidates(ks, book, results)
        if not cands:
            if health == "healthy" and not self.held_any:
                ks["transientStreak"] = 0
                empty = ks["search"]["healthyEmpty"]
                empty.append(iso(self.now()))
                earliest = min(parse_ts(e) for e in empty)
                if self.now() - earliest >= SEARCH_CADENCE:
                    ks["phase"], ks["reason"] = "exhausted", "no_release"
                    ks["search"]["exhaustedAt"] = iso(self.now())
                    ks["search"]["recheckAt"] = iso(self.now() + 7 * D)
                    message = "%s (%s): no usable release after two searches that most indexers answered; rechecking weekly" % (book.get("title"), ks["format"])
                    self.notify("exhausted:" + key, "Book request: no release found", message)
                    log("exhausted key=%s" % key)
                else:
                    ks["phase"], ks["reason"] = "acquiring", "search_empty"
                    ks["nextAttemptAt"] = iso(self.now() + SEARCH_CADENCE)
            else:
                self.backoff(ks, "pool_" + health if health != "healthy" else "candidates_held")
            if self.enforce:
                self.save()
            return True
        ks["search"]["healthyEmpty"] = []
        result, ident, gh = cands[0]
        if not self.enforce:
            log("would grab key=%s candidate=\"%s\" protocol=%s" % (key, hint(result.get("title")), result.get("protocol")))
            return True
        if self.auto_grab_off:
            return True
        self.check_stop()
        entry = attempts.get(ident)
        if entry is None:
            for e in attempts.values():
                if e.get("guidHash") == gh:
                    entry = e
        if entry is None:
            entry = {"count": 0, "lastAt": None, "lastSeenAt": iso(self.now()), "guidHash": gh, "hint": hint(result.get("title"))}
            attempts[ident] = entry
        entry["count"] += 1
        entry["lastAt"] = iso(self.now())
        intent = self.add_intent("grab", key, gh, ident, {"titleHash": sha(normalise(result.get("title") or ""))})
        bracket_ok = self.ready_mtime() == mtime_before
        body = {"guid": result.get("guid"), "title": result.get("title"), "nzbUrl": result.get("nzbUrl"), "size": result.get("size"),
                "bookId": bid, "indexerId": result.get("indexerId"), "protocol": result.get("protocol"), "mediaType": ks["format"]}
        try:
            status, data = self.bapi("POST", "/queue/grab", body=body)
        except NetError as exc:
            status, data = exc.cls, None
        if status in (200, 201, 202) and isinstance(data, dict):
            gen = self.gen_id(data)
            ks["grabs"][gen] = {"identity": ident, "guidHash": gh, "at": iso(self.now()), "bracketOk": bracket_ok, "format": ks["format"]}
            ks["phase"], ks["reason"] = "in_flight", "grabbed"
            ks["nextAttemptAt"] = None
            self.drop_intent(intent)
            log("grabbed key=%s attempt=%d" % (key, entry["count"]))
            return True
        if status == 409:
            self.drop_intent(intent)
            q, err = self.get_json("/queue")
            live = not err and isinstance(q, dict) and any(r.get("bookId") == bid for r in q.get("items") or [])
            if live:
                ks["phase"], ks["reason"] = "in_flight", "resync"
            else:
                self.exclude(ks, ident, gh, result.get("title"), "held_elsewhere", 7)
            log("grab conflict key=%s live_row=%s" % (key, str(live).lower()))
            return True
        if status == 404:
            self.drop_intent(intent)
            self.set_owner(ks, key, "book_missing")
            return True
        if isinstance(status, int) and 400 <= status < 500:
            self.drop_intent(intent)
            self.cooldown(ks, ident, gh, "grab_rejected")
            log("grab rejected key=%s class=%s" % (key, http_class(status)))
            return True
        ks["phase"], ks["reason"] = "acquiring", "grab_ambiguous"
        log("grab ambiguous key=%s class=%s" % (key, http_class(status) if isinstance(status, int) else status))
        return True

    def candidates(self, ks, book, results):
        out = []
        self.held_any = False
        breaker_ok = self.breaker["state"] == "healthy"
        attempts = ks["candidateAttempts"]
        for idx, r in enumerate(results):
            if not r.get("approved") or r.get("pack"):
                continue
            proto = r.get("protocol")
            if proto not in ("usenet", "torrent"):
                continue
            seeders = r.get("seeders")
            if proto == "torrent" and isinstance(seeders, int) and seeders <= 0:
                continue
            if result_format(r, book) != ks["format"]:
                continue
            ident, gh = release_identity(r)
            if self.listed(ks["exclusions"], ident, gh):
                continue
            if self.listed(ks["cooldowns"], ident, gh):
                self.held_any = True
                continue
            if proto == "usenet" and not breaker_ok:
                self.held_any = True
                continue
            entry = attempts.get(ident)
            if entry is None:
                for e in attempts.values():
                    if e.get("guidHash") == gh:
                        entry = e
            count = entry["count"] if entry else 0
            last = (entry or {}).get("lastAt") or ""
            rank = 0 if proto == "usenet" or (isinstance(seeders, int) and seeders > 0) else 1
            out.append(((count, last, rank, idx), r, ident, gh))
        out.sort(key=lambda c: c[0])
        return [(r, ident, gh) for _, r, ident, gh in out]

    def ready_mtime(self):
        try:
            return os.stat(self.ready_file).st_mtime_ns
        except OSError:
            return None

    def created(self, rids):
        times = []
        for rid in rids:
            meta = self.request_meta.get(str(rid)) or {}
            ts = parse_ts(meta.get("decidedAt")) or parse_ts(meta.get("createdAt"))
            if ts is not None:
                times.append(ts)
        return min(times) if times else self.now()

    def report(self):
        now = self.now()
        keys = self.state["keys"]
        author_lines = {}
        for key in sorted(self.pass_keys):
            ks = keys[key]
            rids = ks["requestIds"]
            req = min(rids) if rids else 0
            created = self.created(rids)
            age_days = int((now - created).total_seconds() // 86400)
            phase = ks.get("phase")
            if phase == "unknown":
                since = parse_ts(ks.get("unknownSince"))
                if since is not None and now - since > 24 * H:
                    log("stuck request req=%d book=%d format=%s phase=unknown reason=%s hours=%d age_days=%d" % (
                        req, ks["bookId"], ks["format"], ks.get("unknownReason"), int((now - since).total_seconds() // 3600), age_days))
                continue
            if phase == "owner_required":
                log("request needs owner req=%d book=%d format=%s reason=%s" % (req, ks["bookId"], ks["format"], ks.get("reason")))
                continue
            if phase in ("resolved", "exhausted") or (phase in ("acquiring", "backoff") and ks.get("reason") == "search_empty"):
                continue
            base = created
            progress = parse_ts(ks.get("lastProgressAt"))
            if progress is not None and progress > base:
                base = progress
            if now - base > 24 * H or now - created > 14 * D:
                hours = int((now - base).total_seconds() // 3600)
                if ks.get("source") == "author":
                    for rid in rids:
                        agg = author_lines.setdefault(rid, {"count": 0, "hours": 0, "age": age_days})
                        agg["count"] += 1
                        agg["hours"] = max(agg["hours"], hours)
                else:
                    log("stuck request req=%d book=%d format=%s phase=%s reason=%s hours=%d age_days=%d" % (
                        req, ks["bookId"], ks["format"], phase, ks.get("reason"), hours, age_days))
        for rid, agg in sorted(author_lines.items()):
            log("stuck request req=%d kind=author unresolved=%d hours=%d age_days=%d" % (rid, agg["count"], agg["hours"], agg["age"]))
        for rid, rs in sorted(self.state["requests"].items()):
            if rid not in self.request_meta:
                continue
            created = self.created([rid])
            age_days = int((now - created).total_seconds() // 86400)
            if rs.get("owner"):
                log("request needs owner req=%s reason=%s" % (rid, rs["owner"]))
            since = parse_ts(rs.get("unknownSince"))
            if since is not None and now - since > 24 * H:
                meta = self.request_meta[rid]
                book = meta.get("resultBookId")
                log("stuck request req=%s book=%s format=%s phase=unknown reason=%s hours=%d age_days=%d" % (
                    rid, book if isinstance(book, int) else "-", meta.get("mediaType") or "-", rs.get("unknownReason"), int((now - since).total_seconds() // 3600), age_days))

    def count_phase(self, phase):
        return sum(1 for k in self.pass_keys if self.state["keys"][k].get("phase") == phase)

    def prune_keys(self):
        live = set(self.pass_keys)
        for rid in self.preserve:
            live.update((self.state["requests"].get(rid) or {}).get("keys") or [])
        held = {i.get("key") for i in self.state["intents"]}
        for key in list(self.state["keys"]):
            if key not in live and key not in held:
                del self.state["keys"][key]
        gens = {"%d|%s" % (ks["bookId"], g) for ks in self.state["keys"].values() for g in ks.get("gens") or {}}
        for gid in list(self.state["genMeta"]):
            if gid not in gens:
                del self.state["genMeta"][gid]
        for rid in list(self.state["requests"]):
            if rid not in self.request_meta:
                del self.state["requests"][rid]


def main():
    try:
        reconciler = Reconciler(os.environ)
    except KeyError as exc:
        log("missing setting " + str(exc))
        return 1
    try:
        return reconciler.run()
    except Exception as exc:
        frames = traceback.extract_tb(exc.__traceback__)
        log("pass failed class=exception type=%s line=%d" % (type(exc).__name__, frames[-1].lineno if frames else 0))
        return 1


if __name__ == "__main__":
    sys.exit(main())
