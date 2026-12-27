#!/bin/sh
# Deploys one fee box on Elysium TESTNET. `node cli.js fee-box VAULT --elysium` prints the settings.
# OWNER: your wallet. It owns the shares in the box. ACCOUNT: the Hyperliquid account the fees go to. VAULT: the V9 vault. BOT: the bot's address.
# Everything after the command goes to `forge create`: nothing only shows what would be sent, `--broadcast --interactive` deploys.
set -eu
RPC=https://testnet-rpc.elysium.kinetiq.xyz
cd "$(dirname "$0")"
[ "$(cast chain-id --rpc-url $RPC)" = 99801 ] || { echo "This is not Elysium's testnet."; exit 1; }
exec forge create src/FeeBox.sol:FeeBox --rpc-url $RPC "$@" --constructor-args "$OWNER" "$VAULT" "$BOT" "$ACCOUNT"
