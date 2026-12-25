import itertools
import tomllib

nodes = [minz_broker_0, minz_pki_0, minz_unifi_0, stub]
broker = minz_broker_0
pki = minz_pki_0
unifi = minz_unifi_0
UNIFI = LAB["unifi"]
UI = "https://broker.minz1.com"
PHONE = f"--source {LAB['phone']}"
HOME = "/var/lib/agent-workspace"
AGENT = "setpriv --reuid=1101 --regid=1101 --clear-groups"
STATE = "/var/lib/deploy-txn"
KNOWN = "/root/known_hosts"
HOST = "minz-unifi-0"
DRIFT = "drift-metrics.service"
BACKUP = "restic-backups-unifi-os-data.service"
RUNS = "/run/lab-runs"
RELEASE = "/run/lab-release"
STRIP = 'mb-alert-k">Disruptive'
NO_RECORD = "the host has no record of it, nothing was started"
EXPECTED = sorted((a["host"], a["unit"], a["disruptive"]) for a in json.loads(LAB["units"]))
sessions = itertools.count()


def fetch_certificate(node: Any) -> None:
    unit = f"acme-order-renew-{node.name.replace('_', '-')}.internal.service"
    node.wait_until_succeeds(f"systemctl reset-failed {unit}; systemctl start {unit}", timeout=WAIT)


def read_unifi(after: str) -> None:
    def read(_last: bool) -> bool:
        return any(event["host"] == HOST for event in events(broker, "target_read", after))

    with broker.nested(f"waiting for the broker to read {HOST}"):
        retry(read, timeout=WAIT)


def restarted() -> None:
    before = journal_end(broker, "broker.service")
    restart_broker(broker)
    wait_said(broker, "anchored", before)
    read_unifi(before)


def signed_in() -> str:
    session = f"{PHONE} --state /tmp/session-{next(sessions)}"
    stub.wait_until_succeeds(f"labctl sign-in {session}", timeout=WAIT)
    return session


def review(request: str) -> str:
    session = signed_in()
    state = json.loads(stub.succeed(f"cat {session.split()[-1]}"))
    cookies = "; ".join(f"{cookie['name']}={cookie['value']}" for cookie in state["cookies"])
    shown = stub.succeed(
        f"curl -sS --fail --max-time 30 --cacert {LAB['fixtures']}/ui-ca.crt --interface {LAB['phone']}"
        f" -H {shlex.quote(f'Cookie: {cookies}')} {UI}/r/{request}"
    )
    return str(shown)


def approve(request: str) -> None:
    accepted(stub, f"approve {signed_in()} {request}")


def configured(name: str) -> str:
    return str(stub.succeed(f"cat {HOME}/{name}"))


def server() -> dict[str, Any]:
    found: dict[str, Any] = json.loads(configured(".claude.json"))["mcpServers"]["broker"]
    return found


def brokerctl(arguments: str) -> tuple[int, Any]:
    entry = server()
    environment = " ".join(shlex.quote(f"{name}={value}") for name, value in entry["env"].items())
    code, out = stub.execute(f"{AGENT} env -i {environment} {entry['command']} {arguments}")
    print(f"brokerctl {arguments}: exit {code}: {out.strip()}")
    return code, json.loads(out) if out.strip() else {}


def mcp(method: str, params: dict[str, Any]) -> Any:
    shown = stub.succeed(f"{AGENT} lab-mcp {HOME}/.claude.json {method} {shlex.quote(json.dumps(params))}")
    answer = json.loads(shown)
    print(f"mcp {method} {params}: {answer}")
    assert "error" not in answer, answer
    return answer["result"]


def tool(tool_name: str, arguments: dict[str, Any]) -> Any:
    result = mcp("tools/call", {"name": tool_name, "arguments": arguments})
    assert not result.get("isError"), result
    return result["structuredContent"]


def ask(action: str, unit: str, reason: str) -> str:
    code, said = brokerctl(
        f"ask --action {action} --host {HOST} --unit {unit} --reason {shlex.quote(reason)} --json"
    )
    assert code == 0, said
    return str(said["id"])


