#!/usr/bin/env bash
set -euo pipefail

scripts=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() {
    echo "FAIL: $1" >&2
    exit 1
}

cat > "$work/ca.cnf" << 'EOF'
[req]
distinguished_name = dn
x509_extensions = v3_ca
prompt = no

[dn]
CN = test-broker-agent-ca

[v3_ca]
basicConstraints = critical, CA:TRUE, pathlen:0
keyUsage = critical, keyCertSign, cRLSign
EOF

openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$work/ca.key"
openssl req -x509 -new -key "$work/ca.key" -days 30 -sha256 -config "$work/ca.cnf" -out "$work/ca.crt"

cat > "$work/ca-bad.cnf" << 'EOF'
[req]
distinguished_name = dn
x509_extensions = v3_ca
prompt = no

[dn]
CN = test-bad-ca

[v3_ca]
basicConstraints = critical, CA:TRUE, pathlen:1
keyUsage = critical, keyCertSign, cRLSign
EOF

openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$work/bad.key"
openssl req -x509 -new -key "$work/bad.key" -days 30 -sha256 -config "$work/ca-bad.cnf" -out "$work/bad.crt"

BROKER_AGENT_CA_CERT="$work/ca.crt" \
    BROKER_AGENT_CA_KEY="$work/ca.key" \
    BROKER_AGENT_OUT_DIR="$work/out" \
    bash "$scripts/broker-agent-enroll.sh" "agent/minz-desktop" > "$work/stdout"

grep -qxF "uri=spiffe://minz1.com/agent/minz-desktop" "$work/stdout" || fail "missing URI output"
[ -f "$work/out/agent-minz-desktop.crt" ] || fail "missing cert output"
[ -f "$work/out/agent-minz-desktop.key" ] || fail "missing key output"
[ "$(stat -c '%a' "$work/out/agent-minz-desktop.key")" = "600" ] || fail "key permissions are not 600"

openssl verify -CAfile "$work/ca.crt" "$work/out/agent-minz-desktop.crt" > /dev/null
cert_text=$(openssl x509 -in "$work/out/agent-minz-desktop.crt" -noout -text)
openssl x509 -in "$work/out/agent-minz-desktop.crt" -noout -subject -nameopt RFC2253 \
    | grep -qxF "subject=CN=agent/minz-desktop" || fail "unexpected certificate subject"
grep -Fq "CA:FALSE" <<< "$cert_text" || fail "leaf is not CA:FALSE"
grep -Fq "Digital Signature" <<< "$cert_text" || fail "leaf lacks Digital Signature"
grep -Fq "TLS Web Client Authentication" <<< "$cert_text" || fail "leaf lacks clientAuth"
if grep -Fq "TLS Web Server Authentication" <<< "$cert_text"; then
    fail "leaf unexpectedly includes serverAuth"
fi
grep -Fq "URI:spiffe://minz1.com/agent/minz-desktop" <<< "$cert_text" || fail "leaf lacks SPIFFE URI"
if grep -Fq "DNS:" <<< "$cert_text"; then
    fail "leaf unexpectedly includes DNS SAN"
fi

BROKER_AGENT_CA_CERT="$work/ca.crt" \
    BROKER_AGENT_CA_KEY="$work/ca.key" \
    BROKER_AGENT_OUT_DIR="$work/out" \
    bash "$scripts/broker-agent-enroll.sh" "publisher/minz-desktop" > /dev/null
openssl x509 -in "$work/out/publisher-minz-desktop.crt" -noout -text \
    | grep -Fq "URI:spiffe://minz1.com/publisher/minz-desktop" || fail "publisher URI missing"

for bad in "" "owner/minz-desktop" "agent/Bad" "agent/-lead" "agent/minz-desktop/extra"; do
    if BROKER_AGENT_CA_CERT="$work/ca.crt" BROKER_AGENT_CA_KEY="$work/ca.key" BROKER_AGENT_OUT_DIR="$work/out" \
        bash "$scripts/broker-agent-enroll.sh" "$bad" > /dev/null 2>&1; then
        fail "accepted invalid identity: $bad"
    fi
done

if BROKER_AGENT_CA_CERT="$work/bad.crt" BROKER_AGENT_CA_KEY="$work/bad.key" BROKER_AGENT_OUT_DIR="$work/out" \
    bash "$scripts/broker-agent-enroll.sh" "agent/minz-desktop" > /dev/null 2>&1; then
    fail "accepted non-pathlen:0 CA"
fi

if BROKER_AGENT_CA_CERT="$work/ca.crt" BROKER_AGENT_OUT_DIR="$work/out" \
    bash "$scripts/broker-agent-enroll.sh" "agent/minz-desktop" > /dev/null 2>&1; then
    fail "accepted missing BROKER_AGENT_CA_KEY"
fi

if BROKER_AGENT_CA_CERT="$work/ca.crt" BROKER_AGENT_CA_KEY="$work/ca.key" \
    bash "$scripts/broker-agent-enroll.sh" "agent/minz-desktop" > /dev/null 2>&1; then
    fail "accepted missing BROKER_AGENT_OUT_DIR"
fi

git init -q "$work/repo"
if BROKER_AGENT_CA_CERT="$work/ca.crt" BROKER_AGENT_CA_KEY="$work/ca.key" BROKER_AGENT_OUT_DIR="$work/repo/keys" \
    bash "$scripts/broker-agent-enroll.sh" "agent/minz-desktop" > /dev/null 2>&1; then
    fail "wrote a key inside a git work tree"
fi
[ ! -e "$work/repo/keys/agent-minz-desktop.key" ] || fail "key left inside a git work tree"

echo "broker-agent-enroll.test.sh: all cases passed"
