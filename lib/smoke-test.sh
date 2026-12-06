#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Smoke test of the staged electrs package, before it is built:
#   smoke-test.sh <staging-root> <expected-version>
# The binary's libraries resolve; --version reports the expected version; with the package's
# default configuration and no bitcoind reachable, electrs parses the configuration, opens
# (creates) its index database and then fails on the missing daemon, not earlier. It runs in
# a network namespace with only loopback.
set -euo pipefail
ST=$1; WANT=$2
B=$ST/usr/bin/electrs
fail() { echo "SMOKE FAIL: $*" >&2; exit 1; }

[ -x "$B" ] || fail "no executable usr/bin/electrs"
if ldd "$B" | grep -q 'not found'; then ldd "$B" >&2; fail "unresolved libraries"; fi
got=$("$B" --skip-default-conf-files --version 2>&1) || fail "--version failed: $got"
[ "$got" = "v$WANT" ] || fail "--version says '$got', expected 'v$WANT'"
echo "version: $got"

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
# The package's default configuration, with the paths moved into the scratch directory.
sed -e "s#/var/lib/electrs#$T/db#" -e "s#^cookie_file = .*#cookie_file = \"$T/cookie\"#" \
  "$ST/usr/share/electrs/config.toml" > "$T/config.toml"
echo '__cookie__:smoke' > "$T/cookie"
mkdir -p "$T/db"
rc=0
( cd "$T" && HOME=$T timeout 20 unshare -rn sh -c 'ip link set lo up 2>/dev/null; exec "$0" --conf "$1" --skip-default-conf-files' \
    "$B" "$T/config.toml" ) > "$T/log" 2>&1 || rc=$?
# electrs's own output is shown only when the test fails: on success it always ends with
# "Error: electrs failed ... daemon not available", which is the expected result here.
show() { echo "electrs's output:" >&2; sed 's/^/  | /' "$T/log" | tail -n 15 >&2; }
[ "$rc" != 124 ] || { show; fail "electrs neither failed nor came up within 20 s"; }
# (not just "daemon": electrs's startup line always names daemon_rpc_addr)
grep -qE 'daemon not available|Connection refused' "$T/log" || { show; fail "electrs did not get as far as contacting bitcoind"; }
[ -f "$T/db/bitcoin/CURRENT" ] || { show; fail "electrs did not open its index database in $T/db/bitcoin"; }
echo "smoke test OK: config parsed, index database created, then stopped at the missing bitcoind (expected: none runs here)"
