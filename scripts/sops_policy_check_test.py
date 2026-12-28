import base64
import contextlib
import io
import json
import pathlib
import tempfile
import unittest

import yaml

import sops_policy_check as policy

KEYS = {
    "minz-a-0": "age1aaa",
    "minz-b-0": "age1bbb",
    "minz-desktop": "age1ddd",
    "offline-recovery": "age1pq1ooo",
}
RULES = {
    r"secrets/minz-a-0\.yaml$": ["minz-a-0", "minz-desktop"],
    r"secrets/minz-b-0\.yaml$": ["minz-b-0", "minz-desktop"],
    r"secrets/tofu\.env$": ["minz-desktop"],
    r"secrets/ca\.yaml$": ["offline-recovery"],
    r"secrets/shared/both\.yaml$": ["minz-a-0", "minz-b-0", "minz-desktop"],
}
NODES = {
    "minz-a-0": {"kind": "incus-vm", "hasConfig": True, "roles": []},
    "minz-b-0": {"kind": "vps", "hasConfig": True},
    "minz-desktop": {"kind": "device", "hasConfig": True},
    "minz-planned-0": {"kind": "incus-vm", "hasConfig": False},
}
CERT = "-----BEGIN CERTIFICATE-----\n%s\n-----END CERTIFICATE-----\n" % base64.b64encode(b"der").decode()


def policy_text(rules, keys=KEYS):
    lines = ["keys:"]
    lines += [f"  - &{name} {key}" for name, key in keys.items()]
    lines.append("creation_rules:")
    for regex, names in rules.items():
        lines += [f"  - path_regex: {regex}", "    key_groups:", "      - age:"]
        lines += [f"          - *{name}" for name in names]
    return "\n".join(lines) + "\n"


ENC_VALUE = "ENC[AES256_GCM,data:AAAA,iv:AAAA,tag:AAAA,type:str]"


def sealed_yaml(*names, **extra):
    metadata = {"age": [{"recipient": KEYS.get(name, name), "enc": "x"} for name in names], **extra}
    return json.dumps({"value": ENC_VALUE, "sops": metadata})


def sealed_env(*names):
    lines = [f"VALUE={ENC_VALUE}"]
    for index, name in enumerate(names):
        lines.append(f"sops_age__list_{index}__map_enc=x")
        lines.append(f"sops_age__list_{index}__map_recipient={KEYS.get(name, name)}")
    return "\n".join(lines) + "\n"


