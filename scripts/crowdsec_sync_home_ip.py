import ipaddress
import json
import os
import subprocess
import sys

ALLOWLIST = "homelab-home-ip"
COMMAND_TIMEOUT = 15


class SyncError(Exception):
    pass


def run(*command):
    try:
        return subprocess.run(command, check=True, capture_output=True, text=True, timeout=COMMAND_TIMEOUT).stdout
    except subprocess.CalledProcessError as exc:
        raise SyncError("%s exited with %d: %s" % (os.path.basename(command[0]), exc.returncode, exc.stderr.strip())) from exc
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise SyncError(str(exc)) from exc


def parse_endpoint(endpoint):
    host, colon, port = endpoint.rpartition(":")
    bracketed = host.startswith("[") and host.endswith("]")
    try:
        address = ipaddress.ip_address(host[1:-1] if bracketed else host)
    except ValueError as exc:
        raise SyncError("unusable endpoint %r" % endpoint) from exc
    if not colon or bracketed != (address.version == 6) or getattr(address, "scope_id", None) is not None:
        raise SyncError("unusable endpoint %r" % endpoint)
    if not (port.isascii() and port.isdigit()) or not 1 <= int(port) <= 65535:
        raise SyncError("unusable port in endpoint %r" % endpoint)
    if not address.is_global or address.is_multicast or address.is_reserved:
        raise SyncError("endpoint %s is not a global unicast address" % address)
    return address


def find_address(endpoints, public_key):
    for line in endpoints.splitlines():
        key, _, endpoint = line.partition("\t")
        if key == public_key:
            return None if endpoint == "(none)" else parse_endpoint(endpoint)
    raise SyncError("the home peer is not configured on the interface")


def read_names(cscli):
    try:
        return [allowlist["name"] for allowlist in json.loads(run(cscli, "allowlists", "list", "-o", "json")) or []]
    except (AttributeError, KeyError, TypeError, ValueError) as exc:
        raise SyncError("unexpected output from cscli allowlists list: %r" % exc) from exc


def read_values(cscli):
    try:
        return [item["value"] for item in json.loads(run(cscli, "allowlists", "inspect", ALLOWLIST, "-o", "json"))["items"] or []]
    except (AttributeError, KeyError, TypeError, ValueError) as exc:
        raise SyncError("unexpected output from cscli allowlists inspect: %r" % exc) from exc


def sync(endpoints_path, public_key, cscli):
    with open(endpoints_path, encoding="utf-8") as fh:
        address = find_address(fh.read(), public_key)
    if address is None:
        print("no handshake with the home peer yet, keeping the current allowlist")
        return
    current = str(address)
    if ALLOWLIST not in read_names(cscli):
        run(cscli, "allowlists", "create", ALLOWLIST, "-d", "Home end of the edge tunnel")
    present = read_values(cscli)
    if current not in present:
        run(cscli, "allowlists", "add", ALLOWLIST, current, "-d", "home wg1 peer")
        if current not in read_values(cscli):
            raise SyncError("cscli reported success but %s is not in %s" % (current, ALLOWLIST))
        print("allowlisted home address %s" % current)
    run(cscli, "decisions", "delete", "--ip", current)
    stale = [value for value in present if value != current]
    if stale:
        run(cscli, "allowlists", "remove", ALLOWLIST, *stale)
        print("removed old home address %s" % ", ".join(stale))


def main(argv):
    try:
        sync(*argv)
    except (SyncError, OSError) as exc:
        print(exc, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
