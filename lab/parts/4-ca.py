nodes = [minz_broker_0, minz_pki_0, minz_unifi_0, clients]
broker = minz_broker_0
pki = minz_pki_0
unifi = minz_unifi_0
UNIFI = LAB["unifi"]
KNOWN = "/root/known_hosts"
STATE = "/var/lib/deploy-txn"
RELAY = "http://127.0.0.1:9901"
REDIRECT = f"PREROUTING -p tcp -s {LAB['broker']} --dport 9443 -j REDIRECT --to-ports 19443"


def fetch_certificate(node: Any) -> None:
    unit = f"acme-order-renew-{node.name.replace('_', '-')}.internal.service"
    node.wait_until_succeeds(f"systemctl reset-failed {unit}; systemctl start {unit}", timeout=WAIT)


def read_target(after: str = "") -> None:
    def read(_last: bool) -> bool:
        return any(event["host"] == "minz-unifi-0" for event in events(broker, "target_read", after))

    with broker.nested("waiting for the broker to read minz-unifi-0"):
        retry(read, timeout=WAIT)


def issued(arguments: str) -> dict[str, str]:
    ok, said = mint(broker, arguments)
    assert ok and not said.get("error"), f"mint {arguments}: {said}"
    return dict(said)


def certificate(name: str, host: str = "minz-unifi-0", more: str = "") -> dict[str, str]:
    broker.succeed(f"rm -f /root/{name} /root/{name}-cert.pub")
    return issued(f"--host {host} --key-out /root/{name} --cert-out /root/{name}-cert.pub {more}")


def refused(arguments: str, *reasons: str) -> None:
    cursor = log_end(pki)
    ok, said = mint(broker, arguments)
    assert not ok and said.get("error"), f"mint {arguments} wasn't refused: {said}"
    pki.succeed("journalctl --sync")
    told = said["error"] + str(pki.succeed(f"journalctl -u step-ca -o cat --after-cursor {shlex.quote(cursor)}"))
    assert any(reason in told for reason in reasons), f"mint {arguments}: {said['error']}, want one of {reasons}"
    print(f"mint {arguments}: {said['error']}")


def ssh(name: str, user: str = "broker-deploy", options: str = "", command: str = "", node: Any = None) -> tuple[int, str]:
    node = node or broker
    code, out = node.execute(
        f"timeout 30 ssh {ssh_options(f'/root/{name}', KNOWN)} {options} {user}@{UNIFI}"
        f" {shlex.quote(command) if command else ''} < /dev/null 2>&1"
    )
    print(f"ssh {name} {user} {options} {command!r}: exit {code}: {out.strip()}")
    return code, out


def status(name: str) -> dict[str, Any]:
    code, out = ssh(name)
    assert code == 0, out
    said: dict[str, Any] = json.loads(next(line for line in out.splitlines() if line.startswith("{")))
    assert said["protocol"] == 1, said
    return said


def logging_refusals() -> None:
    sshd = unifi.succeed("readlink -f /proc/$(systemctl show -P MainPID sshd.service)/exe").strip()
    unifi.succeed(
        "systemctl stop sshd.service",
        "install -d -m 0755 /run/sshd",
        f"systemd-run --unit=sshd-verbose {sshd} -D -f /etc/ssh/sshd_config -o LogLevel=VERBOSE",
    )
    unifi.wait_for_open_port(22, UNIFI, timeout=WAIT)


def forget_penalties() -> None:
    cursor = log_end(unifi)
    unifi.succeed("systemctl kill -s HUP sshd-verbose.service")
    logged(unifi, cursor, "Server listening on")


def shut_out(name: str, user: str, reason: str) -> None:
    forget_penalties()
    cursor = log_end(unifi)
    code, out = ssh(name, user)
    assert code == 255 and "Permission denied" in out, f"{name} as {user}: {out}"
    logged(unifi, cursor, reason)


pki.start()

with subtest("S20 an empty log is the empty list"):
    pki.wait_for_unit("step-ca.service", timeout=WAIT)
    pki.wait_for_unit("broker-evidence.service", timeout=WAIT)
    fetch_certificate(pki)
    pki.wait_for_file(HEAD)
    assert head(pki) == [], head(pki)

with subtest("the broker anchors against the empty log and reads the target"):
    start_all()
    for node in (broker, unifi):
        node.wait_for_unit("multi-user.target", timeout=WAIT)
    fetch_certificate(broker)
    broker.wait_for_unit("broker.service", timeout=WAIT)
    first = wait_said(broker, "anchored")
    assert head(pki)[-1]["request_id"] == first["request_id"], head(pki)
    read_target()
    assert recoveries(broker) == 0

with subtest("S20 a reboot of minz-pki-0 keeps the same entries"):
    before = head(pki)
    assert before, "nothing to keep"
    pki.shutdown()
    pki.start()
    pki.wait_for_unit("broker-evidence.service", timeout=WAIT)
    pki.wait_for_file(HEAD)
    assert head(pki) == before, f"{head(pki)} != {before}"
    pki.wait_for_unit("step-ca.service", timeout=WAIT)
    fetch_certificate(pki)

