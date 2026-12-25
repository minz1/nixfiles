#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="$(realpath "$(mktemp -d)")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/out" "$work/etc/keys" "$work/etc/opk" "$work/src" "$work/home/.ssh"

echo "#!$BASH" | tee "$work/bin/ss" "$work/bin/ip" "$work/bin/find" > /dev/null
cat >> "$work/bin/ss" << 'STUB'
[ "$*" = "-H -tulne" ] || exit 1
[ ! -f "$SOCKETS.fail" ] || exit 1
cat "$SOCKETS"
STUB
cat >> "$work/bin/ip" << 'STUB'
[ "$*" = "-o addr show" ] || exit 1
[ ! -f "$ADDRESSES.fail" ] || exit 1
cat "$ADDRESSES"
STUB
cat >> "$work/bin/find" << STUB
$(command -v find) "\$@"
[ ! -f "$work/find.fail" ] || exit 1
STUB
chmod +x "$work/bin/"*

export PATH="$work/bin:$PATH" TEXTFILE_DIR="$work/out"
export SOCKETS="$work/sockets" ADDRESSES="$work/addresses" EXPECTED_LISTENERS="$work/expected"
prom="$work/out/drift.prom"

fail() {
    echo "FAIL: $1" >&2
    cat "$prom" >&2
    exit 1
}
has() { grep -qxF -- "$1" "$prom" || fail "missing: $1"; }
lacks() { ! grep -qF -- "$1" "$prom" || fail "unexpected: $1"; }
run() { bash "$here/drift-metrics.sh"; }
unexpected() { has "homelab_unexpected_listener{proto=\"$1\",address=\"$2\",port=\"$3\",uid=\"$4\"} 1"; }
fails() {
    cp "$prom" "$work/before"
    if run 2> /dev/null; then fail "$1 must fail the run"; fi
    cmp -s "$prom" "$work/before" || fail "$1 replaced the metrics"
    [ "$(command find "$work/out" -type f | wc -l)" = 1 ] || fail "$1 left a temporary file behind"
}

cat > "$EXPECTED_LISTENERS" << 'LISTENERS'
tcp 10.8.0.5 22 *
tcp 192.168.0.5 22 *
tcp * 443 *
tcp * 9100 *
tcp %br0 53 *
udp %br0 53 *
udp %br0 67 *
udp * * 152
udp * 5355 153
udp * 443 239
LISTENERS
cat > "$ADDRESSES" << 'IP'
1: lo    inet 127.0.0.1/8 scope host lo\       valid_lft forever preferred_lft forever
2: eth0    inet 192.168.0.5/24 brd 192.168.0.255 scope global eth0\       valid_lft forever
3: wg0    inet 10.8.0.5/24 scope global wg0\       valid_lft forever preferred_lft forever
7: br0    inet 10.10.0.1/24 brd 10.10.0.255 scope global br0\       valid_lft forever
7: br0    inet6 fd42::1/64 scope global \       valid_lft forever preferred_lft forever
IP
cat > "$work/clean" << 'SS'
udp UNCONN 0      0            0.0.0.0:36983      0.0.0.0:* uid:152 ino:1 sk:a198 cgroup:/system.slice/systemd-networkd.service <->
udp UNCONN 0      0               [::]:36983         [::]:* uid:152 ino:1 sk:a199 cgroup:/system.slice/systemd-networkd.service v6only:1 <->
udp UNCONN 0      0            0.0.0.0:5355       0.0.0.0:* uid:153 ino:1 sk:1 cgroup:/a <->
udp UNCONN 0      0                  *:443              *:* uid:239 ino:1 sk:1 cgroup:/a v6only:0 <->
udp UNCONN 0      0        0.0.0.0%br0:67         0.0.0.0:* ino:1 sk:1 cgroup:/a <->
udp UNCONN 0      0          10.10.0.1:53         0.0.0.0:* ino:1 sk:1 cgroup:/a <->
udp UNCONN 0      0          127.0.0.1:323        0.0.0.0:* ino:1 sk:1 cgroup:/a <->
tcp LISTEN 0      128         10.8.0.5:22         0.0.0.0:* ino:1 sk:1 cgroup:/a <->
tcp LISTEN 0      128      192.168.0.5:22         0.0.0.0:* ino:1 sk:1 cgroup:/a <->
tcp LISTEN 0      32         10.10.0.1:53         0.0.0.0:* ino:1 sk:1 cgroup:/a <->
tcp LISTEN 0      32         [fd42::1]:53            [::]:* ino:1 sk:1 cgroup:/a v6only:1 <->
tcp LISTEN 0      32     [fe80::1]%br0:53            [::]:* ino:1 sk:1 cgroup:/a v6only:1 <->
tcp LISTEN 0      4096   127.0.0.53%lo:53         0.0.0.0:* uid:153 ino:1 sk:1 cgroup:/a <->
tcp LISTEN 0      4096       127.0.0.1:12345      0.0.0.0:* uid:1000 ino:1 sk:1 cgroup:/a <->
tcp LISTEN 0      4096           [::1]:5432          [::]:* uid:71 ino:1 sk:1 cgroup:/a v6only:1 <->
tcp LISTEN 0      4096 [::ffff:127.0.0.1]:7000          *:* uid:1000 ino:1 sk:1 cgroup:/a v6only:0 <->
tcp LISTEN 0      4096               *:443              *:* uid:239 ino:1 sk:1 cgroup:/a v6only:0 <->
SS

