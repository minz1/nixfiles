nodes = [minz_broker_0, minz_obs_0, minz_pki_0, minz_unifi_0, stub]
broker = minz_broker_0
obs = minz_obs_0
pki = minz_pki_0
unifi = minz_unifi_0
others = [node for node in nodes if node is not obs]
UNIFI = LAB["unifi"]
PUSH = f"https://{LAB['obs']}:3101/loki/api/v1"
AUDISP = '{syslog_identifier="audisp-syslog"} |= "type=SYSCALL"'
SHELL = AUDISP + ' |= "key=\\"svc-exec\\"" |~ "comm=\\"(sh|bash|dash)\\""'
SIGNED = '{unit="step-ca.service"} |= "/1.0/ssh/sign"'
MINTED = '{unit="broker.service"} |= `"event":"cert_minted"`'
OPENED = '{unit="broker.service"} |= `"event":"ssh_opened"`'
ACCEPTED = '{unit="sshd.service"} |= "Accepted publickey for '
RULES = {
    "broker-mint-unmatched": "loki-broker-mint",
    "broker-ssh-wrong-source": "loki",
    "broker-ca-other-user": "loki",
    "broker-ca-revoke": "loki-pki",
    "broker-recovery": "loki-broker",
    "broker-unanchored": "loki-broker",
    "broker-pki-silent": "loki-pki",
    "broker-login-minz-unifi-0": "loki-login-minz-unifi-0",
    "broker-login-minz-runner-0": "loki-login-minz-runner-0",
    "ssh-keys-file-write": "loki",
    "svc-exec-shell": "loki",
}
if int(LAB["phase"]) >= 6:
    RULES |= {"deploy-txn-needs-owner": "loki", "unexpected-systemd-run": "loki"}

alerts = Alerts(obs, LAB["secret"])


def nanoseconds() -> int:
    return int(obs.succeed("date +%s%N")) - 10**9


def fetch_certificate(node: Any) -> None:
    unit = f"acme-order-renew-{node.name.replace('_', '-')}.internal.service"
    node.wait_until_succeeds(f"systemctl reset-failed {unit}; systemctl start {unit}", timeout=WAIT)


def fires(uid: str) -> bool:
    return 1 in alerts.matches(uid, datasource=RULES[uid])


def quiet(uid: str) -> None:
    assert not fires(uid), f"{uid} matches before its cause"


def wait_fires(uid: str) -> None:
    with obs.nested(f"waiting for {uid} to match"):
        retry(lambda _last: fires(uid), timeout=WAIT)


def flagged(uid: str) -> set[str]:
    rule = alerts.grafana(f"/api/v1/provisioning/alert-rules/{uid}")
    result = alerts.grafana("/api/v1/eval", {"data": rule["data"], "condition": rule["condition"]})
    found: set[str] = set()
    for frame in result["results"][rule["condition"]].get("frames") or []:
        for field, values in zip(frame["schema"]["fields"], frame["data"]["values"]):
            if field.get("labels") and 1 in values:
                found.add(str(field["labels"].get("serial")))
    return found


def wait_flagged(uid: str, serial: str) -> None:
    with obs.nested(f"waiting for {uid} to name serial {serial}"):
        retry(lambda _last: flagged(uid) == {serial}, timeout=WAIT)


def shown_state(uid: str, state: str, jump: int) -> None:
    ahead = alerts.move_towards(uid, jump, 10, others)
    alerts.scheduled(uid, ahead, state)


def tls(node: Any) -> str:
    certificate = f"/var/lib/acme/{node.name.replace('_', '-')}.internal"
    return (
        "curl -sS --max-time 10 --cacert /etc/ssl/internal-ca.crt"
        f" --cert {certificate}/fullchain.pem --key {certificate}/key.pem"
    )


def forge(line: str) -> None:
    body = {
        "streams": [
            {
                "stream": {"host": "minz-broker-0", "unit": "broker.service"},
                "values": [[str(nanoseconds() + 10**9), line]],
            }
        ]
    }
    unifi.wait_until_succeeds(
        f"{tls(unifi)} --fail-with-body -H 'Content-Type: application/json' -H 'X-Scope-OrgID: minz-broker-0'"
        f" -d {shlex.quote(json.dumps(body))} {PUSH}/push",
        timeout=WAIT,
    )


