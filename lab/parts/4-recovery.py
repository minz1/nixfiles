import base64
import hashlib
import hmac
import itertools
import re
import subprocess
import tempfile
from datetime import timedelta

nodes = [minz_broker_0, minz_pki_0, minz_unifi_0, minz_runner_0, stub]
broker = minz_broker_0
pki = minz_pki_0
unifi = minz_unifi_0
runner = minz_runner_0
UI = "https://broker.minz1.com"
PHONE = f"--source {LAB['phone']}"
JOURNAL = "/var/lib/deploy-txn/journal"
SNAPSHOT = "/persist/lab-snapshot"
RELAY = "http://127.0.0.1:9901"
REDIRECT = f"PREROUTING -p tcp -s {LAB['broker']} --dport 9443 -j REDIRECT --to-ports 19443"
sessions = itertools.count()


def fetch_certificate(node: Any) -> None:
    unit = f"acme-order-renew-{node.name.replace('_', '-')}.internal.service"
    node.wait_until_succeeds(f"systemctl reset-failed {unit}; systemctl start {unit}", timeout=WAIT)


def request_id(digit: str) -> str:
    return "req_" + digit * 26


def signed_in() -> str:
    session = f"{PHONE} --state /tmp/session-{next(sessions)}"
    stub.wait_until_succeeds(f"labctl sign-in {session}", timeout=WAIT)
    return session


def derived(info: str, length: int) -> bytes:
    pseudorandom = hmac.new(bytes(32), LAB["seed"].encode(), hashlib.sha256).digest()
    return hmac.new(pseudorandom, info.encode() + b"\x01", hashlib.sha256).digest()[:length]


