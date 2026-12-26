{
  description = "minz1's nixfiles";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    deploy-rs = {
      url = "github:serokell/deploy-rs";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixos-anywhere.url = "github:nix-community/nixos-anywhere";
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    impermanence = {
      url = "github:nix-community/impermanence";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    authentik-nix = {
      url = "github:nix-community/authentik-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    lanzaboote = {
      url = "github:nix-community/lanzaboote";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    quadlet-nix.url = "github:SEIAROTg/quadlet-nix";
    decypharr.url = "github:minz1/decypharr/main";
    mendarr = {
      url = "github:minz1/media-fixer";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    minz-broker = {
      url = "git+ssh://git@git.minz1.com/minz1/minz-broker.git";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    minz-broker-labctl = {
      url = "git+ssh://git@git.minz1.com/minz1/minz-broker-labctl.git";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    whitelist-sync = {
      url = "github:minz1/minecraft-whitelist-sync";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    robloxassetpreviewer = {
      url = "git+https://git.minz1.com/minz1/robloxassetpreviewer";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nix-topology = {
      url = "github:oddlama/nix-topology";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixos-wsl = {
      url = "github:nix-community/NixOS-WSL/main";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    llm-agents.url = "github:numtide/llm-agents.nix";
    rex = {
      url = "https://pkgs.superlogical.com/rex/nix/stable.tar.gz";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      deploy-rs,
      sops-nix,
      disko,
      nixos-anywhere,
      impermanence,
      authentik-nix,
      lanzaboote,
      quadlet-nix,
      decypharr,
      mendarr,
      minz-broker,
      minz-broker-labctl,
      whitelist-sync,
      robloxassetpreviewer,
      nix-topology,
      treefmt-nix,
      home-manager,
      nixos-wsl,
      llm-agents,
      rex,
    }:
    let
      system = "x86_64-linux";
      overlay = import ./pkgs;
      lib = nixpkgs.lib;
      fleet = import ./common/fleet {
        inherit lib;
        topology = import ./common/topology.nix;
        services = ./common/services.nix;
        contracts = ./common/contracts.nix;
        hostDirs = builtins.attrNames (lib.filterAttrs (_: t: t == "directory") (builtins.readDir ./hosts));
      };
      topology = {
        inherit (fleet)
          networks
          nodes
          services
          hostPorts
          contracts
          ;
      };
      fleetArgs = {
        inherit (fleet)
          addressOf
          isGuest
          withRole
          tunnelEndpoints
          fleetSourcesFor
          restrictedDevices
          ;
      };
      inherit (fleet) isGuest;

      brokerPrograms = {
        inherit (minz-broker.packages.${system})
          broker-evidence
          broker-target-tools
          brokerctl
          closure-publisher
          deploy-txn
          minz-broker
          ;
      };

      overlays = [
        overlay
        (_: _: brokerPrograms)
        nix-topology.overlays.default
      ];

      nixosNodes = nixpkgs.lib.filterAttrs (_: n: n.kind != "device") topology.nodes;

      configurableNodes = nixpkgs.lib.filterAttrs (_: n: n.hasConfig) nixosNodes;

      adminClient = nixpkgs.lib.head (fleet.withRole "admin-client");

      deployHostname = name: _: fleet.addressOf adminClient name;

      deployableNodes = nixpkgs.lib.filterAttrs (_: n: n.incus.running or true) configurableNodes;

      topologyList = nixpkgs.lib.attrValues topology.nodes;
      mgmtHubName =
        (nixpkgs.lib.findFirst (n: n.networks.mgmt.role or "" == "server") null topologyList).name or null;
      incusHostName = (nixpkgs.lib.findFirst (n: n.kind == "incus-host") null topologyList).name or null;
      binaryCacheName = topology.services.attic.host or null;

      routingDependency =
        name: node:
        if isGuest node then
          (if incusHostName != null && incusHostName != name then incusHostName else null)
        else if node.networks ? mgmt then
          (if mgmtHubName != null && mgmtHubName != name then mgmtHubName else null)
        else
          null;

      dependsOnBinaryCache =
        name:
        binaryCacheName != null && name != binaryCacheName && name != incusHostName && name != mgmtHubName;

      deployDependency =
        name: node: if dependsOnBinaryCache name then binaryCacheName else routingDependency name node;

      deployLevel =
        name:
        let
          dep = deployDependency name deployableNodes.${name};
        in
        if dep == null then 0 else 1 + deployLevel dep;

      deployLevels = nixpkgs.lib.mapAttrs (name: _: deployLevel name) deployableNodes;
      maxDeployLevel = nixpkgs.lib.foldl' nixpkgs.lib.max 0 (nixpkgs.lib.attrValues deployLevels);
      deployPhases = map (
        l: nixpkgs.lib.attrNames (nixpkgs.lib.filterAttrs (_: lvl: lvl == l) deployLevels)
      ) (nixpkgs.lib.range 0 maxDeployLevel);

      pkgs = import nixpkgs {
        inherit system;
        inherit overlays;
      };

      fleetJson = {
        inherit (fleet)
          nodes
          networks
          services
          hostPorts
          tunnelEndpoints
          contracts
          ;
        phases = deployPhases;
        addresses = lib.filterAttrs (_: a: a != null) (
          builtins.mapAttrs (name: _: fleet.addressOf adminClient name) fleet.nodes
        );
        targets = builtins.mapAttrs (
          name: node: "${node.sshUser}@${deployHostname name node}"
        ) deployableNodes;
      };

      scripts = import ./scripts {
        inherit pkgs lib fleetJson;
        deploy-rs = deployPkgs.deploy-rs.deploy-rs;
        nixos-anywhere = nixos-anywhere.packages.${system}.nixos-anywhere;
        labMarks = (import ./lab/identities.nix { inherit lib; }).banned;
      };

      deployPkgs = import nixpkgs {
        inherit system;
        overlays = [
          deploy-rs.overlays.default
          (_: super: {
            deploy-rs = super.deploy-rs // {
              inherit (pkgs) deploy-rs;
            };
          })
        ];
      };

      mkHardened = import ./modules/lib/hardening.nix { lib = nixpkgs.lib; };

      bootstrapImage = nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {
          inherit topology;
          fleet = fleetArgs;
        };
        modules = [
          ./modules/profiles/bootstrap.nix
        ];
      };

      bootstrapContainerImage = nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {
          inherit topology;
          fleet = fleetArgs;
        };
        modules = [
          ./modules/profiles/bootstrap-container.nix
        ];
      };

      hostSpecialArgs =
        name:
        let
          node = configurableNodes.${name};
        in
        {
          hostName = name;
          incusGatewayIp = topology.nodes.${incusHostName}.networks.incus_bridge.ip;
          fleet = fleetArgs;
          endpoints = fleet.endpointsFor name;
          inherit
            lanzaboote
            authentik-nix
            topology
            node
            mkHardened
            home-manager
            llm-agents
            rex
            ;
        };

      hostModules =
        name:
        let
          node = configurableNodes.${name};
          isContainer = node.kind == "incus-container";
          isVm = node.kind == "incus-vm";
          isBareMetal = node.kind == "vps" || node.kind == "incus-host";
          vmModule =
            if isVm then
              [
                disko.nixosModules.disko
                impermanence.nixosModules.impermanence
                ./modules/profiles/vm.nix
                ./modules/nixos/impermanence.nix
              ]
            else
              [ ];
          containerModule =
            if isContainer then
              [
                impermanence.nixosModules.impermanence
                ./modules/profiles/container.nix
              ]
            else
              [ ];
          baremetalModule =
            if isBareMetal then
              [
                disko.nixosModules.disko
                impermanence.nixosModules.impermanence
                ./modules/profiles/baremetal.nix
                ./modules/nixos/impermanence.nix
              ]
            else
              [ ];
        in
        [
          sops-nix.nixosModules.sops
          quadlet-nix.nixosModules.quadlet
          decypharr.nixosModules.default
          mendarr.nixosModules.mendarr
          mendarr.nixosModules.mendarr-agent
          whitelist-sync.nixosModules.default
          robloxassetpreviewer.nixosModules.default
          {
            networking.hostName = name;
            services.mendarr.package = mendarr.packages.${system}.mendarr;
            services.mendarr-agent.package = mendarr.packages.${system}.mendarr-agent;
            services.minecraft-whitelist-sync.package =
              whitelist-sync.packages.${system}.minecraft-whitelist-sync;
            services.robloxassetpreviewer.package = robloxassetpreviewer.packages.${system}.default;
          }
          nix-topology.nixosModules.default
          ./modules/nixos/base.nix
        ]
        ++ lib.optional (!lib.elem "control-plane" (node.roles or [ ])) ./modules/nixos/broker-target.nix
        ++ vmModule
        ++ containerModule
        ++ baremetalModule
        ++ [
          (./hosts + "/${name}/configuration.nix")
          { nixpkgs.overlays = overlays; }
        ];

      fleetNixosConfigurations = builtins.mapAttrs (
        name: _:
        nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = hostSpecialArgs name;
          modules = hostModules name;
        }
      ) configurableNodes;

      mkWslHost =
        name:
        nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = {
            inherit
              llm-agents
              rex
              topology
              ;
          };
          modules = [
            nixos-wsl.nixosModules.default
            home-manager.nixosModules.home-manager
            (./hosts + "/${name}/configuration.nix")
            {
              nixpkgs.overlays = [ (_: _: { inherit (brokerPrograms) brokerctl closure-publisher; }) ];
            }
          ];
        };

      nixosConfigurations =
        fleetNixosConfigurations
        // lib.genAttrs [
          "minz-desktop"
          "minz-laptop"
        ] mkWslHost;

      lab = import ./lab {
        inherit
          hostModules
          hostSpecialArgs
          lib
          nixosConfigurations
          pkgs
          topology
          ;
        inherit (minz-broker-labctl.packages.${system}) labctl;
        inherit (scripts.packages) broker-lab;
        programs = { inherit (scripts.packages) deploy-adopt release; };
        source = self;
      };

      withDeployGate =
        checks:
        let
          all = checks // {
            check-secrets-encrypted = checks.sops-policy;
            sops-policy-test = checks.python-tests;
          };
          gated =
            lib.filter (name: lib.hasSuffix "-assertions" name || lib.hasPrefix "broker-target-" name) (
              lib.attrNames all
            )
            ++ [
              "broker-agent-ca"
              "broker-cache-key"
              "broker-ceiling"
              "broker-fail-closed"
              "broker-lab-isolation"
              "broker-sshd"
              "broker-unit-actions"
              "fleet-negative"
              "fleet-output"
              "minz-broker"
              "minz-broker-lint"
              "minz-broker-race"
              "sops-policy"
              "sops-policy-test"
            ];
        in
        all
        // {
          deploy-gate = pkgs.runCommand "deploy-gate" { gated = lib.attrVals gated all; } "touch $out";
        };

    in
    {
      inherit nixosConfigurations;

      topology.${system} = import nix-topology {
        inherit pkgs;
        modules = [
          ./common/nix-topology.nix
          { nixosConfigurations = fleetNixosConfigurations; }
        ];
      };

      inherit deployPhases;

      fleet = fleetJson // {
        publicFirewall = builtins.mapAttrs (
          name: _:
          let
            fw = fleetNixosConfigurations.${name}.config.networking.firewall;
            public = fw.interfaces.enp1s0 or { };
            ports = option: lib.unique (fw.${option} ++ (public.${option} or [ ]));
          in
          assert lib.assertMsg (
            ports "allowedTCPPortRanges" == [ ] && ports "allowedUDPPortRanges" == [ ]
          ) "${name}: publicFirewall does not handle port ranges";
          {
            tcp = ports "allowedTCPPorts";
            udp = ports "allowedUDPPorts";
          }
        ) (lib.filterAttrs (_: node: node.kind == "vps") fleet.nodes);
      };

      checks.${system} = withDeployGate (
        scripts.packages
        // scripts.checks
        // (
          let
            t = import ./common/fleet/tests.nix {
              inherit lib;
              mkFleet = import ./common/fleet;
            };
            passedNegatives = builtins.filter (n: !n.failed) t.negative;
            assertionCheck =
              name: host: base: fixtures:
              let
                failing =
                  m:
                  map (a: a.message) (
                    lib.filter (a: !a.assertion)
                      (host.extendModules {
                        modules = [
                          base
                          m
                        ];
                      }).config.assertions
                  );
                hits = msg: m: lib.any (lib.hasInfix msg) (failing m);
                missed = lib.concatLists (
                  lib.mapAttrsToList (
                    msg: cases:
                    lib.concatLists (
                      lib.imap1 (i: m: lib.optional (!hits msg m) "${msg} (case ${toString i})") (lib.toList cases)
                    )
                  ) fixtures
                );
                onBase = failing { };
                spurious = lib.filter (msg: lib.any (lib.hasInfix msg) onBase) (lib.attrNames fixtures);
              in
              pkgs.runCommand name { } (
                if missed == [ ] && spurious == [ ] then
                  "touch $out"
                else
                  throw "${name}: did not fire: ${lib.concatStringsSep ", " missed}; fired on the base: ${lib.concatStringsSep ", " spurious}"
              );
          in
          brokerPrograms
          // {
            minz-broker-lint = minz-broker.checks.${system}.lint;
            minz-broker-race = minz-broker.checks.${system}.race;
            broker-ceiling =
              pkgs.runCommand "broker-ceiling"
                {
                  nativeBuildInputs = [
                    pkgs.jq
                    pkgs.minz-broker
                  ];
                  expected = builtins.toJSON (fleet.withRole "control-plane");
                }
                ''
                  minz-broker --print-denied-hosts | jq -e --argjson expected "$expected" 'sort == ($expected | sort)' || {
                    echo "minz-broker's denied hosts differ from the control-plane hosts in common/topology.nix" >&2
                    exit 1
                  }
                  touch $out
                '';
            broker-cache-key = import ./modules/nixos/broker-cache-key-check.nix {
              inherit lib pkgs;
              hosts = nixosConfigurations;
            };
            broker-unit-actions = import ./modules/nixos/broker-unit-actions-check.nix {
              inherit lib pkgs topology;
              hosts = fleetNixosConfigurations;
            };
            broker-sshd = import ./modules/nixos/broker-sshd-check.nix {
              inherit lib pkgs topology;
              hosts = fleetNixosConfigurations;
              fingerprintFile = ./hosts/minz-pki-0 + "/ssh_user_ca.fingerprint";
            };
            fleet-unit = pkgs.runCommand "fleet-unit" { } (
              if t.unit == [ ] && t.positive then
                "touch $out"
              else
                throw "fleet unit tests failed: ${builtins.toJSON t.unit}, base fixture evaluates: ${lib.boolToString t.positive}"
            );
            fleet-output =
              let
                keysOf =
                  v:
                  if builtins.isAttrs v then
                    lib.concatLists (lib.mapAttrsToList (k: x: [ k ] ++ keysOf x) v)
                  else if builtins.isList v then
                    lib.concatMap keysOf v
                  else
                    [ ];
                secretKeys = builtins.filter (
                  k: builtins.match ".*(secret|token|password|key|credential).*" (lib.toLower k) != null
                ) (keysOf fleetJson.contracts);
              in
              pkgs.runCommand "fleet-output" { } (
                if self.packages.${system} ? fleet then
                  throw "packages.fleet shadows the fleet data output"
                else if secretKeys != [ ] then
                  throw "fleet contracts carry secret-like keys: ${lib.concatStringsSep ", " secretKeys}"
                else
                  builtins.seq (builtins.toJSON fleetJson.contracts) "touch $out"
              );
            repo-lint = pkgs.runCommand "repo-lint" { } ''
              cd ${self}
              fail=0
              if grep -n 'pull_request_target' .forgejo/workflows/*.yaml; then
                echo "Forgejo gives pull_request_target repo secrets and a write token on fork PRs" >&2
                fail=1
              fi
              if ! awk '
                /^resource "[a-z]+_download_client_sabnzbd"/ { sab = 1 }
                sab && /^[[:space:]]*(username|password)[[:space:]]*=/ { print FILENAME ":" FNR ": " $0; bad = 1 }
                /^}/ { sab = 0 }
                END { exit bad }
              ' tofu/app/*.tf; then
                echo "SABnzbd download clients take api_key: Sonarr logs the password in plain text" >&2
                fail=1
              fi
              if grep -rnE '(^|[^`])s[h]ortcut:' . --exclude-dir=docs --exclude=AGENTS.md --exclude=CLAUDE.md --exclude=HANDOFF.md; then
                echo "code comment markers found; rationale goes in commit messages and docs" >&2
                fail=1
              fi
              [ "$fail" = 0 ]
              touch $out
            '';
            sops-policy =
              pkgs.runCommand "sops-policy"
                { nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.pyyaml ])) ]; }
                ''
                  mkdir root
                  ln -s ${./.sops.yaml} root/.sops.yaml
                  cp -r ${./secrets} root/secrets
                  python3 ${./scripts/sops_policy_check.py} --root root --fleet-json ${pkgs.writeText "fleet.json" (builtins.toJSON fleetJson)}
                  touch $out
                '';
            contracts-recyclarr =
              let
                lp = fleet.contracts.localPorts.minz-media-0;
                yml = builtins.readFile ./config/recyclarr/recyclarr.yml;
                missing = builtins.filter (u: !(lib.hasInfix "base_url: ${u}\n" yml)) (
                  map (a: "http://127.0.0.1:${toString lp.${a}.port}${lp.${a}.urlBase}") [
                    "sonarr"
                    "radarr"
                  ]
                );
              in
              pkgs.runCommand "contracts-recyclarr" { } (
                if missing == [ ] then
                  "touch $out"
                else
                  throw "config/recyclarr/recyclarr.yml lacks the contracted ${lib.concatStringsSep ", " missing}"
              );
            forgejo-runner-uuid =
              let
                got = (import ./modules/lib/forgejo-runner.nix { inherit lib; }).uuidOf "7c31591e8b67225a";
              in
              pkgs.runCommand "forgejo-runner-uuid" { } (
                if got == "37633331-3539-3165-3862-363732323561" then
                  "touch $out"
                else
                  throw "forgejo-runner uuidOf: got ${got}"
              );
            internal-proxy-lib =
              let
                failures = (import ./modules/lib/caddy-tests.nix { inherit lib; }).failures;
              in
              pkgs.runCommand "internal-proxy-lib" { } (
                if failures == [ ] then
                  "touch $out"
                else
                  throw "denyUnless tests failed: ${lib.concatStringsSep ", " failures}"
              );
            fleet-negative = pkgs.runCommand "fleet-negative" { } (
              if passedNegatives == [ ] then
                "touch $out"
              else
                throw "fleet fixtures that should fail evaluated cleanly: ${
                  lib.concatMapStringsSep ", " (n: n.name) passedNegatives
                }"
            );
            internal-proxy-assertions =
              assertionCheck "internal-proxy-assertions" nixosConfigurations.minz-media-0
                { homelab.internalProxy.servers.t.port = 1; }
                {
                  "needs clientAuth".homelab.internalProxy.servers.t.allowedClientNodes = [ "minz-services-0" ];
                  "admits every fleet cert".homelab.internalProxy.servers.t.clientAuth = "require";
                  "set outside the module".services.caddy.settings.apps.http.servers.t.routes = lib.mkBefore [ { } ];
                };
            auth-pin =
              let
                authHost = fleet.contracts.publicHosts.auth;
                authIp = fleet.nodes.${fleet.services.authentik-oidc.host}.networks.incus_bridge.ip;
                pinsOf =
                  host: lib.filter (lib.hasInfix authHost) (lib.splitString "\n" host.config.networking.extraHosts);
                wrong = lib.attrNames (
                  lib.filterAttrs (_: host: pinsOf host != [ "${authIp}  ${authHost}" ]) fleetNixosConfigurations
                );
              in
              pkgs.runCommand "auth-pin" { } (
                if wrong == [ ] then
                  "touch $out"
                else
                  throw "${authHost} is not pinned to ${authIp} in /etc/hosts of ${lib.concatStringsSep ", " wrong}"
              );
            desktop-link-ssh =
              let
                link = import ./common/desktop-link.nix;
                prefix = "iifname \"${link.interface}\" ip saddr ${fleet.nodes.minz-desktop.networks.mgmt.ip} tcp dport { ";
                rules = lib.filter (lib.hasPrefix prefix) (
                  lib.splitString "\n"
                    fleetNixosConfigurations.${incusHostName}.config.networking.firewall.extraInputRules
                );
                accepts22 =
                  rule:
                  lib.hasSuffix " } accept" rule
                  && lib.elem "22" (
                    lib.splitString ", " (lib.removeSuffix " } accept" (lib.removePrefix prefix rule))
                  );
              in
              pkgs.runCommand "desktop-link-ssh" { } (
                if lib.any accepts22 rules then
                  "touch $out"
                else
                  throw "${incusHostName}: ${link.interface} does not accept TCP 22 from minz-desktop"
              );
            admin-ssh-assertions =
              assertionCheck "admin-ssh-assertions" nixosConfigurations.minz-vultr-nix-0 { }
                {
                  "admin-ssh.nix needs networking.firewall.backend".networking.nftables.enable = lib.mkForce false;
                  "TCP 22 is in homelab.wireguard.fleetTCPPorts".homelab.wireguard.fleetTCPPorts = [ 22 ];
                  "TCP 22 is in the global networking.firewall.allowedTCPPorts".networking.firewall.allowedTCPPorts =
                    [ 22 ];
                };
            wg-sources-assertions =
              assertionCheck "wg-sources-assertions" nixosConfigurations.minz-vultr-nix-0
                { homelab.wireguard.fleetTCPPorts = [ 1 ]; }
                {
                  "needs networking.firewall.backend".networking.nftables.enable = lib.mkForce false;
                  "WireGuard interface in trustedInterfaces".networking.firewall.trustedInterfaces = [ "wg0" ];
                  "also open to every source" = [
                    { networking.firewall.allowedTCPPorts = [ 1 ]; }
                    {
                      networking.firewall.allowedTCPPortRanges = [
                        {
                          from = 1;
                          to = 2;
                        }
                      ];
                    }
                  ];
                  "plain per-interface firewall ports".networking.firewall.interfaces.wg0.allowedTCPPorts = [ 22 ];
                };
          }
          // import ./modules/nixos/broker-target-checks.nix {
            inherit assertionCheck lib pkgs;
            deniedHost = nixosConfigurations.minz-pki-0;
            host = nixosConfigurations.minz-obs-0;
          }
          // import ./modules/nixos/closure-publisher-checks.nix {
            inherit assertionCheck lib;
            host = nixosConfigurations.minz-desktop;
          }
          // import ./hosts/minz-broker-0/broker-checks.nix {
            inherit
              assertionCheck
              lib
              nixosConfigurations
              pkgs
              ;
            host = nixosConfigurations.minz-broker-0;
            inherit fleet topology;
          }
          // import ./hosts/minz-pki-0/broker-checks.nix {
            inherit
              assertionCheck
              lib
              pkgs
              topology
              ;
            host = nixosConfigurations.minz-pki-0;
          }
        )
        // lab.checks
      );

      legacyPackages.${system} = { inherit (lab) brokerLab; };

      deploy.nodes = builtins.mapAttrs (name: node: {
        hostname = deployHostname name node;
        inherit (node) sshUser;
        timeout = 600;
        profiles.system = {
          user = "root";
          path = deployPkgs.deploy-rs.lib.activate.nixos self.nixosConfigurations.${name};
        };
      }) deployableNodes;

      devShells.${system}.default = pkgs.mkShell {
        packages = with pkgs; [
          just
          sops
          opentofu
          awscli2
          jq
          curl
          ssh-to-age
          shellcheck
          age
          openssl
          deployPkgs.deploy-rs.deploy-rs
        ];
      };

      formatter.${system} = (treefmt-nix.lib.evalModule pkgs ./treefmt.nix).config.build.wrapper;

      packages.${system} =
        scripts.packages
        // brokerPrograms
        // {
          inherit (pkgs) adguard-exporter;
          kexec-installer =
            nixos-anywhere.inputs.nixos-images.packages.${system}.kexec-installer-nixos-unstable-noninteractive;
          deploy-rs = deployPkgs.deploy-rs.deploy-rs;
          nixos-anywhere = nixos-anywhere.packages.${system}.nixos-anywhere;
          incus-bootstrap-image = pkgs.runCommand "nixos-bootstrap-incus" { } ''
            mkdir -p $out
            ln -s ${bootstrapImage.config.system.build.repartImage}/${bootstrapImage.config.image.baseName}.qcow2 $out/nixos.qcow2
            ln -s ${bootstrapImage.config.system.build.metadata}/tarball/*.tar.xz $out/metadata.tar.xz
          '';
          incus-bootstrap-container-image = pkgs.runCommand "nixos-bootstrap-incus-container" { } ''
            mkdir -p $out
            ln -s ${bootstrapContainerImage.config.system.build.tarball}/tarball/*.tar.xz $out/rootfs.tar.xz
            ln -s ${bootstrapContainerImage.config.system.build.metadata}/tarball/*.tar.xz $out/metadata.tar.xz
          '';
        };
    };
}
