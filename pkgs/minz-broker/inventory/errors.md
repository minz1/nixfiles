# Error and event inventory

## Sentinels

`broker.status` maps every broker sentinel to one HTTP status; TestEverySentinelHasOneStatus compares it with this table.
A `canon` or `systemd` error has no status of its own: in a request body it is wrapped in `broker.errBody`, in stored
data in `broker.errAltered`, and in the configuration or the sockets it stops the start.

| Sentinel | Status | Meaning |
|---|---|---|
| `broker.errAltered` | 403 | stored request doesn't match its digest |
| `broker.errAssertion` | 403 | passkey response refused |
| `broker.errBody` | 400 | JSON body isn't exactly what the endpoint takes |
| `broker.errBusy` | 503 | 256 sign-ins are in progress |
| `broker.errCeremony` | 403 | ceremony unknown, used, replaced, expired or for something else |
| `broker.errConflict` | 409 | the request changed between reading and writing, or between approval and run |
| `broker.errCounter` | 403 | signature counter didn't increase |
| `broker.errDenied` | 403 | a target host is never allowed |
| `broker.errFrozen` | 409 | requester is frozen |
| `broker.errNoCertificate` | 500 | no valid certificate; only a TLS handshake sees it |
| `broker.errNoPasskey` | 409 | no passkey is pinned |
| `broker.errNoSession` | 401 | no valid session; pages redirect to the sign-in |
| `broker.errNotFound` | 404 | no such request, agent or action |
| `broker.errNotFrozen` | 409 | nothing to unfreeze |
| `broker.errNotPending` | 409 | request is already decided |
| `broker.errOpen` | 409 | requester has an open request |
| `broker.errQueueFull` | 500 | notification dropped; only logged |
| `broker.errReason` | 400 | reason too long or not printable |
| `broker.errRowCount` | 500 | a write that must change one row didn't: a bug, never a lost race |
| `broker.errSignIn` | 403 | sign-in refused |
| `broker.errStale` | 409 | the page showed another digest |
| `broker.errStopping` | 500 | notification not sent because of the shutdown; only logged |
| `canon.ErrDepth` | none | nesting deeper than 32 |
| `canon.ErrDuplicateKey` | none | key twice in one object |
| `canon.ErrFloat` | none | fraction, exponent or negative zero |
| `canon.ErrIntegerRange` | none | integer beyond 2^53 - 1 |
| `canon.ErrKey` | none | key isn't ASCII |
| `canon.ErrMissingField` | none | required field is absent |
| `canon.ErrNotCanonical` | none | valid, but spelled differently |
| `canon.ErrNull` | none | null |
| `canon.ErrSurrogate` | none | half a surrogate pair |
| `canon.ErrSyntax` | none | not JSON |
| `canon.ErrTrailing` | none | data after the value |
| `canon.ErrType` | none | value of another type |
| `canon.ErrUTF8` | none | not UTF-8 |
| `canon.ErrUnknownField` | none | field nobody asked for |
| `systemd.ErrSockets` | none | sockets from systemd aren't exactly the expected ones |

## Events

One JSON line each on stdout. *Audited* events are also rows of the `audit` chain, carry its hash as `chain`, and are
printed after the commit. Every name is used by a test, which TestArchitecture checks.

| Event | Audited | When |
|---|---|---|
| `started` | yes | start-up transaction committed |
| `start_failed` | no | the process ends with an error |
| `api_listener_closed` | no | the agent socket was passed, but this build has no agent API |
| `heartbeat` | no | every 5 minutes, with the newest audit hash and the certificate status |
| `background_failed` | no | sweep or heartbeat failed; it runs again at the next tick |
| `log_failed` | no | lines were lost; `failed_event` names the last one |
| `certificate_loaded` | no | a certificate passed all checks and is served |
| `certificate_rejected` | no | a certificate was refused; the old one stays |
| `http_error` | no | message of the HTTP server, or a reply that couldn't be written |
| `http_refused` | no | POST refused before its handler: origin, media type, session or CSRF |
| `internal_error` | no | anything answered with 500; the browser sees only "internal error" |
| `login_failed` | no | sign-in couldn't start or was refused |
| `session_created` | yes | sign-in finished |
| `session_ended` | yes | sign-out |
| `passkey_failed` | yes | ceremony refused; not audited when it was refused before it began |
| `passkey_printed` | yes | enrolment printed an entry |
| `notify_failed` | no | notification not delivered |
| `denied_tier` | no | request for a host that is never allowed |
| `request_created` | yes | new request |
| `request_approved` | yes | passkey accepted |
| `request_denied` | yes | denied |
| `request_expired` | yes | lifetime over, or restart |
| `request_frozen` | yes | ended by a freeze |
| `execution_refused` | yes | approved request failed its check and doesn't run |
| `request_executed` | yes | single use spent, the side effect comes next |
| `request_finished` | yes | outcome, and the reason of a failure |
| `agent_frozen` | yes | freeze |
| `agent_unfrozen` | yes | unfreeze, with the passkey's label |

## How errors travel

- `broker.failureReason` decides what a failed action may record: the text of a `broker.actionError`, a timeout, or only
  the error's type. Proof: TestActionFailureIsFinal.
- `broker.Broker.explain` hides everything that maps to 500 and logs it. Proof: TestInternalErrorsStayInTheLog.
- `broker.store.decide` keeps the expiry of old requests when the decision itself is refused. Proof:
  TestLostBetweenApprovalAndRun.
- `broker.Broker.finishCeremony` keeps the used-up ceremony and an audited `passkey_failed` when an answer is refused.
  Proof: TestRefusedApprovalLeavesTheCounterAlone.
