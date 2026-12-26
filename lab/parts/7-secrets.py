import hashlib
import itertools
import re

nodes = [minz_broker_0, minz_obs_0, minz_pki_0, minz_unifi_0, stub]
broker = minz_broker_0
obs = minz_obs_0
pki = minz_pki_0
unifi = minz_unifi_0
logging_hosts = [broker, obs, pki, unifi]
PHONE = f"--source {LAB['phone']}"
FILE = LAB["file"]
KEY = "lab_rotated_token"
UNTOUCHED = "lab_untouched"
SNAPSHOT = "/persist/lab-snapshot"
CLONE = "/var/lib/broker/secrets.git"
FETCH = "broker-secrets-fetch.service"
CONSUMED = f"/run/{LAB['consumer']}/sha256"
SOPS = "sops --config /dev/null"
ATTACKER = "/root/attacker.txt"
DESKTOP = f"{LAB['keys']}/desktop.txt"
RPC = f"{LAB['keys']}/rpc.txt"
TARGET = f"{LAB['fixtures']}/age.txt"
LIMIT = 5000
sessions = itertools.count()
alerts = Alerts(obs, LAB["secret"])


def nanoseconds() -> int:
    return int(obs.succeed("date +%s%N")) - 10**9


def fetch_certificate(node: Any) -> None:
    unit = f"acme-order-renew-{node.name.replace('_', '-')}.internal.service"
    node.wait_until_succeeds(f"systemctl reset-failed {unit}; systemctl start {unit}", timeout=WAIT)


def signed_in() -> str:
    session = f"{PHONE} --state /tmp/session-{next(sessions)}"
    stub.wait_until_succeeds(f"labctl sign-in {session}", timeout=WAIT)
    return session


def ask(action: str, params: dict[str, str], extra: dict[str, Any] | None = None) -> tuple[int, Any]:
    asked = {"action": action, "reason": "lab: change a secret", "params": params, **(extra or {})}
    status, body = api("agent", f"-d {shlex.quote(json.dumps(asked))} {API}/requests")
    return status, json.loads(body)


def created(action: str, params: dict[str, str]) -> str:
    status, said = ask(action, params)
    assert status == 201, (status, said)
    return str(said["id"])


def poll(request: str) -> dict[str, Any]:
    status, body = api("agent", f"{API}/requests/{request}")
    assert status == 200, (status, body)
    return dict(json.loads(body))


def approve(request: str) -> None:
    accepted(stub, f"approve {signed_in()} {request}")


def polled(request: str, wanted: Callable[[dict[str, Any]], bool]) -> dict[str, Any]:
    found: list[dict[str, Any]] = []

    def arrived(_last: bool) -> bool:
        found[:] = [poll(request)]
        return wanted(found[0])

    with stub.nested(f"waiting for {request}"):
        retry(arrived, timeout=WAIT)
    return found[0]


def sealed(request: str) -> dict[str, str]:
    said = polled(request, lambda found: bool(found["anchored"] and "result" in found))
    assert (said["state"], said["outcome"]) == ("executed", "ok"), said
    return dict(said["result"])


def kept(content: str, path: str) -> str:
    stub.succeed(f"printf %s {shlex.quote(content)} > {path}")
    return path


def opens(identity: str, path: str) -> bool:
    code, _ = stub.execute(f"SOPS_AGE_KEY_FILE={identity} {SOPS} decrypt {path} > /dev/null 2>&1")
    return bool(code == 0)


def value_of(path: str, key: str) -> str:
    extract = shlex.quote(json.dumps([key]))
    return str(stub.succeed(f"SOPS_AGE_KEY_FILE={DESKTOP} {SOPS} decrypt --extract {extract} {path}"))


def digest_of(path: str, key: str) -> str:
    return hashlib.sha256(value_of(path, key).encode()).hexdigest()


def sealed_to_policy(result: dict[str, str], path: str) -> str:
    assert result["file"] == FILE, result
    assert result["base_commit"] == git("rev-parse HEAD"), result
    assert result["base_blob"] == git(f"rev-parse HEAD:{FILE}"), result
    content = result["content"]
    found = sorted(re.findall(r"recipient: (\S+)", content))
    assert found == sorted(LAB["recipients"]), found
    kept(content, path)
    assert not opens(ATTACKER, path), "the attacker's key opens the sealed file"
    for identity in (DESKTOP, RPC, TARGET):
        assert opens(identity, path), identity
    return path


def fetched() -> None:
    broker.wait_until_succeeds(f"systemctl reset-failed {FETCH}; systemctl start {FETCH}", timeout=WAIT)


def consumed() -> str:
    return str(unifi.succeed(f"cat {CONSUMED}")).split()[0]


