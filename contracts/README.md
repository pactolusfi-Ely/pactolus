# Pactolus contracts

Solidity 0.8.28, Foundry, `via_ir`, EVM `cancun`. Built against the **Uniswap v4** deployment on Elysium:

| | Address |
|---|---|
| PoolManager | `0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1` |
| StateView | `0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE` |

> **Not audited.** Launch with small deposit caps.

## Live: v4 (since 2026-12-10)

| Contract | Address |
|---|---|
| `PactolusFactoryV4` | `0x404cDED4099020B772Be60C1353daBf40a3eFB38` |
| `PactolusVaultV4` (implementation) | `0xB1661208eeD9320549A6c2b295314e521eb8C55E` |
| pHYPE-KNTQ (official) | `0xd4B9825a3f166A8021739d53C74c8730B320Ce51` |
| pHYPE-USDC (official) | `0xC8bB2D09438dFC69292969aE07e8B3E48e054f55` |

- **`src/PactolusVaultV4.sol`**: the v3 vault (slow anchor, keeper only picks *when*, guarded swap) as an EIP-1167 clone with `initialize()`, plus a second, one-sided **reserve (limit) position** (salt 1) next to the current price for whatever does not fit the base range's ratio. Fixes v3's idle leftover after a skipped rebalance swap. `redeploy()` (keeper, rate-limited) re-places the leftover without swapping. `creatorShareBps` of the performance fee accrues to the vault's creator (`claimCreatorFees()`).
- **`src/PactolusFactoryV4.sol`**: permissionless `createVault(key, width)` for initialised **hookless** pools; range centred on the current tick; one vault per (pool, width), except the owner may add more so nobody can squat a slot. Vault owner/keeper/fee recipient/perf fee come from timelocked factory defaults; `official` marks vaults Pactolus vouches for; `defaultCap` (0 at launch) means community vaults take deposits only once the owner sets a cap.
- **`test/PactolusVaultV4Fork.t.sol`**: mainnet-fork tests, including the v3 incident replayed on both versions (v3 44% idle, v4 ~0%).
- **`script/DeployV4.s.sol`** (deploy), **`script/LocalSetupV4.s.sol`** (anvil keeper rehearsal).

The sections below describe the original v1 design; v3/v4 keep its accounting and roles and add the anchor, the reserve position and the open factory.

## Files

| File | Purpose |
|---|---|
| `src/PactolusVault.sol` | One vault = one range position in one v4 pool, plus ERC-20 shares. |
| `src/PactolusFactory.sol` | Owner-only vault creation and the registry (`allVaults()`) that the site and keeper read. |
| `src/interfaces/IUniswapV4.sol` | `PoolKey`, `IPoolManager`, `IUnlockCallback`, `IStateView`. |
| `src/lib/` | `TickMath`, `FullMath`, `SafeCast`, etc. from v4-core and `LiquidityAmounts` from v4-periphery (imports adjusted, amount helpers ported in). |
| `test/PactolusVaultFork.t.sol` | Fork tests against Elysium mainnet (creates a fresh HYPE/mock-token pool on the real PoolManager). |
| `script/Deploy.s.sol` | Deploys the factory and optionally a first vault. |
| `script/LocalSetup.s.sol` | anvil rehearsal: test pool, factory, vault and a first deposit. |

## PactolusVault

### Accounting

```
total = idle balances + principal(position liquidity at current price) + pendingFees × (1 − perfFee)
share value = total × shares / totalSupply
```

- **First deposit:** liquidity is computed from `amount0Max` / `amount1Max` at the current price. Shares are `max(amount0, amount1)`, and `MIN_SHARES = 1000` of them are minted to `0xdead` to block share-price inflation.
- **Later deposits:**
  - fees are collected first (`_realiseFees`), so new depositors pay for fees already earned;
  - shares are `min(amount0Max·S/T0, amount1Max·S/T1)`;
  - the amounts pulled are rounded up in the vault's favour;
  - after minting, *all* idle balances are added to the position.
- **Withdraw:**
  - the holder gets `shares/S` of each idle balance, plus the principal from removing `shares/S` of the liquidity, plus `shares/S` of the whole position's net fees. Removing any liquidity in v4 pays out the entire position's fees, and the rest of those fees stay idle for the other holders.
  - It has no pause check and no reference check.
- **Performance fee:** taken whenever fees are realised (deposit, compound, rebalance, withdraw, or a fee change) and sent straight to `feeRecipient`.

### Functions

