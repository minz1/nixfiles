{
  config,
  lib,
  topology,
  fleet,
  ...
}:

let
  criticalInstances =
    map
      (n: "${fleet.addressOf topology.services.loki.host n}:${toString topology.hostPorts.node-exporter}")
      [
        "minz-vultr-nix-0"
        "minz-pki-0"
        "minz-services-0"
      ];
  criticalRe = lib.concatStringsSep "|" criticalInstances;
  homeNixInstance = "${fleet.addressOf topology.services.loki.host "minz-home-nix-0"}:${toString topology.hostPorts.node-exporter}";
  vultrHubInstance = "${fleet.addressOf topology.services.loki.host "minz-vultr-nix-0"}:${toString topology.hostPorts.node-exporter}";
  gameInstance = "${fleet.addressOf topology.services.loki.host "minz-game-0"}:${toString topology.hostPorts.node-exporter}";
  mediaInstance = "${fleet.addressOf topology.services.loki.host "minz-media-0"}:${toString topology.hostPorts.node-exporter}";
  memoryAvailablePercent =
    selector:
    "node_memory_MemAvailable_bytes{${selector}} / node_memory_MemTotal_bytes{${selector}} * 100";
  memoryLowExpr = ''
    (${memoryAvailablePercent ''instance!="${homeNixInstance}"''})
    or (
      (${memoryAvailablePercent ''instance="${homeNixInstance}"''})
      and on (instance) (
        (1 - node_memory_SwapFree_bytes / node_memory_SwapTotal_bytes) > 0.75
        or rate(node_pressure_memory_waiting_seconds_total[5m]) > 0.1
      )
    )
  '';
  # internet names only: home.arpa and reverse/local zones are LAN noise (Ruckus AP lookups)
  nxdomainSelector = ''{job="adguard-querylog"} | json | Rcode="3" | QH=~".+\\..+" | QH!~".+\\.(home\\.arpa|in-addr\\.arpa|ip6\\.arpa|local|lan|invalid|internal)"'';
  provisioned = config.services.grafana.provision.alerting;
  inherit (config.homelab.brokerAlerts) caFingerprint brokeredHosts;
  receivers = lib.concatMap (c: c.receivers) provisioned.contactPoints.settings.contactPoints;
  legacyAuth = map (r: r.uid) (
    lib.filter (r: r.settings ? basicAuthUsername || r.settings ? basicAuthPassword) receivers
  );
  blankedPayload = map (r: r.uid) (
    lib.filter (
      r: lib.hasInfix "$" (lib.replaceStrings [ "$$" ] [ "" ] (r.settings.payload.template or ""))
    ) receivers
  );
  matchesNothing =
    expr:
    lib.any (tail: lib.hasInfix ".*(" (lib.head (builtins.split "[\"`]" tail))) (
      lib.tail (lib.splitString "(?i)" expr)
    );
  silentRules = map (r: r.uid) (
    lib.filter (
      r: lib.any (d: lib.hasPrefix "loki" d.datasourceUid && matchesNothing (d.model.expr or "")) r.data
    ) (lib.concatMap (g: g.rules) provisioned.rules.settings.groups)
  );
  nodeTargets =
    lib.concatMap (s: s.targets)
      (lib.findFirst (
        j: j.job_name == "node"
      ) null config.services.victoriametrics.prometheusConfig.scrape_configs).static_configs;

  # alert rule shape: query A -> threshold expression C -> condition = C (Grafana's current UI-exported shape)
  mkRule =
    {
      uid,
      title,
      for ? "5m",
      summary,
      noDataState ? "OK",
      severity ? "warning",
      query,
      evaluatorType,
      evaluatorParams,
    }:
    assert lib.assertMsg (
      lib.stringLength uid <= 40
    ) "alert rule uid '${uid}' is over Grafana's 40-char limit (Grafana crash-loops on it)";
    {
      inherit
        uid
        title
        for
        noDataState
        ;
      condition = "C";
      execErrState = "Error";
      annotations.summary = summary;
      labels.severity = severity;
      data = [
        (query // { refId = "A"; })
        {
          refId = "C";
          datasourceUid = "__expr__";
          model = {
            type = "threshold";
            expression = "A";
            conditions = [
              {
                evaluator = {
                  type = evaluatorType;
                  params = evaluatorParams;
                };
              }
            ];
            refId = "C";
          };
        }
      ];
    };

  mkThresholdRule =
    { expr, ... }@args:
    mkRule (
      removeAttrs args [ "expr" ]
      // {
        query = {
          datasourceUid = "victoriametrics";
          relativeTimeRange = {
            from = 600;
            to = 0;
          };
          model = {
            inherit expr;
            instant = true;
            refId = "A";
          };
        };
      }
    );

  # NB: `logql` must wrap its count_over_time(...) in `sum by (...) (...)` — Loki shards high-volume streams internally (__stream_shard__), so an unaggregated query returns one series per shard per host, and per-shard churn defeats repeat_interval.
  mkLogCountRule =
    {
      logql,
      threshold,
      datasourceUid ? "loki",
      evaluatorType ? "gt",
      from ? 600,
      ...
    }@args:
    mkRule (
      removeAttrs args [
        "logql"
        "threshold"
        "datasourceUid"
        "from"
      ]
      // {
        inherit evaluatorType;
        evaluatorParams = [ threshold ];
        query = {
          inherit datasourceUid;
          relativeTimeRange = {
            inherit from;
            to = 0;
          };
          model = {
            expr = logql;
            queryType = "instant";
            refId = "A";
          };
        };
      }
    );
  keyFilePlaces =
    if caFingerprint == null then
      "/etc/ssh/authorized_keys.d or /etc/opk"
    else
      "/etc/ssh/authorized_keys.d, /etc/ssh/broker_ca, /etc/ssh/broker_principals or /etc/opk";
