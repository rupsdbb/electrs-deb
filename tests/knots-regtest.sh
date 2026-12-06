#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# electrs against a Bitcoin Knots regtest node across the BLAKE2b fork (164-byte v2 headers).
# Runs as the calling user in a scratch directory; touches nothing else. No sudo.
#
#   tests/knots-regtest.sh <electrs binary> <bitcoind binary> [bitcoin-cli binary]
#
# Mines legacy blocks, then blocks past -testactivationheight=blake2b@FORK, and checks that
# electrs indexes both, serves the v2 headers byte for byte as Knots has them, finds a
# payment in a v2 block, keeps everything across a restart and follows a reorg of v2 blocks.
set -u
ELECTRS=$(readlink -f "${1:?usage: $0 <electrs> <bitcoind> [bitcoin-cli]}")
BITCOIND=$(readlink -f "${2:?usage: $0 <electrs> <bitcoind> [bitcoin-cli]}")
CLI=$(readlink -f "${3:-$(dirname "$BITCOIND")/bitcoin-cli}")
FORK=120
P=0 F=0 FAILS=()
pass() { echo "PASS: $*"; P=$((P + 1)); }
fail() { echo "FAIL: $*"; F=$((F + 1)); FAILS+=("$*"); }
eq() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi; }

T=$(mktemp -d)
EPID=""
cleanup() {
  [ -z "$EPID" ] || kill "$EPID" 2>/dev/null
  "$CLI" -regtest -datadir="$T/node" -rpcport=28443 stop >/dev/null 2>&1
  sleep 2; rm -rf "$T"
}
trap cleanup EXIT
mkdir -p "$T/node" "$T/db"
NODE_ARGS=(-regtest -datadir="$T/node" -rpcport=28443 -port=28444 -bind=127.0.0.1 -listen=1
           -rpcbind=127.0.0.1 -rpcallowip=127.0.0.1 -testactivationheight=blake2b@$FORK -fallbackfee=0.0001)
cli() { "$CLI" -regtest -datadir="$T/node" -rpcport=28443 "$@"; }
"$BITCOIND" "${NODE_ARGS[@]}" -daemon >/dev/null || { echo "bitcoind did not start"; exit 1; }
for _ in $(seq 60); do cli getblockcount >/dev/null 2>&1 && break; sleep 1; done
echo "node: $(cli -version | head -1)"

# Coinbase to OP_TRUE, spendable later without a wallet.
mine() { cli generatetodescriptor "$1" "raw(51)" >/dev/null; }
mine $((FORK - 20))

start_electrs() {
  "$ELECTRS" --skip-default-conf-files --network regtest --db-dir "$T/db" \
    --daemon-rpc-addr 127.0.0.1:28443 --daemon-p2p-addr 127.0.0.1:28444 \
    --cookie-file "$T/node/regtest/.cookie" --electrum-rpc-addr 127.0.0.1:28401 \
    --monitoring-addr 127.0.0.1:28424 --log-filters INFO >>"$T/electrs.log" 2>&1 &
  EPID=$!
}
stop_electrs() { kill "$EPID"; wait "$EPID" 2>/dev/null; EPID=""; }
rpc() {  # method params-json -> result json
  python3 -I - "$1" "$2" <<'EOF'
import json, socket, sys
s = socket.create_connection(("127.0.0.1", 28401), timeout=10)
s.sendall((json.dumps({"id": 1, "method": sys.argv[1], "params": json.loads(sys.argv[2])}) + "\n").encode())
r = json.loads(s.makefile().readline())
print(json.dumps(r.get("result", r.get("error"))))
EOF
}
tip() { rpc blockchain.headers.subscribe '[]' 2>/dev/null | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["height"])' 2>/dev/null; }
wait_tip() {  # height
  for _ in $(seq 120); do [ "$(tip)" = "$1" ] && return 0; sleep 1; done; return 1
}
header_hex() { rpc blockchain.block.header "[$1]" | python3 -I -c 'import json,sys; print(json.load(sys.stdin))'; }
knots_header() { cli getblockheader "$(cli getblockhash "$1")" false; }

