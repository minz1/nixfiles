import json
import subprocess
import sys
from typing import Any


def send(server: subprocess.Popen, message: dict[str, Any]) -> None:
    server.stdin.write(json.dumps({"jsonrpc": "2.0", **message}) + "\n")
    server.stdin.flush()


def ask(server: subprocess.Popen, number: int, method: str, params: dict[str, Any]) -> dict[str, Any]:
    send(server, {"id": number, "method": method, "params": params})
    for line in server.stdout:
        answer = json.loads(line)
        if answer.get("id") == number:
            return answer
    raise SystemExit(f"the server ended before it answered {method}")


def main() -> None:
    config, method, params = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])
    with open(config) as held:
        entry = json.load(held)["mcpServers"]["broker"]
    with subprocess.Popen(
        [entry["command"], *entry["args"]],
        env=entry["env"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        text=True,
    ) as server:
        hello = {
            "protocolVersion": "2025-06-18",
            "capabilities": {},
            "clientInfo": {"name": "lab", "version": "1"},
        }
        greeting = ask(server, 1, "initialize", hello)
        if "result" not in greeting:
            raise SystemExit(f"initialize failed: {greeting}")
        send(server, {"method": "notifications/initialized"})
        answer = ask(server, 2, method, params)
        server.stdin.close()
    print(json.dumps(answer))


main()
