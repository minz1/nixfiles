import json
import shlex
import time
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from datetime import timedelta
from typing import Any, NamedTuple


WAIT = timedelta(seconds=60)


class Answer(NamedTuple):
    ok: bool
    status: int
    id: str
    error: str


def labctl(node: Any, arguments: str) -> tuple[bool, Any]:
    code, out = node.execute(f"labctl {arguments}")
    return code == 0, json.loads(out) if out.strip() else {}


def owner(node: Any, arguments: str) -> Answer:
    ok, said = labctl(node, arguments)
    assert "status" in said, f"labctl {arguments} got no answer from the broker: {said}"
    return Answer(ok, said["status"], said.get("id", ""), said.get("error", ""))


def accepted(node: Any, arguments: str) -> Answer:
    answer = owner(node, arguments)
    assert answer.ok, f"labctl {arguments}: {answer}"
    return answer


def turned_down(node: Any, arguments: str, status: int, reason: str) -> Answer:
    answer = owner(node, arguments)
    print(f"labctl {arguments}: {answer}")
    assert not answer.ok, f"labctl {arguments} was accepted"
    assert answer.status == status, f"labctl {arguments}: {answer}, want {status}"
    assert reason in answer.error, f"labctl {arguments}: {answer}, want {reason!r}"
    return answer


def journal_end(node: Any, unit: str) -> str:
    node.succeed("journalctl --sync")
    shown = node.succeed(f"journalctl -u {shlex.quote(unit)} -n 0 --show-cursor -o cat")
    cursor = shown.strip().removeprefix("-- cursor: ")
    assert cursor.startswith("s="), f"{unit} has no journal yet: {shown}"
    return cursor


def events(node: Any, name: str, after: str = "") -> list[dict[str, str]]:
    since = f"--after-cursor {shlex.quote(after)}" if after else "-b"
    lines = node.succeed("journalctl --sync", f"journalctl -u broker.service -o cat {since}").splitlines()
    found = [json.loads(line) for line in lines if line.startswith("{")]
    return [event for event in found if event.get("event") == name]


def wait_event(node: Any, name: str, after: str) -> dict[str, str]:
    wanted = shlex.quote(f'"event":"{name}"')
    node.wait_until_succeeds(
        f"journalctl -u broker.service -o cat --after-cursor {shlex.quote(after)}"
        f" | grep -F -- {wanted} > /dev/null",
        timeout=WAIT,
    )
    return events(node, name, after)[-1]


def everywhere(nodes: list[Any], work: Callable[[Any], Any]) -> None:
    with ThreadPoolExecutor(len(nodes)) as pool:
        for done in [pool.submit(work, node) for node in nodes]:
            done.result()


def set_clocks(nodes: list[Any], to: float) -> None:
    start = time.monotonic()
    everywhere(nodes, lambda node: node.succeed(f"date -s @{to + time.monotonic() - start:.3f}"))


def move_clocks(nodes: list[Any], seconds: float) -> None:
    set_clocks(nodes, float(nodes[0].succeed("date +%s.%N")) + seconds)


def restart_broker(node: Any) -> None:
    node.succeed("systemctl reset-failed broker.service")
    node.succeed("systemctl restart broker.service")
    node.wait_for_unit("broker.service", timeout=WAIT)
