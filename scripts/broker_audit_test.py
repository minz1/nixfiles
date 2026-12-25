import copy
import hashlib
import json
import unittest

import broker_audit


def chain(events):
    rows = []
    previous = broker_audit.ZERO
    for seq, event in enumerate(events, start=1):
        row = {"seq": seq, "at": 1000 + seq, "event": json.dumps(event, separators=(",", ":"), sort_keys=True)}
        row["prev_hash"] = previous
        row["hash"] = previous = broker_audit.audit_hash(row, previous)
        rows.append(row)
    return rows


def log(statements):
    lines = []
    previous = ""
    for seq, statement in enumerate(statements, start=1):
        entry = {**statement, "seq": seq, "previous_hash": previous, "entry_hash": ""}
        blank = json.dumps(entry, separators=(",", ":"))
        entry["entry_hash"] = previous = hashlib.sha256(broker_audit.ENTRY_DOMAIN + blank.encode()).hexdigest()
        lines.append(json.dumps(entry, separators=(",", ":")) + "\n")
    return "".join(lines)


def mint(serial, request, on):
    return {"kind": "mint", "provisioner": "broker-ssh", "serial": serial, "request_id": request, "chain": on}


class JudgeTest(unittest.TestCase):
    def setUp(self):
        rows = chain(
            [
                {"event": "cert_requested", "request_id": "req_a", "host": "h"},
                {"event": "cert_minted", "request_id": "req_a", "serial": "1"},
            ]
        )
        self.broker = {
            "audit": rows,
            "requests": [{"id": "req_a", "target_hosts": '["h"]'}],
            "certificates": [{"serial": "1", "request_id": "req_a"}],
            "accepted": [],
        }
        self.statements = [mint("1", "req_a", rows[0]["hash"])]
        self.journals = {"h": [{"id": "req_a"}, {"id": "own_b"}]}

    def judge(self, broker=None, statements=None, journals=None, evidence=None):
        return broker_audit.judge(
            self.broker if broker is None else broker,
            log(self.statements if statements is None else statements) if evidence is None else evidence,
            self.journals if journals is None else journals,
        )

    def assert_found(self, needle, **changed):
        findings = self.judge(**changed)
        self.assertTrue(any(needle in f for f in findings), findings)

    def test_agreement_has_no_finding(self):
        self.assertEqual(self.judge(), [])

    def test_changed_audit_row(self):
        broker = copy.deepcopy(self.broker)
        broker["audit"][0]["event"] = broker["audit"][0]["event"].replace('"h"', '"x"')
        self.assert_found("audit row 1 was changed", broker=broker)

    def test_removed_audit_row(self):
        broker = copy.deepcopy(self.broker)
        del broker["audit"][0]
        self.assert_found("audit row 1 is missing", broker=broker)

    def test_rehashed_row_breaks_the_next(self):
        broker = copy.deepcopy(self.broker)
        row = broker["audit"][0]
        row["at"] += 1
        row["hash"] = broker_audit.audit_hash(row, row["prev_hash"])
        self.assert_found("audit row 2 doesn't follow", broker=broker)

    def test_changed_evidence(self):
        self.assert_found("evidence entry 1 was changed", evidence=log(self.statements).replace("req_a", "req_z"))

    def test_half_written_line_is_ignored(self):
        self.assertEqual(self.judge(evidence=log(self.statements) + '{"kind":'), [])

    def test_mint_nobody_recorded(self):
        extra = mint("2", "req_q", "f" * 64)
        self.assert_found("signed serial 2 for req_q on a chain", statements=self.statements + [extra])
        self.assert_found("serial 2 for req_q, which the broker never", statements=self.statements + [extra])

    def test_record_pki_never_signed(self):
        self.assert_found("serial 1 for req_a, which pki never logged", statements=[])

    def test_revocation_is_reported(self):
        revoke = {**self.statements[0], "kind": "revoke"}
        self.assert_found("pki logged a revoke", statements=self.statements + [revoke])

    def test_unknown_target_request(self):
        self.assert_found("h holds req_z, which the broker", journals={"h": [{"id": "req_z"}]})
        self.assert_found("other holds req_a, which the broker", journals={"other": [{"id": "req_a"}]})

    def test_certificate_without_audit_row(self):
        broker = copy.deepcopy(self.broker)
        broker["certificates"].append({"serial": "9", "request_id": "req_a"})
        self.assert_found("certificate 9 has no audit row", broker=broker)

    def test_concatenated_journal(self):
        self.assertEqual(broker_audit.journal_entries('{"id":"a"}{"id":"b"}\n{"id":"c"}\n'),
                         [{"id": "a"}, {"id": "b"}, {"id": "c"}])


if __name__ == "__main__":
    unittest.main()
