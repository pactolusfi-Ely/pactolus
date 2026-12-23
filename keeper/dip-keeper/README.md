# dip-keeper

Keeper for `PactolusRangeOrders` (buy-the-dip / take-profit orders on the HYPE/USDC 0.3% Uniswap v4 pool). Contract and
design: `contracts/src/dip/README.md`. Deploy script: `contracts/script/DeployRangeOrders.s.sol`.

What it does, every block:

1. **Settle.** Reads the pool tick (StateView `getSlot0`) and every open order (multicall `getOrder`). Orders the price
   has fully crossed (dip: `tick < lower`; take-profit: `tick >= upper`) are settled with `settleMany()`, the largest
   first, as many as the gas in the wallet is good for. The last `SETTLE_RESERVE` HYPE are kept for orders of at least
   `SMALL_USD`; smaller ones then wait until there is gas again. Anyone else may settle, too.
2. **Poke + trail.** The contract measures every trail against an *observation window* (`obs()` = lowest/highest tick
   seen since `obs.start`; it has to be `minObsAge` old, and a new one starts after `maxObsAge`). The keeper opens a new
   window once the old one is over and widens a live one when the price leaves it (at most every `POKE_WIDEN_S`).
   Opted-in orders that are still 100% input token move (same width) toward a reference price, within the contract's
   limits: the order's own `drift` (at most ~5% a day at 488), the owner's `capTick`, and `trailBuffer` ticks away from
   the window's low (dips) / high (take-profits). The keeper keeps the gap the owner chose at placement. The reference is
   the median pool tick over the last `REF_SAMPLES` blocks; the live tick has to agree with it (`STABLE_TICKS`) and, with
   `HL_CHECK=1`, so does the Hyperliquid HYPE mid (`HL_MAX_DEV_BPS`). Dip orders trail by default, take-profit orders
   only with `TRAIL_TP=1`. One trail per block; settles always go first.
3. **Health.** JSON log lines on stdout. `STATUS_FILE` holds `{ok, updated, problems, ...}`: `updated` is the time of the
   last block that was worked through completely, so it stands still when the bot or its node does (the shape `alerts.js`
   reads via `KEEPER_STATUS`). Optional `HEALTH_PORT` serves the same on 127.0.0.1, HTTP 503 while `ok` is false.
   `node health.js` reads the files of both programs, prints a line for each and ends with code 1 if something is wrong.
   Alerts go to Telegram like `alerts.js` (`TELEGRAM_BOT_TOKEN` + `TELEGRAM_CHAT_ID`), otherwise to the log only: each problem on
   its own, again every `ALERT_REPEAT_S` while it lasts, and once when it is over.

An order counts as known only once it has really been read; what the node could not answer is asked again at the next block.
One that stays unread for more than `UNREAD_S` is reported and makes `ok` false.
If the contract refuses a batch, each order is tried alone, the others are settled, and the refused one is tried again later.

## The observer (poker.js)

A second program with its own key. It looks every `CHECK_S` (60 s, reads only) and sends `poke()` only when that changes something:

- no open order that can still follow the price: nothing;
- window open: the pool is at least `STEP_TICKS` (10) outside of what the window has recorded, on the side that matters. That is
  always recorded, whatever other markets say;
- window over: opens a new one, only while the pool agrees with Hyperliquid (`HL_MAX_DEV_BPS`).

Above `MAX_GAS_GWEI` (5) it sends nothing and says so. `STATUS_FILE` (`/var/lib/pactolus/dip-poker.json`), `HEALTH_PORT`,
`STALL_S` (180), `UNREAD_S` (60), `MIN_BALANCE` (0.002) as above. `INTERVAL_S` is no longer used.

Dry run is the default: it reads, picks actions, simulates them as the keeper (`eth_call`) and logs `dry_run`, but sends
nothing. Sending needs `DRY_RUN=0` and `KEEPER_PRIVATE_KEY`.

## Run

Uses `../node_modules` (viem 2.21, same as `keeper.js`).

```
cd keeper/dip-keeper
RPC_URL=https://rpc.elysium.kinetiq.xyz VAULT=0x... node dip-keeper.js                  # dry run
RPC_URL=... VAULT=0x... KEEPER_PRIVATE_KEY=0x... DRY_RUN=0 START_BLOCK=<deploy block> node dip-keeper.js
```

