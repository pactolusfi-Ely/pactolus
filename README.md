# Pactolus — Smart Contract Audit Scope (V8)

**Chain:** Elysium (chain id 99901)
**This branch:** `audit-scope`. It contains **only** the in-scope files, taken unchanged from tag `audit-v1` (commit `200cab2`) of github.com/pactolusfi-Ely/pactolus.
**Folder:** `src/` (everything in `src/` is in scope; `src/lib` and `src/interfaces` are check-only)
**Compiler / tooling:** Foundry (`forge build`, `forge test`), fork tests against Elysium mainnet

## 1. What Pactolus is

Pactolus runs auto-ranging liquidity vaults on Uniswap v4 pools. Users deposit two tokens in any ratio and receive ERC-20 shares. A keeper bot keeps the vault's liquidity range centred on the price, and the vault compounds swap fees back into the position. A performance fee (hard cap 20%) on earned swap fees goes to a fee router. The router swaps it to USDC and pays it to PCTLS stakers.

Pactolus is consolidating on **V8**. Older vault versions (V1–V7) will be closed to deposits and users will be asked to withdraw and move to V8. **Only the V8 stack is in scope.**

## 2. In-scope files (~2,780 lines)

| File | Lines | Contracts | Deployed |
|---|---:|---|---|
| `PactolusVaultV8.sol` | 1,048 | `PactolusVaultV8Base`, `PactolusVaultV8` (vault, EIP-1167 clone target), `PactolusVaultV8Module` (delegatecalled admin/income/migration module) | impl `0x1b26602B78080A3Df740F91786a4cb362b1584c8`, module `0xaf86395295b00132f964e633fe00af95bde3155a` |
| `PactolusFactoryV8.sol` | 244 | `PactolusFactoryV8`: vaults on hookless pools and pools with an allowlisted hook | `0xd3D4CA4Bc6EC2C1220B1C0d7D594F309AC7aD27B` |
| `PactolusFactoryNest.sol` | 282 | `PactolusFactoryNest`: V8 vaults on Nest's hooked v4 pools; pins Nest's hook implementation and pauses vaults if it changes | `0x7F055cE3c20ca04E3C1f2b6bb91b5937e888bfDA` |
| `PactolusExitsV8.sol` | 297 | `PactolusExitsV8`: user stop-loss / take-profit orders on vault shares | `0xA92d329108eE7aD45527Cff0aF9D5325117AD213` |
| `PactolusMathV7.sol` + `PactolusPricer.sol` | 124 | Pure math for any-ratio deposits (swap plan, anchor price, drift). Used by V8 despite the name | `0xFE5Cf62B1Df1b506871a73ADb60633029a1994A3` |
| `PactolusFeeRouterV2.sol` | 434 | Receives performance fees, swaps routed tokens to USDC through v4 pools, pays stakers. Owner can add (24h timelock) or remove routes; no fund access | `0x4C1195CAe6Dc9D8b36e10d6FB63F8b11C5061F84` |
| `PactolusStaking.sol` | 244 | PCTLS staking, multi-token rewards, no owner | `0xcFBAC9C54005E0A9d548FD5a5F4bBB717c9FAC40` |
| `PactolusSplit.sol` | 61 | Immutable creator-fee splitter (project / partner) | created per vault when a partner is set |
| `PactolusBase.sol` | 43 | Shared base for router and staking | — |

**Check-only (confirm unmodified copies, no full review):**
- `lib/` (~710 lines): TickMath, FullMath, LiquidityAmounts, SafeCast, BitMath, CustomRevert, FixedPoint96, ported from Uniswap v3/v4-core.
- `interfaces/` (~100 lines): Uniswap v3/v4 interface declarations.

**Out of scope:** older vault/factory versions (V1–V7), the retired fee router V1 and the unused community factory. They are **not** in this branch; they remain in the main repo for reference only.

Off-chain code (keeper bot, indexer, website) is not in scope. The keeper should be treated as a trusted but bounded role (see 4.3).

## 3. Roles