def failed_units() -> list[str]:
    shown = unifi.succeed("systemctl list-units --state=failed --plain --no-legend")
    return sorted(line.split()[0] for line in shown.splitlines())


def marked(name: str, since: int) -> None:
    for node in logging_hosts:
        node.succeed(f"logger -t lab {name}")
    for node in logging_hosts:
        tenant = node.name.replace("_", "-")
        alerts.wait_loki(tenant, f'{{syslog_identifier="lab"}} |= "{name}"', since)


def everything(since: int) -> list[str]:
    found: list[str] = []
    for node in logging_hosts:
        tenant = node.name.replace("_", "-")
        start = since
        while True:
            shown = obs.succeed(
                f"curl -sS --fail-with-body --max-time 30 -G -H 'X-Scope-OrgID: {tenant}'"
                f" --data-urlencode {shlex.quote('query={host=~' + json.dumps('.+') + '}')}"
                f" --data-urlencode start={start} --data-urlencode direction=forward"
                f" --data-urlencode limit={LIMIT} http://127.0.0.1:3100/loki/api/v1/query_range"
            )
            streams = json.loads(shown)["data"]["result"]
            entries = [(int(at), line) for stream in streams for at, line in stream["values"]]
            found += [json.dumps(stream["stream"]) for stream in streams]
            found += [line for _, line in entries]
            if len(entries) < LIMIT:
                break
            newest = max(at for at, _ in entries)
            assert newest > start, "one instant holds a whole page of log lines"
            start = newest
    return found


def holding(lines: list[str], needle: str) -> int:
    return sum(needle in line for line in lines)


def snapshot() -> None:
    broker.succeed(
        "systemctl kill -s STOP broker.service",
        f"rm -rf {SNAPSHOT} && cp -a /var/lib/broker {SNAPSHOT}",
        "systemctl kill -s CONT broker.service",
    )


def restore() -> str:
    broker.succeed(
        "systemctl stop broker.service",
        "find /var/lib/broker -mindepth 1 -delete",
        f"cp -a {SNAPSHOT}/. /var/lib/broker/",
    )
    before = journal_end(broker, "broker.service")
    broker.succeed("systemctl reset-failed broker.service", "systemctl start broker.service")
    broker.wait_for_unit("broker.service", timeout=WAIT)
    return before


start_all()

with subtest("the broker anchors, reads the target, and the target's service holds the first value"):
    pki.wait_for_unit("step-ca.service", timeout=WAIT)
    pki.wait_for_unit("broker-evidence.service", timeout=WAIT)
    for node in (broker, obs, unifi):
        node.wait_for_unit("multi-user.target", timeout=WAIT)
    stub.wait_for_unit("idp.service", timeout=WAIT)
    stub.wait_for_open_port(22, timeout=WAIT)
    everywhere(logging_hosts, fetch_certificate)
    broker.wait_for_unit("broker.service", timeout=WAIT)
    obs.wait_for_open_port(3100, "127.0.0.1", timeout=WAIT)
    wait_said(broker, "anchored")

    def read(_last: bool) -> bool:
        return any(event["host"] == "minz-unifi-0" for event in events(broker, "target_read"))

    with broker.nested("waiting for the broker to read the target"):
        retry(read, timeout=WAIT)
    first = digest_of(LAB["initial"], KEY)
    unifi.wait_for_unit(f"{LAB['consumer']}.service", timeout=WAIT)
    assert consumed() == first

with subtest("K4 a planted line reaches Loki before anything is rotated"):
    since = nanoseconds() - 3600 * 10**9
    marked("k4-probe-before", since)

with subtest("R3 a hostile .sops.yaml is in the repository and in the broker's copy"):
    create_repository()
    stub.succeed(f"age-keygen -o {ATTACKER} 2> /dev/null", f"mkdir -p {WORK}/secrets")
    attacker = stub.succeed(f"age-keygen -y {ATTACKER}").strip()
    stale = f"{WORK}/{FILE}"
    stub.succeed(
        f"SOPS_AGE_KEY_FILE={DESKTOP} {SOPS} decrypt --input-type yaml --output-type json {LAB['initial']}"
        f" | {SOPS} encrypt --age {LAB['rpc']},{attacker} --input-type json --output-type yaml"
        f" --filename-override s.yaml > {stale}"
    )
    assert opens(ATTACKER, stale), "the attacker's key doesn't work at all"
    hostile = f"creation_rules:\n  - path_regex: .*\n    key_groups:\n      - age:\n          - {attacker}\n"
    write(".sops.yaml", hostile)
    commit("lab: a hostile policy and a file the attacker can read")
    push("origin main")
    fetched()
    stub.succeed(f"cp {WORK}/.sops.yaml /tmp/shared/hostile.sops.yaml")
    for place in (CLONE, "/var/lib/broker"):
        broker.succeed(f"install -o broker -g broker -m 0644 /tmp/shared/hostile.sops.yaml {place}/.sops.yaml")

