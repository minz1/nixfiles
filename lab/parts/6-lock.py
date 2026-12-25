BARE = LAB["systems"]["bare"]
TIMER = "deploy-txn-rollback@.timer"
RELAY = f"-o HostName=127.0.0.1 -o Port=2222 -o HostKeyAlias={UNIFI}"
OWNER_LOCK = "Pre-switch check 'deployTxn' failed"


def owner_begin() -> tuple[int, str]:
    code, out = target.execute("deploy-txn begin --owner 2>/dev/null")
    return code, json.loads(out).get("id", "")


def blocked(command: str, reason: str) -> None:
    before = (switches(), running(), default())
    code, out = target.execute(f"{command} 2>&1")
    print(f"{command}: exit {code}: {out.strip()}")
    assert code != 0 and OWNER_LOCK in out and reason in out, out
    assert (switches(), running(), default()) == before, (switches(), running(), default())


def timer_after(seconds: int) -> None:
    drop_in(TIMER, f"[Timer]\nOnActiveSec=\nOnActiveSec={seconds}s")


boot_all()
push(sorted((paths["one"] | paths["bare"]) - paths["base"]))
first = seal(manifest("one", 1))
second = seal(manifest("base", 2))

with subtest("C8 a VPS sees the broker's logins come from the gateway's address"):
    assert LAB["gateway"] == "10.8.0.5", LAB["gateway"]
    vps.wait_for_unit("sshd.service", timeout=WAIT)
    vps_key = vps.succeed("cut -d ' ' -f 1,2 /etc/ssh/ssh_host_ed25519_key.pub").strip()
    stub.succeed(f"echo {shlex.quote(LAB['hub'] + ' ' + vps_key)} >> {KNOWN}")
    for source, code in ((LAB["gateway"], 0), (LAB["broker"], 255)):
        key = f"/root/key-{next(numbers)}"
        stub.succeed(
            f"labctl mint --ssh-ca {LAB['fixtures']}/ssh-user-ca --host minz-vultr-nix-1"
            f" --source-address {source}/32 --key-out {key} --cert-out {key}-cert.pub"
        )
        got, out = stub.execute(
            f"timeout 30 ssh {ssh_options(key, KNOWN)} -b {LAB['broker']} broker-deploy@{LAB['hub']} < /dev/null"
        )
        assert got == code, f"certificate for {source}: exit {got}: {out}"
        assert code or out.split()[0] == "10.8.0.5", out
    vps.succeed("journalctl -u sshd -o cat | grep -F 'Accepted publickey for broker-deploy from 10.8.0.5 ' > /dev/null")

with subtest("T9 while the owner deploys, the broker and a second owner are refused"):
    code, owned = owner_begin()
    assert code == 0 and owned.startswith("own_"), owned
    asked = new_request()
    reply = activate(asked, first)
    assert reply.code == 75, reply
    assert recorded(asked) == {} and current()["id"] == owned, current()
    assert owner_begin()[0] == 75
    blocked(f"{BASE}/bin/switch-to-configuration switch", "")
    target.succeed(f"DEPLOY_TXN_ID={owned} {BASE}/bin/switch-to-configuration test")
    target.succeed(f"deploy-txn end --failed {owned}")
    nothing_left()

with subtest("T5 the session of activate ends while the host still verifies"):
    hold_verifying()
    asked = new_request()
    assert activate(asked, first).code == 0
    held("verifying")
    target.wait_until_fails("pgrep -u broker-deploy", timeout=WAIT)
    assert current()["state"] == "verifying", current()

with subtest("T9 while the broker deploys, the owner, nixos-rebuild and the same request are refused"):
    assert owner_begin()[0] == 75
    again = activate(asked, first)
    assert again.code == 75, again
    assert confirm(asked).code == 77
    blocked(f"{BASE}/bin/switch-to-configuration switch", "")
    blocked(f"DEPLOY_TXN_ID=own_{'0' * 26} {BASE}/bin/switch-to-configuration switch", "")
    blocked(f"nixos-rebuild switch --no-reexec --store-path {BASE}", "")
    assert current()["id"] == asked, current()

with subtest("T5 the deployment finishes without its session"):
    release("verifying")
    wait_state(asked, "awaiting_confirm")
    assert (running(), default()) == (ONE, BASE), (running(), default())
    limit = target.succeed(f"systemctl show -P TimersMonotonic deploy-txn-rollback@{asked}.timer")
    assert "OnActiveUSec=5min" in limit, limit

