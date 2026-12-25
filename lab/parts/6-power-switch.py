boot_all()
push(ADDED)
good = seal(manifest("one", 1))


def interrupted(hold_there: Callable[[], None], name: str, state: str, active: str, outcome: str) -> None:
    hold_there()
    asked = new_request()
    assert activate(asked, good).code == 0
    held(name)
    found = current()
    assert (found["id"], found["state"]) == (asked, state), found
    assert (running(), default()) == (active, BASE), (running(), default())
    power_cut()
    recovered(asked, state, outcome, BASE)


with subtest("T11 a power cut in prepared ends as aborted"):
    interrupted(hold_prepared, "prepared", "prepared", BASE, "aborted")

with subtest("T11 a power cut in verifying ends as aborted"):
    interrupted(hold_verifying, "verifying", "verifying", BASE, "aborted")

with subtest("T11 a power cut in switching, before the new system starts, ends as rolled back"):
    interrupted(lambda: hold("one-test"), "one-test", "switching", BASE, "rolled_back")

with subtest("T11 a power cut in switching, after the new system started, ends as rolled back"):
    interrupted(lambda: hold("one-started"), "one-started", "switching", ONE, "rolled_back")

with subtest("the host still takes the same release after four power cuts"):
    asked = new_request()
    assert activate(asked, good).code == 0
    wait_state(asked, "awaiting_confirm")
    assert confirm(asked).code == 0
    ended(asked, "committed")
    assert (running(), default()) == (ONE, ONE), (running(), default())
