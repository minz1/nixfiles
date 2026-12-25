nodes = [minz_broker_0, stub, clients]
broker = minz_broker_0
PHONE = f"--source {LAB['phone']}"
DESKTOP = LAB["desktop"]
API_URL = "https://minz-broker-0.internal:8443"
API_CERTIFICATES = "/var/lib/acme/minz-broker-0.internal"
REQUIRED_CHECKS = [
    "broker-agent-ca",
    "broker-cache-key",
    "broker-ceiling",
    "broker-sshd",
    "check-secrets-encrypted",
    "fleet-negative",
    "fleet-output",
    "internal-proxy-assertions",
    "sops-policy",
    "sops-policy-test",
    "wg-sources-assertions",
]


def api_call(
    method: str,
    path: str,
    cert: str | None = "agent",
    body: Any = None,
    raw_file: str | None = None,
    source: str = DESKTOP,
) -> tuple[int, int, str]:
    parts = [
        "curl -sS --max-time 5",
        f"--cacert {shlex.quote(LAB['fixtures'] + '/root.crt')}",
        f"--interface {shlex.quote(source)}",
        f"-X {shlex.quote(method)}",
        "-o /tmp/api-body -w '%{http_code}'",
    ]
    if cert is not None:
        stem = f"{LAB['fixtures']}/{cert}"
        parts.append(f"--cert {shlex.quote(stem + '.crt')}")
        parts.append(f"--key {shlex.quote(stem + '.key')}")
    if body is not None:
        parts.append("-H 'Content-Type: application/json'")
        parts.append(f"-d {shlex.quote(json.dumps(body))}")
    elif raw_file is not None:
        parts.append("-H 'Content-Type: application/json'")
        parts.append(f"--data-binary @{shlex.quote(raw_file)}")
    parts.append(shlex.quote(f"{API_URL}{path}"))
    clients.succeed("rm -f /tmp/api-body")
    code, status_out = clients.execute(" ".join(parts))
    _, text = clients.execute("cat /tmp/api-body 2>/dev/null || true")
    status = int(status_out.strip()) if status_out.strip().isdigit() else 0
    return code, status, text


def api_json(
    method: str,
    path: str,
    cert: str = "agent",
    body: Any = None,
    raw_file: str | None = None,
    source: str = DESKTOP,
) -> tuple[int, dict[str, Any]]:
    code, status, text = api_call(method, path, cert=cert, body=body, raw_file=raw_file, source=source)
    assert code == 0, f"{method} {path} with {cert}: curl exit {code}, status {status}, body {text!r}"
    return status, json.loads(text) if text.strip() else {}


def build_manifest(host: str, seq: int = 1, commit_char: str = "a") -> dict[str, Any]:
    nixpkgs_rev = "1234567" + "0" * 33
    toplevel = f"/nix/store/{'0' * 32}-nixos-system-{host}-25.11.20260101.1234567"
    return {
        "schema": 1,
        "release_seq": seq,
        "tag_object": "0" * 40,
        "commit": commit_char * 40,
        "allow_older": False,
        "host": host,
        "system": "x86_64-linux",
        "toplevel": toplevel,
        "target_protocol": 1,
        "kernel": "6.12.10",
        "nixpkgs_rev": nixpkgs_rev,
        "checks": [
            {"name": name, "drv": f"/nix/store/{'a' * 32}-{name}.drv"}
            for name in REQUIRED_CHECKS
        ],
        "closure": [
            {
                "path": toplevel,
                "nar_sha256": "sha256-" + "A" * 43 + "=",
                "nar_size": 1234,
                "references": [],
                "origin": "built",
            }
        ],
    }


def seal_manifest(manifest: dict[str, Any], flags: str = "") -> tuple[str, str]:
    clients.succeed(
        f"printf '%s' {shlex.quote(json.dumps(manifest))} > /tmp/manifest.json",
        f"labctl seal {flags} --input /tmp/manifest.json --output /tmp/manifest.sealed --print-sha256 2> /tmp/manifest.sha",
    )
    digest = clients.succeed("cat /tmp/manifest.sha").strip()
    assert len(digest) == 64, digest
    return "/tmp/manifest.sealed", digest


