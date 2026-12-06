#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Lifecycle test of the installed electrs package: maintainer scripts, the service and its
# sandbox, the configuration, a db_dir elsewhere, upgrade, removal and purge.
# TEST MACHINE ONLY: it installs, reinstalls, removes and purges the package and deletes
# /var/lib/electrs and /srv/electrs-test at the end.
#
#   tests/package-test.sh <electrs_*.deb for this machine> [bitcoind]
#
# Without a node the service can only get as far as "daemon not available", which is what is
# checked. Give the path of a bitcoind (Knots) binary to also run a regtest node (as the
# electrs-test user, in /srv/electrs-test/node) and check that electrs indexes it and answers
# the Electrum protocol. Upgrades use a copy of the package under a higher version ("+t1").
set -u
DEB=$(readlink -f "${1:?usage: $0 <electrs_*.deb> [bitcoind]}")
BITCOIND=${2:-}
P=0 F=0 FAILS=()
pass() { echo "PASS: $*"; P=$((P + 1)); }
fail() { echo "FAIL: $*"; F=$((F + 1)); FAILS+=("$*"); }
t() { local what=$1; shift; if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi; }
section() { printf '\n########## %s\n' "$*"; }
T=$(mktemp -d); trap 'rm -rf "$T"; [ -z "$BITCOIND" ] || sudo pkill -u electrs-test bitcoind 2>/dev/null' EXIT
CONF=/etc/electrs/config.toml
since() { date '+%Y-%m-%d %H:%M:%S'; }
logged() {  # since pattern [seconds]
  for _ in $(seq "${3:-40}"); do sudo journalctl -u electrs --since "$1" --no-pager 2>/dev/null | grep -q "$2" && return 0; sleep 1; done; return 1
}

section "1. Fresh install"
sudo systemctl stop electrs 2>/dev/null; sudo apt-get purge -y electrs >/dev/null 2>&1
sudo rm -rf /var/lib/electrs /srv/electrs-test /etc/systemd/system/electrs.service.d
s=$(since)
sudo apt-get install -y "$DEB" > "$T/install.log" 2>&1; rc=$?
t "apt installs the package" [ "$rc" = 0 ]
t "user electrs exists" getent passwd electrs
t "config created 0640 root:electrs" bash -c "[ \"\$(sudo stat -c '%a %U:%G' $CONF)\" = '640 root:electrs' ]"
t "config is not a conffile" bash -c "! dpkg-query -W -f='\${Conffiles}' electrs | grep -q config.toml"
t "service enabled" systemctl is-enabled electrs
t "index directory 0750 electrs" bash -c "[ \"\$(sudo stat -c '%a %U' /var/lib/electrs)\" = '750 electrs' ]"
v=$(dpkg-deb -f "$DEB" Version); v=${v%%+*}; v=${v%-*}
t "electrs --version is v$v" bash -c "[ \"\$(/usr/bin/electrs --skip-default-conf-files --version)\" = 'v$v' ]"
t "without a node: service reports the missing node (cookie or daemon)" logged "$s" "daemon not available\|bitcoind cookie file"
t "it opened its index in /var/lib/electrs" sudo test -f /var/lib/electrs/bitcoin/CURRENT
score=$(systemd-analyze security electrs 2>/dev/null | sed -n 's/.*Overall exposure level[^:]*: *\([0-9.]*\).*/\1/p')
t "sandbox exposure score is low (${score:-?})" bash -c "awk -v s='${score:-99}' 'BEGIN { exit !(s < 2.5) }'"

section "2. Configuration kept, reinstall and upgrade"
echo "# test-marker" | sudo tee -a $CONF >/dev/null
sudo apt-get install -y --reinstall "$DEB" >/dev/null 2>&1
t "reinstall keeps the config" sudo grep -q test-marker $CONF
mkdir -p "$T/up"; dpkg-deb -R "$DEB" "$T/up/x"
sed -i "s/^Version: .*/&+t1/" "$T/up/x/DEBIAN/control"
dpkg-deb --root-owner-group -b "$T/up/x" "$T/up/new.deb" >/dev/null
sudo apt-get install -y "$T/up/new.deb" > "$T/up.log" 2>&1; rc=$?
t "upgrade to a higher version" [ "$rc" = 0 ]
t "upgrade keeps the config without a prompt" bash -c "sudo grep -q test-marker $CONF && ! grep -q 'Configuration file' '$T/up.log'"
sudo apt-get install -y --allow-downgrades "$DEB" >/dev/null 2>&1
t "downgrade back to the package under test" bash -c "[ \"\$(dpkg-query -W -f='\${Version}' electrs)\" = '$(dpkg-deb -f "$DEB" Version)' ]"
sudo sed -i '/test-marker/d' $CONF

section "3. Disabled stays disabled"
sudo systemctl disable --now electrs >/dev/null 2>&1
sudo apt-get install -y --reinstall "$DEB" >/dev/null 2>&1
t "reinstall does not re-enable a disabled service" bash -c "! systemctl is-enabled electrs"
t "nor start it" bash -c "! systemctl is-active electrs"
sudo systemctl enable electrs >/dev/null 2>&1