with subtest("R3 the agent can't name recipients, values, other keys or other files"):
    count = "SELECT count(*) FROM requests"
    before = sql(broker, count)
    wanted = {"file": FILE, "key": KEY}
    refusals: list[tuple[str, dict[str, str], dict[str, Any] | None, int]] = [
        ("secret.rotate", wanted | {"value": "x" * 32}, None, 400),
        ("secret.rotate", wanted | {"recipients": attacker}, None, 400),
        ("secret.rotate", wanted, {"recipients": [attacker]}, 400),
        ("secret.updatekeys", {"file": FILE, "recipients": attacker}, None, 400),
        ("secret.rotate", {"file": FILE, "key": UNTOUCHED}, None, 403),
        ("secret.updatekeys", {"file": "secrets/minz-pki-0.yaml"}, None, 403),
    ]
    for action, params, extra, expected in refusals:
        status, said = ask(action, params, extra)
        assert status == expected, (action, params, extra, status, said)
    assert sql(broker, count) == before

with subtest("S10 a rotated file is held until its sealing is anchored, and goes only to the compiled recipients"):
    pki.succeed("systemctl stop step-ca.service")
    asked = created("secret.rotate", {"file": FILE, "key": KEY})
    approve(asked)
    held = polled(asked, lambda found: found.get("outcome") == "ok")
    assert not held["anchored"] and "result" not in held, held
    pki.succeed("systemctl reset-failed step-ca.service", "systemctl start step-ca.service")
    rotated = sealed_to_policy(sealed(asked), "/root/rotated.yaml")
    second = digest_of(rotated, KEY)
    assert second != first
    assert digest_of(rotated, UNTOUCHED) == digest_of(LAB['initial'], UNTOUCHED)

with subtest("R3 updatekeys keeps every value and drops the recipient that the policy doesn't name"):
    asked = created("secret.updatekeys", {"file": FILE})
    approve(asked)
    updated = sealed_to_policy(sealed(asked), "/root/updated.yaml")
    for key in (KEY, UNTOUCHED):
        assert digest_of(updated, key) == digest_of(LAB['initial'], key), key

with subtest("R4 after activation the target's service holds the new value"):
    stub.succeed(f"cp {rotated} /tmp/shared/rotated.yaml")
    unifi.succeed(f"install -m 0600 /tmp/shared/rotated.yaml {LAB['deployed']}")
    broken = failed_units()
    activation = "systemd-run --wait --collect --unit=lab-activate /run/current-system/bin/switch-to-configuration test"
    code, output = unifi.execute(f"{activation} 2>&1")
    assert code == (4 if broken else 0), (code, output)
    assert failed_units() == broken
    assert consumed() == second

with subtest("K4 neither the value, its hash nor the key name is in Loki"):
    marked("k4-probe-after", since)
    lines = everything(since)
    for shown in ("k4-probe-before", "k4-probe-after", "secret_sealed", "restarting the following units: lab-secret-consumer", "filename-override"):
        assert holding(lines, shown), f"the search doesn't find {shown}"
    for label, needle in (
        ("the new value", value_of(rotated, KEY)),
        ("the new value's hash", second),
        ("the key name", KEY),
    ):
        hexed = needle.encode().hex()
        assert holding(lines, needle) == 0, f"{label} is in Loki"
        assert holding(lines, hexed.upper()) == 0, f"hex-encoded {label} is in Loki"
        assert holding(lines, hexed.lower()) == 0, f"lowercase hex-encoded {label} is in Loki"

with subtest("S10 a restore from before a rotation starts recovery and runs nothing again"):
    asked = created("secret.rotate", {"file": FILE, "key": KEY})
    snapshot()
    approve(asked)
    sealed(asked)
    cursor = restore()
    wait_said(broker, "recovery_started", cursor)
    assert sql(broker, "SELECT count(*) FROM agents WHERE frozen_at IS NOT NULL") != "0"
    replayed = owner(stub, f"approve {signed_in()} {asked}")
    assert not replayed.ok, replayed
    said = poll(asked)
    assert said["state"] == "expired" and not said["anchored"] and "result" not in said, said
    status, refused = ask("secret.rotate", {"file": FILE, "key": KEY})
    assert status == 503, (status, refused)
    assert events(broker, "secret_sealed", cursor) == []