def status(request: str) -> dict[str, Any]:
    code, said = brokerctl(f"status --json {request}")
    assert code == 0, said
    return dict(said)


def ended(request: str, outcome: str) -> dict[str, Any]:
    found: list[dict[str, Any]] = []

    def settled(last: bool) -> bool:
        found[:] = [status(request)]
        if last:
            print(found)
        return bool(found[0].get("outcome") == outcome and found[0]["anchored"])

    with stub.nested(f"waiting for {request} to end as {outcome}"):
        retry(settled, timeout=WAIT)
    assert found[0]["state"] == "executed", found
    return found[0]


def record(request: str) -> dict[str, Any]:
    found: dict[str, Any] = json.loads(unifi.succeed(f"cat {STATE}/journal/{request}.json"))
    return found


def unrecorded(request: str) -> None:
    unifi.fail(f"test -e {STATE}/journal/{request}.json")


def runs() -> int:
    return len(unifi.succeed(f"cat {RUNS}").splitlines())


def certificates(request: str) -> list[str]:
    return sql(
        broker,
        f"SELECT serial FROM certificates WHERE request_id = '{request}' AND principal = 'broker-ops-{HOST}'",
    ).split()


def wrapper(request: str, verb: str, unit: str) -> int:
    gate = unifi.succeed("getent passwd broker-ops | cut -d: -f7").strip()
    program = gate.removesuffix("broker-gate") + "broker-unit"
    cmd = f"sudo -n {program} {request} {verb} {unit}"
    code, out = unifi.execute(f"su -s /bin/sh broker-ops -c {shlex.quote(cmd)} 2>&1")
    print(f"broker-unit {request} {verb} {unit}: exit {code}: {out.strip()}")
    return int(code)


def refused_on_host(exit_code: int, detail: str) -> None:
    before = runs()
    asked = ask("unit.restart", DRIFT, f"lab: the host answers {exit_code}")
    approve(asked)
    said = ended(asked, "failed")
    assert said["result"]["exit"] == exit_code and said["result"]["detail"] == detail, said
    unrecorded(asked)
    assert runs() == before, f"{runs()} != {before}"


pki.start()

with subtest("the broker anchors and reads the target"):
    pki.wait_for_unit("step-ca.service", timeout=WAIT)
    pki.wait_for_unit("broker-evidence.service", timeout=WAIT)
    fetch_certificate(pki)
    start_all()
    for node in (broker, unifi):
        node.wait_for_unit("multi-user.target", timeout=WAIT)
    stub.wait_for_unit("idp.service", timeout=WAIT)
    fetch_certificate(broker)
    broker.wait_for_unit("broker.service", timeout=WAIT)
    wait_said(broker, "anchored")
    read_unifi("")
    hold = (
        f"ExecStartPre=+{LAB['bash']} -c 'echo run >> {RUNS};"
        f" until [ -e {RELEASE} ]; do {LAB['sleep']} 1; done'"
    )
    unifi.succeed(
        "systemctl stop drift-metrics.timer",
        f"mkdir -p /run/systemd/system/{DRIFT}.d",
        f"printf '%s\\n' '[Service]' {shlex.quote(hold)} > /run/systemd/system/{DRIFT}.d/hold.conf",
        f"touch {RELEASE} {RUNS}",
        "systemctl daemon-reload",
    )