section "4. db_dir elsewhere (with a ReadWritePaths drop-in)"
sudo install -d -o electrs -g electrs -m 0750 /srv/electrs-test/db
sudo sed -i 's#^db_dir = .*#db_dir = "/srv/electrs-test/db"#' $CONF
s=$(since); sudo systemctl reset-failed electrs 2>/dev/null; sudo systemctl restart electrs
t "without a drop-in the sandbox refuses the other directory" logged "$s" "Read-only file system\|Permission denied\|failed to open"
sudo install -d /etc/systemd/system/electrs.service.d
printf '[Unit]\nRequiresMountsFor=/srv/electrs-test\n[Service]\nReadWritePaths=/srv/electrs-test/db\n' \
  | sudo tee /etc/systemd/system/electrs.service.d/data.conf >/dev/null
s=$(since); sudo systemctl daemon-reload; sudo systemctl reset-failed electrs 2>/dev/null; sudo systemctl restart electrs
t "with the drop-in it opens its index there" bash -c "for _ in \$(seq 30); do sudo test -f /srv/electrs-test/db/bitcoin/CURRENT && exit 0; sleep 1; done; exit 1"

if [ -n "$BITCOIND" ]; then
  section "5. Against a regtest node"
  getent passwd electrs-test >/dev/null || sudo adduser --system --group --no-create-home electrs-test >/dev/null
  # bitcoind makes a missing network directory 0700; the electrs group must reach .cookie in it.
  sudo install -d -o electrs-test -g electrs -m 0750 /srv/electrs-test/node /srv/electrs-test/node/regtest
  # The node runs as electrs-test, which may not reach the binaries where they are (a 0700 home).
  sudo install -d -m 0755 /srv/electrs-test/bin
  sudo install -m 0755 "$BITCOIND" "${BITCOIND%d}-cli" /srv/electrs-test/bin/
  BITCOIND=/srv/electrs-test/bin/bitcoind
  sudo runuser -u electrs-test -g electrs -- "$BITCOIND" -regtest -daemon -datadir=/srv/electrs-test/node -rpccookieperms=group \
    -listen=1 -bind=127.0.0.1 -rpcbind=127.0.0.1 -rpcallowip=127.0.0.1 -fallbackfee=0.0001 >/dev/null
  cli() { sudo runuser -u electrs-test -g electrs -- "${BITCOIND%d}-cli" -regtest -datadir=/srv/electrs-test/node "$@"; }
  for _ in $(seq 30); do cli getblockcount >/dev/null 2>&1 && break; sleep 1; done
  # No wallet needed (Knots may be built without one): coinbases go to OP_TRUE.
  cli generatetodescriptor 101 "raw(51)" >/dev/null
  sudo tee $CONF >/dev/null <<EOT
network = "regtest"
daemon_rpc_addr = "127.0.0.1:18443"
daemon_p2p_addr = "127.0.0.1:18444"
cookie_file = "/srv/electrs-test/node/regtest/.cookie"
db_dir = "/srv/electrs-test/db"
electrum_rpc_addr = "127.0.0.1:60401"
log_filters = "INFO"
EOT
  s=$(since); sudo systemctl reset-failed electrs 2>/dev/null; sudo systemctl restart electrs
  t "indexes the regtest chain" logged "$s" "chain updated: tip=" 60
  h=$(printf '{"id":1,"method":"blockchain.headers.subscribe","params":[]}\n' | timeout 5 python3 -c '
import socket,sys
s=socket.create_connection(("127.0.0.1",60401)); s.sendall(sys.stdin.buffer.read()); print(s.makefile().readline())')
  t "answers blockchain.headers.subscribe at height 101" grep -q '"height":101' <<<"$h"
  sudo pkill -u electrs-test bitcoind
fi

section "6. Remove and purge"
sudo apt-get remove -y electrs >/dev/null 2>&1
t "remove stops the service" bash -c "! systemctl is-active electrs"
t "remove keeps the config and the index" bash -c "sudo test -f $CONF && sudo test -d /var/lib/electrs/bitcoin"
sudo apt-get purge -y electrs > "$T/purge.log" 2>&1
t "purge removes the config" bash -c "! sudo test -e /etc/electrs"
t "purge keeps the index and says so" bash -c "sudo test -d /var/lib/electrs/bitcoin && grep -q 'was kept' '$T/purge.log'"
t "purge keeps the electrs user" getent passwd electrs
t "no unit state left behind" bash -c "! systemctl list-unit-files electrs.service | grep -q masked"
sudo rm -rf /var/lib/electrs /srv/electrs-test /etc/systemd/system/electrs.service.d; sudo systemctl daemon-reload

printf '\n########## %s passed, %s failed\n' "$P" "$F"
for f in "${FAILS[@]}"; do echo "  FAILED: $f"; done
[ "$F" = 0 ]
