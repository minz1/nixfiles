#!/usr/bin/env bash
set -euo pipefail
cd "$BROKER_SOURCE"
export GOTOOLCHAIN=local CGO_ENABLED=0
go version
govulncheck -version
govulncheck ./...