def encoded(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def assertion(challenge: str) -> dict[str, Any]:
    client = json.dumps(
        {"type": "webauthn.get", "challenge": challenge, "origin": UI, "crossOrigin": False},
        separators=(",", ":"),
    ).encode()
    data = hashlib.sha256(b"broker.minz1.com").digest() + bytes([0x1D]) + bytes(4)
    scalar = derived("p256/passkey/phone/0", 32)
    key = bytes.fromhex("30310201010420") + scalar + bytes.fromhex("a00a06082a8648ce3d030107")
    with tempfile.NamedTemporaryFile() as held:
        held.write(key)
        held.flush()
        signature = subprocess.run(
            [LAB["openssl"], "dgst", "-sha256", "-keyform", "DER", "-sign", held.name],
            input=data + hashlib.sha256(client).digest(),
            capture_output=True,
            check=True,
        ).stdout
    credential = encoded(derived("credential/phone", 20))
    return {
        "id": credential,
        "rawId": credential,
        "type": "public-key",
        "response": {
            "clientDataJSON": encoded(client),
            "authenticatorData": encoded(data),
            "signature": encoded(signature),
        },
    }


def web(session: str, path: str, body: Any = None) -> tuple[int, str]:
    state = json.loads(stub.succeed(f"cat {session.split()[-1]}"))
    cookies = "; ".join(f"{cookie['name']}={cookie['value']}" for cookie in state["cookies"])
    sent = ""
    if body is not None:
        headers = {
            "Content-Type": "application/json",
            "Origin": UI,
            "Sec-Fetch-Site": "same-origin",
            "X-Csrf-Token": state["csrf"],
        }
        sent = "".join(f" -H {shlex.quote(f'{name}: {value}')}" for name, value in headers.items())
        sent += f" --data-raw {shlex.quote(json.dumps(body))}"
    shown = stub.succeed(
        f"curl -sS --max-time 90 --cacert {LAB['fixtures']}/ui-ca.crt --interface {LAB['phone']}"
        f" -H {shlex.quote(f'Cookie: {cookies}')}{sent} -w '\\n%{{http_code}}' {UI}{path}"
    )
    text, _, status = str(shown).rpartition("\n")
    return int(status), text


def shown_digest(session: str) -> str:
    found: list[str] = []

    def offered(last: bool) -> bool:
        status, page = web(session, "/recovery")
        assert status == 200, page
        found[:] = re.findall('data-finish="/recovery/resume" data-digest="([0-9a-f]{64})"', page)
        if last and not found:
            print(page)
        return bool(found)

    with stub.nested("waiting for the recovery page to offer resume"):
        retry(offered, timeout=WAIT)
    return found[0]


def prepare_resume(session: str) -> dict[str, Any]:
    status, text = web(session, "/recovery/resume/options", {"digest": shown_digest(session)})
    assert status == 200, f"resume options: {status} {text}"
    offer = json.loads(text)
    return {"ceremony": offer["ceremony"], "credential": assertion(offer["public_key"]["challenge"])}


def resume() -> None:
    before = journal_end(broker, "broker.service")
    session = signed_in()
    status, text = web(session, "/recovery/resume", prepare_resume(session))
    assert status == 200, f"resume: {status} {text}"
    wait_said(broker, "recovery_ended", before)
    assert open_recovery(broker) == ""


def frozen() -> list[str]:
    return sql(broker, "SELECT id FROM agents WHERE frozen_at IS NOT NULL ORDER BY id").split()


def unfreeze() -> None:
    session = signed_in()
    for agent in frozen():
        accepted(stub, f"unfreeze {session} {agent}")
    assert not frozen(), frozen()


def recover_and_return() -> None:
    resume()
    unfreeze()


def latest() -> int:
    entries = head(pki)
    return int(entries[0]["seq"]) if entries else 0


def grown(past: int) -> None:
    with pki.nested(f"waiting for evidence past entry {past}"):
        retry(lambda _last: latest() > past, timeout=WAIT)


def started(condition: str = "") -> str:
    before = journal_end(broker, "broker.service")
    restart_broker(broker)
    event = wait_said(broker, "started", before)
    assert condition in event.get("detail", ""), event
    return before


def settled() -> None:
    before = started()
    wait_said(broker, "anchored", before)
    read_targets(before)


def read_targets(after: str, hosts: tuple[str, ...] = ("minz-unifi-0", "minz-runner-0")) -> None:
    def read(_last: bool) -> bool:
        return set(hosts) <= {event["host"] for event in events(broker, "target_read", after)}

    with broker.nested(f"waiting for the broker to read {hosts}"):
        retry(read, timeout=timedelta(minutes=3))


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


def plant(node: Any, request: str) -> None:
    boot = node.succeed("cat /proc/sys/kernel/random/boot_id").strip()
    now = int(node.succeed("date +%s"))
    record = {
        "id": request,
        "kind": "unit",
        "index": int(node.succeed(f"ls {JOURNAL} | wc -l")) + 1,
        "verb": "unit-start",
        "unit": "drift-metrics.service",
        "state": "ok",
        "boot_id": boot,
        "started_at": now,
        "finished_at": now,
    }
    node.succeed(f"printf '%s' {shlex.quote(json.dumps(record))} > {JOURNAL}/{request}.json", "sync")


def relay_up() -> None:
    pki.succeed("systemd-run --collect --unit=lab-relay labctl relay --listen 0.0.0.0:19443 --to 127.0.0.1:9443")
    pki.wait_for_open_port(9901, "127.0.0.1", timeout=WAIT)
    pki.succeed(
        "iptables -I nixos-fw -p tcp --dport 19443 -j nixos-fw-accept",
        f"iptables -t nat -A {REDIRECT}",
    )


def relay(command: str) -> None:
    pki.succeed(f"curl -sS --fail-with-body -X POST '{RELAY}/{command}'")


def relay_down() -> None:
    pki.succeed(
        f"iptables -t nat -D {REDIRECT}",
        "systemctl stop lab-relay.service",
        "iptables -D nixos-fw -p tcp --dport 19443 -j nixos-fw-accept",
    )


pki.start()

with subtest("the broker anchors and reads both targets"):
    pki.wait_for_unit("step-ca.service", timeout=WAIT)
    pki.wait_for_unit("broker-evidence.service", timeout=WAIT)
    fetch_certificate(pki)
    start_all()
    for node in (broker, unifi, runner):
        node.wait_for_unit("multi-user.target", timeout=WAIT)
    stub.wait_for_unit("idp.service", timeout=WAIT)
    fetch_certificate(broker)
    broker.wait_for_unit("broker.service", timeout=WAIT)
    wait_said(broker, "anchored")
    read_targets("")
    assert recoveries(broker) == 0

with subtest("N8 only the broker gets head.json: firewall, then TLS, then 404"):
    fetch = f"curl -sS --max-time 8 --connect-timeout 5 -o /dev/null https://{LAB['pki']}:9444/head.json"
    code, _ = stub.execute(f"{fetch} --insecure")
    assert code == 28, f"the firewall let the stub through: {code}"
    rule = "nixos-fw -p tcp --dport 9444 -j nixos-fw-accept"
    pki.succeed(f"iptables -I {rule}")
    code, said = stub.execute(f"{fetch} --insecure 2>&1")
    assert code == 35, f"want a refused handshake: {code} {said}"
    pki.succeed(f"iptables -D {rule}")
    certificates = "/var/lib/acme/minz-broker-0.internal"
    ask = (
        "curl -sS --max-time 8 -o /dev/null -w '%{http_code}' --cacert /etc/ssl/internal-ca.crt"
        f" --cert {certificates}/fullchain.pem --key {certificates}/key.pem https://minz-pki-0.internal:9444"
    )
    assert broker.succeed(f"{ask}/head.json") == "200"
    for path in ("/", "/log.jsonl", "/head.json.tmp"):
        assert broker.succeed(f"{ask}{path}") == "404", path

with subtest("S9 a restore from before a completed action starts recovery"):
    session = signed_in()
    snapshot()
    done = accepted(stub, f"approve {session} --create 'completed after the snapshot'").id
    before = latest()
    refused_request = accepted(stub, f"create {session} 'denied after the snapshot'").id
    accepted(stub, f"deny {session} {refused_request}")
    grown(before)
    cursor = restore()
    wait_said(broker, "recovery_started", cursor)
    assert frozen(), "no agent was frozen"
    assert sql(broker, f"SELECT count(*) FROM requests WHERE id = '{done}'") == "0"
    recover_and_return()

with subtest("S10 a restore from before a freeze starts recovery"):
    session = signed_in()
    snapshot()
    before = latest()
    accepted(stub, f"freeze {session} owner")
    grown(before)
    cursor = restore()
    wait_said(broker, "recovery_started", cursor)
    assert "owner" in frozen(), frozen()

with subtest("S14 restarts during recovery, an old resume, and quiet restarts afterwards"):
    held = prepare_resume(signed_in())
    seen = [open_recovery(broker)]
    for _ in range(3):
        started("in recovery")
        current = open_recovery(broker)
        assert current and current not in seen, f"{current} after {seen}"
        seen.append(current)
        assert sql(broker, "SELECT count(*) FROM recoveries WHERE resumed_at IS NULL") == "1"
        status, text = web(signed_in(), "/recovery/resume", held)
        assert status != 200, f"an old resume was accepted: {text}"
        print(f"old resume: {status} {text}")
        assert open_recovery(broker) == current
    recover_and_return()
    total = recoveries(broker)
    for _ in range(2):
        settled()
        assert recoveries(broker) == total

with subtest("S12 five restarts without broker-evidence, then the restore is noticed"):
    session = signed_in()
    snapshot()
    before = latest()
    accepted(stub, f"freeze {session} owner")
    grown(before)
    total = recoveries(broker)
    pki.succeed("systemctl stop broker-evidence.service")
    cursor = restore()
    wait_said(broker, "evidence_unread", cursor)
    for _ in range(5):
        cursor = started()
        wait_said(broker, "evidence_unread", cursor)
        assert not events(broker, "anchored", cursor)
    assert recoveries(broker) == total
    assert open_recovery(broker) == ""
    status, shown = web(signed_in(), "/")
    assert status == 200, (status, shown)
    turned_down(stub, f"approve {signed_in()} --create 'without evidence'", 503, "checked the evidence")
    cursor = journal_end(broker, "broker.service")
    pki.succeed("systemctl start broker-evidence.service")
    wait_said(broker, "recovery_started", cursor)
    recover_and_return()

with subtest("S13 five restarts while step-ca's answer is lost after it signed"):
    total = recoveries(broker)
    relay_up()
    relay("hold?direction=s2c&after=1")
    pending = ""
    for _ in range(5):
        before = latest()
        cursor = started()
        grown(before)
        relay("reset")
        wait_said(broker, "mint_failed", cursor)
        kept = sql(broker, "SELECT request_id FROM pending_startup_anchor")
        assert kept and pending in ("", kept), f"{kept} isn't {pending}"
        pending = kept
    relay_down()
    settled()
    assert recoveries(broker) == total
    assert [entry["request_id"] for entry in head(pki)].count(pending) == 1

with subtest("S15 broker-recover with step-ca stopped, then resume"):
    total = recoveries(broker)
    pki.succeed("systemctl stop step-ca.service")
    said = broker.succeed("broker-recover")
    assert "in recovery" in said, said
    broker.wait_for_unit("broker.service", timeout=WAIT)
    assert recoveries(broker) == total + 1 and frozen()
    assert "already open" in broker.succeed("broker-recover")
    status, page = web(signed_in(), "/recovery")
    assert status == 200 and "anchor hasn&#39;t shown up" in page and "data-finish" not in page, page
    pki.succeed("systemctl start step-ca.service")
    recover_and_return()

with subtest("S16 resume accepts only what it lists, per host"):
    foreign = request_id("3")
    plant(unifi, foreign)
    cursor = started()
    wait_said(broker, "recovery_started", cursor)
    recover_and_return()
    settled()
    assert open_recovery(broker) == ""
    plant(runner, foreign)
    cursor = started()
    event = wait_said(broker, "recovery_started", cursor)
    assert "minz-runner-0" in event["detail"], event
    session = signed_in()
    held = prepare_resume(session)
    late = request_id("4")
    plant(unifi, late)
    status, text = web(session, "/recovery/resume", held)
    print(f"resume after {late} appeared: {status} {text}")
    assert status != 200 and "turned up since" in text, text
    assert open_recovery(broker)
    recover_and_return()
    accepted_rows = sql(
        broker, "SELECT host || ' ' || request_id FROM accepted_target_requests ORDER BY 1"
    ).splitlines()
    assert accepted_rows == sorted(
        [f"minz-unifi-0 {foreign}", f"minz-runner-0 {foreign}", f"minz-unifi-0 {late}"]
    ), accepted_rows

with subtest("S18 an owner deploy's own_ entry starts no recovery"):
    total = recoveries(broker)
    plant(unifi, "own_" + "5" * 26)
    settled()
    assert recoveries(broker) == total

with subtest("S11 a restore while a target is off, which returns with an unknown request"):
    total = recoveries(broker)
    plant(runner, request_id("6"))
    runner.shutdown()
    snapshot()
    cursor = restore()
    wait_said(broker, "anchored", cursor)
    assert recoveries(broker) == total
    runner.start()

    def noticed(_last: bool) -> bool:
        return bool(events(broker, "recovery_started", cursor))

    with broker.nested("waiting for the returning target to be read"):
        retry(noticed, timeout=timedelta(minutes=3))
    event = events(broker, "recovery_started", cursor)[-1]
    assert "minz-runner-0" in event["detail"], event
    recover_and_return()

with subtest("S17 somebody else's certificate right after the anchor starts recovery"):
    total = recoveries(broker)
    relay_up()
    relay("hold?direction=s2c&after=1")
    before = latest()
    cursor = started()
    grown(before)
    anchor = latest()
    ok, said = mint(pki, "--host minz-unifi-0")
    assert ok, said
    grown(anchor)
    relay("release")
    event = wait_said(broker, "recovery_started", cursor)
    assert said["request_id"] in event["detail"], f"{event} {said}"
    relay_down()
    recover_and_return()
    assert recoveries(broker) == total + 1

with subtest("S21 the broker starts with every target off and step-ca stopped"):
    total = recoveries(broker)
    unifi.shutdown()
    runner.shutdown()
    pki.succeed("systemctl stop step-ca.service")
    cursor = started()
    broker.succeed("sleep 5")
    assert not events(broker, "anchored", cursor) and recoveries(broker) == total
    session = signed_in()
    turned_down(stub, f"approve {session} --create 'while unanchored'", 503, "checked the evidence")
    accepted(stub, f"freeze {session} owner")
    pki.succeed("systemctl start step-ca.service")
    wait_said(broker, "anchored", cursor)
    assert recoveries(broker) == total
