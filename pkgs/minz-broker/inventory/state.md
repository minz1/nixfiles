# State inventory

Everything `minz-broker` remembers. The database is one SQLite file in the state directory. All rows of one decision are
written in one immediate transaction, on one connection.

## Tables

| Table | Writer | Lifetime | Meaning |
|---|---|---|---|
| `generations` | `broker.store.start` | for ever | one row per process start; hash of the in-memory generation |
| `recoveries` | nothing yet | reserved | an open or finished recovery after a restore |
| `agents` | `broker.store.start`, `broker.Broker.freeze`, `broker.Broker.unfreeze` | for ever | requesters and their freeze; `freeze_id` is new for every freeze |
| `manifests` | nothing yet | reserved | published releases |
| `requests` | `broker.txn.insertRequest`, `broker.txn.transition`; `notified` by `broker.notifier.handle` | for ever | requests and how they ended |
| `sessions` | `broker.Broker.createSession`, `broker.Broker.findSession`, `broker.Broker.endSession` | 15 minutes idle, 60 minutes in all, one process | signed-in browsers, by hash |
| `oidc_transactions` | `broker.Broker.beginLogin`, `broker.Broker.takeLogin` | 10 minutes, one use, one process | sign-ins in progress |
| `ceremonies` | `broker.txn.replaceCeremony`, `broker.txn.takeCeremony`, `broker.txn.dropCeremonies` | 2 minutes, one use, one process | passkey ceremonies in progress |
| `passkey_counters` | `broker.store.addCounters`, `broker.txn.useCounter` | for ever | highest signature counter per passkey |
| `certificates` | nothing yet | reserved | SSH certificates handed out |
| `pending_startup_anchor` | nothing yet | reserved | the start-up anchor that is still to be seen |
| `accepted_evidence` | nothing yet | reserved | evidence accepted when a recovery ended |
| `accepted_target_requests` | nothing yet | reserved | unknown target requests accepted when a recovery ended |
| `audit` | `broker.txn.audit` | for ever | hash chain over every decision |

A start (`broker.txn.endPreviousRun`) deletes all sessions, sign-ins and ceremonies, ends every open request as
`expired`, and turns `running` into `unknown`. Proof: TestSnapshotRestore, TestRunningBecomesUnknown, TestAuditChain,
TestCountersAndFreezeSurviveRestart.

## Request state

`broker.requestState` and `broker.requestOutcome` hold their successors; `broker.phase.allows` combines them;
`broker.txn.transition` is the only writer. The CHECK lists in the schema are the same sets.

| From | To | Caused by |
|---|---|---|
| (new) | `pending` | `broker.Broker.createRequest` |
| `pending` | `approved` | `broker.txn.approve`, with a verified passkey |
| `pending` | `denied` | `broker.Broker.deny` |
| `pending`, `approved` | `frozen` | `broker.Broker.freeze` |
| `pending`, `approved` | `expired` | `broker.txn.expireDue`, `broker.txn.endPreviousRun` |
| `approved` | `executed`, `running` | `broker.Broker.claim`, before the side effect |
| `running` | `ok`, `failed` | `broker.store.finish` |
| `running` | `rolled_back` | reserved for deploys |
| `running` | `unknown` | `broker.txn.endPreviousRun` |

- `denied`, `expired`, `frozen` and every outcome except `running` are final.
- A request that fails `broker.request.verify` after its approval stays `approved`, can't run, and expires.
- A requester has at most one open request: index `one_open_request`.
- Proof: TestTransitionAllPairs, TestEnumsMatchTheSchema, TestSpendingAnApprovalIsGuarded, FuzzRequestMachine.

## Other state machines

- **Agent**: free or frozen, by `frozen_at`. Freeze is a button, unfreeze needs a passkey over the current `freeze_id`.
  Proof: TestFrozenRequester, TestWrongSubjectAndReplay.
- **Ceremony**: exists or not. `broker.txn.takeCeremony` deletes the row whatever the answer is worth, so a failed answer
  uses it up too. A `broker.decision` has no successors: it says what the row is for and never changes.
  Proof: TestAssertionChecks, TestWrongSubjectAndReplay.
- **Sign-in**: exists or not. `broker.Broker.takeLogin` deletes the row before the code is exchanged.
  Proof: TestCallbackReplayed.

## In-memory state

| Symbol | Owner and lifetime | If it is lost |
|---|---|---|
| `broker.store.generation` | set once per process, never stored | intended: it ends every session and ceremony |
| `broker.Broker.actions` | built at start, read-only afterwards | rebuilt from code |
| `broker.certificate.current` | swapped by `broker.Broker.reloadCertificate` | loaded again at start; without one, TLS handshakes fail |
| `broker.identityProvider.provider` | set by the first successful discovery | discovered again |
| `broker.notifier.queue` | filled by `broker.notifier.enqueue`, emptied by `broker.notifier.run`, 16 places | each message left at shutdown is logged as `notify_failed` |
| `broker.EventLog.lost` | set by a failed write, cleared once reported | the count of lost lines is gone |
| `broker.EventLog.torn` | set by half a written line, cleared by the next whole one | one line may be unreadable |

Proof: TestGoodReloadReplacesTheCertificate, TestDiscoveryIsRetried, TestNotifierDrain, TestLogFailuresAreReported.

## Reserved for later phases

The schema is complete from the first version, so that a later phase needs no migration. Nothing writes these yet.

| Item | Phase |
|---|---|
| `recoveries` | 4, restore detection |
| `certificates` | 4, SSH certificates |
| `pending_startup_anchor` | 4, evidence check |
| `accepted_evidence` | 4, end of a recovery |
| `accepted_target_requests` | 4, end of a recovery |
| `manifests` | 6, deploys |
| `agents.consecutive_denials` | 3, rate limits; an unfreeze already resets it |
| `agents.consecutive_unapproved` | 3, rate limits; an unfreeze already resets it |
| `agents.cooldown_until` | 3, rate limits; an unfreeze already resets it |
| `requests.result` | 5, output of unit actions |
| `rolled_back` | 6, deploys |
| `broker.decisionResume` | 4, end of a recovery; `broker.Broker.subject` refuses it |
