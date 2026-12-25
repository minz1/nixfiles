boot_all()
push(ADDED)
good = seal(manifest("one", 1))


def switched() -> str:
    asked = new_request()
    assert activate(asked, good).code == 0
    wait_state(asked, "awaiting_confirm")
    assert (running(), default()) == (ONE, BASE), (running(), default())
    return asked


def cut_while_confirming(name: str, outcome: str, booted: str) -> None:
    hold(name)
    asked = switched()
    with ThreadPoolExecutor(1) as pool:
        answer = pool.submit(order, asked, "confirm", route="-o ServerAliveInterval=2 -o ServerAliveCountMax=3")
        held(name)
        found = current()
        assert (found["id"], found["state"]) == (asked, "committing"), found
        assert (running(), default()) == (ONE, ONE), (running(), default())
        power_cut()
        assert answer.result().code != 0, answer.result()
    recovered(asked, "committing", outcome, booted)


with subtest("T11 a power cut in awaiting_confirm ends as rolled back"):
    asked = switched()
    power_cut()
    recovered(asked, "awaiting_confirm", "rolled_back", BASE)

with subtest("T11 a power cut in rolling_back ends as rolled back"):
    asked = switched()
    hold("base-test")
    target.succeed(f"systemctl start --no-block deploy-txn-rollback@{asked}.service")
    held("base-test")
    assert current()["state"] == "rolling_back", current()
    power_cut()
    recovered(asked, "rolling_back", "rolled_back", BASE, "no confirmation in time, or the deployment unit failed")

with subtest("T11 a power cut in committing, before the boot entry changes, undoes the profile"):
    cut_while_confirming("one-boot", "rolled_back", BASE)

with subtest("T11 a power cut in committing, after the boot entry changed, keeps the new system"):
    cut_while_confirming("one-installed", "committed", ONE)

with subtest("the committed release is what the next restart boots"):
    target.succeed("sync")
    power_cut()
    assert (booted(), running(), default()) == (ONE, ONE, ONE), (booted(), running(), default())
    nothing_left()
