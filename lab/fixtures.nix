{
  pkgs,
  labctl,
  identities,
}:
pkgs.runCommand "broker-lab-fixtures"
  {
    nativeBuildInputs = [
      labctl
      pkgs.age
      pkgs.nix
      pkgs.openssh
      pkgs.openssl
    ];
    inherit (identities) age cache_key;
  }
  ''
    labctl fixtures $out
    if ! cmp $out/identities.json ${./identities.json}; then
      echo "lab/identities.json is stale, run 'just lab fixtures'" >&2
      exit 1
    fi
    for key in client release user-ca; do
      [ "$(ssh-keygen -y -f $out/ssh-$key | cut -d ' ' -f 1,2)" = "$(cat $out/ssh-$key.pub)" ]
    done
    [ "$(age-keygen -y $out/age.txt)" = "$age" ]
    for target in minz-unifi-0 minz-runner-0; do
      ssh-keygen -q -t ed25519 -N "" -C "" -f $out/ssh-host-$target
    done
    [ "$(nix --extra-experimental-features nix-command key convert-secret-to-public < $out/cache.secret)" = "$cache_key" ]
    openssl verify -CAfile $out/root.crt $out/intermediate.crt
    openssl verify -CAfile $out/root.crt -untrusted $out/intermediate.crt $out/services.crt
    openssl verify -CAfile $out/root.crt -untrusted $out/intermediate.crt $out/broker-api.crt
    openssl verify -CAfile $out/root.crt -untrusted $out/intermediate.crt $out/broker-api-renewed.crt
    openssl verify -CAfile $out/agent-ca.crt $out/agent.crt
    openssl verify -CAfile $out/agent-ca.crt $out/publisher.crt
    openssl verify -CAfile $out/ui-ca.crt $out/ui.crt
    openssl verify -CAfile $out/ui-ca.crt $out/ui-renewed.crt
    chmod -R a+rX $out
  ''