| Function | Access | Notes |
|---|---|---|
| `deposit(amount0Max, amount1Max, minShares, to)` | anyone | Payable. Native `currency0` needs `msg.value ≥ amount0Max`, and the excess is refunded. Reverts: `IsPaused`, `BadValue`, `StaleReference`, `PriceDeviation`, `ZeroShares`, `Slippage`, `CapExceeded`. |
| `withdraw(shares, amount0Min, amount1Min, to)` | share holder | Always available. Reverts only on `ZeroShares` or `Slippage` (and on an insufficient balance). |
| `compound()` | anyone | Requires not paused and a fresh reference. |
| `postReferencePrice(sqrtPriceX96)` | keeper / owner | Sets `refSqrtPriceX96`, `refUpdatedAt = now`. |
| `rebalance(newLower, newUpper, zeroForOne, swapAmount, sqrtPriceLimitX96)` | keeper / owner | Checks the reference → removes all liquidity (takes perf fee) → optional exact-input swap → **re-checks the reference** → adds everything in the new range. `sqrtPriceLimitX96 = 0` means no limit. |
| `setKeeper`, `setFeeRecipient`, `setCap`, `setPaused` | owner | `setCap(0)` closes deposits. |
| `setPerformanceFee(bps)` | owner | `≤ 2000`. Collects fees first, so earlier fees are charged at the old rate. |
| `setReferenceParams(maxAge, maxDevBps)` | owner | `30 s ≤ maxAge ≤ 1 day`, `0 < maxDevBps ≤ 2000`. Defaults: 15 min, 150 bps. |
| `transferOwnership(o)` / `acceptOwnership()` | owner / pending owner | Two-step transfer. |

Views: `getTotalAmounts()`, `pendingFees()`, `positionLiquidity()`, `sqrtPrice()`, `poolKey()`, `poolId`, `lower`, `upper`, plus all config fields and the standard ERC-20 views.

### Events

`Deposit`, `Withdraw`, `Rebalance(tick, lower, upper, total0, total1)`, `FeesEarned(fees0, fees1, perf0, perf1)`, `ReferencePrice(sqrtPriceX96)`, `ConfigChanged`, plus the ERC-20 `Transfer` and `Approval` events.

### Uniswap v4 integration

All pool interactions go through `poolManager.unlock` → `unlockCallback`, with action `0` = `modifyLiquidity` and action `1` = `swap`. The callback rejects any caller other than the PoolManager, and any call that arrives outside a vault-initiated unlock (`_inUnlock`). Deltas are settled per currency:

- native: `settle{value}`;
- ERC-20: `sync` → `transfer` → `settle`;
- positive deltas: `take`.

The position uses salt `bytes32(0)`, owned by the vault address.

## PactolusFactory

`createVault(key, lower, upper, perfFeeBps, cap, allowHooks, name, symbol)`, owner only:

- reverts `HookedPool` if `key.hooks != 0` and `allowHooks` is false. A hook can tax or block liquidity changes, so only allow ones you have reviewed;
- reverts `PoolNotInitialized` if the pool has no price;
- the new vault gets the factory's current `owner`, `keeper` and `feeRecipient`. Change them later per vault, or for future vaults with `setDefaults`.

## Roles and trust

| Role | Can | Cannot |
|---|---|---|
| **Holder** | Deposit, withdraw at any time, transfer shares. | — |
| **Keeper** | Post the reference price; rebalance within `maxDeviationBps` of it (checked before and after the swap). | Withdraw, mint, change config, send tokens anywhere. |
| **Owner** | Everything the keeper can do; pause deposits; set the cap, keeper, fee recipient, performance fee (≤ 20%) and reference params. | Withdraw user funds or touch withdrawals. |

**What a malicious keeper could still do:**
- post a reference that is wrong but stays within the deviation window it then trades against. Each rebalance swap can therefore lose up to about `maxDeviationBps` of the swapped amount, plus the pool fee;
- churn re-centres to bleed value through swap fees and impermanent loss.

Mitigations: the keeper key lives only on the keeper server, the owner can replace the keeper at once, and the caps stay small.

**Known limitations:**
- With no TWAP in v4, safety depends on a reference that is reasonably fresh.
- Fee-on-transfer and rebasing tokens are not supported.
- Hooked pools are blocked by default.

## Tests

```bash
forge test -vv    # forks Elysium mainnet via the `elysium` rpc endpoint
```

| Test | Covers |
|---|---|
| `test_fullLifecycle` | Deposit → swaps earn fees → compound → price push → keeper rebalance → withdraw, with accounting checks. |
| `test_withdrawWorksWhilePausedAndStale` | Withdrawal ignores pause and a stale reference. |
| `test_depositGuards` | Stale reference, price deviation after a 3,000 HYPE push, cap, slippage. |
| `test_onlyKeeperRebalances` | Access control on `rebalance` / `postReferencePrice`. |
| `test_hookedPoolsRejected` | Factory refuses hooked pools unless allowed. |

## Deploying

```bash
OWNER=0x… KEEPER=0x… FEE_RECIPIENT=0x… \
forge script script/Deploy.s.sol --rpc-url elysium --broadcast --private-key $DEPLOYER_KEY
```

Optional first vault in the same run. Its pair is always native HYPE (`currency0`) against `C1`, and it must be hookless:

| Var | Example (HYPE/USDC 0.3%) |
|---|---|
| `C1` | `0xb47c4c8f73f009cc0c0d3f92b388d13e293f0b65` |
| `FEE` | `3000` |
| `TS` | `60` |
| `LOWER` / `UPPER` | multiples of `TS` around the current tick |
| `CAP` | share cap in wei (keep it small at launch) |
| `PERF` | performance fee in bps, ≤ 2000 |
| `NAME` / `SYMBOL` | `Pactolus HYPE/USDC` / `pHYPE-USDC` |

Further vaults: call `factory.createVault(...)` from the owner. Each vault needs a reference price posted (by the keeper or owner) before the first deposit.