def audit() -> tuple[int, str]:
    broker.succeed("rm -rf /tmp/audit && mkdir -p /tmp/audit/targets", "broker-audit-export > /tmp/audit/broker.json")
    log = pki.succeed("base64 -w0 /var/lib/broker-evidence/log.jsonl").strip()
    broker.succeed(f"echo {log} | base64 -d > /tmp/audit/evidence.jsonl")
    journal = unifi.succeed("find /var/lib/deploy-txn/journal -maxdepth 1 -name '*.json' -exec cat {} +")
    broker.succeed(f"printf %s {shlex.quote(journal)} > /tmp/audit/targets/minz-unifi-0")
    code, said = broker.execute(f"{LAB['python']} -I {LAB['audit']} /tmp/audit")
    print(f"broker-audit: exit {code}: {said.strip()}")
    return code, said


def clean_audit() -> None:
    with broker.nested("waiting for a clean audit"):
        retry(lambda _last: audit()[0] == 0, timeout=WAIT)


def certificate(node: Any, name: str, ca: str, principal: str, more: str = "") -> None:
    node.succeed(
        f"rm -f /root/{name} /root/{name}.pub /root/{name}-cert.pub",
        f"ssh-keygen -q -t ed25519 -N '' -C '' -f /root/{name}",
        f"ssh-keygen -q -s {ca} -I {more or name} -n {principal} -V +1h /root/{name}.pub",
    )


def login(node: Any, name: str, user: str) -> None:
    code, said = node.execute(
        "timeout 30 ssh -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=no"
        f" -o UserKnownHostsFile=/dev/null -o IdentityFile=/root/{name}"
        f" -o CertificateFile=/root/{name}-cert.pub {user}@{UNIFI} true < /dev/null 2>&1"
    )
    print(f"ssh {name} {user}: exit {code}: {said.strip()}")


start_all()

with subtest("the real broker, pki, obs and target hosts start and ship their logs"):
    pki.wait_for_unit("step-ca.service", timeout=WAIT)
    for node in (broker, obs, unifi):
        node.wait_for_unit("multi-user.target", timeout=WAIT)
    everywhere([broker, obs, pki, unifi], fetch_certificate)
    broker.wait_for_unit("broker.service", timeout=WAIT)
    obs.wait_for_open_port(3100, "127.0.0.1", timeout=WAIT)
    obs.wait_for_open_port(3000, "127.0.0.1", timeout=WAIT)
    wait_said(broker, "anchored")
    start = nanoseconds() - 3600 * 10**9
    for tenant, query in (
        ("minz-pki-0", SIGNED),
        ("minz-broker-0", MINTED),
        ("minz-broker-0", OPENED),
        ("minz-unifi-0", ACCEPTED + 'broker-"'),
    ):
        alerts.wait_loki(tenant, query, start)

with subtest("every broker rule evaluates, and is quiet on a healthy fleet"):

    def evaluated(_last: bool) -> bool:
        groups = alerts.grafana("/api/prometheus/grafana/api/v1/rules")["data"]["groups"]
        health = {r["uid"]: r.get("health") for g in groups for r in g["rules"] if r.get("uid") in RULES}
        print(health)
        assert "error" not in health.values(), health
        return set(health) == set(RULES) and set(health.values()) <= {"ok", "nodata"}

    with obs.nested("waiting for Grafana to evaluate the broker rules"):
        retry(evaluated, timeout=WAIT)
    for uid in RULES:
        if uid not in ("broker-unanchored", "svc-exec-shell"):
            with obs.nested(f"waiting for {uid} to be quiet"):
                retry(lambda _last: not fires(uid), timeout=WAIT)