with subtest("T12 garbage collection during awaiting_confirm keeps both systems"):
    garbage = target.succeed("echo garbage > /run/lab-garbage", "nix-store --add /run/lab-garbage").strip()
    for name, system in (("previous", BASE), ("next", ONE)):
        target.succeed(f"nix-store --query --roots {system} | grep -F '{PINS}/{name} ->' > /dev/null")
    target.succeed("nix-collect-garbage -d")
    assert not valid(garbage)
    target.succeed(f"nix-store --query --requisites {BASE} {ONE} | xargs nix-store --check-validity")

with subtest("T10 confirm works for the open request only, after a clock jump, and once"):
    assert confirm(new_request()).code == 77
    assert current()["state"] == "awaiting_confirm", current()
    move_clocks([target, stub], 7200)
    assert confirm(asked).code == 0
    said = ended(asked, "committed")
    assert (running(), default()) == (ONE, ONE), (running(), default())
    before = switches()
    assert confirm(asked).code == 0
    assert (recorded(asked), switches()) == (said, before), recorded(asked)
    repeated = activate(asked, first, ONE)
    assert repeated.code == 77, repeated

with subtest("T10 a confirm after the deadline is refused, also with the clock set back"):
    timer_after(3600)
    configure({"confirm_deadline_seconds": 2})
    asked = new_request()
    assert activate(asked, second, ONE).code == 0
    deadline = wait_state(asked, "awaiting_confirm")["deadline_boottime_ms"]
    target.wait_until_succeeds(f"awk '{{ exit $1 * 1000 <= {deadline} }}' /proc/uptime", timeout=WAIT)
    move_clocks([target, stub], -7200)
    late = confirm(asked)
    assert late.code == 77 and "time to confirm is over" in late.errors, late
    assert current()["state"] == "awaiting_confirm", current()
    assert (running(), default()) == (BASE, ONE), (running(), default())

with subtest("an undo isn't stuck on the boot unit that a switch starts again"):
    target.succeed("systemctl stop deploy-txn-recover.service")
    target.succeed(f"systemctl start deploy-txn-rollback@{asked}.service")
    ended(asked, "rolled_back")
    assert (running(), default()) == (ONE, ONE), (running(), default())
    assert target.succeed("systemctl show -P ConditionResult deploy-txn-recover.service").strip() == "no"

with subtest("T11 when SSH is cut after the switch, the timer brings the previous system back"):
    timer_after(20)
    stub.succeed(
        f"systemd-run --unit lab-relay $(command -v labctl) relay --listen 127.0.0.1:2222 --to {UNIFI}:22"
        f" --source {LAB['broker']}"
    )
    stub.wait_for_open_port(2222, "127.0.0.1", timeout=WAIT)
    stub.wait_for_open_port(9901, "127.0.0.1", timeout=WAIT)
    asked = new_request()
    command = f"activate {second.toplevel} {ONE} {second.digest}"
    assert order(asked, command, second.file, RELAY).code == 0
    wait_state(asked, "awaiting_confirm")
    stub.succeed("curl -sS --fail -X POST 'http://127.0.0.1:9901/hold?direction=both&after=0'")
    lost = order(asked, "confirm", route=RELAY)
    assert lost.code == 255, lost
    stub.succeed("curl -sS --fail -X POST 'http://127.0.0.1:9901/reset?direction=both'")
    ended(asked, "rolled_back")
    assert (running(), default()) == (ONE, ONE), (running(), default())
    target.succeed(f"journalctl -b -o cat | grep -F 'Undo of the brokered deployment {asked}' > /dev/null")

with subtest("T9 an older system without the module isn't stopped, but the lock stays"):
    target.succeed(
        f"nix --extra-experimental-features nix-command copy --no-recursive --no-check-sigs --from {CACHE}"
        f" {' '.join(sorted(paths['bare'] - paths['base']))}",
    )
    code, owned = owner_begin()
    assert code == 0, owned
    target.succeed(f"{BARE}/bin/switch-to-configuration test")
    assert running() == BARE, running()
    target.fail("command -v deploy-txn", f"test -e {CONFIG}")
    assert current()["id"] == owned, current()
    blocked(f"{ONE}/bin/switch-to-configuration test", "the running system has no deploy-txn")
    target.succeed(f"NIXOS_NO_CHECK=1 {ONE}/bin/switch-to-configuration test")
    assert running() == ONE, running()
    assert owner_begin()[0] == 75
    target.succeed(f"deploy-txn end --failed {owned}")
    nothing_left()
