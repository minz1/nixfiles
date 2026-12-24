# Class map

Every production file and type of `pkgs/minz-broker`, and the problem classes the design rules out. Symbols only.
`internal/archtest` compares the first column of each table with the code in both directions.

Dependencies point one way: `cmd/minz-broker` uses `internal/broker` and `internal/systemd`; `internal/broker` uses
`internal/canon`; `internal/canon` and `internal/systemd` use only the standard library.

## Modules

| File | Responsibility |
|---|---|
| `cmd/minz-broker/main.go` | flags, signals, socket activation, start and stop order |
| `internal/broker/broker.go` | construction, HTTP server, background tasks, shutdown order |
| `internal/broker/ceremony.go` | passkey ceremonies: begin, take once, check, apply; signature counters |
| `internal/broker/certificate.go` | UI certificate: load, check, swap, reload on SIGHUP |
| `internal/broker/config.go` | strict JSON configuration and every lifetime and limit |
| `internal/broker/log.go` | event names, event fields, JSON lines, lost-line reports |
| `internal/broker/notify.go` | ntfy queue, delivery, drain at shutdown |
| `internal/broker/passkeys.go` | the only user of go-webauthn: pinned keys, assertion and registration checks |
| `internal/broker/requests.go` | actions, ceiling, digest, create, deny, freeze, claim, run, finish |
| `internal/broker/session.go` | the only user of go-oidc and oauth2: sign-in, sessions, CSRF |
| `internal/broker/state.go` | request states and outcomes, and the one function that changes them |
| `internal/broker/store.go` | SQLite: pragmas, schema, start-up, transactions, audit chain |
| `internal/broker/web.go` | routes, guards, status mapping, pages, JSON replies |
| `internal/canon/encode.go` | canonical JSON encoding and domain-separated digests |
| `internal/canon/parse.go` | strict JSON parser |
| `internal/canon/unmarshal.go` | strict decoding into structs: no unknown or missing field |
| `internal/systemd/systemd.go` | inherited sockets by name, readiness notification |

## Types

| Type | What it is |
|---|---|
| `broker.Broker` | the service: owns the store, the background tasks and the handlers |
| `broker.Config` | the whole configuration file |
| `broker.TLSConfig` | paths and expected issuer of the UI certificate |
| `broker.OIDCConfig` | identity provider, client and the one allowed subject and group |
| `broker.NtfyConfig` | notification target and its credentials file |
| `broker.PasskeyConfig` | one pinned passkey, as committed in the repo and printed by enrolment |
| `broker.EventLog` | writer of JSON lines on stdout, reports lines it lost |
| `broker.lostEvents` | how many lines were lost, the last one's name and the reason |
| `broker.event` | one log or audit entry |
| `broker.eventName` | closed set of event names |
| `broker.serverLog` | `slog` handler that turns the HTTP server's messages into events |
| `broker.requestState` | closed set of request states with their successors |
| `broker.requestOutcome` | closed set of outcomes of an executed request with their successors |
| `broker.phase` | state and outcome together, the thing a transition moves |
| `broker.decision` | closed set of things a passkey can sign; part of the signed domain |
| `broker.request` | one stored request |
| `broker.action` | a built-in action: version, review text, fixed targets, code |
| `broker.actionError` | a failure text that an action declares safe to record |
| `broker.ending` | how a group of open requests ends: state, event, detail |
| `broker.agent` | a requester and its freeze |
| `broker.scanner` | a row or rows, for one scan function |
| `broker.ceremony` | one stored passkey ceremony |
| `broker.response` | who answers which ceremony for what |
| `broker.decisionFunc` | what a verified ceremony does, inside its transaction |
| `broker.passkeys` | relying party and pinned passkeys |
| `broker.passkey` | a pinned entry with its parsed credential |
| `broker.assertion` | a verified passkey response: which key, which counter |
| `broker.assertionBody` | JSON of an assertion |
| `broker.assertionResponse` | inner part of an assertion |
| `broker.registrationBody` | JSON of a registration |
| `broker.registrationResponse` | inner part of a registration |
| `broker.session` | a signed-in browser: hashed ID, subject, CSRF value |
| `broker.token` | a fresh random value and its hash |
| `broker.identityProvider` | OIDC client with a pinned CA and cached discovery |
| `broker.loginStart` | redirect and cookie of a new sign-in |
| `broker.loginReply` | what the callback brings |
| `broker.pendingLogin` | the stored half of a sign-in |
| `broker.loginResult` | session token and return path of a finished sign-in |
| `broker.certificate` | the served certificate and its checks |
| `broker.notifier` | the ntfy queue and its delivery |
| `broker.store` | database handle, process generation, clock |
| `broker.txn` | one transaction with its time and the events to log after commit |
| `broker.chained` | an event with its audit hash, waiting for the commit |
| `broker.sessionHandler` | page handler that needs a session |
| `broker.apiHandler` | JSON handler that needs a session |
| `broker.refusal` | status and text of a refused POST |
| `broker.pageData` | everything a template may show |
| `broker.requestView` | a request as a page shows it |
| `broker.agentView` | a requester as a page shows it |
| `broker.optionsBody` | JSON body that starts a ceremony |
| `broker.finishBody` | JSON body that answers a ceremony |
| `broker.enrolBody` | JSON body that finishes an enrolment |
| `broker.ceremonyReply` | JSON reply with ceremony ID and browser options |
| `canon.parser` | position in the input of the strict JSON parser |

