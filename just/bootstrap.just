flake := justfile_directory()

# Generates a fresh SSH host key in RAM and prints the age pubkey for .sops.yaml.
keygen node:
    nix run {{ flake }}#bootstrap-keygen -- "{{ node }}"

# Provision a bare-metal or cloud host. Also writes hosts/<node>/hardware-configuration.nix.
install node ip:
    nix run {{ flake }}#bootstrap-install -- "{{ node }}" "{{ ip }}"

# Provision an Incus VM. IP resolved from topology.
install-vm node:
    nix run {{ flake }}#bootstrap-install-vm -- "{{ node }}"
