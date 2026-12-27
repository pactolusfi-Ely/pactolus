#!/bin/sh
# run.mjs on a local copy of the testnet, with stand-ins for the HyperCore reads. Sends nothing to any network.
set -eu
cd "$(dirname "$0")/.."
anvil --fork-url https://testnet-rpc.elysium.kinetiq.xyz --chain-id 99801 --port 8599 --silent & A=$!
trap 'kill $A' EXIT
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do cast chain-id --rpc-url http://127.0.0.1:8599 >/dev/null 2>&1 && break; sleep 1; done
node hyper/run.mjs --rehearse http://127.0.0.1:8599
