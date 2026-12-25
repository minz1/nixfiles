import json
import os
import sys
import tempfile
from functools import partial
from pathlib import Path
from typing import Any

import tomlkit
from tomlkit.exceptions import TOMLKitError
from tomlkit.items import InlineTable

NAME = "broker"


def claude(server: dict[str, Any]) -> dict[str, Any]:
    return {"type": "stdio", **server}


def antigravity(server: dict[str, Any]) -> dict[str, Any]:
    return dict(server)


def opencode(server: dict[str, Any]) -> dict[str, Any]:
    return {
        "type": "local",
        "command": [server["command"], *server["args"]],
        "environment": server["env"],
        "enabled": True,
    }


JSON_FILES = (
    (".claude.json", "mcpServers", claude),
    (".config/opencode/opencode.json", "mcp", opencode),
    (".gemini/config/mcp_config.json", "mcpServers", antigravity),
)
CODEX_FILE = ".codex/config.toml"


def read(path: Path) -> str:
    try:
        return path.read_text()
    except FileNotFoundError:
        return ""


def replace(path: Path, text: str) -> None:
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    handle, temporary = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    try:
        with os.fdopen(handle, "w") as held:
            held.write(text)
        os.replace(temporary, path)
    except BaseException:
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise


def merge_json(path: Path, key: str, entry: dict[str, Any]) -> None:
    text = read(path)
    document = json.loads(text) if text.strip() else {}
    if not isinstance(document, dict) or not isinstance(document.get(key, {}), dict):
        raise ValueError(f"{key} is not inside an object")
    if document.get(key, {}).get(NAME) == entry:
        return
    document.setdefault(key, {})[NAME] = entry
    replace(path, json.dumps(document, indent=2) + "\n")


def remove_json(path: Path, key: str) -> None:
    text = read(path)
    if not text.strip():
        return
    document = json.loads(text)
    if not isinstance(document, dict) or not isinstance(document.get(key, {}), dict):
        raise ValueError(f"{key} is not inside an object")
    section = document.get(key)
    if not isinstance(section, dict) or NAME not in section:
        return
    del section[NAME]
    replace(path, json.dumps(document, indent=2) + "\n")


def merge_toml(path: Path, server: dict[str, Any]) -> None:
    document = tomlkit.parse(read(path))
    if "mcp_servers" not in document:
        document["mcp_servers"] = tomlkit.table(is_super_table=True)
    servers = document["mcp_servers"]
    if not isinstance(servers, dict) or isinstance(servers, InlineTable):
        raise ValueError("mcp_servers is not a table")
    if NAME in servers and servers.unwrap().get(NAME) == server:
        return
    env = tomlkit.table()
    env.update(server["env"])
    table = tomlkit.table()
    table.update({"command": server["command"], "args": server["args"]})
    table["env"] = env
    servers[NAME] = table
    replace(path, tomlkit.dumps(document))


def remove_toml(path: Path) -> None:
    text = read(path)
    if not text.strip():
        return
    document = tomlkit.parse(text)
    if "mcp_servers" not in document:
        return
    servers = document["mcp_servers"]
    if not isinstance(servers, dict) or isinstance(servers, InlineTable):
        raise ValueError("mcp_servers is not a table")
    if NAME not in servers:
        return
    del servers[NAME]
    replace(path, tomlkit.dumps(document))


def run_all(operations: list[tuple[Path, Any]]) -> list[str]:
    failures = []
    for path, operation in operations:
        try:
            operation(Path(os.path.realpath(path)))
        except (OSError, ValueError, TOMLKitError) as error:
            failures.append(f"{path}: {error}")
    return failures


def install(server: dict[str, Any], home: Path) -> list[str]:
    operations = [
        (home / name, partial(merge_json, key=key, entry=shape(server)))
        for name, key, shape in JSON_FILES
    ]
    operations.append((home / CODEX_FILE, partial(merge_toml, server=server)))
    return run_all(operations)


def remove(home: Path) -> list[str]:
    operations = [
        (home / name, partial(remove_json, key=key))
        for name, key, _ in JSON_FILES
    ]
    operations.append((home / CODEX_FILE, remove_toml))
    return run_all(operations)


def main() -> None:
    if len(sys.argv) == 3 and sys.argv[1] == "--remove":
        failures = remove(Path(sys.argv[2]))
    else:
        server = json.loads(Path(sys.argv[1]).read_text())
        failures = install(server, Path(sys.argv[2]))
    for failure in failures:
        print(f"agent-broker-mcp: left alone, {failure}", file=sys.stderr)


if __name__ == "__main__":
    main()
