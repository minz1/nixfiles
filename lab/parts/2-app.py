nodes = [minz_broker_0, stub, clients]
broker = minz_broker_0
PHONE = f"--source {LAB['phone']}"
DATABASE = "/var/lib/broker/broker.db"
CERTIFICATES = "/var/lib/acme/broker.minz1.com"
STATE_SHOWN = (
    '[...document.querySelectorAll("dt")]'
    '.find((d) => d.textContent === "State")?.nextElementSibling.textContent'
)


def sql(statement: str, database: str = DATABASE) -> str:
    query = shlex.quote(f".timeout 5000\n{statement}")
    return broker.succeed(
        f"printf '%s\\n' {query} | setpriv --reuid=903 --regid=903 --clear-groups"
        f" {LAB['sqlite']} -bail {shlex.quote(database)}"
    ).strip()


def request_state(request: str) -> str:
    return sql(f"SELECT state || ',' || ifnull(outcome, '') FROM requests WHERE id = '{request}'")


def stored(needle: str) -> int:
    code, said = broker.execute(
        f"grep -r --include='broker.db*' -aF -c -- {shlex.quote(needle)} /var/lib/broker"
    )
    print(f"searching the database for {needle}: exit {code}, {said.split()}")
    return code


def ask(reason: str) -> str:
    return accepted(clients, f"create {PHONE} {shlex.quote(reason)}").id


def deny(request: str) -> None:
    accepted(clients, f"deny {PHONE} {request}")
    assert request_state(request) == "denied,", request_state(request)


def kept(name: str) -> str:
    accepted(clients, f"sign-in {PHONE} --state /tmp/{name}")
    return f"{PHONE} --state /tmp/{name}"


def hold(session: str, request: str, name: str, more: str = "") -> str:
    accepted(clients, f"approve {session} {more} --save /tmp/{name} {request}")
    assert request_state(request) == "pending,", request_state(request)
    return f"/tmp/{name}"


def browse(passkey: str, steps: list[list[str]]) -> list[Any]:
    return json.loads(clients.succeed(f"labctl browse --passkey {shlex.quote(passkey)} {shlex.quote(json.dumps(steps))}"))


def served() -> str:
    shown = clients.succeed(
        f"{LAB['openssl']} s_client -connect broker.minz1.com:443 -servername broker.minz1.com"
        f" -bind {LAB['phone']} < /dev/null 2> /dev/null | {LAB['openssl']} x509 -noout -fingerprint -sha256"
    )
    return shown.strip()


def fingerprint(name: str) -> str:
    certificate = shlex.quote(f"{LAB['fixtures']}/{name}.crt")
    return clients.succeed(
        f"{LAB['openssl']} x509 -noout -fingerprint -sha256 -in {certificate}"
    ).strip()


def install(certificate: str, key: str) -> str:
    before = journal_end(broker, "broker.service")
    for source, name in ((certificate, "fullchain"), (key, "key")):
        broker.succeed(
            f"install -o acme -g broker -m 0640 -- {shlex.quote(source)} {CERTIFICATES}/{name}.new",
            f"mv -- {CERTIFICATES}/{name}.new {CERTIFICATES}/{name}.pem",
        )
    broker.succeed("systemctl reload broker.service")
    return before


start_all()

with subtest("the production broker starts with the lab's certificate, passkeys and secrets"):
    broker.wait_for_unit("broker.service", timeout=WAIT)
    stub.wait_for_unit("idp.service", timeout=WAIT)
    stub.wait_for_unit("ntfy.service", timeout=WAIT)
    clients.wait_for_unit("lab-browser-trust.service", timeout=WAIT)
    clients.wait_until_succeeds(
        f"curl -sS --max-time 5 --cacert {LAB['fixtures']}/ui-ca.crt https://broker.minz1.com/healthz",
        timeout=WAIT,
    )

with subtest("Chromium: sign in, ask for noop, approve with a passkey, completed"):
    address, shown = browse(
        "yubikey",
        [
            ["open", "https://broker.minz1.com/"],
            ["wait", 'location.pathname === "/" && document.querySelector("#reason")'],
            ["fill", "#reason", "asked in Chromium"],
            ["click", 'form[action="/requests/noop"] button'],
            ["wait", 'location.pathname.startsWith("/r/")'],
            ["read", "location.pathname"],
            ["click", "button.approve"],
            ["wait", f'({STATE_SHOWN})?.startsWith("executed") || document.querySelector("#error").textContent'],
            ["read", f'{STATE_SHOWN} + document.querySelector("#error").textContent'],
        ],
    )
    print(f"{address}: {shown}")
    straight = address.removeprefix("/r/")
    assert shown.startswith("executed, ok, approved with "), shown
    assert request_state(straight) == "executed,ok"
    told = clients.succeed(
        f"curl -sS --max-time 5 --cacert {LAB['fixtures']}/root.crt https://minz-services-0.internal/lab/messages"
    )
    assert straight in told, told