with subtest("every agent harness gets the same broker MCP server"):
    stub.wait_for_unit("agent-t3.service", timeout=WAIT)
    entry = server()
    assert entry["type"] == "stdio" and entry["args"] == ["mcp"], entry
    assert entry["env"] == {
        "BROKER_URL": "https://minz-broker-0.internal:8443",
        "BROKER_CA": "/etc/ssl/internal-ca.crt",
        "BROKER_CERT": f"{HOME}/broker/client.crt",
        "BROKER_KEY": f"{HOME}/broker/client.key",
    }, entry
    plain = {"command": entry["command"], "args": entry["args"], "env": entry["env"]}
    assert tomllib.loads(configured(".codex/config.toml"))["mcp_servers"]["broker"] == plain
    assert json.loads(configured(".gemini/config/mcp_config.json"))["mcpServers"]["broker"] == plain
    opencode = json.loads(configured(".config/opencode/opencode.json"))["mcp"]["broker"]
    assert opencode == {
        "type": "local",
        "command": [entry["command"], *entry["args"]],
        "environment": entry["env"],
        "enabled": True,
    }, opencode
    for name in (
        ".claude.json",
        ".codex/config.toml",
        ".gemini/config/mcp_config.json",
        ".config/opencode/opencode.json",
    ):
        assert stub.succeed(f"stat -c '%a %U' {HOME}/{name}").strip() == "600 agent", name
    assert stub.succeed(f"stat -c '%a %U' {HOME}/broker").strip() == "700 agent"
    stub.succeed("test -x /etc/profiles/per-user/agent/bin/brokerctl")
    pid = stub.succeed("systemctl show -P MainPID agent-t3.service").strip()
    live_env = dict(
        item.split("=", 1)
        for item in stub.succeed(f"tr '\\0' '\\n' < /proc/{pid}/environ").splitlines()
        if "=" in item
    )
    for key, expected in entry["env"].items():
        assert live_env.get(key) == expected, f"agent-t3 {key}: {live_env.get(key)!r} != {expected!r}"
    assert any(
        stub.execute(f"test -x {shlex.quote(p)}/brokerctl")[0] == 0
        for p in live_env.get("PATH", "").split(":")
        if p
    ), live_env.get("PATH")
    kept = json.loads(configured(".claude.json"))
    kept["numStartups"] = 3
    stub.succeed(f"printf '%s' {shlex.quote(json.dumps(kept))} > {HOME}/.claude.json")
    stub.succeed("systemctl restart agent-t3.service")
    stub.wait_for_unit("agent-t3.service", timeout=WAIT)
    assert json.loads(configured(".claude.json")) == kept, configured(".claude.json")
    for part in ("crt", "key"):
        stub.succeed(f"install -o agent -g agent -m 0600 {LAB['fixtures']}/agent.{part} {HOME}/broker/client.{part}")

with subtest("the agent sees the allowlist with its disruptive flags"):
    code, catalog = brokerctl("actions --json")
    assert code == 0, catalog
    tools = sorted(found["name"] for found in mcp("tools/list", {})["tools"])
    assert tools == ["broker_actions", "broker_cancel", "broker_request", "broker_status"], tools
    for listing in (catalog, tool("broker_actions", {})):
        offered = {action["name"]: action for action in listing["actions"]}
        for name in ("unit.start", "unit.restart"):
            units = sorted((u["host"], u["unit"], u["disruptive"]) for u in offered[name]["units"])
            assert units == EXPECTED, f"{name}: {units} != {EXPECTED}"
    assert {disruptive for _, _, disruptive in EXPECTED} == {True, False}, EXPECTED

with subtest("a disruptive unit says so on the review page"):
    asked = ask("unit.restart", BACKUP, "lab: look at the review of a disruptive unit")
    page = review(asked)
    assert STRIP in page and BACKUP in page, page
    assert tool("broker_cancel", {"id": asked})["id"] == asked
    unrecorded(asked)

with subtest("an approved unit runs once, and its certificate's serial is everywhere"):
    broker_cursor = journal_end(broker, "broker.service")
    pki_cursor = log_end(pki)
    unifi_cursor = log_end(unifi)
    before = runs()
    asked = ask("unit.start", DRIFT, "lab: write the drift metrics")
    page = review(asked)
    assert STRIP not in page and DRIFT in page, page
    approve(asked)
    said = ended(asked, "ok")
    assert said["result"]["state"] == "ok", said
    written = record(asked)
    assert (written["state"], written["verb"], written["unit"]) == ("ok", "unit-start", DRIFT), written
    assert runs() == before + 1, runs()
    serials = certificates(asked)
    assert len(serials) == 1, serials
    serial = serials[0]
    minted = [event for event in events(broker, "cert_minted", broker_cursor) if event["request_id"] == asked]
    assert [event["serial"] for event in minted] == [serial], minted
    seen = [entry["serial"] for entry in head(pki) if entry["request_id"] == asked]
    assert seen == [serial], head(pki)
    wanted = shlex.quote(f'"serial":"?{serial}[",}}]')
    pki.succeed(
        "journalctl --sync",
        f"journalctl -u step-ca -o cat --after-cursor {shlex.quote(pki_cursor)} | grep -E -- {wanted} > /dev/null",
    )
    logged(unifi, unifi_cursor, f"Accepted publickey for broker-ops from {LAB['broker']} .* ID {asked} \\(serial {serial}\\)")

