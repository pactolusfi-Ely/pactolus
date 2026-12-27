#!/bin/sh
# Deploys one box on Elysium TESTNET. It links itself to the HyperCore account. `node cli.js box --elysium` prints the settings.
# (Not a forge script: that runs the constructor on this computer first, where Elysium's system contracts do not exist.)
# SIDE: long (also without it) or short. It is fixed for this box. A coin has one position for each account: never both for one coin on one account.
# OWNER, ACCOUNT: your wallet, and the HyperCore account that trades (your wallet too, or your home account). BOT: the bot's address. ASSET, SZ_DECIMALS, MAX_LEVERAGE: the market,
# and the exchange's own highest leverage there.
# ALLOWANCE_USD: dollars of orders the bot may send in all. Everything after the command goes to `forge create`:
# nothing: only shows what would be sent. `--broadcast --interactive` asks for the owner's key and deploys.
set -eu
RPC=https://testnet-rpc.elysium.kinetiq.xyz
cd "$(dirname "$0")"
[ "$(cast chain-id --rpc-url $RPC)" = 99801 ] || { echo "This is not Elysium's testnet."; exit 1; }
case "${SIDE:-long}" in long) BOX=LongBox ;; short) BOX=ShortBox ;; *) echo "SIDE is long or short."; exit 1 ;; esac
exec forge create src/$BOX.sol:$BOX --rpc-url $RPC "$@" \
  --constructor-args "$OWNER" "$ACCOUNT" "$BOT" "$ASSET" "$SZ_DECIMALS" "$MAX_LEVERAGE" "${ALLOWANCE_USD}000000"