def served_api() -> str:
    shown = clients.succeed(
        f"{LAB['openssl']} s_client -connect minz-broker-0.internal:8443"
        f" -servername minz-broker-0.internal -bind {DESKTOP}"
        f" -cert {LAB['fixtures']}/agent.crt -key {LAB['fixtures']}/agent.key"
        f" < /dev/null 2> /dev/null | {LAB['openssl']} x509 -noout -fingerprint -sha256"
    )
    return shown.strip()


def fingerprint(name: str) -> str:
    certificate = shlex.quote(f"{LAB['fixtures']}/{name}.crt")
    return clients.succeed(
        f"{LAB['openssl']} x509 -noout -fingerprint -sha256 -in {certificate}"
    ).strip()


def install_api_cert(certificate: str, key: str) -> str:
    before = journal_end(broker, "broker.service")
    for source, name in ((certificate, "fullchain"), (key, "key")):
        broker.succeed(
            f"install -o acme -g caddy -m 0640 -- {shlex.quote(source)} {API_CERTIFICATES}/{name}.new",
            f"mv -- {API_CERTIFICATES}/{name}.new {API_CERTIFICATES}/{name}.pem",
        )
    broker.succeed("systemctl reload broker.service")
    return before


start_all()

with subtest("the broker starts with the phase 3 mTLS API listener"):
    broker.wait_for_unit("broker-api.socket", timeout=WAIT)
    broker.wait_for_unit("broker.service", timeout=WAIT)
    stub.wait_for_unit("idp.service", timeout=WAIT)
    stub.wait_for_unit("ntfy.service", timeout=WAIT)
    clients.wait_until_succeeds(
        f"curl -sS --max-time 5 --cacert {LAB['fixtures']}/root.crt"
        f" --cert {LAB['fixtures']}/agent.crt --key {LAB['fixtures']}/agent.key"
        f" --interface {DESKTOP} {API_URL}/healthz",
        timeout=WAIT,
    )

with subtest("agent lists actions, creates, polls, approves and withdraws requests"):
    status, catalog = api_json("GET", "/v1/actions")
    assert status == 200, catalog
    assert any(a["name"] == "noop" for a in catalog["actions"]), catalog
    assert catalog["releases"] == [], catalog

    status, created = api_json("POST", "/v1/requests", body={"action": "noop", "reason": "from agent"})
    assert status == 201 and created["id"], created
    req_id = created["id"]

    status, polled = api_json("GET", f"/v1/requests/{req_id}")
    assert status == 200 and polled["state"] == "pending", polled

    accepted(clients, f"approve {PHONE} {req_id}")
    status, polled = api_json("GET", f"/v1/requests/{req_id}")
    assert status == 200 and polled["state"] == "executed" and polled["outcome"] == "ok", polled

    status, withdrawn = api_json("POST", "/v1/requests", body={"action": "noop", "reason": "withdraw me"})
    assert status == 201, withdrawn
    status, gone = api_json("DELETE", f"/v1/requests/{withdrawn['id']}")
    assert status == 200 and gone["state"] == "denied", gone
    status, polled = api_json("GET", f"/v1/requests/{withdrawn['id']}")
    assert status == 200 and polled["state"] == "denied", polled

    owner_req = accepted(clients, f"create {PHONE} 'owned by owner'").id
    status, denied_poll = api_json("GET", f"/v1/requests/{owner_req}")
    assert status == 404, (status, denied_poll)
    accepted(clients, f"deny {PHONE} {owner_req}")

with subtest("negative client certificates are refused at TLS or API identity checks"):
    for cert in (None, "services", "agent-expired"):
        before = journal_end(broker, "broker.service")
        code, status, body = api_call("GET", "/v1/actions", cert=cert)
        print(f"tls negative {cert}: exit={code} status={status} body={body!r}")
        assert code != 0 and status == 0, f"{cert}: expected TLS rejection, got exit={code} status={status}"
        refused = wait_event(broker, "api_auth_failed", before)
        assert refused["rule"] == "tls" and refused["source"] == DESKTOP, (cert, refused)

    for cert, rule in (
        ("agent-unknown", "identity"),
        ("agent-two-uris", "names"),
        ("agent-extra-dns", "names"),
        ("agent-two-usages", "usage"),
    ):
        before = journal_end(broker, "broker.service")
        status, reply = api_json("GET", "/v1/actions", cert=cert)
        print(f"api negative {cert}: status={status} reply={reply}")
        assert status == 403 and rule in reply.get("error", ""), (cert, status, reply)
        logged = wait_event(broker, "api_auth_failed", before)
        assert logged["rule"] == rule, logged

