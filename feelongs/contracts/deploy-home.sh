#!/bin/sh
# Deploys one home account at the same address on HyperEVM TESTNET and Elysium TESTNET. `node cli.js home --elysium` prints the settings.
# OWNER: your wallet, the only one that can take money out freely. BOT: the bot's address. ASSETS: the perps it may have longs in.
# VERSION: 1 (also without it), or 2 for a home account that may have shorts too. The two are different addresses.
# What comes after the command goes to `cast send`: `--interactive` asks for a key, once per chain. Any wallet with a little test HYPE may do it.
# If HyperEVM's normal blocks are too full for it, just run it again: a chain that has it already is left alone.
set -eu
cd "$(dirname "$0")"
DEPLOYER=0x4e59b44847b379578588920cA78FbF26c0B4956C
SALT=0x0000000000000000000000000000000000000000000000000000000000000000
case "${VERSION:-1}" in 1) FILE=home.json ;; 2) FILE=home2.json ;; *) echo "VERSION is 1 or 2."; exit 1 ;; esac
CODE=$(sed -n 's/.*"creation": "0x\([0-9a-f]*\)".*/\1/p' ../$FILE)
ARGS=$(cast abi-encode "f(address,address,uint32[])" "$OWNER" "$BOT" "$ASSETS")
DATA="$SALT$CODE${ARGS#0x}"
HOME_AT=$(cast create2 --deployer $DEPLOYER --salt $SALT --init-code "0x$CODE${ARGS#0x}" | sed -n 's/^Address: //p')
[ -n "$HOME_AT" ] || HOME_AT=$(cast create2 --deployer $DEPLOYER --salt $SALT --init-code "0x$CODE${ARGS#0x}")
# Money for an account that does not exist yet is not credited, and only this order was tried. So the account first.
ROLE=$(curl -s https://api.hyperliquid-testnet.xyz/info -H 'content-type: application/json' -d "{\"type\":\"userRole\",\"user\":\"$HOME_AT\"}")
case "$ROLE" in *'"user"'*) ;; *) echo "$HOME_AT has no account on Hyperliquid's testnet yet. Send it 1.10 USDC there first."; exit 1 ;; esac
for CHAIN in "998 https://rpc.hyperliquid-testnet.xyz/evm" "99801 https://testnet-rpc.elysium.kinetiq.xyz"; do
  ID=${CHAIN%% *}; RPC=${CHAIN#* }
  [ "$(cast chain-id --rpc-url "$RPC")" = "$ID" ] || { echo "This is not chain $ID."; exit 1; }
  if [ "$(cast code "$HOME_AT" --rpc-url "$RPC")" != 0x ]; then echo "Chain $ID: it is there already."; continue; fi
  cast send $DEPLOYER "$DATA" --rpc-url "$RPC" "$@" > /dev/null
  [ "$(cast code "$HOME_AT" --rpc-url "$RPC")" != 0x ] || { echo "Chain $ID: it did not get in."; exit 1; }
  echo "Chain $ID: there now."
done
echo "Home account: $HOME_AT"