with subtest("C4 the record comes before the unit, one request runs once, and a killed broker catches up"):
    unifi.succeed(f"rm {RELEASE}")
    before = runs()
    made = tool(
        "broker_request",
        {"action": "unit.restart", "reason": "lab: hold the unit", "params": {"host": HOST, "unit": DRIFT}},
    )
    asked = made["id"]
    approve(asked)
    unifi.wait_until_succeeds(f"test $(wc -l < {RUNS}) -gt {before}", timeout=WAIT)
    assert record(asked)["state"] == "started", record(asked)
    assert unifi.succeed(f"systemctl show -P ActiveState {DRIFT}").strip() == "activating"
    assert wrapper(asked, "unit-restart", DRIFT) == 73
    broker.succeed("systemctl kill -s KILL broker.service", "systemctl stop broker.service")
    restarted()
    said = status(asked)
    assert said["outcome"] == "unknown", said
    unifi.succeed(f"touch {RELEASE}")
    ended(asked, "ok")
    mcp_status = tool("broker_status", {"id": asked})
    assert mcp_status["done"] and mcp_status["outcome"] == "ok", mcp_status
    unifi.wait_until_succeeds(f"""grep -F '"state":"ok"' {STATE}/journal/{asked}.json""", timeout=WAIT)
    assert wrapper(asked, "unit-restart", DRIFT) == 73
    assert runs() == before + 1, runs()
    assert len(certificates(asked)) == 1
    assert recoveries(broker) == 0

with subtest("S23 a broker killed between approval and the host runs nothing"):
    held = "table inet lab_hold { chain input { type filter hook input priority -10; tcp dport 22 drop; }; }"
    unifi.succeed(f"printf '%s\\n' {shlex.quote(held)} | {LAB['nft']} -f -")
    before = runs()
    asked = ask("unit.start", DRIFT, "lab: killed before it reaches the host")
    approve(asked)
    with broker.nested("waiting for the certificate of the unit"):
        retry(lambda _last: len(certificates(asked)) == 1, timeout=WAIT)
    broker.succeed("systemctl kill -s KILL broker.service", "systemctl stop broker.service")
    unifi.succeed(f"{LAB['nft']} delete table inet lab_hold")
    unrecorded(asked)
    restarted()
    said = status(asked)
    assert (said["state"], said["outcome"]) == ("executed", "unknown"), said
    move_clocks(nodes, 130)
    restarted()
    said = ended(asked, "failed")
    assert said["result"]["detail"] == NO_RECORD, said
    unrecorded(asked)
    assert runs() == before, runs()
    assert len(certificates(asked)) == 1
    assert recoveries(broker) == 0

with subtest("an open deployment on the host refuses every unit until it is closed"):
    transaction = json.dumps({"id": "own_" + "7" * 26, "state": "needs_owner"}, separators=(",", ":"))
    unifi.succeed(f"printf '%s' {shlex.quote(transaction)} > {STATE}/current.json")
    before = runs()
    assert wrapper("req_" + "8" * 26, "unit-start", DRIFT) == 76
    unrecorded("req_" + "8" * 26)
    refused_on_host(76, "a deployment is open on the host, nothing was started")
    unifi.succeed(f"rm {STATE}/current.json")
    asked = ask("unit.restart", DRIFT, "lab: the deployment is closed")
    approve(asked)
    ended(asked, "ok")
    assert runs() == before + 1, runs()

with subtest("C7 a unit that only the broker lists is refused by the host"):
    listed = "/etc/broker/actions.json"
    target = unifi.succeed(f"readlink {listed}").strip()
    actions = json.loads(unifi.succeed(f"cat {listed}"))["actions"]
    narrowed = [a for a in actions if a != {"unit": DRIFT, "verb": "unit-restart"}]
    assert len(narrowed) == len(actions) - 1, actions
    unifi.succeed(f"rm {listed}", f"printf '%s' {shlex.quote(json.dumps({'actions': narrowed}))} > {listed}")
    refused_on_host(77, "the unit is not on the host's own list, nothing was started")
    unifi.succeed(f"ln -sfn {shlex.quote(target)} {listed}")