with subtest("S7 Chromium without a passkey: view, enrol, never approve, deny, freeze"):
    lonely = ask("nobody can approve this")
    broker_file = shlex.quote(
        broker.succeed("systemctl show -P ExecStart broker.service | grep -o '/nix/store/[^ ;]*broker.json' | sort -u").strip()
    )
    before_enrolment = broker.succeed(f"sha256sum -- {broker_file}")
    seen = browse(
        "none",
        [
            ["open", f"https://broker.minz1.com/r/{lonely}"],
            ["wait", f'location.pathname === "/r/{lonely}" && ({STATE_SHOWN})'],
            ["read", STATE_SHOWN],
            ["read", "document.body.innerText"],
            ["click", "button.approve"],
            ["wait", 'document.querySelector("#error").textContent'],
            ["read", 'document.querySelector("#error").textContent'],
            ["open", "https://broker.minz1.com/enroll"],
            ["fill", "#label", "planted-key"],
            ["click", "#enrol"],
            ["wait", '!document.querySelector("#result").hidden || document.querySelector("#error").textContent'],
            ["read", 'document.querySelector("#entry").textContent'],
            ["open", "https://broker.minz1.com/enroll"],
            ["wait", 'document.querySelector("#label") && document.querySelector("#result").hidden'],
            ["read", "document.body.innerText"],
            ["open", f"https://broker.minz1.com/r/{lonely}"],
            ["click", "button.approve"],
            ["wait", 'document.querySelector("#error").textContent'],
            ["read", 'document.querySelector("#error").textContent'],
            ["click", f'form[action="/r/{lonely}/deny"] button'],
            ["wait", f'({STATE_SHOWN})?.startsWith("denied")'],
            ["open", "https://broker.minz1.com/"],
            ["click", 'form[action="/agents/owner/freeze"] button'],
            ["wait", 'document.body.innerText.includes("frozen since")'],
        ],
    )
    state, page, first_refusal, entry, pinned, second_refusal = seen
    assert state == "pending", state
    assert "nobody can approve this" in page, page
    assert first_refusal == "The passkey was cancelled or timed out.", first_refusal
    assert second_refusal == first_refusal, second_refusal
    printed = json.loads(entry)
    print(f"printed entry: {sorted(printed)}")
    assert printed["label"] == "planted-key", entry
    assert printed["credential_id"] not in pinned and "planted-key" not in pinned, pinned
    assert len(events(broker, "passkey_printed")) == 1
    assert request_state(lonely) == "denied,"
    assert stored(lonely) == 0, "the search can't find a request that is in the database"
    assert stored(printed["credential_id"]) == 1, "the new passkey is in the database, or the search failed"
    assert broker.succeed(f"sha256sum -- {broker_file}") == before_enrolment

with subtest("a frozen requester gets nothing until the owner's passkey unfreezes it"):
    turned_down(clients, f"create {PHONE} 'while frozen'", 409, "frozen")
    turned_down(clients, f"unfreeze {PHONE} --passkey stranger owner", 403, "")
    accepted(clients, f"unfreeze {PHONE} owner")

with subtest("S1 a changed request is refused before and after the options"):
    changes = {
        "params": """params = '{"action_version":2' || substr(params, 20)""",
        "target_hosts": """target_hosts = '["minz-git-0"]'""",
        "expires_at": "expires_at = expires_at + 60",
        "review": "review = replace(review, 'altered', 'harmless')",
    }
    signed_in = kept("altered")
    for field, change in changes.items():
        for late in (False, True):
            request = ask("altered")
            path = hold(signed_in, request, "altered-answer") if late else ""
            before = sql(f"SELECT {field} FROM requests WHERE id = '{request}'")
            sql(f"UPDATE requests SET {change} WHERE id = '{request}'")
            after = sql(f"SELECT {field} FROM requests WHERE id = '{request}'")
            assert before != after, f"{field} didn't change: {after}"
            attempt = f"send {signed_in} {path}" if late else f"approve {signed_in} {request}"
            turned_down(clients, attempt, 403, "does not match its digest")
            assert request_state(request) == "pending,", request_state(request)
            deny(request)