## Problem classes ruled out

| Class | How the design rules it out | Proof |
|---|---|---|
| An action runs twice | single use is spent in `broker.txn.transition` before the side effect; `executed` never leads back | TestTransitionAllPairs, TestTwoApprovalsAtOnce, FuzzRequestMachine |
| State written behind the machine's back | one function holds the only UPDATE of state and outcome | TestArchitecture, TestGuardsFindPlantedViolations |
| Approval spent although it expired or was frozen in between | `broker.phase.spendsTheApproval` adds expiry, digest and freeze to the UPDATE; a lost race is `broker.errConflict` | TestSpendingAnApprovalIsGuarded, TestLostBetweenApprovalAndRun |
| A refusal rolls back the expiry that caused it | `broker.store.decide` expires first and refuses inside a savepoint | TestLostBetweenApprovalAndRun |
| The owner signs something other than what runs | the digest covers every field, is recomputed before each use, and is part of the challenge | TestAlteredAfterThePage, TestAlteredAfterTheOptions, TestAlteredAfterApprovalDoesNotRun |
| A signature is used for another purpose | one domain per `broker.decision`, and the ceremony row stores what it is for | TestWrongSubjectAndReplay, TestDigestSeparatesDomains |
| An old signature works after a restart or restore | the challenge holds a generation that exists only in memory | TestRestartBetweenOptionsAndApproval, TestSnapshotRestore, TestReturnedRowsDoNotBringTheChallengeBack, TestRowsOfAnotherGenerationAreRefused |
| Two readers of one JSON text disagree | one strict parser; duplicate keys, floats, null and trailing data are errors | TestRejectVectors, TestStrictBodies, FuzzParse |
| The broker acts on the control plane | `broker.checkCeiling` runs at creation and again before each use | TestCeiling, TestAlteredAfterApprovalDoesNotRun |
| A web page elsewhere acts for the owner | exact Origin, Fetch-Site, media type and a CSRF value bound to the session | TestPostGuards, TestSessionWithAnotherCSRFHashIsRefused |
| A secret reaches the log | action errors are recorded only as `broker.actionError`; internal errors never reach the browser | TestActionFailureIsFinal, TestLogHoldsNoSecrets, TestInternalErrorsStayInTheLog |
| A log line vanishes silently | a failed write is reported with the lost event's name | TestLogFailuresAreReported |
| A log line for something that was rolled back | events are printed after the commit | TestFailedTransactionLogsNothing |
| Work outlives shutdown | every goroutine belongs to the wait group in `broker.Broker.Serve` | TestReloadEndsWithServe, TestNotifierDrain, TestArchitecture |
| A wrong certificate is served | a reload checks everything first and keeps the old certificate on failure | TestCertificateChecks, TestDaemon |
| Documentation drifts from the code | the inventories are compared with the code | TestArchitecture, TestInventoriesHaveNoStaleRows |
