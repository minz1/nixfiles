import copy
import itertools
import tempfile
from pathlib import Path

target = minz_unifi_0
attic = minz_attic_0
UNIFI = LAB["unifi"]
HOST = "minz-unifi-0"
STATE = "/var/lib/deploy-txn"
PINS = "/nix/var/nix/gcroots/deploy-txn"
CONFIG = "/etc/deploy-txn/config.json"
HOLDS = "/run/lab-hold"
PROGRAMS = "/run/current-system/sw/bin"
SWITCHES = "/run/lab-switches"
KNOWN = "/root/known_hosts"
CACHE = "https://minz-attic-0.internal/broker-deploy"
BASE = LAB["systems"]["base"]
ONE = LAB["systems"]["one"]
STORE_PREFIX = len("/nix/store/") + 32 + 1
closures: dict[str, list[dict[str, Any]]] = {
    name: json.loads(Path(file).read_text()) for name, file in LAB["closures"].items()
}
paths = {name: {found["path"] for found in listed} for name, listed in closures.items()}
ADDED = sorted(paths["one"] - paths["base"])
numbers = itertools.count(1)


class Sealed(NamedTuple):
    file: str
    digest: str
    toplevel: str


class Reply(NamedTuple):
    code: int
    said: dict[str, Any]
    errors: str


def new_request() -> str:
    return f"req_{next(numbers):026d}"


def path_named(name: str, system: str = "one") -> str:
    found = [path for path in paths[system] if path[STORE_PREFIX:] == name]
    assert len(found) == 1, f"{name} in {system}: {found}"
    return str(found[0])


def manifest(system: str, seq: int) -> dict[str, Any]:
    return {
        "schema": 1,
        "release_seq": seq,
        "tag_object": "1" * 40,
        "commit": "2" * 40,
        "allow_older": False,
        "host": HOST,
        "system": "x86_64-linux",
        "toplevel": LAB["systems"][system],
        "target_protocol": 1,
        "kernel": LAB["kernel"],
        "nixpkgs_rev": "abcdef0" + "0" * 33,
        "checks": [{"name": name, "drv": f"/nix/store/{'0' * 32}-{name}.drv"} for name in LAB["checks"]],
        "closure": copy.deepcopy(closures[system]),
    }


def entry(document: dict[str, Any], path: str) -> dict[str, Any]:
    found: dict[str, Any] = next(item for item in document["closure"] if item["path"] == path)
    return found


def seal(document: dict[str, Any], flaws: str = "") -> Sealed:
    name = f"manifest-{next(numbers)}"
    with tempfile.TemporaryDirectory() as folder:
        plain = Path(folder) / name
        plain.write_text(json.dumps(document, sort_keys=True, separators=(",", ":")))
        stub.copy_from_host(str(plain), f"/root/{name}.json")
    digest = stub.succeed(
        f"labctl seal --input /root/{name}.json --output /root/{name}.sealed --print-sha256 {flaws} 2>&1"
    ).strip()
    assert len(digest) == 64, digest
    return Sealed(f"/root/{name}.sealed", digest, document["toplevel"])


def order(request: str, command: str, stdin: str = "/dev/null", route: str = "") -> Reply:
    key = f"/root/key-{next(numbers)}"
    stub.succeed(
        f"labctl mint --ssh-ca {LAB['fixtures']}/ssh-user-ca --host {HOST} --request {request}"
        f" --command {shlex.quote(command)} --key-out {key} --cert-out {key}-cert.pub"
    )
    code, out = stub.execute(
        f"timeout 120 ssh -T {ssh_options(key, KNOWN)} -b {LAB['broker']} {route}"
        f" broker-deploy@{UNIFI} < {stdin} 2> {key}.errors"
    )
    errors = stub.succeed(f"cat {key}.errors").strip()
    print(f"{request} {command}: exit {code}: {out.strip()} {errors}")
    said = json.loads(out.splitlines()[-1]) if out.strip().startswith("{") else {}
    return Reply(code, said, errors)