with subtest("S2 a bad assertion is refused, and the request stays open"):
    flawed = ask("flawed assertions")
    for flaw, why in (
        ("--tamper signature", "signature"),
        ("--tamper origin", "wrong origin"),
        ("--tamper relying-party", "other relying party"),
        ("--tamper challenge", "challenge"),
        ("--tamper user-presence", "user presence is missing"),
        ("--tamper user-verification", "user verification is missing"),
        ("--passkey stranger", "not pinned"),
    ):
        before_flaw = journal_end(broker, "broker.service")
        turned_down(clients, f"approve {signed_in} {flaw} {flawed}", 403, "passkey")
        reason = wait_event(broker, "passkey_failed", before_flaw)
        print(f"{flaw}: {reason['detail']}")
        assert why in reason["detail"], reason
        assert request_state(flawed) == "pending,"

    other = kept("other")
    borrowed = hold(signed_in, flawed, "borrowed")
    turned_down(clients, f"send {other} {borrowed}", 403, "ceremony")
    replaced = hold(signed_in, flawed, "replaced")
    current = hold(signed_in, flawed, "current")
    turned_down(clients, f"send {signed_in} {replaced}", 403, "ceremony")
    accepted(clients, f"send {signed_in} {current}")
    assert request_state(flawed) == "executed,ok"
    turned_down(clients, f"send {signed_in} {current}", 403, "ceremony")
    following = ask("replayed assertion")
    clients.succeed(f"sed s/{flawed}/{following}/g {current} > /tmp/replayed")
    clients.succeed(f"grep -F -- {following} /tmp/replayed")
    turned_down(clients, f"send {signed_in} /tmp/replayed", 403, "ceremony")

    late_answer = hold(signed_in, following, "late")
    move_clocks(nodes, 121)
    turned_down(clients, f"send {signed_in} {late_answer}", 403, "ceremony")
    assert request_state(following) == "pending,"
    accepted(clients, f"approve {signed_in} {following}")
    assert request_state(following) == "executed,ok"

with subtest("S3 of 20 approvals at once one succeeds"):
    contested = ask("twenty at once")
    _, report = labctl(clients, f"race {PHONE} --count 20 {contested}")
    outcomes = sorted(result["status"] for result in report["approvals"])
    print(f"twenty at once: {outcomes}")
    assert len(outcomes) == 20 and outcomes.count(200) == 1, report
    assert set(outcomes) <= {200, 403, 409}, report
    assert request_state(contested) == "executed,ok"
    for name in ("request_approved", "request_executed", "request_finished"):
        assert len([e for e in events(broker, name) if e["request_id"] == contested]) == 1, name

with subtest("S3 an approval against a denial, a freeze and the expiry"):
    for rival in ("deny", "freeze"):
        for _ in range(3):
            contested = ask(f"approval against {rival}")
            _, report = labctl(clients, f"race {PHONE} --count 4 --against {rival} {contested}")
            won = [result["status"] for result in report["approvals"]].count(200)
            ended = request_state(contested)
            print(f"against {rival}: {won} approved, rival {report['rival']['status']}, {ended}")
            assert won <= 1, report
            assert ended == ("executed,ok" if won else {"deny": "denied,", "freeze": "frozen,"}[rival]), ended
            if rival == "deny":
                assert (report["rival"]["status"] == 200) == (won == 0), report
            else:
                assert report["rival"]["status"] == 200, report
                accepted(clients, f"unfreeze {PHONE} owner")
        contested = ask(f"approval after {rival}")
        answer = hold(signed_in, contested, "beaten")
        accepted(clients, f"deny {PHONE} {contested}" if rival == "deny" else f"freeze {PHONE} owner")
        turned_down(clients, f"send {signed_in} {answer}", 403, "ceremony")
        assert request_state(contested) == {"deny": "denied,", "freeze": "frozen,"}[rival]
    accepted(clients, f"unfreeze {PHONE} owner")

    contested = ask("approval after the expiry")
    expires = float(sql(f"SELECT expires_at FROM requests WHERE id = '{contested}'"))
    set_clocks(nodes, expires - 30)
    answer = hold(signed_in, contested, "expired")
    ceremony_end = float(sql("SELECT max(expires_at) FROM ceremonies"))
    assert ceremony_end == expires, f"the ceremony ends at {ceremony_end}, the request at {expires}"
    set_clocks(nodes, expires + 1)
    refusal = owner(clients, f"send {signed_in} {answer}")
    print(f"after the expiry: {refusal}")
    assert refusal.status in (403, 409), refusal
    assert request_state(contested) != "executed,ok"
    broker.wait_until_succeeds(
        f"journalctl -u broker.service -o cat | grep -F request_expired | grep -F -- {contested} | grep -F lifetime",
        timeout=WAIT,
    )
    assert request_state(contested) == "expired,"

