{
  fixtures,
  identities,
  labTest,
  labTopology,
  labctl,
  lib,
  pkgs,
  roles,
}:
let
  inherit (labTopology) addresses;
  nft = lib.getExe pkgs.nftables;
  password = pkgs.writeText "lab-password" "lab-dummy";
  server = command: {
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig.ExecStart = command;
    serviceConfig.Restart = "on-failure";
    startLimitIntervalSec = 0;
  };
  brokerConfig = pkgs.writeText "broker.json" (
    builtins.toJSON {
      state_dir = "/var/lib/broker";
      ui_tls = {
        cert_file = "${fixtures}/ui.crt";
        key_file = "/run/broker-ui.key";
        roots_file = "${fixtures}/ui-ca.crt";
        issuer_organization = "Let's Encrypt";
      };
      oidc = {
        issuer = "https://auth.minz1.com/application/o/broker/";
        client_id = "broker";
        client_secret_file = "/run/broker-password";
        ca_file = "${fixtures}/root.crt";
        subject = "lab-owner";
        group = "broker-approvers";
      };
      ntfy = {
        url = "https://minz-services-0.internal/";
        topic = "broker-approvals";
        username = "broker";
        password_file = "/run/broker-password";
        ca_file = "${fixtures}/root.crt";
      };
      passkeys = with identities.passkeys; [
        phone
        yubikey
      ];
    }
  );
in
labTest {
  name = "0-smoke";
  phase = 0;
  hosts.minz-pki-0 = { };
  others = {
    inherit (roles) clients;
    gw = roles.gateway;
    stub = {
      imports = [ roles.stub ];
      systemd.network.networks."10-incus_bridge".address = [ "${addresses.broker}/24" ];
      systemd.services.idp = server "${lib.getExe labctl} idp --client-secret-file ${password}";
      systemd.services.ntfy = server "${lib.getExe labctl} ntfy --password-file ${password}";
      systemd.sockets.broker-ui = {
        wantedBy = [ "sockets.target" ];
        listenStreams = [ "${addresses.broker}:443" ];
        socketConfig = {
          Service = "broker.service";
          FileDescriptorName = "ui";
          FreeBind = true;
        };
      };
      systemd.services.broker = server "${lib.getExe pkgs.minz-broker} --config ${brokerConfig}" // {
        requires = [ "broker-ui.socket" ];
        preStart = ''
          install -m 0400 ${fixtures}/ui.key /run/broker-ui.key
          install -m 0400 ${password} /run/broker-password
        '';
        serviceConfig = {
          Type = "notify";
          ExecStart = "${lib.getExe pkgs.minz-broker} --config ${brokerConfig}";
          StateDirectory = "broker";
          StateDirectoryMode = "0700";
          Restart = "on-failure";
        };
      };
    };
  };
  testScript = ''
    import json

    CURL = "curl -sS --max-time 5 --cacert ${fixtures}/root.crt"
    PHONE = "--source ${addresses.phone}"


    def count(verdict: str, port: int) -> int:
        shown = minz_pki_0.succeed(
            f"${nft} -j list counter inet lab_tap {verdict}_{port}"
        )
        return next(
            item["counter"]["packets"]
            for item in json.loads(shown)["nftables"]
            if "counter" in item
        )


    def owner(arguments: str, accepted: bool = True) -> dict[str, object]:
        code, out = clients.execute(f"labctl {arguments}")
        answer = json.loads(out)
        assert (code == 0) == accepted, f"labctl {arguments}: {code} {answer}"
        return answer


    start_all()

    with subtest("the real pki host starts and answers through the gateway"):
        minz_pki_0.wait_for_unit("step-ca.service", timeout=60)
        minz_pki_0.wait_for_unit("firewall.service", timeout=60)
        minz_pki_0.wait_for_unit("lab-tap.service", timeout=60)
        gw.wait_for_unit("nftables.service", timeout=60)
        health = f"{CURL} --interface ${addresses.desktop} https://minz-pki-0.internal:9443/health"
        clients.wait_until_succeeds(health, timeout=60)
        assert count("arrived", 9443) > 0
        assert count("passed", 9443) > 0

    with subtest("its own firewall refuses a closed port"):
        assert count("arrived", 9444) == 0
        clients.fail(f"{CURL} --interface ${addresses.desktop} https://minz-pki-0.internal:9444/")
        assert count("arrived", 9444) > 0
        assert count("passed", 9444) == 0

    with subtest("starting the counters again leaves one table"):
        minz_pki_0.succeed("systemctl restart lab-tap.service")
        chains = minz_pki_0.succeed("${nft} list table inet lab_tap")
        assert chains.count("chain ") == 2, chains
        assert count("arrived", 9443) == 0

    with subtest("the unmodified broker accepts the lab's sign-in and passkey"):
        for unit in ("idp", "ntfy", "broker"):
            stub.wait_for_unit(f"{unit}.service", timeout=60)
        clients.wait_until_succeeds(
            "curl -sS --max-time 5 --cacert ${fixtures}/ui-ca.crt --interface ${addresses.phone} https://broker.minz1.com/healthz",
            timeout=60,
        )
        owner(f"approve {PHONE} --create smoke")
        messages = json.loads(clients.succeed(f"{CURL} https://minz-services-0.internal/lab/messages"))
        assert messages, "no message reached ntfy"

    with subtest("a counting passkey can approve twice in one second, but not repeat a count"):
        for number in (100, 101):
            owner(f"approve {PHONE} --passkey yubikey --sign-count {number} --create counted")
        repeated = owner(
            f"approve {PHONE} --passkey yubikey --sign-count 101 --create repeated", accepted=False
        )
        print(f"repeated count: {repeated}")
        assert repeated["id"], f"never got as far as the passkey: {repeated}"
        owner(f"deny {PHONE} {repeated['id']}")

    with subtest("the broker refuses bad passkeys"):
        for flaw in ("--passkey stranger", "--tamper signature", "--tamper origin"):
            refused = owner(f"approve {PHONE} {flaw} --create flawed", accepted=False)
            print(f"{flaw}: {refused}")
            assert refused["id"], f"{flaw} never got as far as the passkey: {refused}"
            owner(f"deny {PHONE} {refused['id']}")
  '';
}
