import copy
import http.client
import json
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

ACCEPT = 'application/json; profile="PascalCase"'
CLIENT = 'MediaBrowser Client="nixfiles", Device="jellyfin-reconcile", DeviceId="jellyfin-reconcile", Version="1"'
USABLE = {"Active", "Restart"}
TIMEOUT = 60
INSTALL_TIMEOUT = 300


class ReconcileError(Exception):
    pass


class HttpStatus(ReconcileError):
    def __init__(self, method, path, status):
        super().__init__(f"{method} {path} returned HTTP {status}")
        self.status = status


class Unavailable(Exception):
    pass


def log(msg):
    print("jellyfin-reconcile: " + msg, flush=True)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class Jellyfin:
    def __init__(self, url):
        self.url = url.rstrip("/")
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
        self.token = None

    def request(self, method, path, body=None, timeout=TIMEOUT):
        auth = CLIENT + (f', Token="{self.token}"' if self.token else "")
        headers = {"Accept": ACCEPT, "Authorization": auth}
        data = None
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(self.url + path, data=data, headers=headers, method=method)
        shown = path.split("?")[0]
        try:
            with self.opener.open(req, timeout=timeout) as resp:
                raw = resp.read()
        except urllib.error.HTTPError as exc:
            with exc:
                raise HttpStatus(method, shown, exc.code) from None
        except (OSError, http.client.HTTPException) as exc:
            cause = getattr(exc, "reason", exc)
            if isinstance(cause, TimeoutError):
                raise ReconcileError(f"{method} {shown} timed out") from None
            raise Unavailable(f"{method} {shown}: {type(cause).__name__}") from None
        if not raw:
            return None
        try:
            return json.loads(raw)
        except ValueError:
            raise ReconcileError(f"{method} {shown} returned a body that is not JSON") from None

    def get(self, path):
        return self.request("GET", path)

    def post(self, path, body=None, timeout=TIMEOUT):
        return self.request("POST", path, body, timeout)

    def login(self, username, password):
        reply = self.post("/Users/AuthenticateByName", {"Username": username, "Pw": password})
        token = reply.get("AccessToken") if isinstance(reply, dict) else None
        if not token:
            raise ReconcileError("login returned no access token")
        self.token = token

    def logout(self):
        if not self.token:
            return
        try:
            self.post("/Sessions/Logout")
        finally:
            self.token = None


def wait_ready(api, seconds, sleep=time.sleep, clock=time.monotonic):
    deadline = clock() + seconds
    while True:
        try:
            info = api.get("/System/Info/Public")
            if isinstance(info, dict) and info.get("StartupWizardCompleted"):
                return True
        except (ReconcileError, Unavailable):
            pass
        if clock() >= deadline:
            return False
        sleep(5)


class Secrets:
    def __init__(self, files, seerr_settings):
        self.files = files
        self.seerr_settings = seerr_settings

    def get(self, name):
        try:
            if name == "seerr_api_key":
                with open(self.seerr_settings, encoding="utf-8") as fh:
                    value = json.load(fh)["main"]["apiKey"]
            else:
                with open(self.files[name], encoding="utf-8") as fh:
                    value = fh.read().rstrip("\r\n")
        except (OSError, ValueError, KeyError, TypeError) as exc:
            raise ReconcileError(f"secret {name} is unreadable: {type(exc).__name__}") from None
        if not isinstance(value, str) or not value.strip():
            raise ReconcileError(f"secret {name} is empty")
        return value


def merge_keys(current, declared):
    merged = copy.deepcopy(current)
    merged.update(copy.deepcopy(declared))
    return merged


def merge_by(items, entries, key, new_entry=None):
    merged = copy.deepcopy(items or [])
    index = {item.get(key): item for item in merged}
    for entry in entries:
        found = index.get(entry[key])
        if found is None:
            found = copy.deepcopy(new_entry or {})
            merged.append(found)
            index[entry[key]] = found
        found.update(copy.deepcopy(entry))
    return merged


def merge_instances(raw, entries):
    try:
        existing = json.loads(raw or "[]")
    except ValueError:
        existing = []
    existing = [i for i in existing if isinstance(i, dict)] if isinstance(existing, list) else []

    def url(item):
        return str(item.get("Url") or "").rstrip("/").lower()

    wanted = []
    for entry in entries:
        base = next((i for i in existing if url(i) == url(entry)), None)
        if base is None:
            base = next((i for i in existing if i.get("Name") == entry["Name"]), {})
        wanted.append({**base, **entry})
    if wanted == existing:
        return raw
    return json.dumps(wanted, separators=(",", ":"))


def merge_library(options, types):
    merged = copy.deepcopy(options)
    entries = [{"Type": name, **values} for name, values in types.items()]
    merged["TypeOptions"] = merge_by(merged.get("TypeOptions"), entries, "Type")
    return merged


def is_object_list(value):
    return isinstance(value, list) and len(value) > 0 and all(isinstance(item, dict) for item in value)