with subtest("six unapproved requests notify, the seventh is refused and freezes the agent"):
    move_clocks(nodes, 3700)
    burst = []
    for idx in range(6):
        status, created = api_json("POST", "/v1/requests", body={"action": "noop", "reason": f"burst {idx}"})
        assert status == 201, (idx, status, created)
        burst.append(created["id"])
        status, gone = api_json("DELETE", f"/v1/requests/{created['id']}")
        assert status == 200, (idx, status, gone)

    for req in burst:
        clients.wait_until_succeeds(
            f"curl -sS --max-time 5 --cacert {LAB['fixtures']}/root.crt https://minz-services-0.internal/lab/messages"
            f" | grep -F -- {shlex.quote(req)} > /dev/null",
            timeout=WAIT,
        )

    before = journal_end(broker, "broker.service")
    status, limited = api_json("POST", "/v1/requests", body={"action": "noop", "reason": "seventh"})
    print(f"seventh request: {status} {limited}")
    assert status == 429 and "more than 6 unapproved requests" in limited.get("error", ""), (status, limited)
    frozen_event = wait_event(broker, "agent_frozen", before)
    assert "more than 6 unapproved requests" in frozen_event["detail"], frozen_event

    move_clocks(nodes, 3700)
    status, frozen = api_json("POST", "/v1/requests", body={"action": "noop", "reason": "after the window"})
    assert status == 409 and "frozen" in frozen.get("error", ""), (status, frozen)
    accepted(clients, f"unfreeze {PHONE} agent/minz-desktop")

with subtest("exponential cooldown and three consecutive denials freeze the agent until passkey unfreeze"):
    move_clocks(nodes, 3700)
    status, first = api_json("POST", "/v1/requests", body={"action": "noop", "reason": "denial 1"})
    assert status == 201, first
    accepted(clients, f"deny {PHONE} {first['id']}")
    status, cooling = api_json("POST", "/v1/requests", body={"action": "noop", "reason": "during cooldown 1"})
    assert status == 429 and "cooling down" in cooling.get("error", ""), (status, cooling)

    move_clocks(nodes, 130)
    status, second = api_json("POST", "/v1/requests", body={"action": "noop", "reason": "denial 2"})
    assert status == 201, second
    accepted(clients, f"deny {PHONE} {second['id']}")
    move_clocks(nodes, 130)
    status, still_cooling = api_json("POST", "/v1/requests", body={"action": "noop", "reason": "during cooldown 2"})
    assert status == 429 and "cooling down" in still_cooling.get("error", ""), (status, still_cooling)

    move_clocks(nodes, 130)
    status, third = api_json("POST", "/v1/requests", body={"action": "noop", "reason": "denial 3"})
    assert status == 201, third
    before_freeze = journal_end(broker, "broker.service")
    accepted(clients, f"deny {PHONE} {third['id']}")
    frozen_event = wait_event(broker, "agent_frozen", before_freeze)
    assert "3 denials in a row" in frozen_event["detail"], frozen_event

    move_clocks(nodes, 600)
    status, frozen = api_json("POST", "/v1/requests", body={"action": "noop", "reason": "while frozen"})
    assert status == 409 and "frozen" in frozen.get("error", ""), (status, frozen)

    turned_down(clients, f"unfreeze {PHONE} --passkey stranger agent/minz-desktop", 403, "")
    accepted(clients, f"unfreeze {PHONE} agent/minz-desktop")

    status, resumed = api_json("POST", "/v1/requests", body={"action": "noop", "reason": "after unfreeze"})
    assert status == 201, resumed
    accepted(clients, f"approve {PHONE} {resumed['id']}")