| Role | Who | Powers |
|---|---|---|
| Vault owner | Factory owner / Pactolus | `setCap`, `setPaused`, `revokeKeeper` (instant); fee recipient, performance fee, keeper, params, pool switch (all behind a timelock, default 24h, propose → apply) |
| Keeper | Pactolus bot | `rebalance`, `redeploy`, `postReferencePrice`, `migrate` (to an owner-approved pool only, after a measured trial) |
| Creator | Vault opener (or a `PactolusSplit`) | Receives a share of the performance fee (`claimCreatorFees`) |
| Factory owner | Pactolus | Allowlist hooks / Nest hook impl (timelocked), mark vaults official, default caps, defaults (timelocked) |
| Router owner | Pactolus | Add route (24h timelock), remove route. Cannot move funds |
| Anyone | — | Deposit / withdraw / transfer shares, `compound`, router `collect`/`distribute`/`poke`, staking, exits orders |

## 4. Focus areas (priority order)

1. **Deposit pricing and share accounting.** Any-ratio deposits price the off-ratio part at the worse of the keeper reference and the pool price, charge an imbalance fee, and are capped per deposit (`MathV7`/`Pricer`). Look for share inflation and first-depositor attacks, rounding in the user's favour, and pool-price manipulation (flash swaps within one tx) to mint cheap shares or redeem expensive ones.
2. **Withdrawals always work.** Withdraw must not be blockable by pause, a hook (allowlisted hooks, Nest's hook proxy), a removed hook, or a keeper. Check `hookUsable`/`hookPermissionsOk` and the Nest hook-impl pin plus `pauseIfHookChanged`.
3. **Keeper as a bounded role.** What can a compromised keeper extract through `rebalance`, `redeploy`, `postReferencePrice` (reference drift limits) and `migrate`? Check slippage and impact bounds (`maxSwapImpactBps`, `maxDailyDriftBps`, `maxSwapShareBps`) and sandwich exposure.
4. **Uniswap v4 integration.** `unlockCallback` access control (only the PoolManager, only for self-initiated unlocks), delta settlement, native vs ERC-20 currency handling, fee collection, reentrancy (`nonReentrant` coverage), and the delegatecall module sharing storage layout with the vault.
5. **Clones and initialisation.** `initialize` can't be called twice or on the implementation; factory parameter validation.
6. **Fees.** 20% cap, creator share, timelocked fee-recipient change, income mode (burns only the claimer's own shares, valued at the keeper reference).
7. **Pool switch (`migrate`).** Trial measurement via feeGrowthGlobal, the margin rule, the outside-liquidity requirement, and price checks.
8. **ExitsV8.** Who can `fire` an order; reference-price staleness (`maxRefAge`) and deviation checks; can a price push force a stop-loss; custody of shares held by orders.
9. **FeeRouterV2.** Swap limits (`maxSwap`, `maxFee`), hook allowlist on routes, sandwiching of `distribute`, route timelock, that the owner can't redirect funds.
10. **Staking.** Reward-per-token math, multiple reward tokens, rounding/dust, `notifyReward` from the router.

## 5. Live state (for context)

- **V8 factory vaults:** HYPE/EQTR `0x7FdC…De84`, MONTRA/KNTQ `0xa461857Fc13AA8124a3893115f41295bA63688d6` (Montra hook pool).
- **Nest factory vaults:** USDC/WHYPE `0xE9DA027B3553855b85626F33FB8642f25DF5998d` (official), plus one empty user-opened vault.
- **Allowlisted hooks:** Montra `0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC`; Nest hook proxy pinned to implementation `0xbb1776161aADf73702cA1d2B5dFd44332B5E2DDF`.
- **External contracts:** Uniswap v4 PoolManager `0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1`, StateView `0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE`.

## 6. Tests and prior work

- Fork tests in this branch: `test/PactolusV8Fork.t.sol`, `test/PactolusNestFork.t.sol`, `test/NestHookProbe.t.sol`. The router and staking fork tests (`PactolusFeeRouterV2Fork.t.sol`, `PactolusStakingFork.t.sol`) depend on older-version test helpers, so they stay in the main repo at tag `audit-v1`.
- Setup: `forge install foundry-rs/forge-std --no-git`
- Build: `forge build`
- Test: `forge test --fork-url https://rpc.elysium.kinetiq.xyz`

## 7. Known design choices (not findings)

- The keeper is trusted for liveness, not for funds. Ranges and reference prices are bounded on-chain.
- An allowlisted hook's swap tax only affects the keeper's rebalance swaps, never deposits or withdrawals.
- `vaultFor()` on the factory keeps the original pool after a pool switch; read `poolId()/fee()/tickSpacing()` from the vault.
- No WHYPE route exists in the router (the Nest hook is not on its allowlist). Nest vault fees go to the Pactolus wallet and are forwarded to stakers by hand.
