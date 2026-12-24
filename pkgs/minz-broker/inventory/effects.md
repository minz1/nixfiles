# Effect inventory

Everything `minz-broker` does outside its own memory. It has no `exec`, no SSH and no write access to another host in
this phase.

## External effects

| Effect | Where | Guard | If the process dies in the middle |
|---|---|---|---|
| Run an action | `broker.Broker.execute` | `broker.Broker.claim` commits `executed`, `running` first, after `broker.request.verify` and `broker.checkCeiling`; 1 minute limit | outcome becomes `unknown` at the next start, never a second run |
| Commit to SQLite | `broker.store.tx` | immediate transaction, WAL, `synchronous=FULL`, one connection, not cancelled by the client | whole transaction or nothing |
| Create the schema | `broker.txn.migrate` | only at version 0; an unknown version stops the start | whole transaction or nothing |
| Print an event | `broker.EventLog.emit` | after the commit; a failed write is reported as `log_failed` | the line may be missing, the audit row isn't |
| Send a notification | `broker.notifier.send` | pinned CA, no redirects, 10 second limit, no reason and no digest in the text | request stays unnotified; the restart expires it |
| Read the provider's metadata and keys | `broker.identityProvider.discover` | pinned CA, no redirects, 10 second limit | read again |
| Exchange a sign-in code | `broker.identityProvider.exchange` | state, login cookie and PKCE; the row is deleted first | sign in again |
| Serve HTTPS | `broker.Broker.Serve` | inherited socket, TLS 1.3, own host name only, body limit, time limits | systemd keeps the socket |
| Take over sockets | `systemd.Listeners` | exact set of names, TCP only, close-on-exec | systemd keeps the sockets |
| Tell systemd | `systemd.Notify` | only when `NOTIFY_SOCKET` is set | unit restarts |
| Read certificate, key and roots | `broker.certificate.load` | everything is checked before the swap | read again at start |
| Read secrets | `broker.readSecret` | never logged; an empty file is an error | read again |

## Order at shutdown

`broker.Broker.Serve` stops taking requests, waits at most 10 seconds for open ones, then cancels the background tasks
and waits for them. The notifier logs what it didn't send. The database closes last, so no task, handler or SIGHUP can
reach it afterwards. An action that is still running when the 10 seconds are over is cut off and becomes `unknown`.

## Proof

- Action: TestApproveRunsOnce, TestTwoApprovalsAtOnce, TestRunningBecomesUnknown, TestAlteredAfterApprovalDoesNotRun.
- Database: TestFailedTransactionLogsNothing, TestNewerSchemaIsRefused, TestSnapshotRestore.
- Log: TestLogFailuresAreReported, TestLogHoldsNoSecrets.
- Notification: TestNotification, TestNotificationFailureIsNotFatal, TestFullQueueDoesNotBlock.
- Sign-in: TestCallbackReplayed, TestTokenClaims, TestDiscoveryIsRetried.
- Listener: TestListener, TestReadyWithoutNetworkOrCertificate, TestUnknownHosts.
- systemd: TestListeners, TestListenersRefuseOtherDescriptors, TestNotify, TestDaemonRefusesOtherSockets.
- Files: TestCertificateChecks, TestMissingSecretsStopTheStart.
- Shutdown: TestNotifierDrain, TestNotifierOutlivesTheServer, TestStalledClientDoesNotHoldTheShutdown, TestReloadEndsWithServe.