def activate(request: str, sealed: Sealed, expected: str = BASE, digest: str = "") -> Reply:
    command = f"activate {sealed.toplevel} {expected} {digest or sealed.digest}"
    return order(request, command, sealed.file)


def confirm(request: str) -> Reply:
    return order(request, "confirm")


def running() -> str:
    return str(target.succeed("readlink /run/current-system")).strip()


def default() -> str:
    return str(target.succeed("readlink -f /nix/var/nix/profiles/system")).strip()


def switches() -> list[str]:
    return str(target.succeed(f"cat {SWITCHES} 2>/dev/null || true")).splitlines()


def current() -> dict[str, Any]:
    shown = target.succeed(f"cat {STATE}/current.json 2>/dev/null || true")
    return json.loads(shown) if shown.strip() else {}


def recorded(request: str) -> dict[str, Any]:
    shown = target.succeed(f"cat {STATE}/journal/{request}.json 2>/dev/null || true")
    return json.loads(shown) if shown.strip() else {}


def wait_state(request: str, state: str) -> dict[str, Any]:
    found: dict[str, Any] = {}

    def reached(last: bool) -> bool:
        found.clear()
        found.update(current())
        done = recorded(request)
        if last or done:
            print(target.execute("journalctl -b -o cat -u 'deploy-txn*' | grep -v ^checking")[1])
        assert not done, f"{request} ended before {state}: {done}"
        assert found.get("state") not in ({"rolling_back", "needs_owner"} - {state}), found
        return bool(found) and found["id"] == request and found["state"] == state

    with target.nested(f"waiting for {request} to be {state}"):
        retry(reached, timeout=2 * WAIT)
    return found


def left() -> list[str]:
    shown = target.succeed(
        f"find {STATE} -maxdepth 1 -mindepth 1 ! -name journal ! -name staging ! -name mutex",
        f"find {STATE}/staging {PINS} -mindepth 1 2>/dev/null || true",
        f"find {STATE}/journal -type f ! -name '*.json'",
    )
    return str(shown).split()


def nothing_left() -> None:
    assert left() == [], left()


def ended(request: str, outcome: str) -> dict[str, Any]:
    def finished(last: bool) -> bool:
        units = target.succeed(
            f"systemctl show -P ActiveState deploy-txn@{request}.service deploy-txn-rollback@{request}.service"
        ).split()
        if last:
            print(target.execute("journalctl -b -o cat -u 'deploy-txn*' | grep -v ^checking")[1])
        return bool(recorded(request)) and not current() and not {"activating", "deactivating"} & set(units)

    with target.nested(f"waiting for {request} to end as {outcome}"):
        retry(finished, timeout=2 * WAIT)
    found = recorded(request)
    assert found["outcome"] == outcome, found
    nothing_left()
    return found


def hold(name: str) -> None:
    target.succeed(f"mkdir -p {HOLDS}", f"touch {HOLDS}/{name}")


def held(name: str) -> None:
    def reached(_last: bool) -> bool:
        assert current(), target.execute("journalctl -b -o cat -u 'deploy-txn*' | grep '^{'")[1]
        return bool(target.execute(f"test -e {HOLDS}/{name}.reached")[0] == 0)

    with target.nested(f"waiting for the hold {name}"):
        retry(reached, timeout=2 * WAIT)


def release(name: str) -> None:
    target.succeed(f"rm -f {HOLDS}/{name} {HOLDS}/{name}.reached")


def waits_for(name: str, then: str) -> str:
    script = (
        "#!/bin/sh\n"
        f"if [ -e {HOLDS}/{name} ]; then\n"
        f"{PROGRAMS}/touch {HOLDS}/{name}.reached\n"
        f"while [ -e {HOLDS}/{name} ]; do {PROGRAMS}/sleep 0.1; done\n"
        "fi\n"
        f"{then}\n"
    )
    program = f"/run/lab-{name}"
    target.succeed(f"printf %s {shlex.quote(script)} > {program}", f"chmod 0755 {program}")
    return program


