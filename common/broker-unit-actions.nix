let
  entry = disruptive: host: unit: {
    inherit disruptive host unit;
    verbs = [
      "start"
      "restart"
    ];
  };
  quiet = host: map (entry false host);
  disruptive = host: map (entry true host);
in
quiet "minz-game-0" [
  "drift-metrics.service"
  "restic-backups-atm10ultimate-world.service"
]
++ quiet "minz-git-0" [
  "drift-metrics.service"
  "fleet-health.service"
  "restic-backups-forgejo.service"
]
++ quiet "minz-media-0" [
  "drift-metrics.service"
  "fleet-health.service"
  "restic-backups-books.service"
  "restic-backups-custom-media-meta.service"
  "restic-backups-decypharr-usenet.service"
]
++ disruptive "minz-media-0" [ "restic-backups-media-configs.service" ]
++ quiet "minz-obs-0" [
  "drift-metrics.service"
  "fleet-health.service"
]
++ quiet "minz-runner-0" [ "drift-metrics.service" ]
++ quiet "minz-services-0" [
  "drift-metrics.service"
  "fleet-health.service"
]
++ disruptive "minz-services-0" [ "restic-backups-services-state.service" ]
++ quiet "minz-unifi-0" [ "drift-metrics.service" ]
++ disruptive "minz-unifi-0" [ "restic-backups-unifi-os-data.service" ]
++ quiet "minz-vultr-nix-0" [
  "b2-mirror.service"
  "drift-metrics.service"
  "fleet-health.service"
]
++ quiet "minz-vultr-nix-1" [ "drift-metrics.service" ]
