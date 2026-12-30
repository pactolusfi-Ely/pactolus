# Pactolus V9: smart contract audit scope

| | |
|---|---|
| Chain | Elysium, chain id 99901 (EVM; the native token is HYPE) |
| Branch | `v9-fixes`: the audited code (`audit-scope-v9`) with the fixes on top |
| Folder | `src/`, except `src/lib` and `src/interfaces` |
| Size | 11 files, 4,308 lines, **3,177 nSLOC** |
| Language, tools | Solidity 0.8.28, Foundry |
| Status | Version for the fix review of the first external audit. Not deployed |

## 1. What the product does

Pactolus runs liquidity vaults on Uniswap v4 pools. Users deposit one or both tokens of a pool and receive ERC-20 shares. An off-chain keeper decides when the vault moves its liquidity range; the contract decides where to and limits every swap. Swap fees compound, or a holder can take them as income. A performance fee (10% in the deployment script, at most 20%) is taken only from what the vault's positions earn in the pool: swap fees, and donations to the pool, which Uniswap v4 pays out in the same way. Part of it goes to the vault's creator (25% in the script's example). The rest goes to a fee router, which converts it and passes it to a staking contract. Holders can also park shares in a separate contract that sells them when a price line is reached (stop-loss / take-profit).

## 2. In scope

| File (`src/`) | Lines | nSLOC | What it is |
|---|---:|---:|---|
| `PactolusVaultV9.sol` | 1,161 | 910 | `PactolusVaultV9Base` (storage and internals), `PactolusVaultV9` (vault, target of EIP-1167 clones), `PactolusVaultV9Module` (income mode, creator fees, owner settings and the views of queued changes, run by delegatecall) |
| `PactolusMathV9.sol` | 201 | 137 | Maths without storage: deposit pricing, price bounds, swap size, limit and result. Its one setting, the fee on one-sided deposits, is fixed at deployment |
| `PactolusCheckV9.sol` | 197 | 128 | Price check every vault gets from its factory: the second key's price per vault, and optionally an oracle behind it |
| `PactolusOracleV9.sol` | 79 | 53 | Outside feeds behind the price check, for HYPE/USDC from the start |
| `PactolusFactoryV9.sol` | 292 | 222 | Vaults on pools without a hook or with an allowlisted hook |
| `PactolusFactoryNestV9.sol` | 380 | 277 | Vaults on Nest pools; also the owner of those vaults |
| `PactolusCommunityFactoryV9.sol` | 686 | 523 | Permissionless vaults on Montra-hook pools; also the owner of those vaults |
| `PactolusExitsV9.sol` | 600 | 425 | Stop-loss / take-profit orders on vault shares, two keys |
| `PactolusFeeRouterV3.sol` | 572 | 405 | Receives performance fees, sells them on fixed routes, pays the staking contract |
| `PactolusBase.sol` | 43 | 31 | Reentrancy lock and transfer helpers of the router |
| `PactolusSplit.sol` | 97 | 66 | Two-way split of creator fees, one per vault opened with a partner |
| **Total** | **4,308** | **3,177** | |

**What is used at launch and what comes later.** All files above are in scope.

| | At launch | Later |
|---|---|---|
| Vaults | Official vaults of `PactolusFactoryV9`, for pairs whose two tokens have a market outside the pool. Proposed first pair: HYPE/USDC | Nest pools (`PactolusFactoryNestV9`), community vaults (`PactolusCommunityFactoryV9`), other pairs |
| Factories | Only `PactolusFactoryV9` is deployed. Anyone can call `createVault`, but a vault opens with cap 0 and only its owner can raise it | The other two are deployed when they are needed. Their vaults need an exits contract that lists them |
| Price check | `PactolusCheckV9` for every vault; for HYPE/USDC with `PactolusOracleV9` and five feeds behind it | The same for other pairs, when feeds exist |
| Exits, fee router, maths, split | Used | |

**How nSLOC was counted:** lines left after removing `//` and `/* */` comments and blank lines. Imports, interfaces declared inside these files and lines with only a brace count. A statement over several lines counts once per line.

**Libraries and interfaces, to compare with their originals only (not in the total):**

- `lib/`: `TickMath`, `FullMath`, `LiquidityAmounts`, `SafeCast`, `BitMath`, `CustomRevert`, `FixedPoint96`. 711 lines, 448 nSLOC, taken from Uniswap v4-core and v4-periphery. Imports were adjusted, and amount helpers were added to `LiquidityAmounts`.
- `interfaces/`: `IUniswapV4.sol`, `IUniswapV3.sol` (the ERC-20 interface comes from the second). 102 lines, 90 nSLOC.

There are no other on-chain libraries. `forge-std` is used by tests and scripts only.

## 3. Out of scope

- All V1 to V8 vaults and factories, and the older exits and fee router contracts. They are being retired. The few that V9 tests import are in `reference/`.
- `PactolusStaking.sol`, the live staking contract that the router pays. It is in `reference/` to read along.
- Range orders, a separate product.
- The website and the indexer.
- Tests and deployment scripts (useful as reference).
- The off-chain programs:

| Program | What it does | What the contracts trust it with |
|---|---|---|
| Keeper | Posts reference prices, starts rebalances and redeploys, compounds, claims fees, runs checks and cap updates of community vaults, arms and fires exit orders, runs the router | Timing, and the reference price within the on-chain step limits. It cannot send vault funds anywhere |
| Watcher (second key, other machine) | Confirms armed exit orders after its own look at the market, with the range of prices it accepts; names the vaults that take orders; disputes router references | One yes or no per armed order, that range, and that it really has an outside price for the vaults it names. Disputing needs no special right |
| Price program (second key, same machine as the watcher, own address) | Posts a price for each official vault to the price check | That price. It lets deposits and moves happen or wait; by itself it moves nothing in a pool with real liquidity of others (section 7, point 16) |

## 4. How the contracts fit together

```
 factory (official / Nest / community) --creates--> vault clone --delegatecall--> module
                                                     |  |  |
                         Uniswap v4 PoolManager <----+  |  +--view calls--> MathV9, CheckV9 --> OracleV9 (HYPE/USDC)
                                                        |
                    performance fee --> fee router --> staking contract
                    creator share   --> creator, or PactolusSplit

 share holder --parks shares--> exits contract --withdraw--> vault, then swap in the same v4 pool
```

- **Vault.** Each vault is a clone for one pool and one range width. It holds two v4 positions: a base range centred on a slow price (the anchor), and a one-sided limit range for what does not fit. Pool, fee tier, tick spacing and range width are fixed at creation. Calls the vault does not know, the views of queued changes among them, go to the module by delegatecall; both share the storage layout in `PactolusVaultV9Base`. There is no upgrade path.
- **Prices in the vault.** The keeper's reference moves only toward the pool price, in limited steps; a posted value past the pool price or behind the old reference counts as that end. The anchor follows the reference at a limited daily speed. A recent low and high of the reference are kept as well; the far one closes in at four times the anchor's speed. All three follow a reference only if the price check accepts it. One reference counts for 15 minutes at most, and time without an accepted one is not made up for.
- **Price check.** `deposit`, `compound`, `rebalance` and `redeploy` ask the vault's check about the pool price and revert if it refuses. `PactolusCheckV9` accepts a price within 1% of the one the second key posted for this vault, for 15 minutes from the block time it was read at; behind it an oracle can have a veto. It refuses every vault that the admin has not named as one with an outside price (`setOutsidePrice`), and while the vault's keeper is also the second key. `NoFreshPrice()` means that deposits are paused. `payIncome`, the keeper's payout for a holder, asks it too. Withdrawals, a holder's own `claimIncome`, fee claims, references and exits do not. A vault's check can be replaced behind the timelock, not removed.
- **Deposits.** The part in the vault's own ratio is minted pro rata. The one-sided rest is valued at the worst of reference, pool, the second key's price, anchor and recent low and high. It pays the fee of the vault's maths contract (0.30% for official vaults) and shares a daily allowance of 20% of supply. A token that is at most 0.25% of the vault does not count for the ratio. If all but reference and pool cost the depositor more than 1%, the deposit is refused. A deposit adds to each range at most what its shares are a claim on there; the rest waits for the next `compound`, which anyone can call.
- **Income.** A counter per share credits a holder in income mode with the fees the vault collects. A withdrawal takes the credit of its shares along. What a payout cannot cover, because shares are parked elsewhere, stays due. Whoever parks some shares and withdraws the rest should claim first. The credit stays with the sender when shares are transferred or parked, and a rest can also stay after a large fall of the price; later payouts then come from the holder's other or new shares. A full `withdraw` leaves no credit.
- **Exits.** Accepts vaults of the factories listed at its deployment, once the confirmer has named them as vaults with an outside price. The vault's keeper arms, the confirmer confirms with a lowest and a highest reference, the keeper fires while the reference is between them. An order's cost limit must be above the pool's fee, the hook's included, which the factory reports (`swapFeeOf`). On a pool with a hook whose fee it does not report, as in the official factory, no order is taken.
- **Fee router.** Set as `feeRecipient` of the vaults. HYPE and USDC are passed on as they are, wrapped HYPE is unwrapped, other tokens are sold on their route.

## 5. Roles

"Timelock" is the delay set at deployment: 1 hour to 30 days for vaults and factories (24 hours in the script's example), 3 to 30 days for the router (3 days in the script). A queued change can be applied for 3 days after the delay, then it expires.

### Owner wallet

| Contract | At once | After the timelock | Cannot |
|---|---|---|---|
| Official vault | `setCap`, `setPaused`, `revokeKeeper`, cancel a queued change | Keeper, performance fee (at most 20%), fee recipient, risk parameters within fixed bounds, another price check, ownership (the new owner must accept) | Take deposits, block withdrawals, change pool or width, replace the code |
| Official factory | Mark official, default cap, remove a hook; price check of a pair until there has been an official vault, whatever vaults others open (one still queued then is dropped) | Allow a hook (with the code it had when proposed), price check for new vaults of a pair, defaults for new vaults, ownership of the factory alone: each vault is handed on by itself | Change existing vaults through the factory |
| Nest factory | Mark official, default cap, remove a hook implementation, take the keeper's role in the factory away (`revokeKeeper`); price check of a pair while no vault exists, `guardPause`, and through `ownerCall` everything a vault owner can do at once | Approve a hook implementation, price check for new vaults of a pair, defaults, ownership; vault changes keep the vault's own timelock | Unpause a vault while its hook reports an implementation that is not approved; hand a vault to another owner |
| Community factory (`admin`) | Stop and resume deposits, revoke a vault's keeper, take the keeper's role in the factory away (`removeKeeper`; no new vaults until another is applied), count another vault against a pool's limit | Base token and its cap, token template, keeper, no longer counting another vault, admin | Change fee, fee recipient, parameters, price check, pause or owner of a community vault: no function exists for it |
| Price check (`admin`, the owner wallet) | Remove the second key (`removeSigner`): nothing it posted counts any more. Name vaults with an outside price, or take them off (`setOutsidePrice`) | Another second key; another admin, who must accept and cannot be the second key | Post a price, change the band, the 15 minutes or the oracle behind it: fixed at deployment |
| Fee router | Remove a route (selling stops, the tokens stay) | Add or replace a route, ownership | Move tokens directly, change the staking contract, the tip or the swap guards |
| Exits, maths, oracle, split | No owner | No owner | Everything is fixed at deployment |

### Keeper

- **Vault:** `postReferencePrice`, `rebalance`, `redeploy`, and `payIncome` (always pays the holder, and only while the price check agrees with the pool price). A new reference lies between the old one and the pool price. Default limits:

| Parameter | Default | Bounds for a timelocked change |
|---|---|---|
| Largest reference step | 0.50% | 0.05% to 1%, not above the largest pool difference |
| Shortest time between references | 1 min | at least 1 min, below the oldest reference |
| Oldest reference for deposits and moves | 15 min | 5 min to 1 day |
| Largest difference between pool and reference | 1.5% | 0.1% to 5% |
| Anchor speed per day | 5% | 0.5% to 20% |
| Swap limit against anchor, reference, the second key's price and pool; keep it below the band of the price check (1%) | 0.5% | 0.04% to 2% |
| Largest part of the sold token per rebalance | 60% | 1% to 90% |
| Shortest time between rebalances or redeploys | 10 min | 5 min to 1 day |

- **Exits:** `arm`, `disarm`, `fire`, for orders on vaults where it is the keeper.
- **Nest factory:** `guardPause`; it cannot unpause.
- **Community factory:** can stop deposits but not resume them. Its `check` and `syncCap` calls are the only ones that record a pool's liquidity. It has to make one per pool at least every 6 hours; without that, deposits into the pool's community vaults wait.
- **Cannot:** withdraw, mint, choose the range or swap size, change settings, or send funds to an address of its choice.

### Second key

Two addresses on one machine, not the keeper's. The deployment scripts refuse one address for both, or one that is also an owner or a keeper.

- **`confirmer` of the exits contract.** Fixed at deployment; it cannot be replaced. Its functions there are `setOutsidePrice`, which says for which vaults orders can be placed or changed, and `confirm`, for one numbered arm of one order and a range of references. A yes counts for 5 minutes and ends when the order is armed again, updated, disarmed or cancelled. It cannot arm, fire, cancel, change an order or move anything. If it is also a vault's keeper, orders on that vault cannot be armed or fired.
- **`signer` of the price check.** Its only function is `post(vaults, prices, at)`. `at` is the block time the prices were read at; it cannot lie in the future, and an older price never replaces a later one of the same key. The admin removes it at once and names another behind a delay of its own (24 hours in the script). A price counts only for the key that posted it, and not if it was read before that key's start.
- The price program takes the price from a market outside the pool. It posts nothing for a pair without one, or while that market gives none, unless it is configured to use the pool's own median. A vault served that way must not be named in the price check.
- Stolen alone, the signer can pause deposits and moves, or agree to prices that the keeper's reference and all other limits still have to agree with. By posting at the edge of the band it can make a one-sided deposit up to about 1% dearer, to the good of the holders. Exits, withdrawals, income and references do not depend on it.

### Others

| Role | Can | Cannot |
|---|---|---|
| Fee recipient | Receives the performance fee less the creator share. Anyone may trigger `claimFees`; the money always goes to the recipient | Anything else |
| Vault creator (official and Nest factories) | Chooses pool, width and an optional partner. Receives the creator share, by `claimCreatorFees`, or `claimCreatorFeesIn` for one currency (anyone may call) | Change or control the vault |
| Partner | Receives 20% of the creator share through `PactolusSplit`, on an account of its own; may name another receiver for it, as the project may for its part | Change the split, or hold up the project's part |
| Community vault creator | Chooses an eligible pool and one of three widths (2000, 4000 or 8000 ticks). Receives the creator share | Open deposits without the checks, set a cap, control the vault |
| Share holder | Withdraw at any time, transfer, income mode, place and cancel exit orders | Touch other holders' shares |
| Anyone | Deposit, `compound`, claim fees to their recipients, create vaults, `check` / `open` / `syncCap`, `pauseIfHookChanged`, exits `follow`, router `collect` / `distribute` / `poke` / `dispute` / `convert` | |

**Community vault rules.** Deposits open only after 8 good price checks, each 15 to 60 minutes after the last. A check is good when pool, keeper's reference and second key's price agree, near the starting price and inside the range without its edges. So the admin of the price check has to name the vault and the second key has to post for it within a day of its creation; a vault on a pair without an outside price never opens. The cap is the lower of a fixed amount per base token and 20% of the liquidity others hold near the price; all community vaults of a pool share it. It is not stored: the vault asks the factory at the end of each deposit, so `maxTotalSupply()` of a community vault can change with every block. The liquidity that counts is the lowest of what is in the pool at that moment, the keeper's last reading (at most 6 hours old) and a slow record of the keeper's readings, which moves only after a day of readings on one side of it. Withdrawals ask for none of this. The cap limits deposits, not holdings: tokens given to a vault come on top. To replace the keeper: `removeKeeper`, `proposeKeeper`, `applyKeeper`, and only then `proposeVaultKeeper` for each vault. A launch token must never be added as a base token.

## 6. External dependencies

| Dependency | Use |
|---|---|
| Uniswap v4 PoolManager `0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1` | All liquidity changes and swaps, through `unlock` and `unlockCallback` |
| Uniswap v4 StateView `0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE` | Prices, liquidity, fee growth |
| Permit2, swap routers, position manager | **Not used.** Plain ERC-20 approvals; the contracts call the PoolManager directly |
| Montra hook `0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC` | Allowed in the official factory if listed at deployment or through the timelock. The community factory accepts only the one hook set at its deployment. The code hash is recorded and checked for new vaults |
| Montra token templates | A community vault needs a token that is an EIP-1167 copy of an allowed template, or a pair of two allowed base tokens |
| Nest pool hooks | One upgradeable proxy per pool. The factory checks that Nest's hook factory `0x24c1E5076230a496083a23D7c00482D982A06171` made the hook for this pool, and code hash, permission bits, reported implementation and pool. The hook factory's address is fixed at deployment |
| Price feeds, Chainlink style | 3 to 6 per oracle, each with its own maximum age. More than half of all must be fresh and within the band; a silent one counts like one that disagrees. HYPE/USDC has five with a 1.5% band: three operators' own feeds (90, 150 and 90 minutes), Chainlink's from HyperEVM passed on, and RedStone's (390 minutes each: both post on a 0.5% move). Each can be changed or fed by its operator's few keys; the first three seem to take their price from Hyperliquid, as does the second key's program. Three of five are enough, so a wrong Hyperliquid price can pass without Chainlink or RedStone agreeing. A feed that went silent still counts with its last price until its maximum age is over |
| `PactolusStaking` | Fixed destination of the router |
| Tokens | Native HYPE, WHYPE, USDC and the tokens of each pool. Factories do not check how a token behaves, except the community factory's template check. A token's supply must stay below 2^127 raw units, the most Uniswap v4 can count: above it, donated fees could block withdrawals. Official and Nest factory check it when a vault is made, `OpenVaultV9` before each new cap; a token that can mint past it later must not get a cap. Rewards that a token pays its holders only on request (some Montra tokens) are not collected by vault, router or split |

In the official factory a hook is refused if its address has the permission bits for before/after remove liquidity or for add/remove return deltas. Hooks that act on swaps or before adding liquidity are possible.

## 7. Trust assumptions and accepted limits

These are design limits we know and accept.

1. **Keeper.** Without it no reference is posted. After `maxRefAge` (15 minutes) deposits, moves, income claims and stop orders wait. Withdrawals go on.
2. **A stolen keeper key.** The reference must move toward the pool, but whoever has the key and enough capital can push the pool for a moment at each step and undo it. That takes the reference, and over hours the anchor and both bounds, away from the market; the thief pays the pool's fees. The on-chain limits slow this down, they do not stop it. The second key is what stops it: nothing follows such a reference while the check refuses it. If both keys are stolen, only the slower on-chain limits are left, and the outside feeds where a pair has them; holders can then lose part of their funds, more the longer it goes on. Our own estimates go to the auditor directly.
3. **Both keys must be online for deposits and moves.** 15 minutes after the last price of the second key they revert, and funds stay where they are. The same holds while the pool is more than 1% from that price. In December 2026 that was rare for the HYPE/USDC pool, and the case 38% of the time for the HYPE/KNTQ pool. Trades bring a pool price back only when it is off by more than the pool's fee, so a fee near the band could keep a vault waiting for long; `OpenVaultV9` refuses a fee above 80% of the band. Before a community vault is named in the price check, its pool's fee (`swapFeeOf`) has to be compared with the band, and with the one-sided fee of its maths contract, in the same way.
4. **Pairs without an outside price.** There the second key could only read the pool itself, and whoever moves the pool would move both keys. The price check therefore says no for every vault until the admin has named it, and the exits contract takes no orders for a vault its confirmer has not named. Deposits, moves and slow prices of other vaults wait; withdrawals and cancelling do not. The contracts cannot see where a posted price comes from: naming a vault without an outside price would bring the problem back.
5. **Exits need two independent keys and both programs online.** Someone who holds both keys can trigger an order and sell within its cost limit against the reference of that moment. If either is offline, nothing sells; cancelling still works. An exit is not a guaranteed price.
6. **Owner key.** It can pause deposits and queue the changes in section 5. After the timelock it can set a route to any pool that passes the route checks. The delay is there so that others can see it.
7. **Nest hooks are upgradeable by a third party** and have permissions on liquidity removal. The factory reads the implementation from the hook itself, so an off-chain check is the main one. Pausing limits new deposits; it does not remove this dependency for withdrawals.
8. **Pool prices.** The router has no outside price. It relies on slow references, disputes, size limits and an output floor. Each `maxSwap` has to stay small against the pool's liquidity. Somebody who pays the pool's fees again and again can stop the sales of a route with short pushes; the tokens wait in the router.
9. **Community tokens.** The checks cover the token template and price stability, not the quality of a token. Liquidity that somebody keeps in a pool at every keeper reading for a day counts like any other, so the fixed amount per base token stays the hard limit.
10. **Stablecoin.** The oracle takes it as one dollar. The price program does the same. The oracle cannot see a lost peg: it compares the pool with feeds in dollars, and what that means depends on the unit of each feed. If the pool price leaves the band because of it, deposits and moves pause for vaults with an oracle. RedStone's USDC feed is watched off-chain for alerts only.
11. **Tokens that take a fee on transfer or change balances** are not supported in vaults. If a token refuses transfers from the vault or the PoolManager (a freeze, or an upgrade of a bridged token), withdrawals revert until it allows them again, for both tokens of the pool. A second way out for the other token would be much new code, so we name the exception.
12. **Large one-sided deposits** can be refused, or receive fewer shares, when the daily allowance is used or prices moved fast. In a nearly empty vault, whoever is first or gives it tokens sets the ratio in which it takes deposits; a first deposit of the team that stays makes that expensive, not impossible.
13. **Pending fees on Nest pools** are an estimate in views. Deposits, withdrawals and income count what really arrived. Only the smallest size of an exit order uses the estimate.
14. **The cap of a vault counts shares, not value.** Tokens given to a vault make each share worth more, so the cap then allows more value. Official vaults are opened in steps because of this (section 10), and the cap is worked out again before each raise.
15. **Very narrow ranges are refused.** The edge of a range must lie further from its centre than a rebalance may move the price (0.5% by default), the band of the price check (1%) and one tick spacing together. Raising `maxSwapImpactBps` later has to keep to that.
16. **A stolen second key in an empty pool.** Where a vault is nearly the only liquidity, whoever holds the signer key can hold the pool away from the market for days, post that price, and trade back through the vault's range. The keeper program does not post while the pool is away from an outside price. Vaults are opened only in pools with liquidity of others. With pool pushes at each keeper post, the same key can also keep an old reference in use for one-token deposits.
17. **Exit orders on pools with a tick spacing of 1 or 2.** A large sale there can need more gas than a block has, or end half sold. Listed vaults use wider spacings.

## 8. Properties that must hold

**Vault**

1. A holder can always withdraw their share of both positions, idle tokens and net fees. Pause, keeper, second key, reference, oracle and owner do not matter. (For Nest pools see section 7, point 7, for tokens that refuse transfers point 11.)
2. A deposit never lowers the value of the other holders' shares, at any price between the bounds used, apart from rounding.
3. No sequence of deposit, withdrawal and pool trades within one transaction takes value from other holders, while at least one of the prices a deposit is valued at shows the market. If both keys are stolen and the pair has no outside feeds, none may. On a pool where a swap costs more than the vault's one-sided fee, a deposit and withdrawal can be a cheaper swap: its vaults need a maths contract with a higher fee (at most 10%).
4. Fees owed to the fee recipient and the creator are never counted as holders' money, and the other way round.
5. The performance fee is never above 20% and is taken only from what the positions earn in the pool, never from deposits.
6. A rebalance swap never goes past the tightest of the limits around anchor, reference, the second key's price and pool. Through a hook that can take a part of a swap, it also brings at least its value at that limit less the LP fee the pool stores, or there is no swap: this rules it out where a hook keeps more than about 0.5%. A hook that charges another LP fee than the stored one must not be listed.
7. Income claims and payouts burn only the holder's own shares, and never for fees that a withdrawal has paid already.
8. A vault is initialised once. The implementation and the module cannot be initialised.
9. No deposit, compound, rebalance or redeploy goes through while the vault's price check refuses the pool price, and the keeper pays no income then. No vault made by a factory is ever without a check.
10. Vault and module use the same storage layout. `unlockCallback` works only for the PoolManager during the contract's own call.

**Factories**

11. No timelocked change takes effect early, or later than 3 days after its delay.
12. Community vaults take no deposits before the checks are done, and none while a stop holds their cap at 0. A stop never affects withdrawals.

**Exits**

13. Parked shares leave only to the order's owner, or in a fire that pays the order's owner.
14. Cancelling needs no price, key, open pool or unpaused vault.
15. No order fires without keeper and confirmer, for the same arm and the same line, or at a reference outside the confirmed range.
16. The sold part brings at least its reference value less `maxCostBps`, and the whole exit at least the order's minimum.

**Fee router**

17. Tokens leave only to the staking contract, to the route's pool in a guarded swap, or as the caller's tip (at most 0.5%; 0 in the deployment script).
18. The owner cannot take tokens directly. HYPE, WHYPE and USDC never depend on a route.
19. A sale brings at least the limit price less `maxFee` and 0.01% for rounding, whatever pool and hook do.
20. A route sells at most `maxSwap` at once and per 30 minutes on average; a smaller sale uses up only its part of that time, so up to twice `maxSwap` can go within one such period. Nothing is sold into a token that no longer reaches HYPE, WHYPE or USDC.

## 9. Build and test

Used: Foundry 1.5.1 and `forge-std` 1.17.0. `forge-std` is not in the repository.

```bash
forge install foundry-rs/forge-std --no-git
forge build src --sizes
```

Tests of the contracts in scope, 246 in total, including fuzz and invariant tests:

```bash
forge test --match-path 'test/v9/*.sol'
forge test --match-path 'test/PactolusExitsV9Fork.t.sol'
forge test --match-path 'test/PactolusFeeRouterV3Fork.t.sol'
forge test --match-path 'test/DeployPeripheryChecks.t.sol'
```

All 246 passed on this code (167, 31, 37 and 11, in this order).

Most tests fork Elysium through the RPC address in `foundry.toml`. Those for exits, router and the whole launch use a fixed block and need an RPC that answers for past blocks; the others use the latest block.

## 10. Deployment order

1. `DeployFeeRouterV3`: the router, with its routes and the existing staking contract. Its script compares pool prices with given prices first; its `check(address)` is run again right after.
2. `DeployV9`: price check with the second key's posting address (`SIGNER`), maths, module, vault implementation, official factory. The router is the fee recipient, and the default cap has to be 0. It sets the check with the five feeds for HYPE/USDC and stops if fewer than four of them agree with the pool. The factory takes such a check at once until there has been an official vault, whatever vaults others open. Nest and community factory are left out unless the script is told that this is a later deployment. They then get a maths contract of their own, with the one-sided fee in `LATER_FEE_BPS`.
3. `DeployExitsV9`: with every factory whose vaults may have orders, and the confirmer. Both are final.
4. Start keeper, watcher and price program.
5. `OpenVaultV9`, three times per vault, each time with the same description of it. First it creates the vault and makes it official in one transaction (`createOfficial`), closed, and names it in its price check. Then it finds the vault by pool and width, compares creator, owner, keeper, fee recipient, second key, price check and starting price, and, once the second key and the feeds agree with the pool, sets a cap with room for one first deposit of at most 2,000 dollars, which the team makes and leaves there. The third time it checks that this wallet holds at least 80% of the shares and sets the cap for everybody from what a share is worth by then, at most 50 times what the vault holds. It refuses tokens that are not on its list of tokens with an outside market, a supply Uniswap v4 cannot count, a pool fee near the band of the price check, and one above the vaults' fee for one-token deposits.

## 11. Compiler and sizes

Solidity 0.8.28, optimizer on with 200 runs, `via_ir = true`, EVM version `cancun`. The limit for deployed code is 24,576 bytes.

| Contract | Runtime (bytes) | Init code (bytes) |
|---|---:|---:|
| `PactolusVaultV9` | 24,198 | 24,365 |
| `PactolusVaultV9Module` | 17,708 | 17,747 |
| `PactolusMathV9` | 4,651 | 4,808 |
| `PactolusCheckV9` | 4,631 | 5,337 |
| `PactolusOracleV9` | 2,016 | 3,359 |
| `PactolusFactoryV9` | 14,335 | 15,490 |
| `PactolusFactoryNestV9` | 16,769 | 18,291 |
| `PactolusCommunityFactoryV9` | 24,567 | 26,190 |
| `PactolusExitsV9` | 16,706 | 17,955 |
| `PactolusFeeRouterV3` | 15,114 | 18,701 |
| `PactolusSplit` | 2,197 | 2,550 |

The vault has 378 bytes left below the limit, the community factory 9. Please keep that in mind when suggesting changes to them.