with subtest("C1 the ops template issues unit commands for brokered hosts and nothing else"):

    def ops(host: str, verb: str, name: str) -> str:
        broker.succeed(f"rm -f /root/{name} /root/{name}-cert.pub")
        ok, said = mint(
            broker,
            f"--host {host} --profile ops --command {shlex.quote(f'{verb} {DRIFT}')}"
            f" --key-out /root/{name} --cert-out /root/{name}-cert.pub",
        )
        assert ok and not said.get("error"), f"mint {verb} for {host}: {said}"
        shown = str(broker.succeed(f"ssh-keygen -L -f /root/{name}-cert.pub"))
        assert f"broker-ops-{host}\n" in shown, shown
        assert f"force-command broker-gate {said['request_id']} {verb} {DRIFT}\n" in shown, shown
        return str(said["request_id"])

    def refused(arguments: str, reason: str) -> None:
        cursor = log_end(pki)
        ok, said = mint(broker, arguments)
        assert not ok and said.get("error"), f"mint {arguments} wasn't refused: {said}"
        pki.succeed("journalctl --sync")
        told = said["error"] + str(pki.succeed(f"journalctl -u step-ca -o cat --after-cursor {shlex.quote(cursor)}"))
        assert reason in told, f"mint {arguments}: {said['error']}, want {reason!r}"
        print(f"mint {arguments}: {said['error']}")

    ops("minz-runner-0", "unit-start", "runner")
    ops("minz-runner-0", "unit-restart", "runner")
    ops(HOST, "unit-restart", "unifi")
    ops(HOST, "unit-start", "unifi")
    good = f"--profile ops --command {shlex.quote(f'unit-start {DRIFT}')}"
    for principals, reason in (
        (f"broker-deploy-{HOST}", "principal mismatch"),
        ("broker-ops-minz-runner-0", "principal mismatch"),
        ("root", "principal mismatch"),
        ("minz1", "principal mismatch"),
        (f"broker-ops-{HOST},root", "exactly one principal"),
    ):
        refused(f"--host {HOST} {good} --principals {principals}", reason)
    system = "/nix/store/" + "0" * 32 + f"-nixos-system-{HOST}-26.05.20260101.abcdef"
    for command in (
        "status",
        "confirm",
        f"activate {system} {system} " + "0" * 64,
        f"unit-stop {DRIFT}",
        "unit-start drift-metrics.timer",
        f"unit-start {DRIFT}; id",
        f"unit-start {DRIFT}\nid",
        f"unit-start ../{DRIFT}",
        f"unit-start {DRIFT} {BACKUP}",
    ):
        refused(f"--host {HOST} --profile ops --command {shlex.quote(command)}", "bad ops command")
    for host in ("minz-pki-0", "minz-vultr-nix-0"):
        refused(f"--host {host} {good}", "host not brokered")
    refused(f"--host {HOST} --command {shlex.quote(f'unit-start {DRIFT}')}", "bad deploy command")
    refused(f"--host {HOST} --profile admin --command status", "unknown profile")

    broker.succeed(
        f"printf '%s %s\\n' {UNIFI} \"$(cut -d ' ' -f 1,2 {LAB['fixtures']}/ssh-host-{HOST}.pub)\" > {KNOWN}"
    )
    before = runs()
    for name, user in (("unifi", "broker-deploy"), ("unifi", "root"), ("runner", "broker-ops")):
        unifi.succeed("systemctl restart sshd.service")
        unifi.wait_for_open_port(22, UNIFI, timeout=WAIT)
        code, out = broker.execute(
            f"timeout 30 ssh {ssh_options(f'/root/{name}', KNOWN)} {user}@{UNIFI} < /dev/null 2>&1"
        )
        assert code == 255 and "Permission denied" in out, f"{name} as {user}: exit {code}: {out}"
    assert runs() == before, runs()
