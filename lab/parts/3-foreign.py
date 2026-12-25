DESKTOP = LAB["desktop"]
EDGE_TUNNEL = LAB["edgeTunnel"]
AGENT_UID = "1101"


def fetch_certificate(node: Any) -> None:
    unit = f"acme-order-renew-{node.name.replace('_', '-')}.internal.service"
    node.wait_until_succeeds(f"systemctl reset-failed {unit}; systemctl start {unit}", timeout=WAIT)


def passed_count(node: Any, source: str, port: int) -> int:
    listed = json.loads(node.succeed(f"{LAB['nft']} -j list set inet lab_tap passed_from"))
    members = next(item["set"] for item in listed["nftables"] if "set" in item).get("elem", [])
    for member in members:
        pair = member["elem"]["val"]["concat"]
        if pair[0] == source and pair[1] == port:
            return int(member["elem"]["counter"]["packets"])
    return 0


def agent_egress_rejects() -> tuple[int, int]:
    listed = json.loads(clients.succeed(f"{LAB['nft']} -j list chain inet agent-egress restricted"))
    loopback = 0
    private = 0
    for item in listed["nftables"]:
        if "rule" not in item:
            continue
        expr = item["rule"]["expr"]
        if not any("reject" in part for part in expr):
            continue
        packets = next(int(part["counter"]["packets"]) for part in expr if "counter" in part)
        is_loopback = any(
            part.get("match", {}).get("left", {}).get("meta", {}).get("key") == "oifname"
            for part in expr
        )
        if is_loopback:
            loopback += packets
        else:
            private += packets
    return loopback, private


def probe_tls(url: str, source: str, cert: str, key: str) -> tuple[int, int, str]:
    clients.succeed("rm -f /tmp/probe-err")
    code, status_out = clients.execute(
        f"curl -sv --max-time 5 --cacert {shlex.quote(LAB['fixtures'] + '/root.crt')}"
        f" --cert {shlex.quote(cert)} --key {shlex.quote(key)}"
        f" --interface {shlex.quote(source)} -o /dev/null -w '%{{http_code}}'"
        f" {shlex.quote(url)} 2> /tmp/probe-err"
    )
    _, err = clients.execute("cat /tmp/probe-err 2>/dev/null || true")
    status = int(status_out.strip()) if status_out.strip().isdigit() else 0
    return code, status, err


def tcp_probe(url: str, source: str = "", user: str = "root", extra: str = "") -> tuple[int, bool]:
    become = "" if user == "root" else f"setpriv --reuid={user} --regid={user} --clear-groups "
    iface = f"--interface {shlex.quote(source)} " if source else ""
    code, out = clients.execute(
        f"{become}curl -sk --max-time 3 {iface}{extra} -o /dev/null"
        f" -w '%{{time_connect}}' {shlex.quote(url)}"
    )
    connected = False
    try:
        connected = float(out.strip()) > 0
    except ValueError:
        connected = False
    return code, connected


start_all()

with subtest("broker, obs, pki, gateway and agent-host clients boot with real step-ca certificates"):
    minz_pki_0.wait_for_unit("step-ca.service", timeout=WAIT)
    for node in (minz_broker_0, minz_obs_0, minz_pki_0):
        node.wait_for_unit("lab-tap.service", timeout=WAIT)
        node.wait_for_unit("firewall.service" if node is not minz_broker_0 else "nftables.service", timeout=WAIT)
    everywhere([minz_broker_0, minz_obs_0, minz_pki_0], fetch_certificate)
    minz_broker_0.wait_for_unit("broker-api.socket", timeout=WAIT)
    minz_broker_0.wait_for_unit("broker.service", timeout=WAIT)
    minz_obs_0.wait_for_unit("caddy.service", timeout=WAIT)
    minz_obs_0.wait_for_unit("prometheus-node-exporter.service", timeout=WAIT)
    clients.wait_for_unit("agent-egress.service", timeout=WAIT)
    clients.wait_for_unit("lab-open.socket", timeout=WAIT)

    pki_cert = minz_pki_0.succeed("cat /var/lib/acme/minz-pki-0.internal/fullchain.pem")
    pki_key = minz_pki_0.succeed("cat /var/lib/acme/minz-pki-0.internal/key.pem")
    clients.succeed(
        f"printf '%s' {shlex.quote(pki_cert)} > /run/pki-client.crt",
        f"printf '%s' {shlex.quote(pki_key)} > /run/pki-client.key",
        "chmod 0600 /run/pki-client.key",
    )