with subtest("S20 a missing head.json is no answer, not an empty log"):
    pki.succeed(f"rm {HEAD}")
    cursor = journal_end(broker, "broker.service")
    restart_broker(broker)
    unread = wait_said(broker, "evidence_unread", cursor)
    assert "404" in unread["detail"], unread
    broker.succeed("sleep 5")
    assert not events(broker, "anchored", cursor), "anchored without evidence"
    assert not events(broker, "recovery_started", cursor)
    assert recoveries(broker) == 0
    pki.succeed("systemctl restart broker-evidence.service")
    wait_said(broker, "anchored", cursor)
    assert recoveries(broker) == 0

with subtest("S22 a broker killed between signature and commit finds its certificate in the evidence"):
    pki.succeed("systemd-run --unit=lab-relay labctl relay --listen 0.0.0.0:19443 --to 127.0.0.1:9443")
    pki.wait_for_open_port(9901, "127.0.0.1", timeout=WAIT)
    pki.succeed(
        "iptables -I nixos-fw -p tcp --dport 19443 -j nixos-fw-accept",
        f"iptables -t nat -A {REDIRECT}",
        f"curl -sS --fail-with-body -X POST '{RELAY}/hold?direction=s2c&after=1'",
    )
    known = {entry["request_id"] for entry in head(pki)}
    restart_broker(broker)

    def signed(_last: bool) -> bool:
        return bool({entry["request_id"] for entry in head(pki)} - known)

    with pki.nested("waiting for a signature that the broker never hears of"):
        retry(signed, timeout=WAIT)
    broker.succeed("systemctl kill -s KILL broker.service", "systemctl stop broker.service")
    pending = sql(broker, "SELECT request_id FROM pending_startup_anchor WHERE minted_at IS NULL")
    assert {entry["request_id"] for entry in head(pki)} - known == {pending}, pending
    assert sql(broker, f"SELECT count(*) FROM certificates WHERE request_id = '{pending}'") == "0"
    pki.succeed(
        f"iptables -t nat -D {REDIRECT}",
        "systemctl stop lab-relay.service",
        "iptables -D nixos-fw -p tcp --dport 19443 -j nixos-fw-accept",
    )
    cursor = journal_end(broker, "broker.service")
    broker.succeed("systemctl reset-failed broker.service", "systemctl start broker.service")
    broker.wait_for_unit("broker.service", timeout=WAIT)
    again = wait_said(broker, "anchored", cursor)
    assert again["request_id"] == pending, f"{again} isn't {pending}"
    assert recoveries(broker) == 0
    assert int(sql(broker, "SELECT count(*) FROM audit WHERE event LIKE '%found in the evidence%'")) == 1

with subtest("C1 the provisioner issues status and refuses every other shape"):
    status_token = "/root/token"
    issued(f"--host minz-unifi-0 --token-out {status_token}")
    refused(f"--host minz-unifi-0 --token {status_token}", "token already used")
    other = "req_" + "1" * 26
    template_rows: list[tuple[str, tuple[str, ...]]] = [
        (f"--subject {other}", ("key id is not the request id",)),
        (f"--key-id {other}", ("key id is not the request id",)),
        ("--valid-before 15m", ("validity must be 5m",)),
        ("--valid-before 60m", ("validity must be 5m",)),
        ("--omit step.ssh.validBefore", ("validity must be 5m",)),
        ("--valid-after 1m", ("validAfter not allowed",)),
        ("--cert-type host", ("user certificates only", "forbidden", "not enabled")),
        ("--principals broker-deploy-minz-runner-0", ("principal mismatch",)),
        ("--principals minz1", ("principal mismatch",)),
        ("--principals broker-deploy-minz-unifi-0,root", ("exactly one principal",)),
        (f"--command {shlex.quote('status; id')}", ("bad deploy command",)),
        (f"--command {shlex.quote(chr(10).join(['status', 'id']))}", ("bad deploy command",)),
        ("--command confirm", ("bad deploy command",)),
        (f"--command {shlex.quote('unit-start drift-metrics.service')}", ("bad deploy command",)),
        (f"--command {shlex.quote('unit-stop drift-metrics.service')}", ("bad deploy command",)),
        ("--command -", ("bad deploy command",)),
        (f"--profile ops --command {shlex.quote('unit-restart drift-metrics.service')}", ("unknown profile",)),
        ("--omit broker", ("forbidden", "bad request id", "template", "nil")),
        ("--omit broker.chain", ("bad chain head", "forbidden", "template", "nil")),
    ]
    for arguments, reasons in template_rows:
        refused(f"--host minz-unifi-0 {arguments}", *reasons)
    system = "/nix/store/" + "0" * 32 + "-nixos-system-minz-unifi-0-26.05.20260101.abcdef"
    activate = f"activate {system} {system} " + "0" * 64
    refused(f"--host minz-unifi-0 --command {shlex.quote(activate)}", "bad deploy command")
    refused("--host minz-pki-0", "host not brokered")
    refused("--host minz-vultr-nix-1 --endpoint sign", "x509 disabled")
    refused("--host minz-unifi-0 --endpoint ssh/renew", "forbidden", "not supported", "missing", "authorize", "401")
    refused("--host minz-unifi-0 --endpoint ssh/rekey", "forbidden", "not supported", "missing", "authorize", "401")
    for endpoint in ("ssh/revoke", "revoke"):
        issued(f"--endpoint {endpoint} --serial 4242")

