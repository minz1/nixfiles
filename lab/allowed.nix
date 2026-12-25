let
  entry = side: reason: path: { inherit path reason side; };
  unit = kind: name: [
    "systemd"
    kind
    name
  ];
  service = unit "services";
  timer = unit "timers";

  everywhere =
    map (entry "production" "the lab sets the clock itself") [
      [
        "access"
        "groups"
        "systemd-timesync"
      ]
      [
        "access"
        "users"
        "systemd-timesync"
      ]
      (service "systemd-timesyncd")
    ]
    ++ [
      (entry "both" "the lab sets the clock itself" [ "timesyncd" ])
      (entry "production" "there is no Incus host to talk to" (service "incus-agent"))
      (entry "lab" "keeps the test driver's own network card unmanaged" [
        "systemd"
        "networks"
        "05-lab-eth0"
      ])
      (entry "lab" "counts connections before and after the firewall" (service "lab-tap"))
    ]
    ++ map (entry "production" "the test driver turns it off") [
      (service "logrotate")
      (service "logrotate-checkconf")
      (timer "logrotate")
    ]
    ++ map (name: entry "lab" "the test driver adds it" (service name)) [
      "backdoor"
      "qemu-guest-agent"
      "register-nix-paths"
      "serial-getty@hvc0"
      "serial-getty@ttyS0"
    ];

  perHost = {
    minz-broker-0 = [
      (entry "both" "the lab signs in with its own passkeys" [
        "brokerConfig"
        "passkeys"
      ])
      (entry "both" "the lab signs its own web certificate" [
        "brokerConfig"
        "ui_tls"
        "roots_file"
      ])
      (entry "lab" "a test can't wait five minutes" [
        "brokerConfig"
        "heartbeat_seconds"
      ])
    ]
    ++ map (entry "both" "there is no public CA to ask") [
      (service "acme-order-renew-broker.minz1.com")
      (timer "acme-renew-broker.minz1.com")
    ];
    minz-obs-0 = [
      (entry "production" "the test driver has no swap" (service "mkswap-persist-swapfile"))
      (entry "both" "production doesn't declare its data source plugins yet" [
        "grafana"
        "plugins"
      ])
    ]
    ++ map (entry "both" "no part looks at it") [
      (service "adguard-exporter")
      (service "forgejo-advisory-check")
      (service "obs-deadman")
      (service "prometheus-blackbox-exporter")
      (timer "forgejo-advisory-check")
      (timer "obs-deadman")
    ];
    minz-unifi-0 = map (name: entry "production" "containers aren't simulated" (service name)) [
      "unifi-os-server"
      "unifi-os-server-image"
    ];
  };

  fromPhase4.minz-broker-0 = [
    (entry "both" "the lab's targets have their own host keys" [
      "brokerConfig"
      "targets"
      "host_key"
    ])
  ];
in
phase: host:
everywhere ++ perHost.${host} or [ ] ++ (if phase >= 4 then fromPhase4.${host} or [ ] else [ ])
