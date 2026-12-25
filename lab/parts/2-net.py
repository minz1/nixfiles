nodes = [minz_broker_0, minz_obs_0, minz_pki_0, stub, gw, clients]
PHASE = int(LAB["phase"])
PHONE = f"--source {LAB['phone']}"
BROKER = "903"
HEARTBEAT = '{unit="broker.service"} |= `"event":"heartbeat"`'

watch = Watch(minz_broker_0)
alerts = Alerts(minz_obs_0, LAB["secret"])


def to_broker(node: Any, source: str, port: int, more: str = "") -> Knock:
    return Knock(node, LAB["broker"], port, source, more=more)


def nanoseconds(node: Any) -> int:
    return int(node.succeed("date +%s%N"))


def fetch_certificate(node: Any) -> None:
    unit = f"acme-order-renew-{node.name.replace('_', '-')}.internal.service"
    node.wait_until_succeeds(f"systemctl reset-failed {unit}; systemctl start {unit}", timeout=WAIT)


minz_broker_0.start(allow_reboot=True)
start_all()

with subtest("the real broker, pki and obs hosts start"):
    minz_pki_0.wait_for_unit("step-ca.service", timeout=WAIT)
    gw.wait_for_unit("dnsmasq.service", timeout=WAIT)
    for node in (minz_broker_0, minz_obs_0, minz_pki_0):
        node.wait_for_unit("lab-tap.service", timeout=WAIT)
        node.wait_for_unit("firewall.service" if node is not minz_broker_0 else "nftables.service", timeout=WAIT)
    everywhere([minz_broker_0, minz_obs_0, minz_pki_0], fetch_certificate)
    minz_broker_0.wait_for_unit("broker.service", timeout=WAIT)
    stub.wait_for_unit("idp.service", timeout=WAIT)
    clients.wait_until_succeeds(
        f"curl -sS --max-time 5 --cacert {LAB['fixtures']}/ui-ca.crt --interface {LAB['phone']}"
        " https://broker.minz1.com/healthz",
        timeout=WAIT,
    )

with subtest("N5 auth.minz1.com is the bridge address on every node"):
    for node in nodes:
        said = node.succeed("getent hosts auth.minz1.com")
        assert said.split()[0] == LAB["identity"], f"{node.name}: {said}"

with subtest("N1 services, both VPSes and the edge tunnel are refused by the guest firewall"):
    strangers = [
        (stub, LAB["services"]),
        (clients, LAB["hub"]),
        (clients, LAB["edgeMgmt"]),
        (clients, LAB["edgeTunnel"]),
    ]
    watch.refused(
        "guest firewall",
        [to_broker(node, source, port) for node, source in strangers for port in (22, 443, 8443, 9100)],
    )

with subtest("N2 the phone reaches 443, and nothing else"):
    watch.reaches([to_broker(clients, LAB["phone"], 443)])
    watch.refused("guest firewall", [to_broker(clients, LAB["phone"], port) for port in (22, 8443, 9100)])
    watch.reaches([to_broker(clients, LAB[device], port) for device in ("desktop", "laptop") for port in (22, 443)])
    watch.refused("guest firewall", [to_broker(clients, LAB["laptop"], 8443)])
    if PHASE >= 3:
        watch.reaches([to_broker(clients, LAB["desktop"], 8443)])
    else:
        watch.refused("guest firewall", [to_broker(clients, LAB["desktop"], 8443)])

with subtest("a refusal by TLS or by the broker itself isn't taken for the firewall"):
    old_tls = [to_broker(clients, LAB["phone"], 443, "--tls-max 1.2")]
    watch.refused("TLS", old_tls)
    foreign = [
        Knock(
            clients,
            LAB["broker"],
            443,
            LAB["phone"],
            more="-X POST -H 'Host: broker.minz1.com' -H 'Origin: https://elsewhere.example' --request-target /auth/logout",
        )
    ]
    watch.refused("authorization", foreign)

with subtest("N3 the broker's own user is refused by broker-egress, root isn't"):
    targets = [
        (LAB["identity"], 9443),
        (LAB["pki"], 22),
        (LAB["attic"], 22),
        (LAB["gateway"], 22),
        (LAB["edgePublic"], 443),
    ]
    for address, port in targets:
        watch.refused("egress", [Knock(minz_broker_0, address, port, user=BROKER)])
    watch.reaches([Knock(minz_broker_0, address, port) for address, port in targets])

with subtest("N7 pages load from the owner's devices, DNS works, the desktop is out of reach"):
    for device in ("desktop", "laptop", "phone"):
        accepted(clients, f"sign-in --source {LAB[device]}")
    drop = f"setpriv --reuid={BROKER} --regid={BROKER} --clear-groups"
    minz_broker_0.succeed(f"resolvectl dns enp5s0 {LAB['gateway']}")
    for server in (LAB["gateway"], "127.0.0.53"):
        for more in ("", "+tcp"):
            said = minz_broker_0.succeed(f"{drop} {LAB['dig']} +short +time=5 +tries=1 {more} @{server} planted.lab.example")
            assert said.strip() == "192.0.2.7", f"{server} {more}: {said}"
    watch.refused("egress", [Knock(minz_broker_0, LAB["desktop"], 443, user=BROKER)])
    watch.reaches([Knock(minz_broker_0, LAB["desktop"], 443)])

