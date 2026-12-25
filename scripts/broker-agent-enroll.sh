#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 1 ]; then
    echo "usage: broker-agent-enroll <agent|publisher>/<host>" >&2
    exit 2
fi

identity=$1
if ! [[ "$identity" =~ ^(agent|publisher)/[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
    echo "invalid identity: $identity (expected agent/<host> or publisher/<host>)" >&2
    exit 2
fi

days=${BROKER_AGENT_DAYS:-90}
if ! [[ "$days" =~ ^[1-9][0-9]*$ ]]; then
    echo "BROKER_AGENT_DAYS must be a positive integer: $days" >&2
    exit 2
fi

if [ -n "${BROKER_AGENT_CA_CERT:-}" ]; then
    ca_cert=$BROKER_AGENT_CA_CERT
else
    repo=$(git rev-parse --show-toplevel)
    ca_cert="$repo/hosts/minz-pki-0/broker_agent_ca.crt"
fi

ca_key=${BROKER_AGENT_CA_KEY:-}
if [ -z "$ca_key" ]; then
    echo "BROKER_AGENT_CA_KEY must point to the offline broker agent CA private key" >&2
    exit 2
fi

if [ ! -r "$ca_cert" ]; then
    echo "cannot read CA certificate: $ca_cert" >&2
    exit 1
fi

if [ ! -r "$ca_key" ]; then
    echo "cannot read CA private key: $ca_key" >&2
    exit 1
fi

ca_text=$(openssl x509 -in "$ca_cert" -noout -text)
if ! grep -Fq "CA:TRUE, pathlen:0" <<< "$ca_text"; then
    echo "CA certificate is not a pathlen:0 CA: $ca_cert" >&2
    exit 1
fi

out_dir=${BROKER_AGENT_OUT_DIR:-}
if [ -z "$out_dir" ]; then
    echo "BROKER_AGENT_OUT_DIR must point to a directory outside any git work tree" >&2
    exit 2
fi

umask 077
mkdir -p "$out_dir"
if [ "$(git -C "$out_dir" rev-parse --is-inside-work-tree 2> /dev/null || true)" = true ]; then
    echo "refusing to write a private key inside a git work tree: $out_dir" >&2
    exit 1
fi
slug=${identity//\//-}
key_out="$out_dir/${slug}.key"
cert_out="$out_dir/${slug}.crt"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cat > "$work/ext.cnf" << EOF
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, clientAuth
subjectAltName = critical, URI:spiffe://minz1.com/${identity}
EOF

openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$work/leaf.key"
openssl req -new -key "$work/leaf.key" -subj "/CN=${identity//\//\\/}" -out "$work/leaf.csr"
openssl x509 -req \
    -in "$work/leaf.csr" \
    -CA "$ca_cert" \
    -CAkey "$ca_key" \
    -CAcreateserial \
    -CAserial "$work/ca.srl" \
    -days "$days" \
    -sha256 \
    -extfile "$work/ext.cnf" \
    -out "$work/leaf.crt"

openssl verify -CAfile "$ca_cert" "$work/leaf.crt" > /dev/null

install -m 0600 "$work/leaf.key" "$key_out"
install -m 0644 "$work/leaf.crt" "$cert_out"

printf 'uri=spiffe://minz1.com/%s\ncert=%s\nkey=%s\n' "$identity" "$cert_out" "$key_out"
