CA = "https://minz-pki-0.internal:9443"
DATABASE = "/var/lib/broker/broker.db"
HEAD = "/run/broker-evidence/head.json"


def sql(node: Any, statement: str) -> str:
    query = shlex.quote(f".timeout 5000\n{statement}")
    shown = node.succeed(
        f"printf '%s\\n' {query} | setpriv --reuid=903 --regid=903 --clear-groups"
        f" {LAB['sqlite']} -bail {shlex.quote(DATABASE)}"
    )
    return str(shown).strip()


def recoveries(node: Any) -> int:
    return int(sql(node, "SELECT count(*) FROM recoveries"))


def open_recovery(node: Any) -> str:
    return sql(node, "SELECT recovery_id FROM recoveries WHERE resumed_at IS NULL")


def head(node: Any) -> list[dict[str, Any]]:
    found: list[dict[str, Any]] = json.loads(node.succeed(f"cat {HEAD}"))
    return found


def mint(node: Any, arguments: str) -> tuple[bool, Any]:
    return labctl(node, f"mint --ca-url {CA} {arguments}")


def log_end(node: Any) -> str:
    node.succeed("journalctl --sync")
    shown = str(node.succeed("journalctl -n 0 --show-cursor -o cat"))
    cursor = shown.strip().removeprefix("-- cursor: ")
    assert cursor.startswith("s="), shown
    return cursor


def logged(node: Any, cursor: str, pattern: str) -> None:
    with node.nested(f"waiting for {pattern!r} in the journal"):
        node.wait_until_succeeds(
            f"journalctl --sync && journalctl -o cat --after-cursor {shlex.quote(cursor)}"
            f" | grep -E -- {shlex.quote(pattern)} > /dev/null",
            timeout=WAIT,
        )


def wait_said(node: Any, name: str, after: str = "") -> dict[str, str]:
    found: list[dict[str, str]] = []

    def said(_last: bool) -> bool:
        found[:] = events(node, name, after)
        return bool(found)

    with node.nested(f"waiting for the broker's {name} event"):
        retry(said, timeout=WAIT)
    return found[-1]


def ssh_options(key: str, known: str) -> str:
    return (
        "-o BatchMode=yes -o StrictHostKeyChecking=yes -o IdentitiesOnly=yes -o ConnectTimeout=10"
        f" -o UserKnownHostsFile={known} -o IdentityFile={key} -o CertificateFile={key}-cert.pub"
    )