def configure(changes: dict[str, Any]) -> None:
    shown = json.loads(target.succeed(f"cat {CONFIG}"))
    programs = shown["programs"] | changes.pop("programs", {})
    text = json.dumps(shown | changes | {"programs": programs}, sort_keys=True, separators=(",", ":"))
    target.succeed(f"printf %s {shlex.quote(text)} > /run/lab-config", f"install -m 0444 /run/lab-config {CONFIG}")


def drop_in(unit: str, text: str) -> None:
    folder = f"/run/systemd/system/{unit}.d"
    target.succeed(
        f"mkdir -p {folder}", f"printf '%s\\n' {shlex.quote(text)} > {folder}/lab.conf", "systemctl daemon-reload"
    )


def hold_prepared() -> None:
    drop_in("deploy-txn@.service", f"[Service]\nExecStartPre={waits_for('prepared', 'exit 0')}")
    hold("prepared")


def hold_verifying() -> None:
    nix = json.loads(target.succeed(f"cat {BASE}{CONFIG}"))["programs"]["nix"]
    configure({"programs": {"nix": waits_for("verifying", f'exec {nix} "$@"')}})
    hold("verifying")


def valid(path: str) -> bool:
    return bool(target.execute(f"nix-store --check-validity {path} 2>/dev/null")[0] == 0)


def forget_next() -> None:
    target.succeed("nix-store --gc > /dev/null 2>&1")
    kept = [path for path in ADDED if valid(path)]
    assert kept == [], kept


def push(pushed: list[str], remote: str = "") -> None:
    attic.succeed(f"{remote} attic push --no-closure --ignore-upstream-cache-filter broker-deploy {' '.join(pushed)}")


def create_cache() -> None:
    attic.succeed("attic cache create --public broker-deploy")


def boot_target() -> None:
    target.wait_for_unit("multi-user.target", timeout=3 * WAIT)
    target.wait_for_open_port(22, UNIFI, timeout=WAIT)


def boot_all() -> None:
    start_all()
    boot_target()
    attic.wait_for_unit("atticd.service", timeout=2 * WAIT)
    attic.wait_for_open_port(443, timeout=WAIT)
    stub.wait_for_unit("multi-user.target", timeout=WAIT)
    stub.succeed(f"printf '%s %s\\n' {UNIFI} \"$(cut -d ' ' -f 1,2 {LAB['fixtures']}/ssh-host-{HOST}.pub)\" > {KNOWN}")
    rights = " ".join(
        f"--{right} '*'" for right in ("pull", "push", "create-cache", "configure-cache", "destroy-cache")
    )
    token = attic.succeed(f"atticd-atticadm make-token --sub lab --validity 1d {rights}").strip()
    attic.succeed(f"attic login lab https://minz-attic-0.internal/ {token}")
    create_cache()
    failed = target.succeed("systemctl list-units --failed --plain --no-legend")
    assert failed.strip() == "", failed
    assert (running(), default()) == (BASE, BASE), (running(), default())
    target.succeed("sync")


def booted() -> str:
    return str(target.succeed("readlink /run/booted-system")).strip()


def power_cut() -> None:
    target.crash()
    target.start()
    boot_target()


def started_at(unit: str) -> int:
    return int(target.succeed(f"systemctl show -P ExecMainStartTimestampMonotonic {unit}"))


def recovered(request: str, state: str, outcome: str, system: str, reason: str = "") -> None:
    said = ended(request, outcome)
    assert said["last_state"] == state and said["reason"] == (reason or f"the host restarted in {state}"), said
    assert (booted(), running(), default()) == (system,) * 3, (booted(), running(), default())
    unit = "deploy-txn-recover.service"
    assert target.succeed(f"systemctl show -P ActiveState -P Result {unit}").split() == ["active", "success"]
    finished = int(target.succeed(f"systemctl show -P ExecMainExitTimestampMonotonic {unit}"))
    assert 0 < finished < started_at("sshd.service"), finished