if int(LAB["phase"]) >= 6:
    DEPLOYS = '{unit=~"deploy-txn.*"}'
    PRIVILEGED = AUDISP + ' |= "key=\\"privesc\\""'
    DEPLOY_STATE = "/var/lib/deploy-txn"

    def as_login(command: str) -> int:
        logged_in = f"echo 1102 > /proc/self/loginuid && {command}"
        return int(unifi.execute(f"bash -c {shlex.quote(logged_in)}")[0])

    with subtest("R2 starting the deployment units is no unexpected systemd-run, a real one is"):
        since = nanoseconds()
        asked = "req_" + "6" * 26
        assert as_login(f"systemctl start deploy-txn@{asked}.service") != 0
        assert as_login(f"systemctl start deploy-txn-rollback@{asked}.timer") == 0
        assert as_login(f"systemctl stop deploy-txn-rollback@{asked}.timer") == 0
        alerts.wait_loki("minz-unifi-0", DEPLOYS + ' |= "not open"', since)
        for verb in ("start", "stop"):
            wanted = f'{PRIVILEGED} |= "comm=\\"systemctl\\""'
            with obs.nested(f"waiting for the audit lines of systemctl {verb}"):
                retry(lambda _last: len(alerts.loki("minz-unifi-0", wanted, since)) >= 3, timeout=WAIT)
        quiet("unexpected-systemd-run")
        assert as_login("systemd-run --wait true") == 0
        wait_fires("unexpected-systemd-run")

    with subtest("a deployment that needs the owner fires, and nothing before it does"):
        assert alerts.matches("deploy-txn-needs-owner", RULES["deploy-txn-needs-owner"]) == [], "deploy-txn-needs-owner has data before its cause"
        system = unifi.succeed("readlink /run/current-system").strip()
        stuck = {
            "schema": 1,
            "id": "req_" + "7" * 26,
            "owner": "broker",
            "state": "switching",
            "commit": "2" * 40,
            "manifest_sha256": "3" * 64,
            "release_seq": 1,
            "previous_toplevel": f"/nix/store/{'0' * 32}-nixos-system-minz-unifi-0-26.05.20260101.abcdef0",
            "previous_generation": 1,
            "new_toplevel": system,
            "boot_id": "00000000-0000-0000-0000-000000000000",
            "started_at": "2026-01-01T00:00:00Z",
            "updated_at": "2026-01-01T00:00:00Z",
        }
        text = json.dumps(stuck, sort_keys=True, separators=(",", ":"))
        unifi.succeed(
            f"printf %s {shlex.quote(text)} > {DEPLOY_STATE}/current.json",
            "systemctl stop deploy-txn-recover.service",
            "rm /run/deploy-txn-recovered",
        )
        unifi.fail("systemctl start deploy-txn-recover.service")
        assert json.loads(unifi.succeed(f"cat {DEPLOY_STATE}/current.json"))["state"] == "needs_owner"
        wait_fires("deploy-txn-needs-owner")
        shown_state("deploy-txn-needs-owner", "firing", 0)
        unifi.succeed(f"rm {DEPLOY_STATE}/current.json", "systemctl reset-failed")

with subtest("S19 a mint runs no shell on the CA host, and head.json is readable"):
    user = pki.succeed("systemctl show -P User broker-evidence.service").strip()
    assert user and user != "root", user
    since = nanoseconds()
    pki.succeed(f"setpriv --reuid={user} --regid={user} --clear-groups sh -c true")
    alerts.wait_loki("minz-pki-0", SHELL, since)
    wait_fires("svc-exec-shell")
    after = int(obs.succeed("date +%s%N"))
    seen = int(head(pki)[0]["seq"])
    cursor = journal_end(broker, "broker.service")
    restart_broker(broker)
    wait_said(broker, "anchored", cursor)
    with pki.nested("waiting for broker-evidence to see the mint"):
        retry(lambda _last: int(head(pki)[0]["seq"]) > seen, timeout=WAIT)
    pki.succeed("logger -t lab s19-mint-seen")
    alerts.wait_loki("minz-pki-0", '{syslog_identifier="lab"} |= "s19-mint-seen"', after)
    assert alerts.loki("minz-pki-0", SIGNED, after), "no sign call arrived"
    assert alerts.loki("minz-pki-0", SHELL, after) == []
    assert pki.succeed(f"stat -c %a {HEAD}").strip() == "644"