with subtest("S4 a flawed callback is refused, and signing in changes the session"):
    for flaw, reason in (
        ("replay", "unknown, used or expired state"),
        ("state", "unknown, used or expired state"),
        ("cookie", "login cookie is missing"),
    ):
        before_flaw = journal_end(broker, "broker.service")
        turned_down(clients, f"sign-in {PHONE} --flaw {flaw}", 403, "")
        said = wait_event(broker, "login_failed", before_flaw)
        print(f"{flaw}: {said['detail']}")
        assert reason in said["detail"], said

    rotating = kept("rotating")

    def session_cookie() -> str:
        held = json.loads(clients.succeed("cat /tmp/rotating"))["cookies"]
        return next(f"{c['name']}={c['value']}" for c in held if c["name"] == "__Host-broker")

    def home(cookie: str) -> str:
        return clients.succeed(
            f"curl -sS --max-time 5 --cacert {LAB['fixtures']}/ui-ca.crt -o /dev/null"
            f" -w '%{{http_code}}' -b {shlex.quote(cookie)} https://broker.minz1.com/"
        )

    old = session_cookie()
    assert home(old) == "200"
    accepted(clients, f"sign-in {rotating} --again")
    new = session_cookie()
    assert old != new, "the session ID stayed the same"
    assert (home(old), home(new)) == ("303", "200"), "the old session still works"

with subtest("S6 a restart between the options and the approval ends both"):
    interrupted = ask("restart in between")
    answer = hold(rotating, interrupted, "interrupted")
    restart_broker(broker)
    turned_down(clients, f"send {rotating} {answer}", 401, "sign in again")
    fresh = kept("fresh")
    refusal = owner(clients, f"send {fresh} {answer}")
    print(f"after a restart: {refusal}")
    assert refusal.status in (403, 409), refusal
    assert request_state(interrupted) == "expired,"

with subtest("S6 a restored disk doesn't bring a saved assertion back to life"):
    restored = ask("disk snapshot")
    answer = hold(fresh, restored, "snapshot")
    broker.succeed(
        "systemctl kill --signal=STOP --kill-whom=main broker.service",
        "rm -rf /persist/lab-snapshot /persist/lab-look",
        "cp -a /var/lib/broker /persist/lab-snapshot",
        "cp -a /persist/lab-snapshot /persist/lab-look",
        "systemctl kill --signal=CONT --kill-whom=main broker.service",
    )
    waiting = f"SELECT count(*) FROM ceremonies WHERE subject_ref = '{restored}' AND decision = 'approve'"
    held = sql(waiting, "/persist/lab-look/broker.db")
    assert held == "1", f"the snapshot holds {held} challenges for {restored}"
    accepted(clients, f"send {fresh} {answer}")
    assert request_state(restored) == "executed,ok"
    broker.succeed(
        "systemctl stop broker.service",
        "find /var/lib/broker -mindepth 1 -delete",
        "cp -a /persist/lab-snapshot/. /var/lib/broker/",
    )
    assert request_state(restored) == "pending,", "the snapshot isn't back"
    assert sql(waiting) == "1", "the challenge isn't back"
    before_return = journal_end(broker, "broker.service")
    restart_broker(broker)
    turned_down(clients, f"send {fresh} {answer}", 401, "sign in again")
    later = kept("later")
    refusal = owner(clients, f"send {later} {answer}")
    print(f"after the restore: {refusal}")
    assert refusal.status in (403, 409), refusal
    assert request_state(restored) == "expired,", request_state(restored)
    assert not events(broker, "request_approved", before_return)
    accepted(clients, f"approve {later} {ask('after the restore')}")

with subtest("R1 a renewed certificate is served without a restart"):
    process = broker.succeed("systemctl show -P MainPID broker.service")
    assert served() == fingerprint("ui"), served()
    surviving = ask("survives the renewal")
    before_renewal = install(f"{LAB['fixtures']}/ui-renewed.crt", f"{LAB['fixtures']}/ui-renewed.key")
    wait_event(broker, "certificate_loaded", before_renewal)
    assert served() == fingerprint("ui-renewed"), served()

with subtest("R1 a bad certificate is refused and the good one stays"):
    broker.succeed("echo garbage > /run/garbage.pem")
    for certificate, key in (
        ("/run/garbage.pem", f"{LAB['fixtures']}/ui.key"),
        (f"{LAB['fixtures']}/ui.crt", f"{LAB['fixtures']}/ui-renewed.key"),
        (f"{LAB['fixtures']}/services.crt", f"{LAB['fixtures']}/services.key"),
    ):
        before_renewal = install(certificate, key)
        rejected = wait_event(broker, "certificate_rejected", before_renewal)
        print(f"{certificate}: {rejected['detail']}")
        assert rejected["outcome"] == "ok", rejected
        assert served() == fingerprint("ui-renewed"), served()
    assert broker.succeed("systemctl show -P MainPID broker.service") == process, "the broker restarted"
    assert broker.succeed(f"stat -c '%U:%G %a' {CERTIFICATES}/key.pem").strip() == "acme:broker 640"
    accepted(clients, f"approve {later} {surviving}")
    assert request_state(surviving) == "executed,ok"
    before_renewal = install(f"{LAB['fixtures']}/ui.crt", f"{LAB['fixtures']}/ui.key")
    wait_event(broker, "certificate_loaded", before_renewal)
    assert served() == fingerprint("ui"), served()