cp "$work/clean" "$SOCKETS"
run
has "homelab_unexpected_listeners 0"
lacks "homelab_unexpected_listener{"
lacks homelab_key_file_ok

cat >> "$SOCKETS" << 'SS'
tcp LISTEN 0      128          0.0.0.0:22         0.0.0.0:* ino:1 sk:1 cgroup:/a <->
tcp LISTEN 0      128             [::]:22            [::]:* ino:1 sk:1 cgroup:/a v6only:1 <->
tcp LISTEN 0      128                *:22               *:* ino:1 sk:1 cgroup:/a v6only:0 <->
tcp LISTEN 0      128        10.10.0.1:22         0.0.0.0:* ino:1 sk:1 cgroup:/a <->
tcp LISTEN 0      128     0.0.0.0%eth0:22         0.0.0.0:* ino:1 sk:1 cgroup:/a <->
tcp LISTEN 0      32           0.0.0.0:53         0.0.0.0:* ino:1 sk:1 cgroup:/a <->
tcp LISTEN 0      32       192.168.0.5:53         0.0.0.0:* ino:1 sk:1 cgroup:/a <->
tcp LISTEN 0      32    [fe80::1]%eth0:53            [::]:* ino:1 sk:1 cgroup:/a v6only:1 <->
udp UNCONN 0      0            0.0.0.0:67         0.0.0.0:* ino:1 sk:1 cgroup:/a <->
udp UNCONN 0      0            0.0.0.0:41000      0.0.0.0:* uid:1000 ino:1 sk:1 cgroup:/x uid:152 <->
udp UNCONN 0      0            0.0.0.0:41001      0.0.0.0:* ino:1 sk:1 cgroup:/x uid:152 <->
udp UNCONN 0      0                  *:9100             *:* uid:998 ino:1 sk:1 cgroup:/a v6only:0 <->
udp UNCONN 0      0            0.0.0.0:443        0.0.0.0:* uid:1000 ino:1 sk:1 cgroup:/a <->
udp UNCONN 0      0            0.0.0.0:443        0.0.0.0:* uid:1001 ino:1 sk:1 cgroup:/a <->
tcp LISTEN 0      1    0.0.0.0%we"i\rd:4444       0.0.0.0:* uid:1000 ino:1 sk:1 cgroup:/a <->
SS
run
has "homelab_unexpected_listeners 15"
unexpected tcp 0.0.0.0 22 0
unexpected tcp "[::]" 22 0
unexpected tcp "*" 22 0
unexpected tcp 10.10.0.1 22 0
unexpected tcp 0.0.0.0%eth0 22 0
unexpected tcp 0.0.0.0 53 0
unexpected tcp 192.168.0.5 53 0
unexpected tcp "[fe80::1]%eth0" 53 0
unexpected udp 0.0.0.0 67 0
unexpected udp 0.0.0.0 41000 1000
unexpected udp 0.0.0.0 41001 0
unexpected udp "*" 9100 998
unexpected udp 0.0.0.0 443 1000
unexpected udp 0.0.0.0 443 1001
unexpected tcp '0.0.0.0%we\"i\\\\rd' 4444 1000

touch "$SOCKETS.fail"
fails "a failing ss"
rm "$SOCKETS.fail"
touch "$ADDRESSES.fail"
fails "a failing ip"
rm "$ADDRESSES.fail"
: > "$SOCKETS"
fails "an empty socket list"
grep '^tcp' "$work/clean" > "$SOCKETS"
fails "a socket list without udp"
cp "$work/clean" "$SOCKETS"

admin="$work/etc/keys/admin"
providers="$work/etc/opk/providers"
echo key-a > "$work/src/admin"
echo providers > "$work/src/providers"
printf '%s\t%s\n' \
    "$admin" "$work/src/admin" \
    "$providers" "$work/src/providers" \
    "$work/home/.ssh/authorized_keys" absent > "$work/key-files"