with subtest("S8 a reboot without a visitor still brings heartbeats to Loki"):
    minz_obs_0.wait_for_open_port(3100, "127.0.0.1", timeout=WAIT)
    started = minz_broker_0.succeed("cat /proc/sys/kernel/random/boot_id")
    minz_broker_0.succeed("sync")
    minz_broker_0.reboot()
    minz_broker_0.wait_for_unit("broker.service", timeout=WAIT)
    assert minz_broker_0.succeed("cat /proc/sys/kernel/random/boot_id") != started, "the broker didn't reboot"
    booted = int(minz_broker_0.succeed("date -d \"$(uptime -s)\" +%s")) * 10**9
    beats = alerts.wait_loki("minz-broker-0", HEARTBEAT, booted)
    print(beats[0])
    assert not events(minz_broker_0, "session_created"), "somebody visited"

with subtest("R5 broker-passkey-failed: no data, then a bad assertion, then a match"):
    minz_obs_0.wait_for_open_port(3000, "127.0.0.1", timeout=WAIT)
    move_clocks([minz_obs_0, *(node for node in nodes if node is not minz_obs_0)], 0)
    assert alerts.matches("broker-passkey-failed") == []
    before = nanoseconds(minz_obs_0) - 10**9
    bad = turned_down(clients, f"approve {PHONE} --tamper signature --create 'bad assertion'", 403, "passkey")
    found = alerts.wait_loki("minz-broker-0", '{unit="broker.service"} |= `"event":"passkey_failed"`', before)
    assert bad.id in found[0], found
    assert alerts.matches("broker-passkey-failed")[-1:] == [1]
    ahead = alerts.move_towards("broker-passkey-failed", 0, 10, [node for node in nodes if node is not minz_obs_0])
    alerts.scheduled("broker-passkey-failed", ahead, "firing")
    accepted(clients, f"deny {PHONE} {bad.id}")

if PHASE >= 3:
    with subtest("R5 broker-api-auth-failed: quiet, then six refused API calls, then a match"):
        assert 1 not in alerts.matches("broker-api-auth-failed")
        before = nanoseconds(minz_obs_0) - 10**9
        for _ in range(6):
            status = clients.succeed(
                f"curl -sS --max-time 5 --cacert {LAB['fixtures']}/root.crt"
                f" --cert {LAB['fixtures']}/agent-unknown.crt --key {LAB['fixtures']}/agent-unknown.key"
                f" --interface {LAB['desktop']} -o /dev/null -w '%{{http_code}}'"
                " https://minz-broker-0.internal:8443/v1/actions"
            ).strip()
            assert status == "403", status

        def six_arrived(_last: bool) -> bool:
            lines = alerts.loki("minz-broker-0", '{unit="broker.service"} |= `"event":"api_auth_failed"`', before)
            return len(lines) >= 6

        with minz_obs_0.nested("waiting for six api_auth_failed lines in Loki"):
            retry(six_arrived, timeout=WAIT)
        assert alerts.matches("broker-api-auth-failed")[-1:] == [1]
        ahead = alerts.move_towards(
            "broker-api-auth-failed", 0, 10, [node for node in nodes if node is not minz_obs_0]
        )
        alerts.scheduled("broker-api-auth-failed", ahead, "firing")

    with subtest("R5 broker-agent-frozen: no data, then freezing the agent, then a match"):
        assert alerts.matches("broker-agent-frozen") == []
        before = nanoseconds(minz_obs_0) - 10**9
        accepted(clients, f"freeze {PHONE} agent/minz-desktop")
        found = alerts.wait_loki("minz-broker-0", '{unit="broker.service"} |= `"event":"agent_frozen"`', before)
        assert "agent/minz-desktop" in found[0], found
        assert alerts.matches("broker-agent-frozen")[-1:] == [1]
        ahead = alerts.move_towards(
            "broker-agent-frozen", 0, 10, [node for node in nodes if node is not minz_obs_0]
        )
        alerts.scheduled("broker-agent-frozen", ahead, "firing")
        accepted(clients, f"unfreeze {PHONE} agent/minz-desktop")

with subtest("R5 broker-silent: no data while heartbeats arrive"):
    assert alerts.wait_loki("minz-broker-0", HEARTBEAT, nanoseconds(minz_obs_0) - 30 * 10**9)
    assert alerts.matches("broker-silent") == []

with subtest("R5 broker-silent: the broker stops, another host's heartbeat doesn't hide it"):
    minz_broker_0.shutdown()
    alerts.move_towards("broker-silent", 16 * 60, 30, [minz_pki_0, stub, gw, clients])
    jumped = nanoseconds(minz_obs_0)
    forged = {
        "streams": [
            {
                "stream": {"host": "minz-broker-0", "unit": "broker.service"},
                "values": [[str(jumped), '{"event":"heartbeat","outcome":"ok","detail":"forged"}']],
            }
        ]
    }
    certificate = "/var/lib/acme/minz-pki-0.internal"
    minz_pki_0.wait_until_succeeds(
        "curl -sS --fail-with-body --max-time 10 --cacert /etc/ssl/internal-ca.crt"
        f" --cert {certificate}/fullchain.pem --key {certificate}/key.pem"
        " -H 'Content-Type: application/json' -H 'X-Scope-OrgID: minz-broker-0'"
        f" -d {shlex.quote(json.dumps(forged))} https://{LAB['obs']}:3101/loki/api/v1/push",
        timeout=WAIT,
    )
    planted = alerts.wait_loki("minz-pki-0", HEARTBEAT, jumped - 10**9)
    assert any("forged" in line for line in planted), planted
    assert alerts.loki("minz-broker-0", HEARTBEAT, jumped - 10**9) == []
    assert alerts.matches("broker-silent")[-1:] == [1]
    alerts.scheduled("broker-silent", jumped // 10**9, "firing")
