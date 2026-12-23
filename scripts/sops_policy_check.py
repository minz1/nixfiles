import argparse
import json
import pathlib
import re
import ssl
import sys

import yaml

DESKTOP = "minz-desktop"
OFFLINE = "offline-recovery"
OFFLINE_ONLY = ("secrets/ca.yaml",)
DESKTOP_ONLY = (
    "secrets/tofu.env",
    "secrets/incus-client.yaml",
    "secrets/shared/providers.yaml",
    "secrets/attic-push.env",
)
OTHER_KEY_TYPES = ("pgp", "kms", "gcp_kms", "azure_kv", "azure_keyvault", "hc_vault", "hc_vault_transit_uri", "hckms")
DOTENV_RECIPIENT = re.compile(r"^sops_age__list_\d+__map_recipient=(.*)$", re.MULTILINE)
DOTENV_OTHER = re.compile(r"^sops_(%s|key_groups)__" % "|".join(OTHER_KEY_TYPES), re.MULTILINE)
DOTENV_META = re.compile(
    r"^sops_(age__|lastmodified=|mac=|version=|unencrypted_suffix=|encrypted_suffix=|unencrypted_regex=|encrypted_regex=|shamir_threshold=)"
)
SOPS_ENC_VALUE = re.compile(
    r"^ENC\[AES256_GCM,data:[A-Za-z0-9+/=]*,iv:[A-Za-z0-9+/=]+,tag:[A-Za-z0-9+/=]+,type:(str|int|float|bool|bytes)\]$"
)
AGE_RECIPIENT = re.compile(r"^age1[0-9a-z]+$")


class PolicyError(Exception):
    pass


class UniqueKeyLoader(yaml.SafeLoader):
    pass


def construct_unique_mapping(loader, node, deep=False):
    mapping = {}
    for key_node, value_node in node.value:
        key = loader.construct_object(key_node, deep=deep)
        if key in mapping:
            raise PolicyError(f"has duplicate YAML key '{key}'")
        mapping[key] = loader.construct_object(value_node, deep=deep)
    return mapping


UniqueKeyLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, construct_unique_mapping)


def parse_policy(text):
    config = yaml.load(text, Loader=UniqueKeyLoader) or {}
    names = {
        event.anchor: event.value
        for event in yaml.parse(text, Loader=yaml.SafeLoader)
        if isinstance(event, yaml.ScalarEvent) and event.anchor
    }
    return names, config.get("keys") or [], config.get("creation_rules") or []


def age_list(value):
    if value is None:
        return []
    if isinstance(value, str):
        return [part.strip() for part in value.split(",") if part.strip()]
    return list(value)


def rule_recipients(rule):
    groups = rule.get("key_groups") or []
    if len(groups) > 1:
        raise PolicyError("has more than one key group")
    recipients = age_list(rule.get("age"))
    for source in [rule, *groups]:
        extra = sorted(kind for kind in OTHER_KEY_TYPES if source.get(kind))
        if extra:
            raise PolicyError("uses non-age keys: " + ", ".join(extra))
    for group in groups:
        recipients += age_list(group.get("age"))
    return recipients


def check_yaml_encrypted(value, field=""):
    if isinstance(value, dict):
        for key, item in value.items():
            if field == "" and key == "sops":
                continue
            child = f"{field}.{key}" if field else str(key)
            check_yaml_encrypted(item, child)
    elif isinstance(value, list):
        for index, item in enumerate(value):
            check_yaml_encrypted(item, f"{field}[{index}]")
    elif not (isinstance(value, str) and SOPS_ENC_VALUE.match(value)):
        raise PolicyError(f"has unencrypted value at {field or '<root>'}")


def check_dotenv_encrypted(text):
    for lineno, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or DOTENV_META.match(line):
            continue
        if "=" not in line:
            raise PolicyError(f"has unencrypted line {lineno}")
        _, value = line.split("=", 1)
        if not SOPS_ENC_VALUE.match(value):
            raise PolicyError(f"has unencrypted value at line {lineno}")


def validate_recipients(recipients):
    if not recipients or not all(isinstance(r, str) and r for r in recipients):
        raise PolicyError("is not sops-encrypted (no age recipients)")
    if not all(AGE_RECIPIENT.match(r) for r in recipients):
        raise PolicyError("has invalid age recipient entry")


def file_recipients(path):
    text = path.read_text(encoding="utf-8")
    if path.suffix == ".env":
        if DOTENV_OTHER.search(text):
            raise PolicyError("has non-age or grouped sops recipients")
        recipients = [value.strip().strip('"') for value in DOTENV_RECIPIENT.findall(text)]
        validate_recipients(recipients)
        check_dotenv_encrypted(text)
    else:
        try:
            document = yaml.load(text, Loader=UniqueKeyLoader)
        except yaml.YAMLError as error:
            raise PolicyError("is not valid YAML") from error
        metadata = document.get("sops") if isinstance(document, dict) else None
        if not isinstance(metadata, dict):
            raise PolicyError("is not sops-encrypted (no sops metadata)")
        if any(metadata.get(kind) for kind in (*OTHER_KEY_TYPES, "key_groups")):
            raise PolicyError("has non-age or grouped sops recipients")
        recipients = [entry.get("recipient") for entry in metadata.get("age") or []]
        validate_recipients(recipients)
        check_yaml_encrypted(document)
    return recipients