if int(LAB["phase"]) >= 6:
    RAN_GIT = AUDISP + ' |= "key=\\"svc-exec\\"" |= "comm=\\"git\\""'

    with subtest("S19 the broker fetches a release tag, and no shell runs on its host"):
        stub.wait_for_open_port(22, timeout=WAIT)
        create_repository()
        write("release", "one")
        head_commit = commit("lab: first release")
        tag_object = sign_tag(1, head_commit, ["minz-unifi-0"])
        push(f"origin main {TAGS}/1")
        system = f"/nix/store/{'0' * 32}-nixos-system-minz-unifi-0-26.05.20260101.abcdef0"
        plain = {
            "schema": 1,
            "release_seq": 1,
            "tag_object": tag_object,
            "commit": head_commit,
            "allow_older": False,
            "host": "minz-unifi-0",
            "system": "x86_64-linux",
            "toplevel": system,
            "target_protocol": 1,
            "kernel": "6.12.10",
            "nixpkgs_rev": "abcdef0" + "0" * 33,
            "checks": [{"name": name, "drv": f"/nix/store/{'a' * 32}-{name}.drv"} for name in LAB["checks"].split()],
            "closure": [
                {
                    "path": system,
                    "nar_sha256": "sha256-" + "A" * 43 + "=",
                    "nar_size": 1234,
                    "references": [],
                    "origin": "built",
                }
            ],
        }
        digest = stub.succeed(
            f"printf %s {shlex.quote(json.dumps(plain))} > /tmp/manifest",
            "labctl seal --input /tmp/manifest --output /tmp/sealed --print-sha256 2>&1",
        ).split()[-1]
        status, body = api("publisher", f"-X PUT --data-binary @/tmp/sealed {API}/manifests/{digest}")
        assert status in (200, 201, 204), body
        unifi.succeed("nix-env --profile /nix/var/nix/profiles/system --set $(readlink /run/current-system)")
        since = nanoseconds()
        broker.succeed("setpriv --reuid=903 --regid=903 --clear-groups sh -c true")
        alerts.wait_loki("minz-broker-0", SHELL, since)
        after = int(obs.succeed("date +%s%N"))
        git_cursor = log_end(stub)
        status, body = ask_deploy("minz-unifi-0", digest)
        assert status == 409 and "the owner has to adopt a release first" in body, (status, body)
        logged(stub, git_cursor, f"Accepted publickey for git from {LAB['broker']} ")
        broker.succeed("logger -t lab s19-fetch-done")
        alerts.wait_loki("minz-broker-0", '{syslog_identifier="lab"} |= "s19-fetch-done"', after)
        alerts.wait_loki("minz-broker-0", RAN_GIT, after)
        assert alerts.loki("minz-broker-0", SHELL, after) == []

with subtest("L6 broker-audit passes, and reports a changed audit row"):
    clean_audit()
    sql(broker, "UPDATE audit SET at = at + 1 WHERE seq = 1")
    code, said = audit()
    assert code == 1 and "audit row 1 was changed" in said, said
    sql(broker, "UPDATE audit SET at = at - 1 WHERE seq = 1")
    clean_audit()

with subtest("L1 a forged tenant header and host label stay with the sender, and reads are refused"):
    since = nanoseconds()
    forged = '{unit="broker.service"} |= "forged-by-unifi"'
    forge('{"event":"heartbeat","outcome":"ok","detail":"forged-by-unifi"}')
    alerts.wait_loki("minz-unifi-0", forged, since)
    assert alerts.loki("minz-broker-0", forged, since) == []
    status = unifi.succeed(
        f"{tls(unifi)} -o /dev/null -w '%{{http_code}}' -G -H 'X-Scope-OrgID: minz-broker-0'"
        f" --data-urlencode {shlex.quote('query=' + forged)} {PUSH}/query_range"
    ).strip()
    assert status == "403", status

with subtest("L5 a certificate the broker never asked for fires, and a forged line doesn't stop it"):
    with obs.nested("waiting for every serial to be matched"):
        retry(lambda _last: flagged("broker-mint-unmatched") == set(), timeout=WAIT)
    ok, said = mint(broker, "--host minz-unifi-0 --key-out /root/stray --cert-out /root/stray-cert.pub")
    assert ok and not said.get("error"), said
    serial = broker.succeed("ssh-keygen -L -f /root/stray-cert.pub | awk '$1 == \"Serial:\" { print $2 }'").strip()
    assert serial.isdigit(), serial
    wait_flagged("broker-mint-unmatched", serial)
    since = nanoseconds()
    forge(json.dumps({"event": "cert_minted", "serial": serial}, separators=(",", ":")))
    alerts.wait_loki("minz-unifi-0", '{unit="broker.service"} |= "cert_minted"', since)
    assert flagged("broker-mint-unmatched") == {serial}
    shown_state("broker-mint-unmatched", "pending", 0)
    shown_state("broker-mint-unmatched", "firing", 120)