start_electrs
if wait_tip $((FORK - 20)); then pass "indexes the legacy chain (height $((FORK - 20)))"; else fail "indexes the legacy chain"; tail -20 "$T/electrs.log"; exit 1; fi
eq "$(header_hex 50 | wc -c)" 161 "legacy header is 80 bytes"

mine 40   # crosses the fork at height FORK
H=$((FORK + 20))
if wait_tip $H; then pass "follows the chain across the BLAKE2b fork to $H"; else fail "follows the chain across the fork"; tail -20 "$T/electrs.log"; fi
eq "$(knots_header $((FORK - 1)) | wc -c)" 161 "Knots: block $((FORK - 1)) has a legacy header"
eq "$(knots_header $FORK | wc -c)" 329 "Knots: block $FORK has a 164-byte v2 header"
eq "$(header_hex $FORK)" "$(knots_header $FORK)" "electrs serves the first v2 header exactly as Knots has it"
eq "$(header_hex $H)" "$(knots_header $H)" "electrs serves the tip v2 header exactly as Knots has it"
eq "$(header_hex $((FORK - 1)))" "$(knots_header $((FORK - 1)))" "electrs serves the last legacy header exactly"
sub=$(rpc blockchain.headers.subscribe '[]')
eq "$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1])["hex"])' "$sub")" "$(knots_header $H)" "headers.subscribe returns the v2 tip header"
hdrs=$(rpc blockchain.block.headers "[$((FORK - 2)), 4]")
eq "$(python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]); print(d["count"], len(d["hex"])//2)' "$hdrs")" "4 $((2 * 80 + 2 * 164))" "block.headers spans the fork (2 legacy + 2 v2)"

# A payment inside a v2 block: a coinbase paid to a P2WSH address (mined after the fork).
SPK=0020$(printf '\x51' | sha256sum | cut -c1-64)   # P2WSH of OP_TRUE
cli generatetodescriptor 1 "raw($SPK)" >/dev/null; H=$((H + 1))
TXID=$(cli getblock "$(cli getblockhash $H)" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["tx"][0])')
wait_tip $H || fail "tip after the payment block"
SH=$(python3 -I -c 'import hashlib,sys; print(hashlib.sha256(bytes.fromhex(sys.argv[1])).digest()[::-1].hex())' "$SPK")
hist=$(rpc blockchain.scripthash.get_history "[\"$SH\"]")
eq "$(python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]); print(len(d), d[0]["tx_hash"], d[0]["height"]) if d else print(0)' "$hist")" "1 $TXID $H" "finds a payment confirmed in a v2 block"
pf=$(rpc blockchain.transaction.get_merkle "[\"$TXID\", $H]")
eq "$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1])["block_height"])' "$pf")" "$H" "merkle proof for a tx in a v2 block"
bal=$(rpc blockchain.scripthash.get_balance "[\"$SH\"]")
eq "$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1])["confirmed"] > 0)' "$bal")" "True" "balance of the address paid in a v2 block"

# Restart: v2 header rows read back from the database.
stop_electrs; start_electrs
if wait_tip $H; then pass "restart: reloads the index with v2 headers"; else fail "restart"; tail -20 "$T/electrs.log"; fi
eq "$(header_hex $H)" "$(knots_header $H)" "restart: v2 tip header unchanged"

# Reorg across v2 blocks: drop the last 3, mine 5 others.
# (to another script: blocks identical to the invalidated ones would be rejected)
cli invalidateblock "$(cli getblockhash $((H - 2)))"
cli generatetodescriptor 5 "raw(5152)" >/dev/null; H=$((H - 3 + 5))
if wait_tip $H; then pass "follows a 3-block reorg of v2 blocks"; else fail "reorg"; tail -20 "$T/electrs.log"; fi
eq "$(header_hex $H)" "$(knots_header $H)" "reorg: new v2 tip header matches Knots"
eq "$(header_hex $((H - 4)))" "$(knots_header $((H - 4)))" "reorg: replaced block's header matches Knots"

if grep -qiE 'panicked|error:' "$T/electrs.log"; then fail "electrs log has errors"; grep -iE 'panicked|error:' "$T/electrs.log" | head -5
else pass "electrs log has no errors"; fi

printf '\n%s passed, %s failed\n' "$P" "$F"
for f in "${FAILS[@]}"; do echo "  FAILED: $f"; done
[ "$F" = 0 ]
