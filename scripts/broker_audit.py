import hashlib
import json
import pathlib
import sys

AUDIT_DOMAIN = b"minz1.com/broker/v1/audit\0"
ENTRY_DOMAIN = b"broker-evidence/entry/v1\n"
ZERO = "0" * 64
OWNER_PREFIX = "own_"


def canonical(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), sort_keys=True).encode()


def audit_hash(row, previous):
    body = {"at": row["at"], "event": row["event"], "prev_hash": previous, "seq": row["seq"]}
    return hashlib.sha256(AUDIT_DOMAIN + canonical(body)).hexdigest()


def audit_chain(rows):
    findings = []
    previous = ZERO
    for position, row in enumerate(sorted(rows, key=lambda r: r["seq"]), start=1):
        if row["seq"] != position:
            findings.append(f"audit row {position} is missing")
            return findings
        if row["prev_hash"] != previous:
            findings.append(f"audit row {row['seq']} doesn't follow the row before it")
        if audit_hash(row, row["prev_hash"]) != row["hash"]:
            findings.append(f"audit row {row['seq']} was changed: its hash doesn't match")
        previous = row["hash"]
    return findings


def evidence_entries(text):
    findings = []
    entries = []
    previous = ""
    for line in text.split("\n")[:-1]:
        try:
            entry = json.loads(line)
            recorded = entry["entry_hash"]
            number = entry["seq"]
        except (ValueError, KeyError):
            findings.append(f"evidence entry {len(entries) + 1} can't be read")
            break
        tail = f'"entry_hash":"{recorded}"}}'
        blank = line.removesuffix(tail) + '"entry_hash":""}'
        if not line.endswith(tail) or hashlib.sha256(ENTRY_DOMAIN + blank.encode()).hexdigest() != recorded:
            findings.append(f"evidence entry {number} was changed: its hash doesn't match")
        if number != len(entries) + 1 or entry["previous_hash"] != previous:
            findings.append(f"evidence entry {number} doesn't follow the entry before it")
        previous = recorded
        entries.append(entry)
    return findings, entries


def journal_entries(text):
    decoder = json.JSONDecoder()
    position = 0
    entries = []
    while position < len(text):
        if text[position].isspace():
            position += 1
            continue
        entry, position = decoder.raw_decode(text, position)
        entries.append(entry)
    return entries


def judge(broker, evidence, journals):
    findings = audit_chain(broker["audit"])
    broken, entries = evidence_entries(evidence)
    findings += broken

    events = {row["hash"]: json.loads(row["event"]) for row in broker["audit"]}
    minted = {e["serial"]: e for e in events.values() if e["event"] == "cert_minted"}
    mints = [e for e in entries if e["kind"] == "mint" and e["provisioner"] == "broker-ssh"]

    for entry in entries:
        if entry["kind"] != "mint":
            findings.append(f"pki logged a {entry['kind']} at evidence entry {entry['seq']}")

    for entry in mints:
        serial, request = entry["serial"], entry["request_id"]
        asked = events.get(entry["chain"])
        if asked is None:
            findings.append(f"pki signed serial {serial} for {request} on a chain the broker's audit doesn't have")
        elif asked["event"] == "cert_requested" and asked.get("request_id") != request:
            findings.append(f"pki signed serial {serial} for {request}, but the chain belongs to another request")
        record = minted.get(serial)
        if record is None:
            findings.append(f"pki signed serial {serial} for {request}, which the broker never recorded")
        elif record.get("request_id") != request:
            findings.append(f"serial {serial} is {request} at pki and {record.get('request_id')} at the broker")

    signed = {e["serial"] for e in mints}
    for serial, record in minted.items():
        if serial not in signed:
            findings.append(f"the broker recorded serial {serial} for {record.get('request_id')}, which pki never logged")

    for certificate in broker["certificates"]:
        if certificate["serial"] not in minted:
            findings.append(f"certificate {certificate['serial']} has no audit row")

    known = {
        (host, request["id"]) for request in broker["requests"] for host in json.loads(request["target_hosts"])
    } | {(row["host"], row["request_id"]) for row in broker["accepted"]}
    certified = {e["request_id"] for e in mints}
    for host, journal in sorted(journals.items()):
        for entry in journal:
            request = entry["id"]
            if request.startswith(OWNER_PREFIX):
                continue
            if (host, request) not in known:
                findings.append(f"{host} holds {request}, which the broker doesn't know")
            if request not in certified:
                findings.append(f"{host} holds {request}, for which pki signed nothing")
    return findings


def main(directory):
    stage = pathlib.Path(directory)
    broker = json.loads((stage / "broker.json").read_text())
    journals = {path.name: journal_entries(path.read_text()) for path in (stage / "targets").iterdir()}
    findings = judge(broker, (stage / "evidence.jsonl").read_text(), journals)
    for finding in findings:
        print(finding)
    if findings:
        return 1
    print(f"no break: {len(broker['audit'])} audit rows, {len(journals)} target journals")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
