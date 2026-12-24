import datetime
import json
import os
import re
import sys
import tempfile
import time
import urllib.parse
import urllib.request

DAY = 86400
LOKI_WINDOW = 29 * DAY
LOKI_WINDOWS = 4
LOKI_LIMIT = 5000
MAX_PAGES = 20
TIMEOUT = 30
DNS_TYPES = {"A": 1, "NS": 2, "CNAME": 5, "DS": 43, "CAA": 257}
PUBKEY = re.compile(r"[0-9a-f]{64}")
ISSUED = re.compile(r"broker-cert-issued pubkey_sha256=([0-9a-f]{64})\b")


class WatchError(Exception):
    pass


def fetch(url, params, headers=None):
    request = urllib.request.Request(
        url + "?" + urllib.parse.urlencode(params, doseq=True),
        headers={"User-Agent": "cert-watch", **(headers or {})},
    )
    try:
        with urllib.request.urlopen(request, timeout=TIMEOUT) as response:
            return json.load(response)
    except (OSError, ValueError) as exc:
        raise WatchError("%s: %s" % (urllib.parse.urlsplit(url).hostname, exc)) from exc


def normalize(name):
    return name.rstrip(".").lower()


def resolve(doh_url, name, kind):
    reply = fetch(doh_url, {"name": name, "type": kind}, {"Accept": "application/dns-json"})
    try:
        if reply["Status"] not in (0, 3):
            raise WatchError("%s %s: DNS status %s" % (name, kind, reply["Status"]))
        found = []
        for answer in reply.get("Answer") or []:
            data = answer["data"] if kind == "CAA" else normalize(answer["data"])
            if answer["type"] == DNS_TYPES[kind] and normalize(answer["name"]) == normalize(name):
                found.append(data)
            elif answer["type"] in (DNS_TYPES[kind], DNS_TYPES["CNAME"]):
                found.append("%s type %d %s" % (answer["name"], answer["type"], data))
        return sorted(found)
    except (AttributeError, KeyError, TypeError) as exc:
        raise WatchError("%s %s: unexpected DNS reply: %r" % (name, kind, exc)) from exc


def check_dns(config, now):
    lines = []
    for record in config["records"]:
        found = resolve(config["doh_url"], record["name"], record["type"])
        matches = found == sorted(record["values"])
        if not matches:
            print("%s %s is %s, expected %s" % (record["name"], record["type"], found, record["values"]), file=sys.stderr)
        lines.append('broker_dns_record_ok{name="%s",type="%s"} %d' % (record["name"], record["type"], matches))
    return lines


def issued_keys(config, now):
    keys = set()
    for index in range(LOKI_WINDOWS):
        end = now - index * LOKI_WINDOW
        reply = fetch(
            config["loki_url"] + "/loki/api/v1/query_range",
            {
                "query": '{unit="%s"} |= "broker-cert-issued"' % config["issuer_unit"],
                "start": int(end - LOKI_WINDOW),
                "end": int(end),
                "limit": LOKI_LIMIT,
            },
            {"X-Scope-OrgID": config["tenant"]},
        )
        try:
            for stream in reply["data"]["result"]:
                for _, line in stream["values"]:
                    keys.update(ISSUED.findall(line))
        except (KeyError, TypeError, ValueError) as exc:
            raise WatchError("unexpected Loki reply: %r" % exc) from exc
    return keys


def list_certificates(config):
    certificates = []
    after = None
    for _ in range(MAX_PAGES):
        params = {"domain": config["fqdn"], "match_wildcards": "true", "expand": ["dns_names", "issuer"]}
        if after is not None:
            params["after"] = after
        page = fetch(config["ct_url"], params)
        if not isinstance(page, list):
            raise WatchError("unexpected certificate transparency reply")
        if not page:
            return certificates
        certificates += page
        try:
            after = page[-1]["id"]
        except (KeyError, TypeError) as exc:
            raise WatchError("unexpected certificate transparency reply: %r" % exc) from exc
    raise WatchError("certificate transparency reply did not end after %d pages" % MAX_PAGES)


def parse_utc(value):
    parsed = datetime.datetime.fromisoformat(value)
    if parsed.utcoffset() != datetime.timedelta(0):
        raise ValueError("not a UTC timestamp: %r" % value)
    return parsed


def ordered_keys(config, now):
    active = []
    try:
        entries = config.get("ordered_keys", [])
        if not isinstance(entries, list):
            raise ValueError("not a list: %r" % (entries,))
        for entry in entries:
            if not isinstance(entry, dict) or set(entry) != {"pubkey_sha256", "until"}:
                raise ValueError("not an object with only pubkey_sha256 and until: %r" % (entry,))
            key = entry["pubkey_sha256"]
            until = parse_utc(entry["until"])
            if not PUBKEY.fullmatch(key):
                raise ValueError("not a SHA-256 hash: %r" % key)
            if now < until.timestamp():
                active.append((key, until))
    except (TypeError, ValueError) as exc:
        raise WatchError("malformed ordered_keys: %r" % exc) from exc
    return active


def is_ordered(certificate, ordered):
    limits = [until for key, until in ordered if key == certificate["pubkey_sha256"]]
    if not limits:
        return False
    try:
        return parse_utc(certificate["not_after"]) <= max(limits)
    except (KeyError, TypeError, ValueError):
        return False


def check_certificates(config, now):
    ordered = ordered_keys(config, now)
    ours = issued_keys(config, now)
    unexpected = 0
    newest_wildcard = 0
    try:
        for certificate in list_certificates(config):
            names = [name.lower() for name in certificate["dns_names"]]
            summary = "%s from %s, valid from %s" % (", ".join(names), certificate["issuer"]["name"], certificate["not_before"])
            if certificate["pubkey_sha256"] in ours or is_ordered(certificate, ordered):
                continue
            if config["fqdn"] in names:
                unexpected += 1
                print("certificate nobody ordered: " + summary, file=sys.stderr)
            else:
                issued = datetime.datetime.fromisoformat(certificate["not_before"])
                newest_wildcard = max(newest_wildcard, int(issued.timestamp()))
                print("wildcard certificate: " + summary)
    except (AttributeError, KeyError, TypeError, ValueError) as exc:
        raise WatchError("unexpected certificate transparency reply: %r" % exc) from exc
    return [
        "broker_ct_unexpected_certificates %d" % unexpected,
        "broker_ct_newest_wildcard_timestamp_seconds %d" % newest_wildcard,
    ]


CHECKS = {"dns": check_dns, "ct": check_certificates}


def last_success(name, timestamp):
    return 'broker_cert_watch_last_success_timestamp_seconds{check="%s"} %d' % (name, timestamp)


def write_textfile(directory, path, lines):
    descriptor, temporary = tempfile.mkstemp(dir=directory)
    try:
        with os.fdopen(descriptor, "w") as handle:
            handle.write("\n".join(lines) + "\n")
        os.chmod(temporary, 0o644)
        os.replace(temporary, path)
    except OSError:
        os.unlink(temporary)
        raise


def main(config_path, directory):
    with open(config_path) as handle:
        config = json.load(handle)
    now = int(time.time())
    failed = False
    for name, check in CHECKS.items():
        path = os.path.join(directory, "broker-cert-watch-%s.prom" % name)
        try:
            lines = check(config, now)
        except WatchError as exc:
            print("%s check failed: %s" % (name, exc), file=sys.stderr)
            failed = True
            if not os.path.exists(path):
                write_textfile(directory, path, [last_success(name, 0)])
            continue
        write_textfile(directory, path, [*lines, last_success(name, now)])
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