def merge_plugin(current, spec, secrets):
    name = spec["name"]
    settings = dict(spec.get("settings", {}))
    for field, secret in spec.get("secrets", {}).items():
        settings[field] = secrets.get(secret)
    preserve = set(spec.get("preserve", []))
    refused = sorted(preserve & (settings.keys() | spec.get("instances", {}).keys()))
    if refused:
        raise ReconcileError(f"{name}: refusing to manage {', '.join(refused)}")
    missing = sorted(preserve - current.keys())
    if missing:
        raise ReconcileError(f"{name}: refusing to write, Jellyfin returned no {', '.join(missing)}")
    merged = merge_keys(current, settings)
    if "sections" in spec:
        sections = current.get("SectionSettings")
        if not is_object_list(sections):
            raise ReconcileError(f"{name}: refusing to write over an empty or invalid SectionSettings")
        merged["SectionSettings"] = merge_by(sections, spec["sections"], "SectionId", spec.get("newSection"))
    for field, instance in spec.get("instances", {}).items():
        key = secrets.get(instance["secret"])
        entries = [{**entry, "ApiKey": key} for entry in instance["entries"]]
        merged[field] = merge_instances(current.get(field), entries)
    return merged


def changed_keys(current, merged):
    return sorted(k for k in merged if k not in current or current[k] != merged[k])


def keeps(after, written):
    if isinstance(written, dict):
        return isinstance(after, dict) and all(k in after and keeps(after[k], v) for k, v in written.items())
    if isinstance(written, list):
        return isinstance(after, list) and len(after) == len(written) and all(map(keeps, after, written))
    return after == written


def verify_write(label, before, written, changed, after):
    changed_set = set(changed)
    declared = sorted(k for k in changed if k not in after or not keeps(after[k], written[k]))
    undeclared = sorted(k for k in before if k not in changed_set and (k not in after or not keeps(after[k], before[k])))
    problems = []
    if declared:
        problems.append(f"did not keep {', '.join(declared)}")
    if undeclared:
        problems.append(f"altered undeclared {', '.join(undeclared)}")
    if problems:
        raise ReconcileError(f"{label}: after the write Jellyfin {' and '.join(problems)}")


def get_object(api, label, path):
    reply = api.get(path)
    if not isinstance(reply, dict):
        raise ReconcileError(f"{label}: GET returned no object")
    return reply


def converge(api, label, path, merge, preserve=()):
    for attempt in range(2):
        current = get_object(api, label, path)
        before = copy.deepcopy(current)
        merged = merge(current)
        changed = changed_keys(current, merged)
        if not changed:
            return False
        if preserve:
            recheck = get_object(api, label, path)
            if any(recheck.get(k) != before.get(k) for k in preserve):
                if attempt == 0:
                    continue
                raise ReconcileError(f"{label}: protected fields changed during write")
        api.post(path, merged)
        verify_write(label, before, merged, changed, get_object(api, label, path))
        log(f"{label}: updated {', '.join(changed)}")
        return True
    return False


def reconcile_config(api, name, declared):
    path = "/System/Configuration" + ("" if name == "system" else "/" + name)
    return converge(api, name, path, lambda current: merge_keys(current, declared))


def list_libraries(api):
    return api.get("/Library/VirtualFolders") or []


def find_library(api, name):
    for folder in list_libraries(api):
        if folder.get("Name") == name:
            if not folder.get("ItemId") or not isinstance(folder.get("LibraryOptions"), dict):
                raise ReconcileError(f"library {name}: no item id or options yet")
            return folder["ItemId"], folder["LibraryOptions"]
    raise ReconcileError(f"library {name}: not found")


def valid_path_infos(value):
    return is_object_list(value) and all(isinstance(item.get("Path"), str) and item["Path"].strip() for item in value)


def create_missing_library(api, name, collection_type, paths):
    if any(folder.get("Name") == name for folder in list_libraries(api)):
        return False
    query = urllib.parse.urlencode({"name": name, "collectionType": collection_type, "refreshLibrary": "false"})
    api.post(f"/Library/VirtualFolders?{query}", {"LibraryOptions": {"PathInfos": [{"Path": path} for path in paths]}})
    log(f"library {name}: created")
    return True


def reconcile_library(api, name, library):
    created = "collectionType" in library and create_missing_library(api, name, library["collectionType"], library["paths"])
    item_id, options = find_library(api, name)
    before = copy.deepcopy(options)
    if not valid_path_infos(options.get("PathInfos")):
        raise ReconcileError(f"library {name}: refusing to write, Jellyfin returned no valid PathInfos")
    merged = merge_library(merge_keys(options, library.get("options", {})), library["types"])
    changed = changed_keys(options, merged)
    if not changed:
        return created
    api.post("/Library/VirtualFolders/LibraryOptions", {"Id": item_id, "LibraryOptions": merged})
    _, after = find_library(api, name)
    verify_write(f"library {name}", before, merged, changed, after)
    log(f"library {name}: updated {', '.join(changed)}")
    return True


