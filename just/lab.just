flake := justfile_directory()

[doc("Check that a part's nodes match production, then run it, for example 0-smoke.")]
run part:
    nix run {{ flake }}#broker-lab -- run "{{ part }}"

[doc("Run all parts of a phase, one after another.")]
phase number:
    nix run {{ flake }}#broker-lab -- phase "{{ number }}"

[doc("Run every part.")]
all:
    nix run {{ flake }}#broker-lab -- all

[doc("Tell whether every part of a phase has passed on exactly this tree. Runs nothing.")]
verify number:
    nix run {{ flake }}#broker-lab -- verify "{{ number }}"

[doc("Open the interactive test driver for a part.")]
debug part:
    nix run {{ flake }}#broker-lab -- debug "{{ part }}"

[doc("Look for lab keys and lab paths in the working directory, docs included.")]
scan:
    nix run {{ flake }}#broker-lab -- scan "{{ flake }}"

[doc("Write the lab's public identities again from the seed.")]
fixtures:
    nix run {{ flake }}#broker-lab -- fixtures