| Env | Default | |
|---|---|---|
| `RPC_URL`, `VAULT` | required | |
| `DRY_RUN` | `1` | anything but `0` sends nothing |
| `KEEPER_PRIVATE_KEY` | - | required with `DRY_RUN=0`; must be `vault.keeper()` to trail (any wallet can settle) |
| `KEEPER_ADDRESS` | `vault.keeper()` | identity for dry-run simulations without a key |
| `POLL_MS` | `1000` | how often to look for a new block |
| `START_BLOCK` | `0` | vault deploy block (printed by the deploy script); only used to find placement prices of orders the keeper didn't see placed |
| `BATCH_MAX` | `40` | orders per `settleMany` |
| `TRAIL` / `TRAIL_TP` | `1` / `0` | trail dip orders / also take-profit orders |
| `TRAIL_MIN_TICKS` | `60` | smallest move worth a tx |
| `TRAIL_COOLDOWN_S` | `1800` | per order, between trails (chain time). Drift isn't banked past a day, so anything under ~3 h loses nothing |
| `POKE_WIDEN_S` | `600` | at most this often, poke a live window when the tick is below `obs.low` (dips) / above `obs.high` (TPs) |
| `POKE_WIDEN_TICKS` | `10` | and only when it is at least this far outside |
| `OBS_END_MARGIN_S` | `15` | no trail this close to the window's expiry (the next block could start a new window and revert) |
| `DEFAULT_GAP_TICKS` | `120` | gap kept when the placement price is unknown (~1.2%) |
| `REF_SAMPLES` / `STABLE_TICKS` | `60` / `50` | reference median window (blocks) / live-vs-median tolerance (~0.5%) |
| `HL_CHECK`, `HL_URL`, `HL_COIN`, `HL_MAX_DEV_BPS` | `1`, `https://api.hyperliquid.xyz/info`, `HYPE`, `150` | Hyperliquid sanity check before trailing (not before settling) |
| `MAX_GAS_GWEI` / `SETTLE_MAX_GAS_GWEI` | `100` / `1000` | gas price above which trails / settles wait |
| `MIN_BALANCE` | `0.05` | HYPE; below it trailing stops (settles continue) + alert |
| `TRAIL_GAS_BUDGET` | `0.5` | HYPE per rolling 24 h on trails and pokes (~38k gas each); settles are never budgeted |
| `SETTLE_RESERVE` / `SMALL_USD` | `0.015` / `10` | HYPE kept for larger orders / what counts as small, in USD |
| `UNREAD_S` | `60` | an order that could not be read for this long = not ok |
| `STALL_S` / `ALERT_REPEAT_S` | `60` / `21600` | no block worked through for this long = not ok / how often a lasting problem is repeated |
| `STATUS_FILE` | `/var/lib/pactolus/dip-keeper.json` | health JSON, every block and every 5 s |
| `STATE_FILE` | `/var/lib/pactolus/dip-keeper-state.json` | per-order gaps + trail spend (survives restarts) |
| `HEALTH_PORT` | off | HTTP health on 127.0.0.1 |
| `TELEGRAM_BOT_TOKEN`, `TELEGRAM_CHAT_ID`, `ALERT_ACTIVITY` | - | alerts |

## Deploy (contract)

```
cd contracts
# dry run (default; simulates against the chain, sends nothing)
OWNER=0x.. KEEPER=0x.. TREASURY=0x.. forge script script/DeployRangeOrders.s.sol --rpc-url elysium --sender 0x<deployer>
# real deployment, after the dry run checks out (hardware wallet / keystore, never a raw key on the command line)
OWNER=0x.. KEEPER=0x.. TREASURY=0x.. PERF_FEE_BPS=1000 MAX_DRIFT_TICKS=488 MIN_AMOUNT0=10000000000000000 MIN_AMOUNT1=1000000 \
  forge script script/DeployRangeOrders.s.sol --rpc-url elysium --ledger --sender 0x<deployer> --broadcast
```

Trailing guard (optional; only when `--sender` is `OWNER`, else the owner calls the setters later):
`TRAIL_BUFFER_TICKS` (100), `MIN_OBS_AGE_S` (600), `MAX_OBS_AGE_S` (21600), `MAX_CAP_OFFSET_TICKS` (2000); defaults
are the contract's and are read back after the deploy.

The script refuses another chain (`EXPECT_CHAIN_ID`, default 99901), checks the pool key hashes to the live pool id
and the pool is initialised, then reads back roles and config after the deploy and prints the deploy block.

## Tests

`npm test` runs both programs against a small stand-in for the chain (`test/fakechain.js`), without a network. `BOT_DIR=<folder>` runs the
same tests against another version of them.

## End-to-end test (local anvil fork)

```
anvil --fork-url https://rpc.elysium.kinetiq.xyz --port 8545 --block-time 1
cd contracts && forge build
# anvil test keys #0 (owner/deployer), #1 (keeper), #2 (treasury)
OWNER=0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 KEEPER=0x70997970C51812dc3A010C7d01b50e0d17dc79C8 \
TREASURY=0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC forge script script/DeployRangeOrders.s.sol \
  --rpc-url http://127.0.0.1:8545 --broadcast --private-key <anvil test key #0>
cd ../keeper/dip-keeper
RPC_URL=http://127.0.0.1:8545 VAULT=<vault> KEEPER_PRIVATE_KEY=<anvil test key #1> DRY_RUN=0 \
  REF_SAMPLES=5 TRAIL_COOLDOWN_S=60 HL_MAX_DEV_BPS=500 STATUS_FILE=/tmp/dk.json STATE_FILE=/tmp/dks.json node dip-keeper.js &
RPC_URL=http://127.0.0.1:8545 VAULT=<vault> node e2e.js
```

`e2e.js` (refuses anything but a localhost RPC) deploys the fork test's `Trader` swap helper, funds anvil test key #3
(USDC via `anvil_setStorageAt`, balance mapping at slot 51), places a trailing dip 120 ticks below (5% wide), a
trailing dip 300 ticks below, and a take-profit 5% above; jumps 6 h and lifts the price ~1% (keeper trails); pushes the
price down through the first dip band (keeper settles), bounces it back and claims; pushes it up through the
take-profit band (keeper settles) and claims. It also checks that nothing trails before the observation window is
`minObsAge` old, and that the trailed band ends at least `trailBuffer` below `obs.low`. Exit code 0 = all checks passed.

## Production checklist

- [ ] Dry run of the deploy script; check owner (multisig), keeper, treasury, fees and limits. Note the vault address and
      deploy block (`START_BLOCK`).
- [ ] A wallet of its own for each program, used for nothing else. Keys in a root-only env file read by systemd, never in
      the repo or on a command line.
- [ ] `DRY_RUN=1` for a day: `dry_run` lines as expected, no `error` lines.
- [ ] systemd units with `Restart=always`, `DRY_RUN=0`. Both need to create files in the folder of their `STATUS_FILE` and
      `STATE_FILE`.
- [ ] Something that runs `node health.js` regularly and passes on when it ends with code 1, or the Telegram variables.
- [ ] A reliable RPC endpoint.

Not audited.
