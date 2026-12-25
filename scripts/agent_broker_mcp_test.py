import json
import tempfile
import tomllib
import unittest
from pathlib import Path

from agent_broker_mcp import install, remove

SERVER = {
    "command": "/nix/store/brokerctl/bin/brokerctl",
    "args": ["mcp"],
    "env": {"BROKER_URL": "https://minz-broker-0.internal:8443", "BROKER_CA": "/etc/ssl/internal-ca.crt"},
}

FILES = (
    ".claude.json",
    ".codex/config.toml",
    ".config/opencode/opencode.json",
    ".gemini/config/mcp_config.json",
)


class InstallTest(unittest.TestCase):
    def setUp(self):
        held = tempfile.TemporaryDirectory()
        self.addCleanup(held.cleanup)
        self.home = Path(held.name)

    def written(self, name):
        return (self.home / name).read_text()

    def put(self, name, text):
        path = self.home / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def test_writes_every_provider_config(self):
        self.assertEqual(install(SERVER, self.home), [])
        claude = json.loads(self.written(".claude.json"))["mcpServers"]["broker"]
        self.assertEqual(claude, {"type": "stdio", **SERVER})
        codex = tomllib.loads(self.written(".codex/config.toml"))["mcp_servers"]["broker"]
        self.assertEqual(codex, SERVER)
        opencode = json.loads(self.written(".config/opencode/opencode.json"))["mcp"]["broker"]
        self.assertEqual(opencode["command"], [SERVER["command"], "mcp"])
        self.assertEqual(opencode["environment"], SERVER["env"])
        self.assertEqual((opencode["type"], opencode["enabled"]), ("local", True))
        antigravity = json.loads(self.written(".gemini/config/mcp_config.json"))["mcpServers"]["broker"]
        self.assertEqual(antigravity, SERVER)
        for name in FILES:
            self.assertEqual((self.home / name).stat().st_mode & 0o777, 0o600, name)

    def test_keeps_what_is_there_and_changes_nothing_the_second_time(self):
        self.put(".claude.json", '{"projects": {"a": 1}, "mcpServers": {"kagi": {"command": "k"}}}')
        self.put(".codex/config.toml", '# kept\nmodel = "m"\n\n[mcp_servers.kagi]\ncommand = "k"\n')
        self.put(".config/opencode/opencode.json", '{"skills": [], "mcp": {"kagi": {"type": "local"}}}')
        self.assertEqual(install(SERVER, self.home), [])
        claude = json.loads(self.written(".claude.json"))
        self.assertEqual(claude["projects"], {"a": 1})
        self.assertEqual(sorted(claude["mcpServers"]), ["broker", "kagi"])
        codex = self.written(".codex/config.toml")
        self.assertIn("# kept", codex)
        self.assertEqual(tomllib.loads(codex)["model"], "m")
        self.assertEqual(sorted(tomllib.loads(codex)["mcp_servers"]), ["broker", "kagi"])
        self.assertEqual(sorted(json.loads(self.written(".config/opencode/opencode.json"))["mcp"]), ["broker", "kagi"])
        first = [self.written(name) for name in FILES]
        self.assertEqual(install(SERVER, self.home), [])
        self.assertEqual([self.written(name) for name in FILES], first)

    def test_replaces_a_stale_entry(self):
        self.assertEqual(install({**SERVER, "command": "/old"}, self.home), [])
        self.assertEqual(install(SERVER, self.home), [])
        codex = tomllib.loads(self.written(".codex/config.toml"))["mcp_servers"]["broker"]
        self.assertEqual(codex["command"], SERVER["command"])
        self.assertNotIn("/old", "".join(self.written(name) for name in FILES))

    def test_leaves_a_file_it_cannot_read_and_still_writes_the_others(self):
        broken = {
            ".claude.json": "{",
            ".codex/config.toml": "= 1",
            ".config/opencode/opencode.json": '{"mcp": 1}',
        }
        for name, text in broken.items():
            self.put(name, text)
        self.assertEqual(len(install(SERVER, self.home)), len(broken))
        for name, text in broken.items():
            self.assertEqual(self.written(name), text)
        self.assertIn("broker", json.loads(self.written(".gemini/config/mcp_config.json"))["mcpServers"])

    def test_refuses_inline_toml_mcp_servers_without_corrupting_it(self):
        inline = 'mcp_servers = { kagi = { command = "k" } }\n'
        self.put(".codex/config.toml", inline)
        failures = install(SERVER, self.home)
        self.assertEqual(len(failures), 1)
        self.assertEqual(self.written(".codex/config.toml"), inline)

    def test_remove_deletes_only_broker_and_creates_nothing(self):
        self.assertEqual(remove(self.home), [])
        for name in FILES:
            self.assertFalse((self.home / name).exists(), name)
        self.put(".claude.json", '{"mcpServers": {"kagi": {"command": "k"}}}')
        self.put(".codex/config.toml", '[mcp_servers.kagi]\ncommand = "k"\n')
        self.assertEqual(install(SERVER, self.home), [])
        self.assertEqual(remove(self.home), [])
        self.assertEqual(list(json.loads(self.written(".claude.json"))["mcpServers"]), ["kagi"])
        self.assertEqual(list(tomllib.loads(self.written(".codex/config.toml"))["mcp_servers"]), ["kagi"])
        self.assertEqual(json.loads(self.written(".config/opencode/opencode.json"))["mcp"], {})
        self.assertEqual(json.loads(self.written(".gemini/config/mcp_config.json"))["mcpServers"], {})


if __name__ == "__main__":
    unittest.main()
