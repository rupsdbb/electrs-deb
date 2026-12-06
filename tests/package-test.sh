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
T=$(mktemp -d); moved_hsk=0
# (an existing stream block file, moved aside in section 6, always goes back)
trap '[ "$moved_hsk" = 1 ] && sudo mv "$T/hsk.conf" "$HSK" && sudo systemctl reload nginx; rm -rf "$T"; sudo rm -rf /srv/electrs-test-ca; [ -z "$BITCOIND" ] || sudo pkill -u electrs-test bitcoind 2>/dev/null' EXIT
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
fi

section "6. nginx TLS proxy (electrs-nginx)"
NG=/etc/electrs/nginx.env
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends nginx libnginx-mod-stream openssl >/dev/null 2>&1
# A stream { } block this machine's nginx already has (not electrs-nginx's own), from the
# whole configuration (nginx -T): its file, and the first directory it includes. A block in a
# file of modules-enabled can be moved aside for a while, so that every case is tested; one
# in nginx.conf itself cannot, and then only the existing-block case runs.
BLOCKS=$(sudo nginx -T 2>/dev/null | awk '
  /^# configuration file / { f = $4; sub(/:$/, "", f); inb = 0; next }
  { l = $0; sub(/#.*/, "", l)
    if (!inb && f !~ /90-electrs-stream\.conf$/ && l ~ /^[ \t]*stream[ \t]*\{/) { inb = 1; d = 0; blk = f }
    if (inb) {
      if (match(l, /include[ \t]+\/[^ \t;]*\/\*(\.conf)?[ \t]*;/)) {
        x = substr(l, RSTART, RLENGTH); sub(/^include[ \t]+/, "", x); sub(/\/\*(\.conf)?[ \t]*;$/, "", x); print blk " " x }
      n = gsub(/\{/, "{", l); d += n; n = gsub(/\}/, "}", l); d -= n; if (d <= 0 && l ~ /\}/) inb = 0 } }' | head -n 1)
BLOCK_FILE=${BLOCKS%% *}; HSK_DIR=${BLOCKS#* }; [ -n "$BLOCKS" ] || { BLOCK_FILE=''; HSK_DIR=''; }
HSK=''; case $BLOCK_FILE in /etc/nginx/modules-enabled/*) HSK=$BLOCK_FILE ;; esac
t "manual pages installed" bash -c "man -w 1 electrs && man -w 8 electrs-nginx"
t "nginx settings file created, nothing enabled" bash -c "sudo test -f $NG && ! sudo test -e /etc/nginx/streams-enabled/electrs.conf"
t "without sudo: says to run as root" bash -c "! /usr/sbin/electrs-nginx status 2>&1 | grep -q '^enabled' && /usr/sbin/electrs-nginx status 2>&1 | grep -q 'run as root: sudo electrs-nginx status'"
O=(--name electrs.test --listen 127.0.0.1:50992)
t "enable refuses without a certificate, nginx.env unchanged" bash -c "c=\$(sudo cat $NG); ! sudo electrs-nginx enable ${O[*]} && [ \"\$(sudo cat $NG)\" = \"\$c\" ] && ! sudo test -e /etc/electrs/nginx.state"
t "a bad option is refused, nginx.env unchanged" bash -c "c=\$(sudo cat $NG); ! sudo electrs-nginx enable --listen 'x;y' && [ \"\$(sudo cat $NG)\" = \"\$c\" ]"
# a test CA (as mkcert makes one), a leaf that is not a CA, an unrelated key
# (under /srv, not /tmp: electrs-tls-renew.service has a private /tmp and must read the CA)
CA=/srv/electrs-test-ca; sudo rm -rf "$CA"; sudo install -d -m 0755 -o "$(id -u)" "$CA"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$CA/rootCA-key.pem" -out "$CA/rootCA.pem" -days 3650 -subj "/CN=electrs test CA" \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" >/dev/null 2>&1
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$CA/leaf-key.pem" -out "$CA/leaf.pem" -days 30 -subj "/CN=leaf" -addext "basicConstraints=CA:FALSE" >/dev/null 2>&1
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$CA/other-key.pem" >/dev/null 2>&1
ST=(setup-tls --ca "$CA/rootCA.pem" --ca-key "$CA/rootCA-key.pem" "${O[@]}")
t "setup-tls refuses a certificate that is not a CA" bash -c "! sudo electrs-nginx setup-tls --ca $CA/leaf.pem --ca-key $CA/leaf-key.pem ${O[*]} && ! sudo test -e /etc/electrs/tls/fullchain.pem"
t "setup-tls refuses a key that is not the CA's" bash -c "! sudo electrs-nginx setup-tls --ca $CA/rootCA.pem --ca-key $CA/other-key.pem ${O[*]} && ! sudo test -e /etc/electrs/tls/fullchain.pem"
tls_ok() {  # TLS handshake on 127.0.0.1:50992 verified against the test CA for electrs.test
  for _ in $(seq 10); do
    echo | timeout 5 openssl s_client -connect 127.0.0.1:50992 -servername electrs.test -verify_hostname electrs.test \
      -CAfile "$CA/rootCA.pem" -verify_return_error >/dev/null 2>&1 && return 0; sleep 1
  done; return 1
}
site() { sudo sed -n 's/^SITE=//p' /etc/electrs/nginx.state 2>/dev/null; }
OWN=/etc/nginx/modules-enabled/90-electrs-stream.conf
if [ -n "$BLOCK_FILE" ] && [ -z "$HSK" ]; then
  # a stream block in nginx.conf (cannot be moved aside): the existing-block case only
  t "setup-tls (options only): issued, electrs.conf put into the existing block's directory" \
    bash -c "sudo electrs-nginx ${ST[*]} | grep -q 'issued a certificate for electrs.test' && [ \"\$(sudo sed -n 's/^SITE=//p' /etc/electrs/nginx.state)\" = $HSK_DIR/electrs.conf ] && ! test -e $OWN"
  echo "(stream block in $BLOCK_FILE: the cases without it are not run here)"
elif [ -n "$HSK" ]; then
  # nginx already has a stream block (in $HSK, including $HSK_DIR)
  t "setup-tls --stream-dir that the block does not include: refused" \
    bash -c "! sudo electrs-nginx ${ST[*]} --stream-dir /etc/nginx/elsewhere; sudo nginx -t"
  t "setup-tls (options only): issued, electrs.conf put into the existing block's directory" \
    bash -c "sudo electrs-nginx ${ST[*]} --stream-dir '' | grep -q 'issued a certificate for electrs.test' && [ \"\$(sudo sed -n 's/^SITE=//p' /etc/electrs/nginx.state)\" = $HSK_DIR/electrs.conf ] && ! test -e $OWN"
  t "  options saved to nginx.env" bash -c "sudo grep -qx 'LISTEN_TLS=127.0.0.1:50992' $NG && sudo grep -qx 'SERVER_NAME=electrs.test' $NG"
  t "  TLS handshake verifies against the CA for electrs.test" tls_ok
  # as on a machine whose nginx has no stream block
  sudo mv "$HSK" "$T/hsk.conf"; moved_hsk=1
  t "no stream block any more: enable makes its own and moves electrs.conf there" \
    bash -c "sudo electrs-nginx enable && sudo head -1 $OWN | grep -q electrs-nginx && [ \"\$(sudo sed -n 's/^SITE=//p' /etc/electrs/nginx.state)\" = /etc/nginx/streams-enabled/electrs.conf ] && ! test -e $HSK_DIR/electrs.conf && sudo nginx -t"
  t "  TLS handshake through its own block" tls_ok
  t "  the other block's directory is left in place" test -d "$HSK_DIR"
  # nginx gets a stream block of its own again (the moved one comes back)
  sudo mv "$T/hsk.conf" "$HSK"; moved_hsk=0
  t "another stream block appears: enable gives up its own block and moves electrs.conf" \
    bash -c "sudo electrs-nginx enable | grep -q 'removed, electrs.conf moved' && ! test -e $OWN && test -f $HSK_DIR/electrs.conf && ! test -e /etc/nginx/streams-enabled && sudo nginx -t"
else
  t "setup-tls (no stream block yet): issued, enabled with its own block" bash -c "sudo electrs-nginx ${ST[*]} | grep -q issued && test -f $OWN"
fi
t "TLS handshake verifies against the CA for electrs.test" tls_ok
t "certificate is not valid for another name" bash -c "! echo | timeout 5 openssl s_client -connect 127.0.0.1:50992 -verify_hostname other.test -CAfile $CA/rootCA.pem -verify_return_error >/dev/null 2>&1"
if [ -n "$BITCOIND" ]; then
  # electrs (regtest config above) behind the proxy: a wallet request over TLS
  sudo electrs-nginx enable >/dev/null 2>&1   # upstream follows electrum_rpc_addr (127.0.0.1:60401)
  r=$(python3 -I - "$CA/rootCA.pem" <<'PYEOF'
import json, socket, ssl, sys
ctx = ssl.create_default_context(cafile=sys.argv[1])
with socket.create_connection(("127.0.0.1", 50992), timeout=10) as raw:
    with ctx.wrap_socket(raw, server_hostname="electrs.test") as s:
        s.sendall(b'{"id":1,"method":"blockchain.headers.subscribe","params":[]}\n')
        print(json.loads(s.makefile().readline())["result"]["height"])
PYEOF
)
  t "a wallet request over TLS reaches electrs (tip $r)" [ "$r" = 101 ]
fi
sudo electrs-nginx enable --allow 192.0.2.0/24,198.51.100.0/24 >/dev/null 2>&1
t "ALLOW: other addresses are refused" bash -c "grep -q 'deny all;' $(site) && sleep 1 && ! { echo | timeout 5 openssl s_client -connect 127.0.0.1:50992 2>/dev/null | grep -q 'BEGIN CERTIFICATE'; }"
sudo electrs-nginx enable --allow '' >/dev/null 2>&1
SITE=$(site); export SITE cp_site; cp_site=$(cat "$SITE")
sudo sed -i 's/^TIMEOUT=.*/TIMEOUT=forever/' $NG
t "invalid settings refused, proxy unchanged" bash -c "! sudo electrs-nginx enable && [ \"\$(cat \$SITE)\" = \"\$cp_site\" ]"
sudo sed -i 's/^TIMEOUT=.*/TIMEOUT=10m/' $NG
t "status reports enabled and manual renewal" bash -c "sudo electrs-nginx status | grep -q '^enabled' && sudo electrs-nginx status | grep -q '^renewal: manual'"
s0=$(sudo openssl x509 -in /etc/electrs/tls/fullchain.pem -noout -serial)
t "renew when not due: unchanged" bash -c "sudo electrs-nginx renew && [ \"\$(sudo openssl x509 -in /etc/electrs/tls/fullchain.pem -noout -serial)\" = '$s0' ]"
t "renew --force reissues, still trusted" bash -c "sudo electrs-nginx renew --force && [ \"\$(sudo openssl x509 -in /etc/electrs/tls/fullchain.pem -noout -serial)\" != '$s0' ]"
t "  and the proxy serves the new certificate" tls_ok
# The renewal as the timer runs it: the real electrs-tls-renew.service, with its sandbox.
s1=$(sudo openssl x509 -in /etc/electrs/tls/fullchain.pem -noout -serial)
sudo sed -i 's/^RENEW_BEFORE=.*/RENEW_BEFORE=500/' /etc/electrs/tls/renew.env      # due now
sudo systemctl start electrs-tls-renew.service >/dev/null 2>&1
t "electrs-tls-renew.service renews the certificate (as the timer does)" \
  bash -c "[ \"\$(systemctl show -P Result electrs-tls-renew.service)\" = success ] && [ \"\$(sudo openssl x509 -in /etc/electrs/tls/fullchain.pem -noout -serial)\" != '$s1' ]"
t "  and the proxy serves the renewed certificate" tls_ok
t "status reports the last renewal check and its result" bash -c "sudo electrs-nginx status | grep -q '^last renewal check: .*(ok): renewed the certificate'"
sudo sed -i 's/^RENEW_BEFORE=.*/RENEW_BEFORE=30/' /etc/electrs/tls/renew.env
sudo sed -i 's#^CA_KEY=.*#CA_KEY=/tmp/elsewhere-key.pem#' /etc/electrs/tls/renew.env
t "status warns about a CA under /tmp (the timer cannot read it)" bash -c "sudo electrs-nginx status | grep -q 'WARNING: the CA is under /tmp'"
# a renewal that is due while the CA key is gone: the unit fails, status says so
sudo sed -i 's#^CA_KEY=.*#CA_KEY=/srv/electrs-test-ca/missing-key.pem#; s/^RENEW_BEFORE=.*/RENEW_BEFORE=500/' /etc/electrs/tls/renew.env
sudo systemctl start electrs-tls-renew.service >/dev/null 2>&1
t "a failed renewal shows in status as a warning" bash -c "sudo electrs-nginx status | grep -q 'WARNING: the last renewal check failed'"
sudo sed -i 's/^RENEW_BEFORE=.*/RENEW_BEFORE=30/' /etc/electrs/tls/renew.env
sudo systemctl reset-failed electrs-tls-renew.service 2>/dev/null
sudo sed -i "s#^CA_KEY=.*#CA_KEY=$CA/rootCA-key.pem#" /etc/electrs/tls/renew.env
sudo mv "$SITE" "$T/ours"; echo "# someone else's" | sudo tee "$SITE" >/dev/null
t "enable refuses to overwrite a foreign file" bash -c "! sudo electrs-nginx enable && grep -qx \"# someone else's\" \$SITE"
sudo mv -f "$T/ours" "$SITE"
sudo apt-get install -y --reinstall "$DEB" >/dev/null 2>&1
t "reinstall keeps the proxy enabled and the settings" bash -c "sudo head -1 \$SITE | grep -q electrs-nginx && sudo grep -q '^SERVER_NAME=electrs.test' $NG && sudo nginx -t"
[ -z "$BITCOIND" ] || sudo pkill -u electrs-test bitcoind

section "7. Remove, then install again"
sudo systemctl enable electrs-tls-renew.timer >/dev/null 2>&1   # as setup-tls --timer leaves it
inv0=$(systemctl show -P InvocationID electrs)
sudo apt-get remove -y electrs >/dev/null 2>&1
t "remove masks the service and the renewal timer" bash -c "[ \"\$(systemctl is-enabled electrs 2>&1)\" = masked ] && [ \"\$(systemctl is-enabled electrs-tls-renew.timer 2>&1)\" = masked ]"
sudo apt-get install -y "$DEB" >/dev/null 2>&1
t "installing again unmasks: the service is enabled" bash -c "[ \"\$(systemctl is-enabled electrs)\" = enabled ]"
inv1=$(systemctl show -P InvocationID electrs)
t "  and started anew (new invocation)" bash -c "[ -n '$inv1' ] && [ '$inv1' != '$inv0' ]"
t "  and the renewal timer is enabled and active again" bash -c "[ \"\$(systemctl is-enabled electrs-tls-renew.timer)\" = enabled ] && systemctl is-active electrs-tls-renew.timer"
t "  and the TLS proxy is still in place" bash -c "sudo head -1 \$SITE | grep -q electrs-nginx && sudo nginx -t"

section "8. Remove and purge"
sudo apt-get remove -y electrs >/dev/null 2>&1
t "remove stops the service" bash -c "! systemctl is-active electrs"
t "remove keeps the config and the index" bash -c "sudo test -f $CONF && sudo test -d /var/lib/electrs/bitcoin"
sudo apt-get purge -y electrs > "$T/purge.log" 2>&1
t "purge removes the config" bash -c "! sudo test -e /etc/electrs"
t "purge keeps the index and says so" bash -c "sudo test -d /var/lib/electrs/bitcoin && grep -q 'was kept' '$T/purge.log'"
t "purge keeps the electrs user" getent passwd electrs
t "no unit state left behind" bash -c "! systemctl list-unit-files electrs.service | grep -q masked"
t "purge removes the proxy, its stream block and the issued certificate" bash -c "! test -e \$SITE && ! test -e /etc/nginx/modules-enabled/90-electrs-stream.conf && ! sudo test -e /etc/electrs/tls && ! sudo test -e /etc/electrs/nginx.state"
t "nginx still valid after the purge" sudo nginx -t
if [ "$moved_hsk" = 1 ]; then sudo mv "$T/hsk.conf" "$HSK"; moved_hsk=0; sudo systemctl reload nginx; fi
sudo rm -rf /var/lib/electrs /srv/electrs-test /etc/systemd/system/electrs.service.d /srv/electrs-test-ca; sudo systemctl daemon-reload

printf '\n########## %s passed, %s failed\n' "$P" "$F"
for f in "${FAILS[@]}"; do echo "  FAILED: $f"; done
[ "$F" = 0 ]