def check_certificate(path):
    text = path.read_text(encoding="utf-8", errors="replace").strip()
    if "PRIVATE KEY" in text:
        raise PolicyError("contains a private key")
    try:
        ssl.PEM_cert_to_DER_cert(text)
    except ValueError as error:
        raise PolicyError("is not a PEM certificate") from error


def first_rule(rules, relative):
    for index, rule in enumerate(rules):
        if re.search(rule.get("path_regex") or "", relative):
            return index
    return None


def check(root, nodes):
    problems = []
    names, declared, rules = parse_policy((root / ".sops.yaml").read_text(encoding="utf-8"))
    labels = {key: name for name, key in names.items()}

    def describe(recipients):
        return ", ".join(sorted(labels.get(key, key) for key in recipients)) or "nobody"

    desktop = names.get(DESKTOP)
    if desktop is None:
        return [f".sops.yaml: no key is anchored as {DESKTOP}"]
    offline = names.get(OFFLINE)
    if offline is None:
        return [f".sops.yaml: no key is anchored as {OFFLINE}"]
    if offline in {key for name, key in names.items() if name != OFFLINE}:
        problems.append(f".sops.yaml: {OFFLINE} must not share a key with another anchor")
    if not rules:
        return [".sops.yaml: no creation rules"]

    files = sorted(path for path in (root / "secrets").rglob("*") if not path.is_dir())
    relatives = {path.relative_to(root).as_posix(): path for path in files}
    offline_rules = {first_rule(rules, relative) for relative in OFFLINE_ONLY} - {
        first_rule(rules, relative) for relative in relatives if relative not in OFFLINE_ONLY
    }

    allowed = {}
    for index, rule in enumerate(rules):
        where = f".sops.yaml rule {rule.get('path_regex') or index}"
        try:
            recipients = rule_recipients(rule)
        except PolicyError as error:
            problems.append(f"{where} {error}")
            continue
        allowed[index] = sorted(recipients)
        if desktop not in recipients and index not in offline_rules:
            problems.append(f"{where} does not include {DESKTOP}")
        for key in recipients:
            if key not in declared:
                problems.append(f"{where} uses {key}, which is not listed under keys")

    def exact(relative):
        if relative in OFFLINE_ONLY:
            return [offline]
        if relative in DESKTOP_ONLY:
            return [desktop]
        host = re.fullmatch(r"secrets/([^/]+)\.yaml", relative)
        if host and (host[1] in nodes or host[1] in names):
            return sorted([names.get(host[1], f"<no key anchored as {host[1]}>"), desktop])
        return None

    def check_rule(relative):
        index = first_rule(rules, relative)
        expected = exact(relative)
        if index in allowed and expected is not None and allowed[index] != expected:
            problems.append(
                f".sops.yaml: {relative} may only be readable by {describe(expected)}, its rule allows {describe(allowed[index])}"
            )
        return index

    deployed = sorted(
        name for name, node in nodes.items() if node["kind"] != "device" and node["hasConfig"]
    )
    for host in deployed:
        if first_rule(rules, f"secrets/{host}.yaml") is None:
            problems.append(f".sops.yaml: no rule matches secrets/{host}.yaml")

    if not files:
        problems.append("secrets/: no files found")
    known = {*DESKTOP_ONLY, *OFFLINE_ONLY, *(f"secrets/{host}.yaml" for host in deployed)}
    for relative in sorted(known - set(relatives)):
        check_rule(relative)

    for relative, path in relatives.items():
        try:
            if path.suffix == ".crt":
                check_certificate(path)
                continue
            actual = sorted(file_recipients(path))
        except PolicyError as error:
            problems.append(f"{relative} {error}")
            continue
        index = check_rule(relative)
        expected = exact(relative)
        if expected is not None and actual != expected:
            problems.append(
                f"{relative} may only be readable by {describe(expected)}, but is encrypted to {describe(actual)}"
            )
        if index is None:
            problems.append(f"{relative} matches no creation rule in .sops.yaml")
        elif index in allowed and actual != allowed[index]:
            hint = (
                "re-encrypt fresh with sops encrypt (not sops updatekeys)"
                if relative in OFFLINE_ONLY
                else "run sops updatekeys"
            )
            problems.append(
                f"{relative} is encrypted to {describe(actual)}, but its rule says {describe(allowed[index])}; {hint}"
            )
    return problems


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", type=pathlib.Path, required=True)
    parser.add_argument("--fleet-json", type=pathlib.Path, required=True)
    options = parser.parse_args(argv)
    nodes = json.loads(options.fleet_json.read_text(encoding="utf-8"))["nodes"]
    problems = check(options.root, nodes)
    for problem in problems:
        print(problem, file=sys.stderr)
    if problems:
        return 1
    print("sops policy: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
