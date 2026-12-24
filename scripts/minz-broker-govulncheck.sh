#!/usr/bin/env bash
set -euo pipefail
cd "$(git rev-parse --show-toplevel)/pkgs/minz-broker"
export GOTOOLCHAIN=local CGO_ENABLED=0
go version
govulncheck -version
govulncheck ./...
