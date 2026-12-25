class Alerts:
    def __init__(self, node: Any, secret: str) -> None:
        self.node = node
        self.secret = secret

    def grafana(self, path: str, body: Any = None) -> Any:
        sent = "" if body is None else f" -H 'Content-Type: application/json' -d {shlex.quote(json.dumps(body))}"
        shown = self.node.succeed(
            f"curl -sS --fail-with-body --max-time 20 -u {shlex.quote(f'admin:{self.secret}')}{sent}"
            f" {shlex.quote(f'http://127.0.0.1:3000{path}')}"
        )
        return json.loads(shown)

    def loki(self, tenant: str, query: str, start: int) -> list[str]:
        shown = self.node.succeed(
            f"curl -sS --fail-with-body --max-time 20 -G -H {shlex.quote(f'X-Scope-OrgID: {tenant}')}"
            f" --data-urlencode {shlex.quote(f'query={query}')} --data-urlencode start={start}"
            " --data-urlencode limit=1000 http://127.0.0.1:3100/loki/api/v1/query_range"
        )
        return [line for stream in json.loads(shown)["data"]["result"] for _, line in stream["values"]]

    def wait_loki(self, tenant: str, query: str, start: int) -> list[str]:
        found: list[str] = []

        def arrived(_last: bool) -> bool:
            found[:] = self.loki(tenant, query, start)
            return bool(found)

        with self.node.nested(f"waiting for {query} of {tenant}"):
            retry(arrived, timeout=WAIT)
        return found

    def matches(self, uid: str, datasource: str = "loki-broker") -> list[float]:
        rule = self.grafana(f"/api/v1/provisioning/alert-rules/{uid}")
        assert rule["uid"] == uid and not rule["isPaused"], rule
        asked = {part["datasourceUid"] for part in rule["data"]} - {"__expr__"}
        assert asked == {datasource}, f"{uid} asks {asked}, want {datasource}"
        result = self.grafana("/api/v1/eval", {"data": rule["data"], "condition": rule["condition"]})
        failed = {name: part["error"] for name, part in result["results"].items() if part.get("error")}
        assert not failed, f"{uid}: {failed}"
        frames = result["results"][rule["condition"]].get("frames") or []
        return [value for frame in frames for column in frame["data"]["values"] for value in column]

    def _shown(self, uid: str) -> dict[str, str]:
        groups = self.grafana("/api/prometheus/grafana/api/v1/rules")["data"]["groups"]
        rule = next(rule for group in groups for rule in group["rules"] if rule.get("uid") == uid)
        said = {key: str(rule.get(key)) for key in ("health", "state", "lastEvaluation", "lastError")}
        return said | {"at": self.node.succeed(f"date -d {shlex.quote(said['lastEvaluation'])} +%s").strip()}

    def move_towards(self, uid: str, seconds: int, margin: int, others: list[Any]) -> int:
        last: list[int] = []

        def evaluated(_last: bool) -> bool:
            last[:] = [int(self._shown(uid)["at"])]
            return last[0] > 0

        with self.node.nested(f"waiting for the first evaluation of {uid}"):
            retry(evaluated, timeout=WAIT)
        now = int(self.node.succeed("date +%s"))
        move_clocks([self.node, *others], seconds + (last[0] - now - seconds - margin) % 60)
        return int(self.node.succeed("date +%s"))

    def scheduled(self, uid: str, after: int, state: str) -> None:
        said: dict[str, str] = {}

        def evaluated(_last: bool) -> bool:
            said.update(self._shown(uid))
            return int(said["at"]) >= after and said["state"] == state

        with self.node.nested(f"waiting for Grafana to evaluate {uid}"):
            retry(evaluated, timeout=WAIT)
        print(f"{uid}: {said}")
        assert said["health"] == "ok", said
