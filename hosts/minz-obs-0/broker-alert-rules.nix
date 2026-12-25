{
  caFingerprint,
  brokeredHosts,
  deployTxn,
  lib,
  mkLogCountRule,
  topology,
}:

let
  brokerSources = [
    topology.nodes.${topology.services.broker-ui.host}.networks.incus_bridge.ip
    topology.nodes.minz-home-nix-0.networks.mgmt.ip
  ];
  brokerSourceRe = lib.concatMapStringsSep "|" lib.escapeRegex brokerSources;
  certLogin = ''{unit="sshd.service"} |= "Accepted publickey for broker-"'';

  bySerial = selector: "sum by (__tenant_id__, serial) (count_over_time(${selector} [15m]))";
  oneSideOnly = sides: "count by (serial) (${sides}) == 1";

  serialRule =
    args:
    mkLogCountRule (
      args
      // {
        threshold = 0;
        from = 900;
        for = "2m";
        severity = "critical";
      }
    );
  eventRule =
    args:
    mkLogCountRule (
      {
        datasourceUid = "loki-broker";
        threshold = 0;
        for = "0s";
        severity = "critical";
      }
      // args
    );
in
[
  (serialRule {
    uid = "broker-mint-unmatched";
    title = "SSH certificate known to only one of pki and broker";
    datasourceUid = "loki-broker-mint";
    logql = oneSideOnly (
      bySerial ''{unit=~"step-ca.service|broker.service"} | json | path="/1.0/ssh/sign" or event="cert_minted" | serial=~".+"''
    );
    summary = "SSH certificate serial {{ $labels.serial }} is in only one of the step-ca and broker logs; somebody else may hold the broker's signing key";
  })
  (eventRule {
    uid = "broker-ssh-wrong-source";
    title = "Broker SSH login from another address";
    datasourceUid = "loki";
    logql = "sum by (host) (count_over_time(${certLogin} !~ `Accepted publickey for broker-(deploy|ops) from (${brokerSourceRe}) ` [10m]))";
    summary = "{{ $labels.host }}: a broker-* login came from an address that is neither the broker nor its NAT";
  })
  (eventRule {
    uid = "broker-ca-other-user";
    title = "Broker certificate used for another user";
    datasourceUid = "loki";
    logql = "sum by (host) (count_over_time({unit=\"sshd.service\"} |= \"Accepted publickey for \" |= \"CA ED25519 ${caFingerprint}\" !~ \"Accepted publickey for broker-(deploy|ops) \" [10m]))";
    summary = "{{ $labels.host }}: a certificate from the broker's CA logged in a user that is not broker-*";
  })
  (eventRule {
    uid = "broker-ca-revoke";
    title = "Certificate revocation at step-ca";
    datasourceUid = "loki-pki";
    logql = ''sum by (path) (count_over_time({unit="step-ca.service"} | json | path=~".+revoke.*" [10m]))'';
    summary = "step-ca got a {{ $labels.path }} call; nothing in the fleet revokes on its own";
  })
  (eventRule {
    uid = "broker-recovery";
    title = "Broker is in recovery";
    logql = ''sum by (host) (count_over_time({unit="broker.service"} |~ `"event":"recovery_(started|extended)"|"detail":"(recovery|in recovery)"` [10m]))'';
    summary = "The broker's database is behind the evidence or a target, or recovery was forced; agents are frozen until someone resumes it";
  })
  (eventRule {
    uid = "broker-unanchored";
    title = "Broker has no current anchor";
    logql = ''sum by (host) (count_over_time({unit="broker.service"} |= `"event":"heartbeat"` |~ `"detail":"(unanchored|anchor_waiting)"` [10m]))'';
    for = "45m";
    severity = "warning";
    summary = "The broker's evidence check has not passed, or an anchor has waited, for 45m; check minz-pki-0 and broker.service";
  })
  (eventRule {
    uid = "broker-pki-silent";
    title = "No logs from the CA host";
    datasourceUid = "loki-pki";
    logql = ''absent_over_time({unit=~".+"} [30m])'';
    from = 1800;
    severity = "warning";
    summary = "No log line from minz-pki-0 in 30m, so certificates it signs cannot be matched";
  })
]
++ map (
  host:
  serialRule {
    uid = "broker-login-${host}";
    title = "SSH login known to only one of ${host} and broker";
    datasourceUid = "loki-login-${host}";
    logql = oneSideOnly "${bySerial "${certLogin} | regexp `ID req_[0-9a-z]+ \\(serial (?P<serial>[0-9]+)\\)`"} or ${bySerial "{unit=\"broker.service\"} |= `\"event\":\"ssh_opened\"` | json | host_extracted=\"${host}\""}";
    summary = "Serial {{ $labels.serial }} is in only one of the ${host} and broker logs: a login the broker did not open, or a missing line";
  }
) brokeredHosts
++ lib.optional deployTxn (eventRule {
  uid = "deploy-txn-needs-owner";
  title = "Brokered deployment needs the owner";
  datasourceUid = "loki";
  logql = ''sum by (host) (count_over_time({unit=~"deploy-txn.*"} |~ `"(to|error)":"needs_owner"` [10m]) or count_over_time({syslog_identifier="broker-activate"} |= `deploy-txn ended with status 69` [10m]))'';
  summary = "{{ $labels.host }}: a deployment could be neither finished nor undone, so the host refuses every other one. Run 'deploy-txn show' there, repair the host, then 'deploy-txn takeover --owner'";
})
