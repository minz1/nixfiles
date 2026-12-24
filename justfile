mod admin "just/admin.just"
mod bootstrap "just/bootstrap.just"
mod ci "just/ci.just"
mod deploy "just/deploy.just"
mod media "just/media.just"
mod tofu "just/tofu.just"

sops-edit node:
    sops secrets/{{ node }}.yaml

setup-dev-ca:
    sudo cp "{{ justfile_directory() }}/hosts/minz-pki-0/root_ca.crt" /usr/local/share/ca-certificates/minz-pki-0-root.crt
    sudo cp "{{ justfile_directory() }}/hosts/minz-pki-0/root_ca_2026_12.crt" /usr/local/share/ca-certificates/minz-pki-0-root-2026-12.crt
    sudo update-ca-certificates

topology:
    nix build .#topology.x86_64-linux.config.output -o result-topology
    @echo "SVGs at {{ justfile_directory() }}/result-topology/{main,network}.svg"

desktop-update:
    nix flake update nixpkgs home-manager nixos-wsl llm-agents
    sudo nixos-rebuild switch --flake .#minz-desktop
    systemctl --user start desktop-update-check.service
