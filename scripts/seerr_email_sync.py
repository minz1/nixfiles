import collections
import json
import os
import re
import ssl
import sys
import unicodedata
import urllib.error
import urllib.request

import ldap3
from ldap3.core.exceptions import LDAPException

EMAIL_RE = re.compile(r"^[^@\s]+@[^@\s]+\.[^@\s]+$")
USER_TYPE_JELLYFIN = 3
OWNER_ID = 1
PAGE_SIZE = 200
TIMEOUT = 20


class SyncError(Exception):
    pass


def log(msg):
    print("seerr-email-sync: " + msg, flush=True)


def fold(name):
    return unicodedata.normalize("NFC", name).casefold()


def first(value):
    if isinstance(value, (list, tuple)):
        value = value[0] if value else None
    return value if isinstance(value, str) else None


def directory(entries, group_dn):
    wanted = group_dn.casefold()
    found = collections.defaultdict(list)
    for attrs in entries:
        name = first(attrs.get("cn"))
        if not name:
            continue
        mail = (first(attrs.get("mail")) or "").strip()
        groups = attrs.get("memberOf") or []
        if isinstance(groups, str):
            groups = [groups]
        eligible = wanted in (g.casefold() for g in groups)
        found[fold(name)].append((name, mail if (eligible and EMAIL_RE.match(mail)) else None))
    return found


def find_mail(people, name):
    matches = people.get(fold(name), [])
    exact = [mail for cn, mail in matches if cn == name]
    if exact:
        return exact[0] if len(exact) == 1 else None
    return matches[0][1] if len(matches) == 1 else None


def read_directory(host, port, ca_file, bind_dn, password, base_dn):
    tls = ldap3.Tls(validate=ssl.CERT_REQUIRED, ca_certs_file=ca_file)
    server = ldap3.Server(host, port=port, use_ssl=True, tls=tls, get_info=ldap3.NONE, connect_timeout=TIMEOUT)
    try:
        with ldap3.Connection(server, bind_dn, password, auto_bind=True, read_only=True, raise_exceptions=True, receive_timeout=TIMEOUT) as conn:
            conn.search(base_dn, "(cn=*)", attributes=["cn", "mail", "memberOf"])
            return [e["attributes"] for e in conn.response if e.get("type") == "searchResEntry"]
    except LDAPException as exc:
        raise SyncError("directory query failed: %s" % type(exc).__name__) from None


class Seerr:
    def __init__(self, url, api_key):
        self.url = url.rstrip("/") + "/api/v1"
        self.api_key = api_key

    def call(self, method, path, body=None, as_user=None):
        headers = {"X-Api-Key": self.api_key, "Accept": "application/json"}
        if as_user is not None:
            headers["X-API-User"] = str(as_user)
        data = None
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(self.url + path, data=data, headers=headers, method=method)
        with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
            return json.load(resp)

    def users(self):
        out = []
        while True:
            page = self.call("GET", "/user?take=%d&skip=%d" % (PAGE_SIZE, len(out)))
            out.extend(page["results"])
            if not page["results"] or len(out) >= page["pageInfo"]["results"]:
                return out

    def set_email(self, user_id, mail):
        path = "/user/%d/settings/main" % user_id
        settings = self.call("GET", path, as_user=user_id)
        settings["email"] = mail
        saved = self.call("POST", path, settings, as_user=user_id)
        return (saved.get("email") or "").casefold() == mail.casefold()


def describe(exc):
    if isinstance(exc, urllib.error.HTTPError):
        return "HTTP %d" % exc.code
    return type(exc).__name__


def error_code(exc):
    if not isinstance(exc, urllib.error.HTTPError):
        return None
    with exc:
        try:
            return json.load(exc).get("message")
        except (OSError, ValueError, AttributeError):
            return None


def sync(seerr, people):
    counts = collections.Counter()
    for user in seerr.users():
        if user["id"] == OWNER_ID or user.get("userType") != USER_TYPE_JELLYFIN:
            continue
        name = user.get("jellyfinUsername") or ""
        mail = find_mail(people, name)
        if mail is None:
            counts["unmatched"] += 1
            log("no directory address for %s" % name)
            continue
        if (user.get("email") or "").casefold() == mail.casefold():
            counts["unchanged"] += 1
            continue
        try:
            saved = seerr.set_email(user["id"], mail)
        except (OSError, ValueError) as exc:
            if error_code(exc) == "INVALID_EMAIL":
                counts["conflict"] += 1
                log("address of %s refused, another Seerr user has it" % name)
            else:
                counts["failed"] += 1
                log("update of %s failed: %s" % (name, describe(exc)))
            continue
        if saved:
            counts["updated"] += 1
            log("updated %s" % name)
        else:
            counts["failed"] += 1
            log("update of %s was not kept" % name)
    log(" ".join("%s=%d" % (k, counts[k]) for k in ("updated", "unchanged", "unmatched", "conflict", "failed")))
    return counts


def main(env):
    with open(env["LDAP_PASSWORD_FILE"], encoding="utf-8") as fh:
        password = fh.read().strip()
    with open(env["SEERR_SETTINGS_FILE"], encoding="utf-8") as fh:
        api_key = json.load(fh)["main"]["apiKey"]
    try:
        entries = read_directory(env["LDAP_HOST"], int(env["LDAP_PORT"]), env["LDAP_CA_FILE"], env["LDAP_BIND_DN"], password, env["LDAP_BASE_DN"])
        people = directory(entries, env["LDAP_GROUP_DN"])
        if not any(mail for matches in people.values() for _, mail in matches):
            raise SyncError("directory returned no usable addresses")
        counts = sync(Seerr(env["SEERR_URL"], api_key), people)
    except SyncError as exc:
        log(str(exc))
        return 1
    except (OSError, ValueError, KeyError) as exc:
        log("Seerr query failed: %s" % describe(exc))
        return 1
    return 1 if counts["failed"] else 0


if __name__ == "__main__":
    sys.exit(main(os.environ))