export KEY_FILES="$work/key-files" KEY_DIRS="$work/etc/keys $work/etc/opk"
KEY_OWNER="$(id -u)"
export KEY_OWNER
label() { printf 'homelab_key_file_ok{path="%s"} %s' "$1" "$2"; }
reset_keys() {
    mv "$work/etc" "$(mktemp -d "$work/old.XXXXXX")/"
    rm -f "$work/home/.ssh/authorized_keys"
    mkdir -p "$work/etc/keys" "$work/etc/opk"
    chmod 0755 "$work/etc/keys" "$work/etc/opk"
    install -m 0444 "$work/src/admin" "$admin"
    install -m 0640 "$work/src/providers" "$providers"
}
only_bad() {
    run
    has "$(label "$1" 0)"
    [ "$(grep -c '^homelab_key_file_ok.* 0$' "$prom")" = 1 ] || fail "$1 is not the only bad path"
}

reset_keys
run
for path in "$admin" "$providers" "$work/home/.ssh/authorized_keys" $KEY_DIRS; do
    has "$(label "$path" 1)"
done
[ "$(grep -c '^homelab_key_file_ok' "$prom")" = 5 ] || fail "clean key file count"

echo key-b > "$work/etc/keys/a+b"
echo key-b > "$work/etc/keys/a_b"
echo key-b > "$work/etc/keys/ro\"ot"
echo key-b > "$work/etc/keys/new"$'\n'"line"
echo key-b > "$work/etc/keys/byte"$'\xff'
echo key-b > "$work/etc/keys/byte\\xff"
rm "$providers"
ln -s /nonexistent "$work/home/.ssh/authorized_keys"
chmod u+w "$admin"
echo key-c >> "$admin"
run
has "$(label "$admin" 0)"
has "$(label "$providers" 0)"
has "$(label "$work/home/.ssh/authorized_keys" 0)"
has "$(label "$work/etc/keys/a+b" 0)"
has "$(label "$work/etc/keys/a_b" 0)"
has "$(label "$work/etc/keys/ro\\\"ot" 0)"
has "$(label "$work/etc/keys/new\\\\x0aline" 0)"
has "$(label "$work/etc/keys/byte\\\\xff" 0)"
has "$(label "$work/etc/keys/byte\\\\\\\\xff" 0)"
[ -z "$(grep -v '^#' "$prom" | sed 's/ [^ ]*$//' | sort | uniq -d)" ] || fail "two series share their labels"

reset_keys
touch "$work/find.fail"
fails "a failing key scan"
rm "$work/find.fail"

ln -sf "$work/src/admin" "$admin"
only_bad "$admin"

reset_keys
rm -f "$admin"
mkdir "$admin"
only_bad "$admin"

reset_keys
rm -f "$admin"
mkfifo -m 0444 "$admin"
only_bad "$admin"

for mode in 0664 0646; do
    reset_keys
    chmod "$mode" "$admin"
    only_bad "$admin"
done

reset_keys
chmod 0775 "$work/etc/keys"
only_bad "$work/etc/keys"

reset_keys
mv "$work/etc/opk" "$work/etc/moved"
ln -s "$work/etc/moved" "$work/etc/opk"
run
has "$(label "$work/etc/opk" 0)"
has "$(label "$providers" 0)"

reset_keys
rm -rf "$work/etc/opk"
run
has "$(label "$work/etc/opk" 0)"
has "$(label "$providers" 0)"

reset_keys
KEY_OWNER=$((KEY_OWNER + 1)) run
has "$(label "$admin" 0)"
has "$(label "$work/etc/keys" 0)"

ca="$work/etc/ssh/broker_ca/user_ca.pub"
principals="$work/etc/ssh/broker_principals/broker-ops"
echo broker-ca > "$work/src/user_ca.pub"
echo broker-ops-h > "$work/src/broker-ops"
printf '%s\t%s\n' "$ca" "$work/src/user_ca.pub" "$principals" "$work/src/broker-ops" > "$work/key-files"
export KEY_DIRS="$work/etc/ssh/broker_ca $work/etc/ssh/broker_principals"
reset_broker() {
    mv "$work/etc" "$(mktemp -d "$work/old.XXXXXX")/"
    mkdir -p "${ca%/*}" "${principals%/*}"
    chmod 0755 "$work/etc" "$work/etc/ssh" "${ca%/*}" "${principals%/*}"
    install -m 0444 "$work/src/user_ca.pub" "$ca"
    install -m 0444 "$work/src/broker-ops" "$principals"
}

reset_broker
run
for path in "$ca" "$principals" $KEY_DIRS; do
    has "$(label "$path" 1)"
done

reset_broker
chmod u+w "$ca"
echo other-ca >> "$ca"
only_bad "$ca"

reset_broker
echo minz1 > "${principals%/*}/minz1"
only_bad "${principals%/*}/minz1"

reset_broker
echo second-ca > "${ca%/*}/second.pub"
only_bad "${ca%/*}/second.pub"

reset_broker
rm -rf "${ca%/*}"
run
has "$(label "${ca%/*}" 0)"
has "$(label "$ca" 0)"

echo "drift-metrics.test.sh: all cases passed"
