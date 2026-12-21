import datetime
import json
import os
import re
import stat
import sys
import urllib.error
import urllib.parse
import urllib.request

MEDIA_EXT = {
    "ebook": (".epub", ".pdf", ".mobi", ".azw", ".azw3", ".kfx", ".fb2", ".djvu", ".cbz", ".cbr"),
    "audiobook": (".m4b", ".mp3", ".m4a", ".aac", ".flac", ".opus", ".ogg", ".oga", ".wma", ".wav", ".mka"),
}
ROOT_DIRS = {"ebook": "ebooks", "audiobook": "audiobooks"}
DISC_RE = re.compile(r"^(cd|dis[ck])\s*\d{1,3}$", re.I)
PAGE_SIZE = 200
FIRST_NUDGE = datetime.timedelta(minutes=15)
SCAN_AFTER_NUDGE = datetime.timedelta(minutes=45)
SCAN_INTERVAL = datetime.timedelta(hours=6)
HTTP_TIMEOUT = 20


class AbsError(Exception):
    def __init__(self, cls):
        super().__init__(cls)
        self.cls = cls


def log(msg):
    print("bindery-abs-verify: " + msg, flush=True)


def iso(ts):
    if ts is None:
        return None
    return ts.astimezone(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_ts(value):
    if not isinstance(value, str) or not value:
        return None
    try:
        ts = datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    if ts.tzinfo is None:
        ts = ts.replace(tzinfo=datetime.timezone.utc)
    return ts


def utcnow():
    return datetime.datetime.now(datetime.timezone.utc)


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
    dfd = os.open(directory, os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def load_json(path):
    try:
        with open(path) as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def is_media_file(path, root_real, fmt):
    if not path.lower().endswith(MEDIA_EXT[fmt]):
        return False
    try:
        st = os.lstat(path)
    except OSError:
        return False
    if not stat.S_ISREG(st.st_mode) or st.st_size <= 0:
        return False
    real = os.path.realpath(path)
    return real.startswith(root_real + os.sep)


def media_files(directory, root, fmt):
    root_real = os.path.realpath(root)
    dir_real = os.path.realpath(directory)
    if not dir_real.startswith(root_real + os.sep):
        return []
    try:
        names = sorted(os.listdir(directory))
    except OSError:
        return []
    return [os.path.join(directory, n) for n in names if is_media_file(os.path.join(directory, n), root_real, fmt)]


def walk_books(root, fmt):
    found = {}
    if not os.path.isdir(root) or os.path.islink(root):
        return found
    for dirpath, dirnames, _ in os.walk(root, followlinks=False):
        dirnames[:] = sorted(d for d in dirnames if not os.path.islink(os.path.join(dirpath, d)))
        if os.path.normpath(dirpath) == os.path.normpath(root):
            continue
        files = media_files(dirpath, root, fmt)
        if files:
            found[os.path.normpath(dirpath)] = files
    return found


def group_books(media_dirs, by_path, root):
    root = os.path.normpath(root)
    groups = {}
    for media_dir, files in sorted(media_dirs.items()):
        book_dir = item_path(by_path, media_dir, root)
        if book_dir is None:
            book_dir = media_dir
            parent = os.path.dirname(media_dir)
            if DISC_RE.match(os.path.basename(media_dir)) and parent.startswith(root + os.sep):
                book_dir = parent
        groups.setdefault(book_dir, []).extend(files)
    return groups


class Abs:
    def __init__(self, base, timeout=HTTP_TIMEOUT):
        self.base = base.rstrip("/")
        self.timeout = timeout
        self.token = None

    def call(self, method, path, query=None, body=None, auth=True):
        url = self.base + path
        if query:
            url += "?" + urllib.parse.urlencode(query)
        headers = {"Accept": "application/json"}
        data = None
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        if auth:
            headers["Authorization"] = "Bearer " + self.token
        req = urllib.request.Request(url, data=data, method=method, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                raw = resp.read()
                status = resp.status
        except urllib.error.HTTPError as exc:
            status = exc.code
            raw = b""
            exc.close()
        except (urllib.error.URLError, OSError, ValueError):
            raise AbsError("network")
        if status == 401:
            raise AbsError("login_401" if not auth else "http_401")
        if status >= 500:
            raise AbsError("http_5xx")
        if status >= 400:
            raise AbsError("http_4xx")
        if not raw:
            return None
        try:
            return json.loads(raw)
        except ValueError:
            return None

    def login(self, password):
        data = self.call("POST", "/login", body={"username": "root", "password": password}, auth=False)
        token = ((data or {}).get("user") or {}).get("accessToken")
        if not isinstance(token, str) or not token:
            raise AbsError("login_401")
        self.token = token

    def libraries(self):
        data = self.call("GET", "/api/libraries")
        libs = (data or {}).get("libraries")
        if not isinstance(libs, list):
            raise AbsError("paging")
        return libs

    def items(self, library_id):
        out = []
        total = None
        page = 0
        while True:
            data = self.call("GET", "/api/libraries/" + library_id + "/items", query={"minified": 1, "limit": PAGE_SIZE, "page": page})
            if not isinstance(data, dict) or not isinstance(data.get("results"), list) or not isinstance(data.get("total"), int):
                raise AbsError("paging")
            if total is None:
                total = data["total"]
            elif data["total"] != total:
                raise AbsError("paging")
            results = data["results"]
            out.extend(results)
            if len(out) >= total:
                break
            if not results:
                raise AbsError("paging")
            page += 1
        if len(out) != total:
            raise AbsError("paging")
        return out


def export_item(raw):
    media = raw.get("media") or {}
    meta = media.get("metadata") or {}
    item = {
        "path": os.path.normpath(raw.get("path") or ""),
        "title": meta.get("title") or "",
        "authorName": meta.get("authorName") or "",
        "numAudioFiles": int(media.get("numAudioFiles") or 0),
        "ebookFormat": media.get("ebookFormat") or "",
        "isMissing": bool(raw.get("isMissing")),
        "isInvalid": bool(raw.get("isInvalid")),
    }
    if meta.get("subtitle"):
        item["subtitle"] = meta["subtitle"]
    if meta.get("seriesName"):
        item["seriesName"] = meta["seriesName"]
    return item


def item_state(item, fmt):
    if item is None:
        return "unindexed"
    if item["isMissing"]:
        return "missing"
    if item["isInvalid"]:
        return "invalid"
    if fmt == "audiobook" and item["numAudioFiles"] <= 0:
        return "wrong_format"
    if fmt == "ebook" and not item["ebookFormat"]:
        return "wrong_format"
    return "indexed"


def item_path(by_path, book_dir, root):
    probe = book_dir
    root = os.path.normpath(root)
    while probe.startswith(root + os.sep):
        if probe in by_path:
            return probe
        probe = os.path.dirname(probe)
    return None


def find_item(by_path, book_dir, root):
    path = item_path(by_path, book_dir, root)
    return by_path[path] if path is not None else None


class Verifier:
    def __init__(self, env, clock=utcnow):
        self.mode = env.get("MODE", "dry-run")
        self.abs_url = env["ABS_URL"]
        self.password_file = env["PASSWORD_FILE"]
        self.ready_file = env["READY_FILE"]
        self.state_dir = env["STATE_DIR"]
        self.books_root = env.get("BOOKS_ROOT", "/data/books")
        self.timeout = float(env.get("HTTP_TIMEOUT", HTTP_TIMEOUT))
        self.clock = clock
        self.inventory_path = os.path.join(self.state_dir, "inventory.json")
        self.status_path = os.path.join(self.state_dir, "run_status.json")

    def write_status(self, started, finished, ok, generation, error_class=None):
        data = {"schema": 1, "startedAt": iso(started), "finishedAt": iso(finished), "ok": ok, "generation": generation}
        if error_class is not None:
            data["errorClass"] = error_class
        atomic_write(self.status_path, data, 0o640)

    def run(self):
        started = self.clock()
        previous = load_json(self.inventory_path)
        last_gen = None
        if previous and previous.get("schema") == 1 and isinstance(previous.get("generation"), int):
            last_gen = previous["generation"]
        else:
            previous = None
        try:
            self.write_status(started, None, False, last_gen, "in_progress")
        except OSError:
            log("cannot write run status")
            return 1
        if not os.path.exists(self.ready_file):
            self.write_status(started, self.clock(), False, last_gen, "abs_not_ready")
            log("skipped, audiobookshelf not ready")
            return 0
        try:
            inventory = self.verify(previous, last_gen)
        except AbsError as exc:
            self.write_status(started, self.clock(), False, last_gen, exc.cls)
            log("run failed class=" + exc.cls)
            return 1
        except Exception:
            self.write_status(started, self.clock(), False, last_gen, "exception")
            log("run failed class=exception")
            return 1
        atomic_write(self.inventory_path, inventory, 0o640)
        self.write_status(started, self.clock(), True, inventory["generation"])
        counts = {}
        for entry in inventory["paths"].values():
            counts[entry["state"]] = counts.get(entry["state"], 0) + 1
        log("verified generation=%d %s" % (inventory["generation"], " ".join("%s=%d" % kv for kv in sorted(counts.items())) or "paths=0"))
        return 0

    def verify(self, previous, last_gen):
        try:
            with open(self.password_file) as fh:
                password = fh.read().rstrip("\n")
        except OSError:
            raise AbsError("exception")
        client = Abs(self.abs_url, self.timeout)
        client.login(password)
        password = None
        libs = client.libraries()
        prev_paths = (previous or {}).get("paths") or {}
        prev_libs = (previous or {}).get("libraries") or {}
        now = self.clock()
        libraries = {}
        paths = {}
        for fmt in ("ebook", "audiobook"):
            root = os.path.normpath(os.path.join(self.books_root, ROOT_DIRS[fmt]))
            lib = None
            for candidate in libs:
                folders = [os.path.normpath(f.get("fullPath") or "") for f in candidate.get("folders") or []]
                if root in folders:
                    lib = candidate
                    break
            if lib is None:
                continue
            raw_items = client.items(lib["id"])
            items = [export_item(r) for r in raw_items]
            by_path = {i["path"]: i for i in items}
            prev_lib = prev_libs.get(root) or {}
            lib_entry = {"id": lib["id"], "lastScanAt": prev_lib.get("lastScanAt"), "items": items}
            libraries[root] = lib_entry
            for book_dir, files in sorted(group_books(walk_books(root, fmt), by_path, root).items()):
                item = find_item(by_path, book_dir, root)
                state = item_state(item, fmt)
                prev = prev_paths.get(book_dir) or {}
                entry = {
                    "library": root,
                    "state": state,
                    "firstUnindexedAt": None,
                    "lastNudgeAt": None,
                    "scanTriggeredAt": None,
                    "lastScanAt": lib_entry["lastScanAt"],
                    "item": None,
                }
                if item is not None:
                    entry["item"] = {k: v for k, v in item.items() if k != "path"}
                if state != "indexed":
                    entry["firstUnindexedAt"] = prev.get("firstUnindexedAt") or iso(now)
                    entry["lastNudgeAt"] = prev.get("lastNudgeAt")
                    entry["scanTriggeredAt"] = prev.get("scanTriggeredAt")
                    self.nudge(client, lib_entry, book_dir, files, entry, now)
                    entry["lastScanAt"] = lib_entry["lastScanAt"]
                paths[book_dir] = entry
        for lib_entry in libraries.values():
            lib_entry.pop("scannedThisRun", None)
        return {
            "schema": 1,
            "generation": (last_gen or 0) + 1,
            "verifiedAt": iso(now),
            "ok": True,
            "libraries": libraries,
            "paths": paths,
        }

    def nudge(self, client, lib_entry, book_dir, files, entry, now):
        first = parse_ts(entry["firstUnindexedAt"])
        last_nudge = parse_ts(entry["lastNudgeAt"])
        if last_nudge is None:
            if first is not None and now - first >= FIRST_NUDGE:
                if self.mode != "enforce":
                    log("would nudge state=%s path=%s" % (entry["state"], book_dir))
                    return
                try:
                    client.call("POST", "/api/watcher/update", body={"libraryId": lib_entry["id"], "path": files[0], "type": "add"})
                except AbsError as exc:
                    log("nudge failed class=" + exc.cls)
                    return
                entry["lastNudgeAt"] = iso(now)
                log("nudged state=%s path=%s" % (entry["state"], book_dir))
            return
        if entry["scanTriggeredAt"] is not None or now - last_nudge < SCAN_AFTER_NUDGE:
            return
        last_scan = parse_ts(lib_entry["lastScanAt"])
        if last_scan is not None and now - last_scan < SCAN_INTERVAL:
            if lib_entry.get("scannedThisRun"):
                entry["scanTriggeredAt"] = lib_entry["lastScanAt"]
            return
        if self.mode != "enforce":
            log("would scan library=%s path=%s" % (lib_entry["id"], book_dir))
            return
        try:
            client.call("POST", "/api/libraries/" + lib_entry["id"] + "/scan")
        except AbsError as exc:
            log("scan failed class=" + exc.cls)
            return
        lib_entry["lastScanAt"] = iso(now)
        lib_entry["scannedThisRun"] = True
        entry["scanTriggeredAt"] = iso(now)
        log("scan requested library=%s" % lib_entry["id"])


def main():
    try:
        verifier = Verifier(os.environ)
    except KeyError as exc:
        log("missing setting " + str(exc))
        return 1
    rc = verifier.run()
    return rc


if __name__ == "__main__":
    sys.exit(main())