with subtest("C2 foreign principals and logins are refused, and so is the desktop"):
    broker.succeed(
        f"printf '%s %s\\n' {UNIFI} \"$(cut -d ' ' -f 1,2 {LAB['fixtures']}/ssh-host-minz-unifi-0.pub)\" > {KNOWN}"
    )
    certificate("unifi")
    certificate("runner", "minz-runner-0")
    status("unifi")
    logging_refusals()
    for user in ("minz1", "root"):
        shut_out("unifi", user, f"Failed publickey for {user} from .* ED25519-CERT .* CA ED25519 ")
    shut_out("runner", "broker-deploy", "Certificate does not contain an authorized principal")
    shut_out("unifi", "broker-ops", "Certificate does not contain an authorized principal")
    broker.succeed("install -m 0600 /root/unifi /root/plain")
    forget_penalties()
    code, out = ssh("plain", options="-o CertificateFile=none")
    assert code == 255 and "Permission denied (publickey)" in out, out
    for name in ("unifi", "unifi-cert.pub"):
        content = broker.succeed(f"base64 -w0 /root/{name}").strip()
        clients.succeed(f"umask 077 && echo {content} | base64 -d > /root/{name}")
    clients.succeed(f"printf '%s\\n' {shlex.quote(broker.succeed(f'cat {KNOWN}').strip())} > {KNOWN}")
    forget_penalties()
    cursor = log_end(unifi)
    code, out = ssh("unifi", options=f"-b {LAB['desktop']}", node=clients)
    assert code == 255, out
    logged(unifi, cursor, "valid certificate but not from a permitted source address")
    unifi.succeed("systemctl stop sshd-verbose.service", "systemctl start sshd.service")
    unifi.wait_for_open_port(22, UNIFI, timeout=WAIT)

with subtest("C3 the certificate runs status and nothing else"):
    said = certificate("unifi")
    status("unifi")
    for command in ("id", f"broker-gate {said['request_id']} status"):
        code, out = ssh("unifi", command=command)
        assert code == 64 and "client command refused" in out, out
    code, out = broker.execute(
        f"echo ls | timeout 30 sftp {ssh_options('/root/unifi', KNOWN)} -b - broker-deploy@{UNIFI} 2>&1"
    )
    assert code != 0 and "status" not in out, out
    code, out = ssh("unifi", options="-tt")
    assert "PTY allocation request failed" in out, out
    code, out = ssh("unifi", options="-W 127.0.0.1:22")
    assert code != 0 and "administratively prohibited" in out, out
    code, out = ssh("unifi", options="-N -o ExitOnForwardFailure=yes -R 127.0.0.1:2222:127.0.0.1:22")
    assert code != 0 and "remote port forwarding failed" in out, out

with subtest("C4 ten status calls leave the journal alone"):
    snapshot = f"find {STATE} -printf '%p %s %T@\\n' | sort"
    certificate("unifi")
    before = unifi.succeed(snapshot)
    for _ in range(10):
        status("unifi")
    assert unifi.succeed(snapshot) == before, unifi.succeed(snapshot)

with subtest("C7 an empty actions.json refuses every unit"):
    assert json.loads(unifi.succeed("cat /etc/broker/actions.json")) == {"actions": []}
    gate = unifi.succeed("getent passwd broker-ops | cut -d: -f7").strip()
    tool = gate.removesuffix("broker-gate") + "broker-unit"
    request = "req_" + "2" * 26
    shown = unifi.succeed(
        "for unit in $(systemctl list-unit-files --type=service --no-legend --plain | cut -d ' ' -f 1); do"
        f" for verb in unit-start unit-restart; do code=0; {tool} {request} $verb \"$unit\" > /dev/null 2>&1"
        ' || code=$?; echo "$code $verb $unit"; done; done'
    )
    outcomes = [line.split() for line in shown.splitlines()]
    strays = [outcome for outcome in outcomes if outcome[0] not in ("64", "77")]
    assert not strays, strays
    listed = [outcome for outcome in outcomes if outcome[0] == "77"]
    print(f"{len(listed)} of {len(outcomes)} calls refused as not listed")
    assert len(listed) > 40, shown
