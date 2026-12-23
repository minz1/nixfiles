#!/usr/bin/env bash
set -euo pipefail

nix flake update

mapfile -t hosts < <(fleet hosts)
ci-build "${hosts[@]}"
