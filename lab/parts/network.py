class Knock(NamedTuple):
    node: Any
    address: str
    port: int
    source: str = ""
    user: str = "root"
    more: str = ""


class Reply(NamedTuple):
    code: int
    status: int
    connected: bool


class Evidence(NamedTuple):
    arrived: dict[tuple[str, int], int]
    passed: dict[tuple[str, int], int]
    egress: int
    cursor: str


def knock(action: list[Knock]) -> list[Reply]:
    replies: dict[int, Reply] = {}

    def send(node: Any) -> None:
        lines = []
        for index, k in enumerate(action):
            if k.node is not node:
                continue
            become = "" if k.user == "root" else f"setpriv --reuid={k.user} --regid={k.user} --clear-groups "
            source = f"--interface {k.source} " if k.source else ""
            lines.append(
                f"{become}curl -sk -o /dev/null --max-time 3 {source}{k.more}"
                f" -w '{index} %{{exitcode}} %{{http_code}} %{{time_connect}}\\n'"
                f" https://{k.address}:{k.port}/ &"
            )
        for line in node.succeed("\n".join([*lines, "wait"])).splitlines():
            number, code, status, connect = line.split()
            replies[int(number)] = Reply(int(code), int(status), float(connect) > 0)

    everywhere(list({id(k.node): k.node for k in action}.values()), send)
    return [replies[index] for index in range(len(action))]


class Watch:
    def __init__(self, node: Any) -> None:
        self.node = node

    def _seen(self, verdict: str) -> dict[tuple[str, int], int]:
        listed = json.loads(self.node.succeed(f"nft -j list set inet lab_tap {verdict}_from"))
        members = next(item["set"] for item in listed["nftables"] if "set" in item).get("elem", [])
        return {
            (member["elem"]["val"]["concat"][0], member["elem"]["val"]["concat"][1]): member["elem"]["counter"]["packets"]
            for member in members
        }

    def _egress(self) -> int:
        listed = json.loads(self.node.succeed("nft -j list chain inet broker-egress broker"))
        rules = [item["rule"]["expr"] for item in listed["nftables"] if "rule" in item]
        rejecting = [rule for rule in rules if any("reject" in part for part in rule)]
        assert len(rejecting) == 1, rejecting
        return next(part["counter"]["packets"] for part in rejecting[0] if "counter" in part)

    def evidence(self) -> Evidence:
        return Evidence(
            self._seen("arrived"), self._seen("passed"), self._egress(), journal_end(self.node, "broker.service")
        )

    def _layer(self, k: Knock, reply: Reply, before: Evidence, after: Evidence, blocked: int) -> str:
        flow = (k.source, k.port)
        arrived = after.arrived.get(flow, 0) > before.arrived.get(flow, 0)
        passed = after.passed.get(flow, 0) > before.passed.get(flow, 0)
        if k.node is self.node:
            stopped = not reply.connected and reply.code == 7 and after.egress - before.egress >= blocked
            return "egress" if stopped else "none"
        if arrived and not passed and not reply.connected and reply.code == 28:
            return "guest firewall"
        if not (passed and reply.connected):
            return "none"
        if reply.status == 0 and any(
            f"TLS handshake error from {k.source}:" in said["detail"]
            for said in events(self.node, "http_error", before.cursor)
        ):
            return "TLS"
        if reply.status in (401, 403, 404, 421) and any(
            said["source"] == k.source for said in events(self.node, "http_refused", before.cursor)
        ):
            return "authorization"
        return "none"

    def layers(self, action: list[Knock]) -> list[str]:
        before = self.evidence()
        replies = knock(action)
        after = self.evidence()
        blocked = sum(k.node is self.node for k in action)
        found = [self._layer(k, reply, before, after, blocked) for k, reply in zip(action, replies)]
        for k, reply, layer in zip(action, replies, found):
            print(f"{k.user} {k.source or k.node.name} -> {k.address}:{k.port} {k.more}: {reply}, refused by: {layer}")
        return found

    def refused(self, layer: str, action: list[Knock]) -> None:
        found = self.layers(action)
        wrong = [(k.source, k.address, k.port, got) for k, got in zip(action, found) if got != layer]
        assert action and not wrong, f"not refused by {layer}: {wrong}"

    def reaches(self, action: list[Knock]) -> None:
        before = self.evidence()
        replies = knock(action)
        after = self.evidence()
        for k, reply in zip(action, replies):
            print(f"{k.user} {k.source or k.node.name} -> {k.address}:{k.port}: {reply}")
            assert reply.connected, f"no connection from {k.source or k.node.name} to {k.address}:{k.port}: {reply}"
            if k.node is not self.node:
                flow = (k.source, k.port)
                assert after.passed.get(flow, 0) > before.passed.get(flow, 0), f"{flow} wasn't counted"
        if any(k.node is self.node for k in action):
            assert after.egress == before.egress, "broker-egress counted a connection of another user"
