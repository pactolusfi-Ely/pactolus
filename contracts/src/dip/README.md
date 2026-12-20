# Pactolus Dip / Take-profit vault

**A limit order that earns fees.** Uniswap v4 has no native limit orders on Elysium. This contract gives you one:
your order sits in the pool as a one-sided liquidity band, earns LP fees while traders cross it, and is pulled out
as soon as it has fully converted, so it can't flip back when the price returns.

> Not audited. Not a yield product: one clean crossing earns ~0.3% of the order. The fees are a bonus on top of
> the fill. Launch with small `minAmount`s and watch it.

## Order types (HYPE/USDC 0.3% pool: token0 = native HYPE, token1 = USDC)

| Order | `sell0` | Deposit | Band | Filled when | You get |
|---|---|---|---|---|---|
| Buy the dip | `false` | USDC | below the price (`upper <= tick`) | `tick < lower` | HYPE + fees |
| Take profit | `true` | HYPE | above the price (`tick < lower`) | `tick >= upper` | USDC + fees |

Backtested defaults (see the research report): dip = offset 0-2% below the price, width 2-5%, trailing on (at most
~5%/day); take-profit = 5% above, 5% wide, no trailing. 1% is ~100 ticks; ticks must be multiples of 60.

## Design: one position per order

Users join at different prices, so a pooled NAV vault would mix fills that happened at different levels. Instead
every `place()` creates an **order** with its own v4 position, owned by this contract and keyed by
`salt = orderId`. Orders never share liquidity, fills or fees; v4 tracks each one's fees separately. There are no
shares and no epochs. The cost is gas per order (one `modifyLiquidity` to place, one to settle/cancel) and that the
keeper trails orders one at a time.

Lifecycle: `Open` -> (`settle`) `Filled` -> (`claim`) `Closed`, or `Open`/`Filled` -> (`cancel`) `Closed`.

| Function | Who | What |
|---|---|---|
| `place(sell0, lower, upper, amountIn, trailing, capTick)` | anyone (not while paused) | Pulls the input token (native HYPE as `msg.value`) and mints a band entirely on the input side of the price. Rounding dust (~1e-6) stays credited to the order. |
| `settle(id)` / `settleMany(ids)` | **anyone** | Once the order is 100% output token: removes the liquidity, credits output + net fees to the order. Keepers call it right after a fill ("exit on fill"). |
| `claim(id, to)` | order owner | Pays out a settled order. |
| `cancel(id, to, min0, min1)` | order owner | Any time, even while paused: removes the band at the current price (input, output or a mix if partly filled) + net fees. `min0/min1` guard against a price push just before the cancel. |
| `trail(id, newLower)` | keeper (not while paused) | See below. |
| `poke()` | **anyone** | Records the current tick in the trailing observation window (see below). |
| `orderValue(id)`, `pendingFees(id)`, `isFilled(id)`, `ordersOf(user)`, `getOrder(id)`, `obs()` | view | For the UI and the keeper. |

### Trailing (opt-in per order)

The keeper may move a band, same width, toward the price, only if:
- the order is `Open`, opted in (`trailing = true`) and **still 100% input token** (dip: `tick >= upper`);
- the new band is still entirely on the input side of the price (never into or across it);
- it moves toward the price by at most `o.drift * min(time since last move, 1 day) / 1 day` (no banking of unused
  drift; 488 ticks is ~5%). `o.drift` is `maxDriftTicksPerDay` snapshotted at placement;
- it stays within the owner's `capTick`: a dip band's upper edge never goes above `capTick`, a take-profit band's
  lower edge never goes below it. This is the worst price the owner accepts. `place()` requires, when trailing,
  a tick-aligned `capTick` with `upper <= capTick <= currentTick + maxCapOffsetTicks` (dip) or
  `currentTick - maxCapOffsetTicks <= capTick <= lower` (take profit). `maxCapOffsetTicks` defaults to 2000
  (~22%), owner-settable up to 4000. So a dip band can follow a rally above the placement price, up to the cap.
  Sentinels like `0` or `type(int24).max` are out of range and revert. Without trailing `capTick` is ignored and
  stored as 0;
- it stays at least `o.trailBuffer` ticks (snapshot of `trailBufferTicks`, default 100) beyond the **observation
  window**: dip `newUpper + buffer <= obs.low`, take profit `newLower - buffer >= obs.high`;