with subtest("foreign agent.crt is rejected at TLS handshake on obs node_exporter, loki and grafana"):
    targets = [
        (9100, "/metrics", 200),
        (3101, "/loki/api/v1/push", 403),
        (3443, "/api/health", 403),
    ]
    tls_markers = ("unknown ca", "bad certificate", "certificate unknown", "tlsv1 alert", "tls alert")

    for source in (DESKTOP, EDGE_TUNNEL):
        for port, path, expected_status in targets:
            url = f"https://minz-obs-0.internal:{port}{path}"
            code, status, err = probe_tls(url, source, "/run/pki-client.crt", "/run/pki-client.key")
            print(f"positive {source} -> {url}: exit={code} status={status}")
            assert code == 0 and status == expected_status, (source, url, code, status, err)

            before_passed = passed_count(minz_obs_0, source, port)
            code, status, err = probe_tls(
                url, source, f"{LAB['fixtures']}/agent.crt", f"{LAB['fixtures']}/agent.key"
            )
            after_passed = passed_count(minz_obs_0, source, port)
            print(f"foreign {source} -> {url}: exit={code} status={status} passed={before_passed}->{after_passed}")
            assert after_passed > before_passed, f"{source} -> obs:{port} did not pass firewall"
            assert code in (35, 56) and status == 0, f"{source} -> {url} accepted foreign agent.crt: {code} {status} {err}"
            assert any(marker in err.lower() for marker in tls_markers), err

    code, status, err = probe_tls(
        "https://minz-broker-0.internal:8443/healthz",
        DESKTOP,
        f"{LAB['fixtures']}/agent.crt",
        f"{LAB['fixtures']}/agent.key",
    )
    assert code == 0 and status == 200, (code, status, err)

    before = journal_end(minz_broker_0, "broker.service")
    code, status, err = probe_tls(
        "https://minz-broker-0.internal:8443/healthz",
        DESKTOP,
        "/run/pki-client.crt",
        "/run/pki-client.key",
    )
    print(f"reverse foreign pki-client -> broker:8443: exit={code} status={status}")
    assert code in (35, 56) and status == 0, (code, status, err)
    assert any(marker in err.lower() for marker in tls_markers), err
    assert wait_event(minz_broker_0, "api_auth_failed", before)["rule"] == "tls"

with subtest("real agent-host egress rules permit broker:8443 and block other private and loopback ports"):
    before_lo, before_priv = agent_egress_rejects()
    out = clients.succeed(
        f"setpriv --reuid={AGENT_UID} --regid={AGENT_UID} --clear-groups"
        f" curl -sS --max-time 5 --cacert {shlex.quote(LAB['fixtures'] + '/root.crt')}"
        f" --cert {shlex.quote(LAB['fixtures'] + '/agent.crt')}"
        f" --key {shlex.quote(LAB['fixtures'] + '/agent.key')}"
        f" --interface {shlex.quote(DESKTOP)} -o /dev/null -w '%{{http_code}}'"
        " https://minz-broker-0.internal:8443/healthz"
    )
    assert out.strip() == "200", out
    after_lo, after_priv = agent_egress_rejects()
    assert (after_lo, after_priv) == (before_lo, before_priv), (
        (before_lo, before_priv),
        (after_lo, after_priv),
    )

    blocked_private = [
        (LAB["broker"], 443),
        (LAB["broker"], 22),
        (LAB["obs"], 3443),
        (LAB["obs"], 3101),
        (LAB["pki"], 9443),
    ]
    for address, port in blocked_private:
        url = f"https://{address}:{port}/"
        _, before_priv = agent_egress_rejects()
        code, connected = tcp_probe(url, source=DESKTOP, user=AGENT_UID)
        _, after_priv = agent_egress_rejects()
        print(f"agent -> {address}:{port}: exit={code} connected={connected} rejects={before_priv}->{after_priv}")
        assert code == 7 and not connected, (address, port, code, connected)
        assert after_priv > before_priv, (address, port, before_priv, after_priv)

        _, before_root = agent_egress_rejects()
        code, connected = tcp_probe(url, source=DESKTOP, user="root")
        _, after_root = agent_egress_rejects()
        print(f"root -> {address}:{port}: exit={code} connected={connected} rejects={before_root}->{after_root}")
        assert connected, (address, port, code, connected)
        assert after_root == before_root, (address, port, before_root, after_root)

    before_lo, _ = agent_egress_rejects()
    code, connected = tcp_probe("http://127.0.0.1:3773/", user=AGENT_UID, extra="--http0.9")
    after_lo, _ = agent_egress_rejects()
    print(f"agent -> 127.0.0.1:3773: exit={code} connected={connected} lo_rejects={before_lo}->{after_lo}")
    assert code == 7 and not connected and after_lo > before_lo, (code, connected, before_lo, after_lo)

    before_lo, _ = agent_egress_rejects()
    code, connected = tcp_probe("http://127.0.0.1:3773/", extra="--http0.9")
    after_lo, _ = agent_egress_rejects()
    print(f"root -> 127.0.0.1:3773: exit={code} connected={connected} lo_rejects={before_lo}->{after_lo}")
    assert connected and after_lo == before_lo, (code, connected, before_lo, after_lo)