with subtest("publisher role separation, signed manifest upload, and ceiling enforcement"):
    sealed_path, digest = seal_manifest(build_manifest("minz-media-0", seq=1))

    before = journal_end(broker, "broker.service")
    status, reply = api_json("PUT", f"/v1/manifests/{digest}", cert="agent", raw_file=sealed_path)
    assert status == 403 and "role" in reply.get("error", ""), (status, reply)
    assert wait_event(broker, "api_auth_failed", before)["rule"] == "role"

    for method, path, body in (
        ("GET", "/v1/actions", None),
        ("POST", "/v1/requests", {"action": "noop", "reason": "publisher ask"}),
    ):
        before = journal_end(broker, "broker.service")
        status, reply = api_json(method, path, cert="publisher", body=body)
        assert status == 403 and "role" in reply.get("error", ""), (method, path, status, reply)
        assert wait_event(broker, "api_auth_failed", before)["rule"] == "role"

    tampered_path, tampered_sha = seal_manifest(build_manifest("minz-media-0", seq=1), "--tamper-sig")
    before = journal_end(broker, "broker.service")
    status, reply = api_json("PUT", f"/v1/manifests/{tampered_sha}", cert="publisher", raw_file=tampered_path)
    assert status == 403, (status, reply)
    wait_event(broker, "manifest_refused", before)

    wrong_key_flags = f"--key {shlex.quote(LAB['fixtures'] + '/manifest-wrong.key')} --key-id lab-publisher-2"
    wrong_path, wrong_sha = seal_manifest(build_manifest("minz-media-0", seq=1), wrong_key_flags)
    before = journal_end(broker, "broker.service")
    status, reply = api_json("PUT", f"/v1/manifests/{wrong_sha}", cert="publisher", raw_file=wrong_path)
    assert status == 403, (status, reply)
    wait_event(broker, "manifest_refused", before)

    ceiling_path, ceiling_sha = seal_manifest(build_manifest("minz-broker-0", seq=1))
    before = journal_end(broker, "broker.service")
    status, reply = api_json("PUT", f"/v1/manifests/{ceiling_sha}", cert="publisher", raw_file=ceiling_path)
    assert status == 403, (status, reply)
    denied_tier = wait_event(broker, "denied_tier", before)
    assert denied_tier["host"] == "minz-broker-0", denied_tier

    good_path, good_sha = seal_manifest(build_manifest("minz-media-0", seq=1, commit_char="a"))
    before = journal_end(broker, "broker.service")
    status, reply = api_json("PUT", f"/v1/manifests/{good_sha}", cert="publisher", raw_file=good_path)
    assert status == 201 and reply["manifest_sha256"] == good_sha, (status, reply)
    wait_event(broker, "manifest_stored", before)

    status, reply = api_json("PUT", f"/v1/manifests/{good_sha}", cert="publisher", raw_file=good_path)
    assert status == 200 and reply["manifest_sha256"] == good_sha, (status, reply)

    conflict_path, conflict_sha = seal_manifest(build_manifest("minz-media-0", seq=1, commit_char="b"))
    status, reply = api_json("PUT", f"/v1/manifests/{conflict_sha}", cert="publisher", raw_file=conflict_path)
    assert status == 409, (status, reply)

    status, catalog = api_json("GET", "/v1/actions")
    assert status == 200, catalog
    assert any(r["manifest_sha256"] == good_sha and r["host"] == "minz-media-0" for r in catalog["releases"]), catalog

with subtest("API server TLS certificate reloads live and rejects bad replacements"):
    process = broker.succeed("systemctl show -P MainPID broker.service")
    assert served_api() == fingerprint("broker-api"), served_api()

    before = install_api_cert(f"{LAB['fixtures']}/broker-api-renewed.crt", f"{LAB['fixtures']}/broker-api-renewed.key")
    wait_event(broker, "certificate_loaded", before)
    assert served_api() == fingerprint("broker-api-renewed"), served_api()

    broker.succeed("echo garbage > /run/api-garbage.pem")
    for certificate, key in (
        ("/run/api-garbage.pem", f"{LAB['fixtures']}/broker-api.key"),
        (f"{LAB['fixtures']}/broker-api.crt", f"{LAB['fixtures']}/broker-api-renewed.key"),
        (f"{LAB['fixtures']}/services.crt", f"{LAB['fixtures']}/services.key"),
    ):
        before = install_api_cert(certificate, key)
        rejected = wait_event(broker, "certificate_rejected", before)
        print(f"api bad cert {certificate}: {rejected['detail']}")
        assert rejected["outcome"] == "ok", rejected
        assert served_api() == fingerprint("broker-api-renewed"), served_api()

    assert broker.succeed("systemctl show -P MainPID broker.service") == process, "the broker restarted"
    assert broker.succeed(f"stat -c '%U:%G %a' {API_CERTIFICATES}/key.pem").strip() == "acme:caddy 640"
    status, catalog = api_json("GET", "/v1/actions")
    assert status == 200, catalog