class PolicyFixture(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = pathlib.Path(directory.name)
        self.rules = dict(RULES)
        self.write("secrets/minz-a-0.yaml", sealed_yaml("minz-a-0", "minz-desktop"))
        self.write("secrets/minz-b-0.yaml", sealed_yaml("minz-desktop", "minz-b-0"))
        self.write("secrets/tofu.env", sealed_env("minz-desktop"))
        self.write("secrets/ca.yaml", sealed_yaml("offline-recovery"))
        self.write("secrets/shared/both.yaml", sealed_yaml("minz-a-0", "minz-b-0", "minz-desktop"))
        self.write("secrets/client.crt", CERT)

    def write(self, relative, text):
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def problems(self, nodes=NODES, text=None):
        self.write(".sops.yaml", text or policy_text(self.rules))
        return policy.check(self.root, nodes)

    def assert_problem(self, *fragments, **kwargs):
        problems = self.problems(**kwargs)
        self.assertTrue(
            any(all(fragment in problem for fragment in fragments) for problem in problems),
            f"{fragments} not in {problems}",
        )


class PolicyTest(PolicyFixture):
    def test_clean_tree(self):
        self.assertEqual(self.problems(), [])

    def test_plaintext_yaml(self):
        self.write("secrets/shared/both.yaml", "password: hunter2\n")
        self.assert_problem("secrets/shared/both.yaml", "no sops metadata")

    def test_plaintext_env(self):
        self.write("secrets/tofu.env", "PASSWORD=hunter2\n")
        self.assert_problem("secrets/tofu.env", "no age recipients")

    def test_plaintext_value_is_not_printed(self):
        self.write("secrets/shared/both.yaml", "password: [hunter2\n")
        problems = self.problems()
        self.assertTrue(problems)
        self.assertNotIn("hunter2", " ".join(problems))

    def test_partially_plaintext_yaml(self):
        doc = json.loads(sealed_yaml("minz-a-0", "minz-b-0", "minz-desktop"))
        doc["nested"] = {"leaked": "hunter2"}
        self.write("secrets/shared/both.yaml", json.dumps(doc))
        problems = self.problems()
        self.assertTrue(any("secrets/shared/both.yaml" in p and "unencrypted value at nested.leaked" in p for p in problems), problems)
        self.assertNotIn("hunter2", " ".join(problems))

    def test_partially_plaintext_env(self):
        self.write("secrets/tofu.env", "LEAKED=hunter2\n" + sealed_env("minz-desktop"))
        problems = self.problems()
        self.assertTrue(any("secrets/tofu.env" in p and "unencrypted value at line 1" in p for p in problems), problems)
        self.assertNotIn("hunter2", " ".join(problems))

    def test_fake_enc_prefix_rejected(self):
        doc = json.loads(sealed_yaml("minz-a-0", "minz-b-0", "minz-desktop"))
        doc["value"] = "ENC[hunter2"
        self.write("secrets/shared/both.yaml", json.dumps(doc))
        problems = self.problems()
        self.assertTrue(any("secrets/shared/both.yaml" in p and "unencrypted value at value" in p for p in problems), problems)
        self.assertNotIn("hunter2", " ".join(problems))
        self.write("secrets/tofu.env", "VALUE=ENC[hunter2\n" + sealed_env("minz-desktop"))
        problems = self.problems()
        self.assertTrue(any("secrets/tofu.env" in p and "unencrypted value at line 1" in p for p in problems), problems)
        self.assertNotIn("hunter2", " ".join(problems))

    def test_duplicate_yaml_key_rejected(self):
        body = (
            "value: hunter2\n"
            f"value: {ENC_VALUE}\n"
            "sops:\n"
            "  age:\n"
            "    - recipient: age1aaa\n"
            "      enc: x\n"
            "    - recipient: age1bbb\n"
            "      enc: x\n"
            "    - recipient: age1ddd\n"
            "      enc: x\n"
        )
        self.write("secrets/shared/both.yaml", body)
        problems = self.problems()
        self.assertTrue(any("secrets/shared/both.yaml" in p and "duplicate YAML key" in p for p in problems), problems)
        self.assertNotIn("hunter2", " ".join(problems))

    def test_invalid_recipient_does_not_leak_value(self):
        self.write("secrets/tofu.env", f"VALUE={ENC_VALUE}\nsops_age__list_0__map_recipient=hunter2\n")
        problems = self.problems()
        self.assertTrue(any("secrets/tofu.env" in p and "invalid age recipient" in p for p in problems), problems)
        self.assertNotIn("hunter2", " ".join(problems))

    def test_unknown_file_type_is_not_ignored(self):
        self.write("secrets/notes.txt", "hello\n")
        self.assert_problem("secrets/notes.txt", "no sops metadata")

    def test_bad_certificate(self):
        self.write("secrets/client.crt", "nope\n")
        self.assert_problem("secrets/client.crt", "not a PEM certificate")

    def test_private_key_in_certificate_file(self):
        self.write("secrets/client.crt", CERT + "-----BEGIN PRIVATE KEY-----\n")
        self.assert_problem("secrets/client.crt", "private key")

    def test_rule_without_desktop(self):
        self.rules[r"secrets/shared/both\.yaml$"] = ["minz-a-0", "minz-b-0"]
        self.assert_problem("both", "does not include minz-desktop")

    def test_rule_with_undeclared_key(self):
        text = policy_text(self.rules).replace("- *minz-b-0", "- age1zzz")
        self.assert_problem("age1zzz", "not listed under keys", text=text)

    def test_deployed_host_without_rule(self):
        del self.rules[r"secrets/minz-b-0\.yaml$"]
        self.assert_problem("no rule matches secrets/minz-b-0.yaml")

    def test_planned_host_and_device_need_no_rule(self):
        self.assertFalse([p for p in self.problems() if "planned" in p or "no rule" in p])

    def test_desktop_only_rule_with_extra_recipient(self):
        self.rules[r"secrets/tofu\.env$"] = ["minz-a-0", "minz-desktop"]
        self.assert_problem(".sops.yaml", "secrets/tofu.env", "rule allows minz-a-0, minz-desktop")

    def test_desktop_only_file_with_extra_recipient(self):
        self.write("secrets/tofu.env", sealed_env("minz-desktop", "minz-a-0"))
        self.assert_problem("secrets/tofu.env may only be readable by minz-desktop")

    def test_desktop_only_rule_and_file_agreeing_on_an_extra_recipient(self):
        self.rules[r"secrets/tofu\.env$"] = ["minz-a-0", "minz-desktop"]
        self.write("secrets/tofu.env", sealed_env("minz-a-0", "minz-desktop"))
        self.assertEqual(len(self.problems()), 2)

    def test_cache_tokens_are_desktop_only_when_present(self):
        self.rules[r"secrets/attic-push\.env$"] = ["minz-a-0", "minz-desktop"]
        self.write("secrets/attic-push.env", sealed_env("minz-a-0", "minz-desktop"))
        self.assert_problem("secrets/attic-push.env may only be readable by minz-desktop")

    def test_offline_only_file_readable_by_anyone_else(self):
        for names in (
            ["minz-desktop"],
            ["minz-desktop", "offline-recovery"],
            ["minz-a-0", "offline-recovery"],
        ):
            with self.subTest(names=names):
                self.write("secrets/ca.yaml", sealed_yaml(*names))
                self.assert_problem("secrets/ca.yaml may only be readable by offline-recovery, but is encrypted to")

    def test_offline_only_rule_allowing_anyone_else(self):
        for names in (
            ["minz-desktop"],
            ["minz-desktop", "offline-recovery"],
            ["minz-a-0", "offline-recovery"],
        ):
            with self.subTest(names=names):
                self.rules[r"secrets/ca\.yaml$"] = names
                self.assert_problem(".sops.yaml: secrets/ca.yaml may only be readable by offline-recovery, its rule allows")

    def test_offline_only_rule_and_file_agreeing_on_desktop(self):
        self.rules[r"secrets/ca\.yaml$"] = ["minz-desktop"]
        self.write("secrets/ca.yaml", sealed_yaml("minz-desktop"))
        self.assertEqual(len(self.problems()), 2)

    def test_offline_only_rule_is_checked_without_the_file(self):
        (self.root / "secrets/ca.yaml").unlink()
        self.assertEqual(self.problems(), [])
        self.rules[r"secrets/ca\.yaml$"] = ["minz-desktop", "offline-recovery"]
        self.assert_problem("secrets/ca.yaml may only be readable by offline-recovery")

    def test_other_rule_may_not_drop_desktop_for_offline_key(self):
        self.rules[r"secrets/shared/both\.yaml$"] = ["offline-recovery"]
        self.write("secrets/shared/both.yaml", sealed_yaml("offline-recovery"))
        self.assert_problem("both", "does not include minz-desktop")

    def test_offline_only_rule_may_not_cover_other_files(self):
        del self.rules[r"secrets/ca\.yaml$"]
        self.rules = {r"secrets/(ca|shared/extra)\.yaml$": ["offline-recovery"], **self.rules}
        self.assertEqual(self.problems(), [])
        self.write("secrets/shared/extra.yaml", sealed_yaml("offline-recovery"))
        self.assert_problem("extra", "does not include minz-desktop")

    def test_missing_offline_recovery_anchor(self):
        text = policy_text(self.rules).replace("&offline-recovery", "&spare").replace("*offline-recovery", "*spare")
        self.assertEqual(self.problems(text=text), [".sops.yaml: no key is anchored as offline-recovery"])

    def test_offline_key_may_be_added_to_shared_file(self):
        names = ["minz-a-0", "minz-b-0", "minz-desktop", "offline-recovery"]
        self.rules[r"secrets/shared/both\.yaml$"] = names
        self.write("secrets/shared/both.yaml", sealed_yaml(*names))
        self.assertEqual(self.problems(), [])

    def test_offline_key_may_not_alias_desktop_or_host(self):
        text = policy_text(self.rules).replace(KEYS["offline-recovery"], KEYS["minz-desktop"])
        self.write("secrets/ca.yaml", sealed_yaml("minz-desktop"))
        self.assert_problem("offline-recovery must not share a key", text=text)

    def test_ca_mismatch_does_not_suggest_updatekeys(self):
        self.write("secrets/ca.yaml", sealed_yaml("minz-desktop"))
        problems = self.problems()
        self.assertTrue(any("re-encrypt fresh with sops encrypt" in p for p in problems), problems)
        self.assertFalse(any("run sops updatekeys" in p for p in problems), problems)

    def test_host_rule_with_another_host(self):
        self.rules[r"secrets/minz-a-0\.yaml$"] = ["minz-a-0", "minz-b-0", "minz-desktop"]
        self.assert_problem(".sops.yaml", "secrets/minz-a-0.yaml may only be readable by")

    def test_host_file_with_another_host(self):
        self.write("secrets/minz-a-0.yaml", sealed_yaml("minz-a-0", "minz-b-0", "minz-desktop"))
        self.assert_problem("secrets/minz-a-0.yaml may only be readable by minz-a-0, minz-desktop")

    def test_broad_rule_before_the_host_rule(self):
        self.rules = {r"secrets/.*\.yaml$": ["minz-a-0", "minz-b-0", "minz-desktop"], **self.rules}
        self.assert_problem(".sops.yaml", "secrets/minz-b-0.yaml may only be readable by")

    def test_forgotten_updatekeys(self):
        self.write("secrets/shared/both.yaml", sealed_yaml("minz-a-0", "minz-desktop"))
        self.assert_problem("secrets/shared/both.yaml", "run sops updatekeys")

    def test_extra_recipient_on_shared_file(self):
        self.write("secrets/shared/both.yaml", sealed_yaml("minz-a-0", "minz-b-0", "minz-desktop", "age1zzz"))
        self.assert_problem("secrets/shared/both.yaml", "age1zzz", "run sops updatekeys")

    def test_file_without_rule(self):
        self.write("secrets/shared/orphan.yaml", sealed_yaml("minz-desktop"))
        self.assert_problem("secrets/shared/orphan.yaml matches no creation rule")

    def test_other_key_types(self):
        self.write("secrets/shared/both.yaml", sealed_yaml("minz-a-0", "minz-b-0", "minz-desktop", pgp=[{"fp": "x"}]))
        self.assert_problem("secrets/shared/both.yaml", "non-age")
        self.write("secrets/tofu.env", sealed_env("minz-desktop") + "sops_pgp__list_0__map_fp=x\n")
        self.assert_problem("secrets/tofu.env", "non-age")
        text = policy_text(self.rules) + "    pgp: ABCD\n"
        self.assert_problem("both", "non-age keys: pgp", text=text)

    def test_inline_age_string(self):
        text = policy_text({}).replace("creation_rules:", "") + "creation_rules:\n  - age: age1aaa, age1ddd\n"
        rule = policy.parse_policy(text)[1][0]
        self.assertEqual(policy.rule_recipients(rule), ["age1aaa", "age1ddd"])

    def test_main_exit_status(self):
        self.write("fleet.json", json.dumps({"nodes": NODES}))
        self.write(".sops.yaml", policy_text(self.rules))
        arguments = ["--root", str(self.root), "--fleet-json", str(self.root / "fleet.json")]
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(policy.main(arguments), 0)
        self.write("secrets/ca.yaml", "root_key: hunter2\n")
        errors = io.StringIO()
        with contextlib.redirect_stderr(errors):
            self.assertEqual(policy.main(arguments), 1)
        self.assertIn("secrets/ca.yaml", errors.getvalue())
        self.assertNotIn("hunter2", errors.getvalue())

    def test_key_without_an_anchor(self):
        text = policy_text(self.rules, KEYS).replace("creation_rules:", "  - age1zzz\ncreation_rules:")
        self.assert_problem("age1zzz is listed under keys without an anchor", text=text)

    def test_entry_that_is_not_an_age_recipient(self):
        for entry in ("&minz-spare-0 hello", "&minz-spare-0 [age1zzz]", "&minz-spare-0 {a: age1zzz}", '&minz-spare-0 "age1zzz\\n"', "&minz-spare-0"):
            with self.subTest(entry=entry):
                text = policy_text(self.rules, KEYS).replace("creation_rules:", f"  - {entry}\ncreation_rules:")
                self.assert_problem("is not an age recipient", text=text)

    def test_keys_that_are_not_a_list(self):
        self.assertEqual(self.problems(text="keys: &minz-a-0 age1aaa\n"), [".sops.yaml has a keys entry that is not a list"])
        self.assertEqual(self.problems(text="- a\n"), [".sops.yaml is not a mapping"])

    def test_ambiguous_yaml_is_rejected(self):
        text = policy_text(self.rules, KEYS)
        self.assert_problem("duplicate YAML key 'keys'", text=text + "keys: []\n")
        for extra in ("---\nkeys: []\n", "<<: {stores: {}}\n", "stores: &minz-desktop x\n"):
            with self.subTest(extra=extra), self.assertRaises(yaml.YAMLError):
                self.problems(text=text + extra)


if __name__ == "__main__":
    unittest.main()