- the observation window is at least `minObsAge` old (default 10 min), else `ObsNotReady`.

**Observation window.** `obs = (low, high, start)`: the lowest/highest tick seen by `poke()`, `place()` and
`trail()` since `start`. Observations inside a live window only widen it; the first observation after `maxObsAge`
(default 6 h) starts a new window. Why: before the review fix a keeper could push the spot price up, trail a dip
band to just under it and sell back into the band in one block (D-1). Now the band is measured against the window
low, which includes every observation over at least `minObsAge`; one honest observation at the real price (any
`poke()`, any user's `place()`) caps it, and a same-block push can only raise spot, not the low. A keeper that is
the only observer could still seed a new window with a pushed price (see the residual risk below). Anyone can
`poke()`; widening a window only restricts trailing, and a live window can't be restarted, so poking is not a
griefing lever. The owner sets `setTrailGuard(buffer, minAge, maxAge)`: buffer 10..2000 ticks (new orders
only), minAge 1 min..1 day, maxAge in (minAge, 7 days].

Removing and re-adding collects fees; fees in the input token go back into the band, fees in the output token stay
credited to the order.

### Fees and admin

- Performance fee `perfFeeBps` (10% at launch, max 20%) of **LP fees only**, taken when fees are collected (settle,
  cancel, trail). Snapshotted per order at placement: changing it never affects open orders. `feeRecipient` claims
  with `claimProtocolFees`.
- Owner (two-step transfer, `OwnershipTransferStarted` / `OwnershipTransferred` events): keeper, fee recipient, perf fee (new orders), `maxDriftTicksPerDay` (max 1000 ticks, new orders only), trail guard,
  `minAmount0/1`, unpause. Keeper or owner can pause. Pause blocks `place` and `trail` only.
- Nobody but the order owner can move an order's funds out; `settle` only moves them from the pool into the order's
  claimable balance.

## Safety notes

- **Residual trailing risk (review D-1, accepted).** There is no manipulation-resistant oracle on Elysium (the pool
  is hookless, no TWAP). A *malicious keeper that is the only observer* can seed a window with a pushed price
  (pump, `poke`, dump back), wait `minObsAge`, pump again, trail up to one day of drift above the real price and
  sell into the band. `test_residual_looseCapSoleObserver` measures it on a 100k USDC dip with a loose cap:
  keeper about +630 USDC, owner about 95 bps under spot. The profit grows with order size while the pump cost does
  not. Bounds and mitigations: the keeper is owner-appointed; per-order drift snapshot (one day max per trail);
  `capTick`; any honest observation in the window (keeper bot, frontend backend, any user's `place()` or `poke()`)
  defeats it (`test_regression_keeperPumpTrailDump`). Owners who don't trust the keeper should use a tight cap
  (`floor(tick)`) or no trailing. A real fix needs an oracle (for example a v3 TWAP), which is not done here.

- **Hookless pools only** (constructor refuses a hooked key): a hook could block removals or skim liquidity.
- One vault per pool; the vault holds every order's claimable balance in the same contract. `_deploy` reverts if a
  mint would ever cost more than the order holds or touch the other token, so one order can't spend another's funds.
- `nonReentrant` on every state-changing entry point; state is cleared before native HYPE is sent; `receive()` only
  accepts HYPE from the PoolManager; `unlockCallback` only runs inside the vault's own `unlock`.
- A receiver that rejects HYPE only blocks its own `cancel`/`claim` (pass another `to`).
- **Pushed fills are real fills.** Someone can swap the price through a band, `settle`, and swap back in one
  transaction. The owner still gets exactly what a limit order at that band pays (the band's prices), and the
  pusher pays the swap fees both ways. That is the product working, not a loss.
- A band fills only once the price crosses its **far** edge, while a limit order fills at its price. The average
  fill is the band's midpoint (geometric). Narrow bands behave more like a limit order.

## Tests

`test/dip/PactolusRangeOrdersFork.t.sol`, on an Elysium fork against the live HYPE/USDC 0.3% pool:

```
forge test --match-path test/dip/PactolusRangeOrdersFork.t.sol
```

Covers: dip fill -> permissionless settle -> claim HYPE (bought below the start price; a bounce after settle can't
un-convert); take-profit mirror (sold >5% above start); `settleMany` skipping unfilled orders; orders placed at
different prices stay isolated; cancel of an unfilled order returns the input; partial fill cancel returns both
tokens with slippage guard; fee accounting (perf fee = 10% of collected fees, solvency check, protocol claim);
perf fee and drift/buffer snapshots; trailing for both sides, including above the placement price on a rally (rate limit, one-day cap, keeper only, opt-in, capTick
validation and limit, observation window and buffer, not once partly filled); the review PoC for D-1 as a
regression test (`test_regression_keeperPumpTrailDump`) and the measured residual
(`test_residual_looseCapSoleObserver`); access control and pause; place validation; re-entrancy from native HYPE transfers on cancel
and claim.

## Not done / open

- Deployment: `script/DeployRangeOrders.s.sol`; keeper: `keeper/dip-keeper/` (settles fills every block, pokes the
  observation window, trails opted-in dip orders; see its README and CONTRACT-NOTES.txt).
- The keeper can still re-pause after the owner unpauses (only `place`/`trail` are blocked); the owner replaces the
  keeper if that happens.
- Orders are not transferable (no ERC721); `owner` is fixed at placement.
- No expiry; orders live until filled or cancelled.
- Single pool per deployment; no factory.
- Not audited.

## Changes after review

Fixes for the private review (D-1 Medium, D-3 Low, D-4/D-5 Info). Interface changes for keepers, UIs and scripts:

- `place(...)` signature unchanged, but with `trailing = true` it now reverts `BadRange` unless `capTick` is a
  multiple of `tickSpacing` and `upper <= capTick <= currentTick + maxCapOffsetTicks` (dip) /
  `currentTick - maxCapOffsetTicks <= capTick <= lower` (take profit). `capTick = 0` / `type(int24).max` no
  longer work as "no limit". With `trailing = false` `capTick` is ignored and stored as 0. UI: default a trailing
  dip's cap to e.g. `floor(tick) + ~1000` (aligned) or let the user pick, within the offset.
- New `maxCapOffsetTicks()` (default 2000), `MAX_CAP_OFFSET` (4000), owner `setMaxCapOffsetTicks(uint16)`.
- `trail(id, newLower)` signature unchanged; new revert `ObsNotReady()` (observation window younger than
  `minObsAge`: call `poke()` and retry after `minObsAge`) and a new `NotTrailable` condition: dip
  `newUpper + o.trailBuffer <= obs.low`, take profit `newLower - o.trailBuffer >= obs.high` (the window includes the
  current tick).
- New `poke()` (permissionless), `obs()` view returning `(int24 low, int24 high, uint64 start)`,
  `minObsAge()`, `maxObsAge()`, `trailBufferTicks()`, constants `MIN_TRAIL_BUFFER`/`MAX_TRAIL_BUFFER`, owner
  `setTrailGuard(uint16 buffer, uint32 minAge, uint32 maxAge)`, event `ObservationWindow(int24 tick, uint64 start)`.
- `Order` struct gains two fields, `uint16 drift`, `uint16 trailBuffer` (per-order snapshots), placed **right after
  `liquidity`** (so they pack into the same storage slot), i.e. the tuple is now `(owner, sell0, trail, status,
  perfFeeBps, lower, upper, capTick, movedAt, liquidity, drift, trailBuffer, amountIn, owed0, owed1)`. The ABI of
  `getOrder(id)` and of the public `orders(id)` getter changes accordingly: decoders that only append two fields
  read wrong values without reverting.
- Drift is per order: `setMaxDriftTicksPerDay` only affects orders placed afterwards.
- `transferOwnership` emits `OwnershipTransferStarted(from, to)`.
- Constructor unchanged (guard defaults: buffer 100 ticks, minObsAge 10 min, maxObsAge 6 h; the first window
  starts at deployment).

Keeper loop after the change: if `block.timestamp > obs.start + maxObsAge`, `poke()`; once
`block.timestamp >= obs.start + minObsAge`, for each trailing dip order target
`newUpper = min(capTick, floor(obs.low - trailBuffer), upper + drift allowance)` (tick-aligned, never lower than
the current upper) and call `trail(id, newUpper - width)`; read `obs.low` fresh since the call adds the current
tick. Mirror for take-profit orders with `obs.high`.