with subtest("C1 a revocation call at step-ca raises an alert"):
    quiet("broker-ca-revoke")
    pki.succeed(
        "curl -sS --max-time 10 --cacert /etc/ssl/internal-ca.crt -H 'Content-Type: application/json'"
        " -d '{\"serial\":\"1\",\"ott\":\"none\"}' https://minz-pki-0.internal:9443/1.0/ssh/revoke"
    )
    wait_fires("broker-ca-revoke")
    shown_state("broker-ca-revoke", "firing", 0)

with subtest("C5 a write under /etc/ssh/broker_ca fires ssh-keys-file-write"):
    quiet("ssh-keys-file-write")
    unifi.succeed("echo planted > /etc/ssh/broker_ca/planted", "rm /etc/ssh/broker_ca/planted")
    wait_fires("ssh-keys-file-write")

with subtest("L4 a certificate from another Ed25519 CA doesn't fire broker-ca-other-user, the broker's does"):
    broker.succeed(
        f"install -m 0600 {LAB['fixtures']}/ssh-user-ca /root/broker-ca",
        "ssh-keygen -q -t ed25519 -N '' -C '' -f /root/other-ca",
    )
    trusted = broker.succeed("cat /root/other-ca.pub; ssh-keygen -y -f /root/broker-ca")
    start_line = unifi.succeed("systemctl cat sshd.service | sed -n 's/^ExecStart=//p' | tail -n 1").strip()
    dropin = f"[Service]\nExecStart=\nExecStart={start_line} -o TrustedUserCAKeys=/run/lab-ca.pub\n"
    unifi.succeed(
        f"printf %s {shlex.quote(trusted)} > /run/lab-ca.pub",
        "mkdir -p /run/systemd/system/sshd.service.d",
        f"printf %s {shlex.quote(dropin)} > /run/systemd/system/sshd.service.d/lab.conf",
        "systemctl daemon-reload",
        "systemctl restart sshd.service",
    )
    unifi.wait_for_open_port(22, UNIFI, timeout=WAIT)
    since = nanoseconds()
    certificate(broker, "other", "/root/other-ca", "minz1")
    login(broker, "other", "minz1")
    alerts.wait_loki("minz-unifi-0", ACCEPTED + 'minz1" |= "ID other"', since)
    quiet("broker-ca-other-user")
    certificate(broker, "ours", "/root/broker-ca", "minz1")
    login(broker, "ours", "minz1")
    wait_fires("broker-ca-other-user")

with subtest("a broker-* login from elsewhere fires the source rule and the login rule"):
    quiet("broker-ssh-wrong-source")
    quiet("broker-login-minz-unifi-0")
    principal = unifi.succeed("head -n 1 /etc/ssh/broker_principals/broker-deploy").strip()
    stub.succeed(f"install -m 0600 {LAB['fixtures']}/ssh-user-ca /root/broker-ca")
    certificate(stub, "elsewhere", "/root/broker-ca", principal, f"'{'req_' + 'w' * 26}' -z 424242")
    login(stub, "elsewhere", "broker-deploy")
    wait_fires("broker-ssh-wrong-source")
    wait_flagged("broker-login-minz-unifi-0", "424242")
    unifi.succeed(
        "rm /run/systemd/system/sshd.service.d/lab.conf",
        "systemctl daemon-reload",
        "systemctl restart sshd.service",
    )

with subtest("broker-unanchored matches while the evidence can't be read"):
    pki.succeed("systemctl stop broker-evidence.service")
    since = nanoseconds()
    cursor = journal_end(broker, "broker.service")
    restart_broker(broker)
    alerts.wait_loki("minz-broker-0", '{unit="broker.service"} |= `"detail":"unanchored"`', since)
    wait_fires("broker-unanchored")

with subtest("broker-recovery fires when the returning evidence holds the unrequested certificate"):
    quiet("broker-recovery")
    pki.succeed("systemctl start broker-evidence.service")
    wait_said(broker, "recovery_started", cursor)
    wait_fires("broker-recovery")
    shown_state("broker-recovery", "firing", 0)

with subtest("broker-pki-silent fires when the CA host's logs stop"):
    quiet("broker-pki-silent")
    pki.succeed("systemctl stop alloy.service")
    move_clocks(nodes, 31 * 60)
    obs.wait_until_succeeds(
        "curl -sS --fail --max-time 20 -G -H 'X-Scope-OrgID: minz-pki-0' --data-urlencode 'query={unit=~\".+\"}'"
        " http://127.0.0.1:3100/loki/api/v1/query_range",
        timeout=WAIT,
    )
    wait_fires("broker-pki-silent")