in
{
  options.homelab.brokerAlerts = {
    apiAuthFailed = lib.mkEnableOption "the Grafana alert for broker API authentication failures";
    deployTxn = lib.mkEnableOption "the Grafana alert for deployments that need the owner";

    caFingerprint = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "SHA256:[A-Za-z0-9+/]{43}");
      default = null;
      description = "Fingerprint of the broker's SSH CA; setting it turns on the SSH, evidence and recovery alerts.";
    };

    brokeredHosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = fleet.withRole "brokered";
      defaultText = lib.literalExpression ''fleet.withRole "brokered"'';
      description = "Hosts whose SSH logins are compared with what the broker says it opened.";
    };
  };

  config = {
    assertions = [
      {
        assertion = lib.all (i: lib.elem i nodeTargets) criticalInstances;
        message = "alerting.nix: critical instances ${criticalRe} are not all node scrape targets";
      }
      {
        assertion = legacyAuth == [ ];
        message = "alerting.nix: receiver ${lib.concatStringsSep ", " legacyAuth} uses basicAuthUsername/basicAuthPassword, which ngalert ignores; use username/password.";
      }
      {
        assertion = blankedPayload == [ ];
        message = "alerting.nix: receiver ${lib.concatStringsSep ", " blankedPayload} has $ in payload.template, which provisioning blanks.";
      }
      {
        assertion = silentRules == [ ];
        message = "alerting.nix: rule ${lib.concatStringsSep ", " silentRules} has a LogQL (?i) regex with .*( that silently matches nothing; use .+, two |~ filters, or drop (?i).";
      }
    ];

    services.grafana.provision = {
      # alerting provisioning only interpolates $VAR from the process env, not $__file{}
      alerting.contactPoints.settings = {
        apiVersion = 1;
        # file provisioning never auto-deletes a receiver removed from `receivers` below — same as alerting.rules.settings.deleteRules
        deleteContactPoints = [
          {
            orgId = 1;
            uid = "homelab-email";
          }
        ];
        contactPoints = [
          {
            orgId = 1;
            name = "homelab-alerts";
            receivers = [
              {
                uid = "homelab-ntfy";
                type = "webhook";
                settings = {
                  # root URL, not the topic path: ntfy only parses structured JSON (title/priority/tags/click) at the root, keyed by the "topic" field below
                  url = "https://${topology.services.services-caddy.host}.internal/";
                  httpMethod = "POST";
                  # ngalert's webhook schema, not the legacy basicAuthUsername/basicAuthPassword names
                  username = "grafana";
                  password = "$NTFY_PASSWORD";
                  payload.template = ''
                    {{ coll.Dict
                      "topic" "homelab-alerts"
                      "title" (print .CommonLabels.alertname " — " .Status)
                      "message" (print (len .Alerts) " alert(s) — " .CommonAnnotations.summary)
                      "priority" (or (and (eq .Status "firing") 4) 3)
                      "tags" (coll.Slice (or (and (eq .Status "firing") "warning") "white_check_mark") (or .CommonLabels.host .CommonLabels.instance "homelab"))
                      "markdown" true
                      "click" (or (and (gt (len .Alerts) 0) (index .Alerts 0).GeneratorURL) "https://${topology.contracts.publicHosts.grafana}/alerting/list")
                      | data.ToJSON }}
                  '';
                };
              }
            ];
          }
          {
            orgId = 1;
            name = "offfleet-critical";
            receivers = [
              {
                uid = "discord-critical";
                type = "discord";
                settings = {
                  url = "$DISCORD_OPS_WEBHOOK_URL";
                  title = "{{ .CommonLabels.alertname }} — {{ .Status }}";
                  message = "{{ len .Alerts }} alert(s) — {{ .CommonAnnotations.summary }}";
                };
              }
            ];
          }
        ];
      };

      # openwrt-firewall-drops omitted: OpenWrt doesn't log firewall drops by default, no data source yet
      alerting.rules.settings = {
        apiVersion = 1;
        # file provisioning never auto-deletes orphaned rules removed from `groups` below — needs an explicit entry here or it keeps evaluating forever
        deleteRules = [
          {
            orgId = 1;
            uid = "auditd-svc-execve";
          }
          {
            orgId = 1;
            uid = "adguard-nxdomain-spike";
          }
          {
            orgId = 1;
            uid = "crowdsec-bouncer-stalled-caddy-bouncer";
          }
        ];
        groups = [
          {
            orgId = 1;
            name = "homelab";
            folder = "Homelab";
            interval = "1m";
            rules = [
              (mkThresholdRule {
                uid = "disk-persist";
                title = "Disk usage /persist high";
                expr = ''100 - (node_filesystem_avail_bytes{mountpoint="/persist"} / node_filesystem_size_bytes{mountpoint="/persist"} * 100)'';
                evaluatorType = "gt";
                evaluatorParams = [ 85 ];
                for = "30m"; # 5m default flapped on boundary crossings (seen on game-0's /persist)
                summary = "{{ $labels.instance }} /persist usage above 85%";
              })
              (mkThresholdRule {
                uid = "disk-nix";
                title = "Disk usage /nix high";
                expr = ''100 - (node_filesystem_avail_bytes{mountpoint="/nix"} / node_filesystem_size_bytes{mountpoint="/nix"} * 100)'';
                evaluatorType = "gt";
                evaluatorParams = [ 85 ];
                for = "30m";
                summary = "{{ $labels.instance }} /nix usage above 85%";
              })
              (mkThresholdRule {
                uid = "disk-root";
                title = "Disk usage / high";
                expr = ''100 - (node_filesystem_avail_bytes{mountpoint="/", fstype!="tmpfs"} / node_filesystem_size_bytes{mountpoint="/", fstype!="tmpfs"} * 100)'';
                evaluatorType = "gt";
                evaluatorParams = [ 85 ];
                for = "10m";
                summary = "{{ $labels.instance }} / usage above 85%";
              })
              (mkThresholdRule {
                uid = "node-scrape-down";
                title = "Host metrics unreachable";
                expr = ''up{job="node", instance!~"${criticalRe}"} or probe_success{job="tunnel"} or up{job="tunnel"}'';
                evaluatorType = "lt";
                evaluatorParams = [ 1 ];
                for = "10m";
                summary = "{{ $labels.job }} check of {{ $labels.instance }} failing — host down, exporter down, its TLS cert invalid, or the WireGuard tunnel dead";
              })
              (mkThresholdRule {
                uid = "node-scrape-down-critical";
                title = "Hub/PKI/services metrics unreachable";
                expr = ''up{job="node", instance=~"${criticalRe}"}'';
                evaluatorType = "lt";
                evaluatorParams = [ 1 ];
                for = "10m";
                severity = "critical";
                summary = "{{ $labels.instance }} (WireGuard hub, step-ca, or services/ntfy host) scrape failing — host down, exporter down, or its TLS cert invalid";
              })
              (mkThresholdRule {
                uid = "memory-low";
                title = "Available memory low";
                expr = memoryLowExpr;
                evaluatorType = "lt";
                evaluatorParams = [ 5 ];
                for = "15m";
                summary = "{{ $labels.instance }} has under 5% memory available (the Incus host alerts only with swap over 75% used or memory pressure over 10%)";
              })
              (mkThresholdRule {
                uid = "zfs-pool-unhealthy";
                title = "ZFS pool not online";
                # LXC guests export the host's pool too; max by collapses the duplicates
                expr = ''max by (zpool, state) (node_zfs_zpool_state{state!="online"})'';
                evaluatorType = "gt";
                evaluatorParams = [ 0 ];
                severity = "critical";
                summary = "ZFS pool {{ $labels.zpool }} is {{ $labels.state }}";
              })
              (mkThresholdRule {
                uid = "smart-disk-unhealthy";
                title = "Disk SMART health failed";
                expr = "smart_device_healthy";
                evaluatorType = "lt";
                evaluatorParams = [ 1 ];
                for = "5m";
                severity = "critical";
                summary = "{{ $labels.device }} ({{ $labels.model }}) on {{ $labels.instance }} fails its SMART health check";
              })
              (mkThresholdRule {
                uid = "smart-disk-wear-high";
                title = "Disk wear high";
                expr = "smart_device_wear_percent";
                evaluatorType = "gt";
                evaluatorParams = [ 85 ];
                for = "1h";
                severity = "warning";
                summary = "{{ $labels.device }} ({{ $labels.model }}) on {{ $labels.instance }} has used over 85% of its rated write endurance";
              })
              (mkThresholdRule {
                uid = "smart-metrics-failed";
                title = "SMART metrics scrape failing";
                expr = ''smart_metrics_scrape_success{instance="${homeNixInstance}"} * on (instance) ((time() - node_textfile_mtime_seconds{instance="${homeNixInstance}", file="/run/prometheus-node-exporter-textfile/smart.prom"}) < bool 3600)'';
                evaluatorType = "lt";
                evaluatorParams = [ 1 ];
                for = "30m";
                noDataState = "Alerting";
                severity = "warning";
                summary = "{{ $labels.instance }} SMART metrics are missing, stale (>1h), or failed to read a configured disk";
              })
              (mkThresholdRule {
                uid = "disk-decypharr-cache";
                title = "Decypharr cache volume nearly full";
                expr = ''100 - (node_filesystem_avail_bytes{mountpoint="/var/cache/decypharr"} / node_filesystem_size_bytes{mountpoint="/var/cache/decypharr"} * 100)'';
                evaluatorType = "gt";
                evaluatorParams = [ 90 ];
                for = "30m";
                summary = "{{ $labels.instance }} decypharr cache volume above 90% — eviction isn't keeping up with diskCacheSize";
              })
              (mkThresholdRule {
                uid = "disk-books";
                title = "Books volume nearly full";
                expr = ''100 - (node_filesystem_avail_bytes{mountpoint="/data/books"} / node_filesystem_size_bytes{mountpoint="/data/books"} * 100)'';
                evaluatorType = "gt";
                evaluatorParams = [ 90 ];
                for = "30m";
                summary = "{{ $labels.instance }} books volume above 90% — grow minz-media-0-books or prune the library";
              })
              (mkThresholdRule {
                uid = "disk-rustfs";
                title = "RustFS volume low on space";
                expr = ''100 - (node_filesystem_avail_bytes{job="node", instance="${vultrHubInstance}", mountpoint="/var/lib/rustfs"} / node_filesystem_size_bytes{job="node", instance="${vultrHubInstance}", mountpoint="/var/lib/rustfs"} * 100)'';
                evaluatorType = "gt";
                evaluatorParams = [ 80 ];
                for = "15m";
                severity = "critical";
                summary = "{{ $labels.instance }} RustFS volume has under 20% free — backups and tofu state writes fail when it fills; grow minz-storage-0 or prune backups";
              })
              (mkThresholdRule {
                uid = "disk-rustfs-missing";
                title = "RustFS volume not mounted";
                expr = ''up{job="node", instance="${vultrHubInstance}"} == 1 unless on (instance) (node_filesystem_size_bytes{job="node", instance="${vultrHubInstance}", mountpoint="/var/lib/rustfs"} > 0)'';
                evaluatorType = "gt";
                evaluatorParams = [ 0 ];
                for = "5m";
                severity = "critical";
                summary = "{{ $labels.instance }} /var/lib/rustfs is missing from node_exporter while the host is up — RustFS block volume may be unmounted";
              })
              (mkThresholdRule {
                uid = "game-disk-write-latency";
                title = "game-0 disk write latency high";
                expr = ''1000 * rate(node_disk_write_time_seconds_total{instance="${gameInstance}", device!~"loop.*|zram.*"}[5m]) / (rate(node_disk_writes_completed_total{instance="${gameInstance}", device!~"loop.*|zram.*"}[5m]) > 0)'';
                evaluatorType = "gt";
                evaluatorParams = [ 250 ];
                for = "5m";
                severity = "warning";
                summary = "{{ $labels.device }} on {{ $labels.instance }} average disk write latency exceeded 250 ms";
              })
              (mkThresholdRule {
                uid = "forgejo-update-available";
                title = "Forgejo update available";
                expr = "forgejo_update_available";
                evaluatorType = "gt";
                evaluatorParams = [ 0 ];
                summary = "Forgejo {{ $labels.latest }} is out and git-0 runs {{ $labels.deployed }}; use the fast track in docs/ops.md";
              })
              (mkThresholdRule {
                uid = "forgejo-security-advisory";
                title = "New Forgejo security announcement";
                expr = "time() - forgejo_security_advisory_latest_timestamp";
                evaluatorType = "lt";
                evaluatorParams = [ 604800 ];
                summary = "Forgejo posted a security announcement in the last 7 days: codeberg.org/forgejo/security-announcements/issues";
              })
              (mkThresholdRule {
                uid = "forgejo-advisory-check-stale";
                title = "Forgejo advisory check stale";
                expr = "time() - forgejo_advisory_check_last_success_timestamp_seconds";
                evaluatorType = "gt";
                evaluatorParams = [ 86400 ];
                for = "30m";
                noDataState = "Alerting";
                summary = "No successful Forgejo release and advisory check in 24h; see journalctl -u forgejo-advisory-check on obs-0";
              })
              (mkLogCountRule {
                uid = "broker-silent";
                title = "Broker heartbeat missing";
                datasourceUid = "loki-broker";
                logql = ''absent_over_time({unit="broker.service"} |= `"event":"heartbeat"` [15m])'';
                threshold = 0;
                from = 900;
                for = "0s";
                summary = "No heartbeat from the broker in 15m; check broker.service and alloy on minz-broker-0";
              })
              (mkLogCountRule {
                uid = "broker-passkey-failed";
                title = "Broker approval failed a passkey check";
                datasourceUid = "loki-broker";
                logql = ''sum by (host) (count_over_time({unit="broker.service"} |= `"event":"passkey_failed"` [10m]))'';
                threshold = 0;
                for = "0s";
                severity = "critical";
                summary = "An approval on minz-broker-0 failed its passkey check; if that was not you, freeze the agents and read the broker log";
              })
              (mkLogCountRule {
                uid = "broker-agent-frozen";
                title = "Broker froze an agent";
                datasourceUid = "loki-broker";
                logql = ''sum by (host) (count_over_time({unit="broker.service"} |= `"event":"agent_frozen"` [10m]))'';
                threshold = 0;
                for = "0s";
                severity = "warning";
                summary = "minz-broker-0 froze an agent; unfreezing needs a passkey";
              })
              (mkLogCountRule {
                uid = "broker-denied-tier";
                title = "Broker request for a denied host";
                datasourceUid = "loki-broker";
                logql = ''sum by (host) (count_over_time({unit="broker.service"} |= `"event":"denied_tier"` [10m]))'';
                threshold = 0;
                for = "0s";
                severity = "warning";
                summary = "An agent asked minz-broker-0 for a host or file that is never allowed";
              })
              (mkLogCountRule {
                uid = "broker-cert-rejected";
                title = "Broker refused its certificate";
                datasourceUid = "loki-broker";
                logql = ''sum by (host) (count_over_time({unit="broker.service"} |= `"event":"certificate_rejected"` [10m]))'';
                threshold = 0;
                for = "0s";
                severity = "warning";
                summary = "minz-broker-0 refused to load its certificate for the approval page";
              })
              (mkThresholdRule {
                uid = "broker-cert-unexpected";
                title = "Broker certificate nobody ordered";
                expr = ''broker_ct_unexpected_certificates{job="node",pushed_by=""}'';
                evaluatorType = "gt";
                evaluatorParams = [ 0 ];
                severity = "critical";
                summary = "Certificate transparency shows a certificate for ${topology.contracts.internalHosts.broker.fqdn} that minz-broker-0 did not order; see journalctl -u broker-cert-watch on obs-0";
              })
              (mkThresholdRule {
                uid = "broker-dns-changed";
                title = "Broker DNS record changed";
                expr = ''broker_dns_record_ok{job="node",pushed_by=""}'';
                evaluatorType = "lt";
                evaluatorParams = [ 1 ];
                severity = "critical";
                summary = "{{ $labels.type }} of {{ $labels.name }} is not what this repo declares; see journalctl -u broker-cert-watch on obs-0";
              })
              (mkThresholdRule {
                uid = "broker-wildcard-cert";
                title = "New wildcard certificate covers the broker";
                expr = ''time() - (broker_ct_newest_wildcard_timestamp_seconds{job="node",pushed_by=""} > 0)'';
                evaluatorType = "lt";
                evaluatorParams = [ 172800 ];
                summary = "A wildcard certificate that covers ${topology.contracts.internalHosts.broker.fqdn} was issued in the last 2 days; Cloudflare Universal SSL does this on its own, anything else is an attack";
              })
              (mkThresholdRule {
                uid = "broker-cert-watch-stale-dns";
                title = "Broker DNS record watch stale";
                expr = ''time() - broker_cert_watch_last_success_timestamp_seconds{check="dns",job="node",pushed_by=""}'';
                evaluatorType = "gt";
                evaluatorParams = [ 21600 ];
                for = "30m";
                noDataState = "Alerting";
                summary = "The broker's DNS record check has not succeeded in 6h; see journalctl -u broker-cert-watch on obs-0";
              })
              (mkThresholdRule {
                uid = "broker-cert-watch-stale-ct";
                title = "Broker certificate transparency watch stale";
                expr = ''time() - broker_cert_watch_last_success_timestamp_seconds{check="ct",job="node",pushed_by=""}'';
                evaluatorType = "gt";
                evaluatorParams = [ 21600 ];
                for = "30m";
                noDataState = "Alerting";
                summary = "The broker's certificate transparency check has not succeeded in 6h; see journalctl -u broker-cert-watch on obs-0";
              })
              (mkLogCountRule {
                uid = "oom-kill";
                title = "Kernel OOM kill";
                logql = ''sum by (host, memcg, task) (count_over_time({transport="kernel"} |= "oom-kill:" | regexp "task_memcg=(?P<memcg>[^,]+),task=(?P<task>[^,]+)" [10m]))'';
                threshold = 0;
                summary = "{{ $labels.host }}: kernel OOM-killed {{ $labels.task }} in {{ $labels.memcg }}";
              })
              (mkLogCountRule {
                uid = "crash-loop";
                title = "Service crash loop";
                logql = ''sum by (host, svc) (count_over_time({syslog_identifier="systemd"} |= "Scheduled restart job" | regexp "^(?P<svc>[^:]+): Scheduled restart" [30m]))'';
                threshold = 3;
                from = 1800;
                summary = "{{ $labels.svc }} on {{ $labels.host }} restarted more than 3 times in 30m";
              })
              (mkThresholdRule {
                uid = "service-down";
                title = "systemd service failed";
                expr = ''node_systemd_unit_state{state="failed"}'';
                evaluatorType = "gt";
                evaluatorParams = [ 0 ];
                summary = "{{ $labels.name }} failed on {{ $labels.instance }}";
              })
              (mkThresholdRule {
                uid = "fleet-health-probe-failed";
                title = "Local service health probe failed";
                expr = "homelab_health_probe_ok";
                evaluatorType = "lt";
                evaluatorParams = [ 1 ];
                for = "5m";
                summary = "{{ $labels.instance }} local health probe {{ $labels.probe }} is failing";
              })
              (mkThresholdRule {
                uid = "acme-renewal-failed";
                title = "ACME cert renewal failing";
                # activating: Restart=on-failure parks a failing renewal in auto-restart, never "failed"
                expr = ''node_systemd_unit_state{name=~"acme-.*", state=~"failed|activating"}'';
                evaluatorType = "gt";
                evaluatorParams = [ 0 ];
                for = "30m";
                summary = "{{ $labels.name }} failed on {{ $labels.instance }} — internal certs are ${toString topology.contracts.pki.certLifetimeHours}h, pki-0 may be unreachable";
              })
              (mkThresholdRule {
                uid = "agent-loop-stalled";
                title = "Agent loop stalled";
                expr = "(time() - agent_heartbeat_last_seconds - agent_heartbeat_max_age_seconds) * agent_heartbeat_armed";
                evaluatorType = "gt";
                evaluatorParams = [ 0 ];
                summary = "{{ $labels.loop }} loop of {{ $labels.user }} on {{ $labels.instance }} missed its heartbeat — crashed, stuck, held or out of quota; run `agent-heartbeat stop {{ $labels.loop }}` if it was stopped on purpose";
              })
              (mkThresholdRule {
                uid = "agent-stop-failure";
                title = "Agent session stopped on an API error";
                expr = ''time() - agent_hook_event_last_seconds{event="stop_failure"}'';
                evaluatorType = "lt";
                evaluatorParams = [ 1800 ];
                for = "0s";
                summary = "Claude Code session of {{ $labels.user }} on {{ $labels.instance }} ended a turn on an API error (usage or rate limit, or outage)";
              })
              (mkThresholdRule {
                uid = "agent-permission-wait";
                title = "Unattended agent waiting on a permission prompt";
                expr = ''(time() - agent_hook_event_last_seconds{event="permission_prompt"}) and on (instance, user) (max by (instance, user) (agent_heartbeat_armed) == 1)'';
                evaluatorType = "lt";
                evaluatorParams = [ 1800 ];
                for = "0s";
                summary = "Claude Code session of {{ $labels.user }} on {{ $labels.instance }} is waiting on a permission prompt while an agent loop is armed";
              })
              (mkThresholdRule {
                uid = "public-cert-expiry";
                title = "Public certificate expiring soon";
                expr = "probe_ssl_earliest_cert_expiry - time()";
                evaluatorType = "lt";
                evaluatorParams = [ (14 * 24 * 60 * 60) ]; # 14 days, seconds
                for = "1h";
                summary = "{{ $labels.instance }} certificate expires in under 14 days";
              })
              (mkThresholdRule {
                uid = "public-endpoint-down";
                title = "Public endpoint down";
                expr = ''probe_success{job=~"blackbox|blackbox-ssh"}'';
                evaluatorType = "lt";
                evaluatorParams = [ 1 ];
                summary = "{{ $labels.instance }} failed its blackbox probe";
              })
              (mkThresholdRule {
                uid = "crowdsec-down";
                title = "CrowdSec metrics missing on edge";
                expr = ''up{job=~"crowdsec|crowdsec-firewall-bouncer"}'';
                evaluatorType = "lt";
                evaluatorParams = [ 1 ];
                # no data means Alloy's push from the edge stopped, which hides everything below
                noDataState = "Alerting";
                summary = "CrowdSec {{ $labels.job }} on the edge is down or its metrics stopped arriving (no job name: the push from the edge stopped)";
              })
              # rejected pulls (bad key) aren't counted, so a stalled counter catches the 2026-10-24 failure mode
              (mkThresholdRule {
                uid = "crowdsec-stalled-caddy";
                title = "CrowdSec bouncer caddy-bouncer not pulling";
                expr = ''sum(increase(cs_lapi_bouncer_requests_total{bouncer="caddy-bouncer",route="/v1/decisions/stream"}[10m])) or vector(0)'';
                evaluatorType = "lt";
                evaluatorParams = [ 1 ];
                summary = "caddy-bouncer has made no successful decision pulls in 10 minutes";
              })
              (mkThresholdRule {
                uid = "crowdsec-stalled-firewall";
                title = "CrowdSec bouncer crowdsec-firewall-bouncer not pulling";
                expr = ''sum(increase(cs_lapi_bouncer_requests_total{bouncer="crowdsec-firewall-bouncer",route="/v1/decisions/stream"}[10m])) or vector(0)'';
                evaluatorType = "lt";
                evaluatorParams = [ 1 ];
                summary = "crowdsec-firewall-bouncer has made no successful decision pulls in 10 minutes";
              })
              (mkThresholdRule {
                uid = "tunnel-packet-loss";
                title = "WireGuard tunnel packet loss";
                expr = ''1 - avg_over_time(probe_success{job="tunnel"}[30m])'';
                evaluatorType = "gt";
                evaluatorParams = [ 0.05 ];
                for = "30m";
                summary = "{{ $labels.instance }} loses over 5% of pings across the WireGuard tunnel; toggle the tunnel (new source port); see main-plan 'attic copy stall on deploys'";
              })
              (mkThresholdRule {
                uid = "loki-error-rate";
                title = "Loki error rate spike";
                expr = ''rate(loki_request_duration_seconds_count{status_code=~"5.."}[5m])'';
                evaluatorType = "gt";
                evaluatorParams = [ 0.1 ];
                summary = "Loki 5xx rate elevated on obs-0";
              })
              (mkLogCountRule {
                uid = "decypharr-fuse-failure";
                title = "Decypharr FUSE mount failure";
                logql = ''sum by (host) (count_over_time({unit="decypharr.service"} |~ "Failed to start mount manager|FUSE handler panic" [10m])) or sum by (host) (count_over_time({unit=~"(jellyfin|sonarr|radarr).service"} |~ "(?i)transport endpoint is not connected" [10m]))'';
                threshold = 0;
                summary = "Decypharr FUSE mount failed to start, panicked, or left consumers on a dead mount";
              })
              (mkLogCountRule {
                uid = "decypharr-prune-aborted";
                title = "Decypharr prune aborted";
                logql = ''sum by (host) (count_over_time({unit="decypharr.service"} |= "prune aborted" [2h]))'';
                threshold = 0;
                summary = "decypharr's prune run aborted (fail-closed); check the reason field and GET /api/prune/status";
              })
              (mkLogCountRule {
                uid = "svc-exec-nonstore";
                title = "Service exec from outside /nix/store";
                # UID="oci"/"podman-runner" excluded: game-0's container and CI job containers have their own rootfs.
                logql = ''
                  sum by (host) (
                    count_over_time(
                      {syslog_identifier="audisp-syslog"}
                        |= "type=SYSCALL"
                        |= "key=\"svc-exec\""
                        !~ "exe=\"/nix/store/"
                        !~ "UID=\"(oci|podman-runner|unifi-oci)\""
                        !~ "exe=\"/var/lib/grafana/plugins/"
                      [10m]
                    )
                  )
                '';
                threshold = 0;
                summary = "{{ $labels.host }}: service user exec'd a binary outside /nix/store";
              })
              (mkLogCountRule {
                uid = "svc-exec-shell";
                title = "Shell/interpreter spawned by service user";
                # excluded: pg_dumpall's sh, Forgejo's bash (git hooks, sshd running forgejo serv as git), CI job containers
                logql = ''
                  sum by (host) (
                    count_over_time(
                      {syslog_identifier="audisp-syslog"}
                        |= "type=SYSCALL"
                        |= "key=\"svc-exec\""
                        |~ "comm=\"(sh|bash|dash|ash|zsh|ksh|python[0-9.]*|perl|ruby|php|node|lua[0-9.]*)\""
                        !~ "comm=\"sh\".*UID=\"postgres\""
                        !~ "comm=\"bash\".*UID=\"git\""
                        !~ "UID=\"(podman-runner|unifi-oci)\""
                      [10m]
                    )
                  )
                '';
                threshold = 0;
                summary = "{{ $labels.host }}: shell or interpreter exec'd by a service user — possible RCE follow-on";
              })
              (mkLogCountRule {
                uid = "ssh-unexpected-source";
                title = "SSH login from unexpected source";
                # SSH is WG/bridge-only plus home-nix-0's LAN break-glass; anything outside these prefixes is anomalous.
                # Public git pushes on minz-git-0 (user git, forced `forgejo serv`) are expected.
                logql = ''
                  sum by (host) (
                    count_over_time(
                      {unit="sshd.service"}
                        |= "Accepted"
                        !~ " from (10\\.8\\.0\\.|10\\.10\\.0\\.|192\\.168\\.)"
                        !~ "Accepted publickey for git from "
                      [10m]
                    )
                  )
                '';
                threshold = 0;
                summary = "{{ $labels.host }}: accepted SSH login from outside WireGuard/bridge/LAN";
              })
              (mkLogCountRule {
                uid = "ssh-lan-login";
                title = "SSH login over home LAN";
                logql = ''
                  sum by (host, src) (
                    count_over_time(
                      {unit="sshd.service"}
                        |= "Accepted"
                        |= " from 192.168."
                        | regexp " from (?P<src>[0-9.]+) "
                      [10m]
                    )
                  )
                '';
                threshold = 0;
                summary = "{{ $labels.host }}: accepted SSH login over the home LAN from {{ $labels.src }}";
              })
              (mkLogCountRule {
                uid = "ssh-password-auth";
                title = "SSH password authentication used";
                # Password auth is disabled fleet-wide; a successful one should be impossible.
                logql = ''
                  sum by (host) (
                    count_over_time(
                      {unit="sshd.service"} |= "Accepted password"
                      [10m]
                    )
                  )
                '';
                threshold = 0;
                summary = "{{ $labels.host }}: SSH password authentication succeeded";
              })
              (mkLogCountRule {
                uid = "identity-file-write";
                title = "Write to identity/sudoers/sshd config files";
                # comm="perl" excluded: NixOS's update-users-groups.pl rewrites these every deploy.
                logql = ''
                  sum by (host) (
                    count_over_time(
                      {syslog_identifier="audisp-syslog"}
                        |= "type=SYSCALL"
                        |~ "key=\"(identity|sshd|sudoers)\""
                        !~ "comm=\"perl\""
                      [10m]
                    )
                  )
                '';
                threshold = 0;
                summary = "{{ $labels.host }}: write to /etc/passwd, shadow, group, sudoers, or sshd_config outside a deploy";
              })
              (mkLogCountRule {
                uid = "ssh-keys-file-write";
                title = "Write to SSH authorized_keys or opkssh config";
                logql = ''
                  sum by (host) (
                    count_over_time(
                      {syslog_identifier="audisp-syslog"}
                        |= "type=SYSCALL"
                        |= "key=\"ssh-keys\""
                        !~ "comm=\"perl\""
                      [10m]
                    )
                  )
                '';
                threshold = 0;
                summary = "{{ $labels.host }}: write to ${keyFilePlaces} outside a deploy";
              })
              (mkThresholdRule {
                uid = "key-file-drift";
                title = "SSH key file differs from the config";
                expr = ''min by (instance, path) (homelab_key_file_ok{job="node",pushed_by="",instance="${mediaInstance}"} * on (instance) group_left () ((time() - node_textfile_mtime_seconds{job="node",pushed_by="",instance="${mediaInstance}", file="/run/prometheus-node-exporter-textfile/drift.prom"}) < bool 1800))'';
                evaluatorType = "lt";
                evaluatorParams = [ 1 ];
                for = "15m";
                noDataState = "Alerting";
                summary = "{{ $labels.instance }}: {{ $labels.path }} was changed, added or removed outside a deploy, or drift-metrics has not run for 30m";
              })
              (mkLogCountRule {
                uid = "unexpected-systemd-run";
                title = "Unexpected systemd-run execution";
                logql = ''
                  sum by (host) (
                    count_over_time(
                      {syslog_identifier="audisp-syslog"}
                        |= "type=SYSCALL"
                        |= "comm=\"systemd-run\""
                        |~ "key=\"(privesc|svc-exec)\""
                        !~ "UID=\"(podman-runner|unifi-oci|oci)\""
                      [10m]
                    )
                  )
                '';
                threshold = 0;
                summary = "{{ $labels.host }}: unexpected systemd-run execution outside known container runtimes";
              })
              (mkLogCountRule {
                uid = "unexpected-nix-env";
                title = "Unexpected nix-env execution";
                logql = ''
                  sum by (host) (
                    count_over_time(
                      {syslog_identifier="audisp-syslog"}
                        |= "type=EXECVE"
                        |~ "a0=\"([^\" ]*/)?nix-env\""
                        != "/nix/var/nix/profiles/system"
                      [10m]
                    )
                  )
                '';
                threshold = 0;
                summary = "{{ $labels.host }}: nix-env executed outside the system profile";
              })
              (mkThresholdRule {
                uid = "adguard-exporter-down";
                title = "AdGuard exporter down";
                expr = ''up{job="adguard"}'';
                evaluatorType = "lt";
                evaluatorParams = [ 1 ];
                for = "10m";
                summary = "adguard-exporter on obs-0 is not being scraped";
              })
              (mkThresholdRule {
                uid = "adguard-unreachable";
                title = "AdGuard unreachable from its exporter";
                expr = "adguard_running";
                evaluatorType = "lt";
                evaluatorParams = [ 1 ];
                for = "10m";
                summary = "adguard-exporter is up but can't reach AdGuard Home on the router";
              })
              (mkLogCountRule {
                uid = "router-syslog-silent";
                title = "Router syslog stream silent";
                logql = ''sum(count_over_time({job=~"openwrt-syslog|adguard-querylog"}[30m]))'';
                threshold = 1;
                evaluatorType = "lt";
                noDataState = "Alerting";
                from = 1800;
                for = "15m";
                summary = "No router syslog lines received in 30m — check stunnel/Alloy syslog listener on home-nix-0";
              })
              (mkLogCountRule {
                uid = "adguard-querylog-silent";
                title = "AdGuard query log stream silent";
                logql = ''sum(count_over_time({job="adguard-querylog"}[30m]))'';
                threshold = 1;
                evaluatorType = "lt";
                noDataState = "Alerting";
                from = 1800;
                for = "15m";
                summary = "No AdGuard query-log lines in 30m — if router-syslog-silent also fires it is the transport, else check /etc/init.d/adguard-querylog on the router";
              })
              (mkLogCountRule {
                uid = "adguard-nxdomain-client";
                title = "LAN client hammering nonexistent domains";
                logql = "sum by (IP) (count_over_time(${nxdomainSelector} [1h]))";
                threshold = 1000;
                from = 3600;
                for = "10m";
                summary = "{{ $labels.IP }} got over 1000 NXDOMAIN answers in 1h; see its Rcode=3 names in Explore ({job=adguard-querylog})";
              })
              (mkLogCountRule {
                uid = "adguard-nxdomain-names";
                title = "LAN client looking up many nonexistent domains";
                logql = "count by (IP) (sum by (IP, QH) (count_over_time(${nxdomainSelector} [1h])))";
                threshold = 100;
                from = 3600;
                for = "10m";
                summary = "{{ $labels.IP }} looked up over 100 distinct nonexistent names in 1h (DGA-shaped); see its Rcode=3 names in Explore ({job=adguard-querylog})";
              })
              (mkThresholdRule {
                uid = "restic-backup-stale";
                title = "restic backup hasn't run recently";
                # "> 0" guard: the metric is 0 for a never-fired timer, else time()-0 reads as ~56y stale.
                expr = ''
                  (time() - node_systemd_timer_last_trigger_seconds{name=~"restic-backups-.+\\.timer"})
                    and node_systemd_timer_last_trigger_seconds{name=~"restic-backups-.+\\.timer"} > 0
                '';
                evaluatorType = "gt";
                evaluatorParams = [ 172800 ]; # 48h
                for = "1h";
                summary = "{{ $labels.name }} on {{ $labels.instance }} hasn't triggered in over 48h";
              })
              (mkLogCountRule {
                uid = "nft-drop-denied";
                title = "Incus ACL denying real traffic";
                logql = ''
                  sum by (host) (
                    count_over_time(
                      {transport="kernel"}
                        |~ "eth0-(ingress|egress) "
                        != "PROTO=ICMPv6"
                        !~ "DST=(ff[0-9a-f]{2}:|22[4-9]\\.|23[0-9]\\.|255\\.255\\.255\\.255 )"
                        !~ "RES=0x00 RST URGP="
                      [10m]
                    )
                  )
                '';
                threshold = 0;
                for = "10m";
                summary = "{{ $labels.host }} logged a non-multicast Incus ACL drop — check for a legitimate flow being denied";
              })
              (mkLogCountRule {
                uid = "game-egress-bypass";
                title = "game-0 container egress outside the allowed ranges";
                logql = ''
                  sum by (host) (
                    count_over_time(
                      {host="minz-game-0", transport="kernel"}
                        |= "oci-egress-bypass"
                        !~ "DST=(162\\.159\\.(12[89]|13[0-9]|14[0-3])\\.|150\\.171\\.(109|110)\\.)"
                      [10m]
                    )
                  )
                '';
                threshold = 0;
                for = "0s";
                summary = "{{ $labels.host }} rootless containers opened a connection outside the Discord and Microsoft ranges — see docs/ops.md known bypasses; journalctl -k | grep oci-egress-bypass on game-0";
              })
              (mkLogCountRule {
                uid = "bindery-request-stuck";
                title = "Bindery request pipeline stuck";
                logql = ''sum by (host) (count_over_time({host="minz-media-0", unit="bindery-reconcile.service"} |= "bindery-reconcile: stuck request" [2h]))'';
                threshold = 0;
                from = 7200;
                for = "10m";
                summary = "An approved book request has made no forward progress for 24h, is over 14 days old, or its records have been unreadable for 24h; see bindery-reconcile stuck request lines on media-0";
              })
              (mkLogCountRule {
                uid = "bindery-reconcile-silent";
                title = "Bindery reconciler silent";
                logql = ''sum(count_over_time({host="minz-media-0", unit="bindery-reconcile.service"} |= "bindery-reconcile: pass complete" [3h]))'';
                threshold = 1;
                evaluatorType = "lt";
                noDataState = "Alerting";
                from = 10800;
                for = "15m";
                summary = "bindery-reconcile has not finished a full pass in 3h (Bindery not ready, inventory failing, or the timer stopped)";
              })
              (mkLogCountRule {
                uid = "jellyfin-edge-5xx-spike";
                title = "Jellyfin edge 5xx or WebSocket spike";
                logql = ''sum by (host) (count_over_time({host="minz-vultr-nix-1", job="systemd-journal", unit="caddy.service"} |= "\"host\":\"jellyfin.minz1.com\"" |~ "\"status\":5[0-9]{2}" [2m]))'';
                threshold = 3;
                from = 600;
                for = "5m";
                summary = "Edge Caddy returned >3 5xx responses in 2m for jellyfin.minz1.com for 5m+ (HTTP or WebSocket /socket failures)";
              })
              (mkLogCountRule {
                uid = "jellyfin-media-probe-fail";
                title = "Jellyfin recurring ffprobe or encoder failures";
                logql = ''sum by (host) (count_over_time({host="minz-media-0", job="systemd-journal", unit="jellyfin.service"} |~ "ffprobe failed|FFmpeg exited with code" != "FFmpeg exited with code 0" != "FFmpeg exited with code 137" [1h]))'';
                threshold = 2;
                from = 3600;
                for = "10m";
                summary = "Jellyfin logged >2 ffprobe or non-zero/non-137 FFmpeg failures in 1h on minz-media-0";
              })
              (mkLogCountRule {
                uid = "jellyfin-transcode-log-silent";
                title = "Jellyfin transcode logs not reaching Loki";
                logql = ''sum by (host) (count_over_time({host="minz-media-0", job="systemd-journal", unit="jellyfin.service"} |= "TranscodeManager:" |= "/bin/ffmpeg" |= "-codec:v:0 " != "-codec:v:0 copy" [1h])) unless on (host) (sum by (host) (count_over_time({job="jellyfin-transcode"} [1h])) > 0)'';
                threshold = 0;
                from = 3600;
                for = "10m";
                summary = "Jellyfin ran transcodes on minz-media-0 in the last 1h but Loki received 0 jellyfin-transcode log lines (check Alloy ACLs/tailing)";
              })
              (mkLogCountRule {
                uid = "jellyfin-ldap-bind-fail";
                title = "Jellyfin cannot bind to LDAP";
                logql = ''sum by (host) (count_over_time({host="minz-media-0", job="systemd-journal", unit="jellyfin.service"} |= "Jellyfin.Plugin.LDAP_Auth" |~ "Failed to Connect or Bind to server|Failed to filter users with|Failed to check for admin with" !~ `(?i)Bind to server as user "?(?:cn|uid)=(?:"[^"]*"|\\.|[^,"\\])+,ou=users,` [30m]))'';
                threshold = 0;
                from = 1800;
                for = "1m";
                summary = "Jellyfin's LDAP plugin failed to connect, bind as ldap-bind or search on {{ $labels.host }}: Jellyfin and Seerr logins are failing. Check authentik's LDAP outpost, then jellyfin-reconcile";
              })
            ]
            ++ lib.optional config.homelab.brokerAlerts.apiAuthFailed (mkLogCountRule {
              uid = "broker-api-auth-failed";
              title = "Broker API authentication failures";
              datasourceUid = "loki-broker";
              logql = ''sum by (host) (count_over_time({unit="broker.service"} |= `"event":"api_auth_failed"` [10m]))'';
              threshold = 5;
              for = "0s";
              severity = "warning";
              summary = "More than 5 broker API authentication failures in 10m on {{ $labels.host }}; check the broker log";
            })
            ++ lib.optionals (caFingerprint != null) (
              import ./broker-alert-rules.nix {
                inherit (config.homelab.brokerAlerts) deployTxn;
                inherit
                  caFingerprint
                  brokeredHosts
                  lib
                  mkLogCountRule
                  topology
                  ;
              }
            );
          }
        ];
      };

      alerting.policies.settings = {
        apiVersion = 1;
        policies = [
          {
            orgId = 1;
            receiver = "homelab-alerts";
            group_by = [
              "alertname"
              "IP"
            ];
            group_wait = "30s";
            group_interval = "5m";
            repeat_interval = "4h";
            routes = [
              {
                object_matchers = [
                  [
                    "probe"
                    "="
                    "ntfy"
                  ]
                ];
                receiver = "offfleet-critical";
                repeat_interval = "1h";
                continue = false;
              }
              {
                object_matchers = [
                  [
                    "severity"
                    "="
                    "critical"
                  ]
                ];
                receiver = "offfleet-critical";
                repeat_interval = "1h";
                continue = true;
              }
              {
                object_matchers = [
                  [
                    "severity"
                    "="
                    "critical"
                  ]
                ];
                receiver = "homelab-alerts";
                repeat_interval = "1h";
              }
            ];
          }
        ];
      };
    };
  };
}