def guid(value):
    return str(value).replace("-", "").lower()


def version(value):
    raw = str(value)
    parts = raw.split(".")
    if not (2 <= len(parts) <= 4) or any(not part.isdigit() for part in parts):
        raise ReconcileError("version is not dotted numbers")
    return tuple(int(part) for part in parts)


def list_plugins(api):
    reply = api.get("/Plugins")
    if not isinstance(reply, list) or not all(isinstance(p, dict) for p in reply):
        raise ReconcileError("GET /Plugins returned no plugin list")
    return reply


def newest_entry(installed, spec):
    try:
        entries = [(version(p.get("Version")), p.get("Status")) for p in installed if guid(p.get("Id")) == guid(spec["id"])]
    except ReconcileError as exc:
        raise ReconcileError(f"plugin {spec['name']}: installed {exc}") from None
    return max(entries, key=lambda e: (e[0], e[1] not in USABLE), default=((), None))


def ensure_plugin(api, spec, installed, ready, pending):
    label = f"plugin {spec['name']}"
    wanted = version(spec["version"])
    have, status = newest_entry(installed, spec)
    install = have < wanted
    if install:
        query = urllib.parse.urlencode({
            "assemblyGuid": spec["id"],
            "version": spec["version"],
            "repositoryUrl": spec["repository"],
        })
        api.post(f"/Packages/Installed/{urllib.parse.quote(spec['name'], safe='')}?{query}", timeout=INSTALL_TIMEOUT)
        have, status = newest_entry(list_plugins(api), spec)
        if have < wanted:
            raise ReconcileError(f"{label}: installed {spec['version']}, but Jellyfin does not list it")
        log(f"{label}: installed {spec['version']}, loads at the next Jellyfin restart")
    if status not in USABLE:
        raise ReconcileError(f"{label}: Jellyfin reports status {status}")
    if install or status == "Restart":
        pending.add(spec["id"])
    else:
        ready.add(spec["id"])
    return install


def reconcile_plugin_config(api, spec, secrets):
    path = f"/Plugins/{spec['id']}/Configuration"
    return converge(
        api,
        f"plugin {spec['name']}",
        path,
        lambda current: merge_plugin(current, spec, secrets),
        preserve=tuple(spec.get("preserve", ())),
    )


class Tally:
    def __init__(self):
        self.changes = 0
        self.failures = 0

    def fail(self, message):
        log(f"error: {message}")
        self.failures += 1

    def step(self, func, *args):
        try:
            result = func(*args)
        except ReconcileError as exc:
            self.fail(exc)
            return None
        self.changes += result is True
        return result


def reconcile(api, spec, secrets, tally):
    for name in ("system", "network", "encoding"):
        tally.step(reconcile_config, api, name, spec[name])
    for name, library in spec["libraries"].items():
        tally.step(reconcile_library, api, name, library)
    ready = set()
    pending = set()
    installed = tally.step(list_plugins, api)
    if installed is not None:
        for plugin in spec["plugins"]:
            tally.step(ensure_plugin, api, plugin, installed, ready, pending)
    for plugin in spec["plugins"]:
        if {"settings", "secrets", "sections", "instances"} & plugin.keys():
            if plugin["id"] in pending:
                log(f"plugin {plugin['name']}: waiting for the next Jellyfin restart before updating settings")
                continue
            if plugin["id"] not in ready:
                continue
            tally.step(reconcile_plugin_config, api, plugin, secrets)


def run(spec, api, secrets):
    if not wait_ready(api, spec["readyTimeout"]):
        log("skipped, Jellyfin not ready")
        return 0
    tally = Tally()
    gone = False
    logged_in = False
    try:
        api.login(spec["username"], secrets.get("admin_password"))
        logged_in = True
        reconcile(api, spec, secrets, tally)
    except ReconcileError as exc:
        tally.fail(exc)
    except Unavailable as exc:
        gone = True
        log(f"stopped early, Jellyfin went away ({exc})")
    finally:
        if logged_in:
            try:
                api.logout()
            except ReconcileError as exc:
                tally.fail(f"logout failed: {exc}")
            except Unavailable as exc:
                if gone:
                    log(f"logout skipped, Jellyfin unreachable ({exc})")
                else:
                    tally.fail(f"logout failed: {exc}")
    log(f"pass {'stopped' if gone else 'complete'} changes={tally.changes} failures={tally.failures}")
    return 1 if tally.failures else 0


def main(argv):
    if len(argv) != 2:
        print("usage: jellyfin-reconcile SPEC", file=sys.stderr)
        return 2
    with open(argv[1], encoding="utf-8") as fh:
        spec = json.load(fh)
    return run(spec, Jellyfin(spec["url"]), Secrets(spec["secretFiles"], spec["seerrSettings"]))


if __name__ == "__main__":
    sys.exit(main(sys.argv))
