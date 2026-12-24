# Pactolus vaults on Ramses V3 pools: smart contract audit scope

| | |
|---|---|
| Chain | Elysium, chain id 99901 (EVM; the native token is HYPE) |
| Branch | `audit-scope-ramses`. It holds only what is needed for these vaults |
| Folder | `src/cl`, except `IRamsesV3.sol` |
| Size | 6 files, 1,859 lines, **1,377 nSLOC** |
| Language, tools | Solidity 0.8.28, Foundry |
| Status | Not externally audited. Deployed on Elysium on 23 December 2026. The first vault opened on 24 December 2026 |

## 1. What the product does

Pactolus runs liquidity vaults. These ones use concentrated-liquidity pools of Ramses V3, an exchange on Elysium whose pools are a fork of Uniswap v3. Users deposit one or both tokens of a pool and receive ERC-20 shares. An off-chain keeper decides when the vault moves its liquidity range; the contract decides where to and limits every swap. Swap fees compound. A performance fee (10% for the first vault, at most 20%) is taken from earned swap fees only, and from sold rewards. Holders can park shares in a separate contract that sells them when a price line is reached (stop-loss / take-profit).

They are the sister of the Pactolus V9 vaults on Uniswap v4 pools (branch `audit-scope-v9`), with the same rules and the same maths. Section 5 lists what is different.

## 2. In scope

| File (`src/cl/`) | Lines | nSLOC | What it is |
|---|---:|---:|---|
| `PactolusVaultCL.sol` | 957 | 725 | `PactolusVaultCLBase` (storage and internals), `PactolusVaultCL` (vault, target of EIP-1167 clones), `PactolusVaultCLModule` (announced owner changes, reward claims, the way out with one token; run by delegatecall) |
| `PactolusExitsCL.sol` | 516 | 365 | Stop-loss / take-profit orders on vault shares, two keys |
| `PactolusFactoryCL.sol` | 169 | 127 | Opens vaults, by its owner only and on announced pools only |
| `PactolusRewardSeller.sol` | 165 | 124 | Sells one vault's reward tokens and pays the proceeds to the vault over time |
| `PactolusMathCL.sol` | 28 | 19 | How the slow prices of a vault follow its reference and the pool's average; the rest comes from `PactolusMathV9` |
| `PoolAverage.sol` | 24 | 17 | 30-minute average price from the pool's own history |
| **Total** | **1,859** | **1,377** | |

**How nSLOC was counted:** as in `audit-scope-v9`: lines left after removing `//` and `/* */` comments and blank lines. Imports, interfaces declared inside these files and lines with only a brace count. A statement over several lines counts once per line.

**Covered by the audit of V9.** These files are used here and are byte for byte the ones of `audit-scope-v9` (commit `a8bbf7a`), where they are in scope. They stay in `src/` because the deployed contracts import them from there:

| File (`src/`) | Lines | nSLOC | Used for |
|---|---:|---:|---|
| `PactolusMathV9.sol` | 175 | 119 | Deposit pricing, price bounds, swap size and limit. `PactolusMathCL` inherits it |
| `PactolusCheckV9.sol` | 131 | 86 | Price check: the second key's price per vault |
| `PactolusOracleV9.sol` | 78 | 53 | Outside feeds behind the price check of HYPE/USDC |

**Libraries and interfaces, to compare with their originals only (not in the totals):**

- `lib/`: `TickMath`, `FullMath`, `LiquidityAmounts`, `SafeCast`, `BitMath`, `CustomRevert`, `FixedPoint96`. 711 lines, 448 nSLOC, taken from Uniswap v4-core and v4-periphery and the same as in `audit-scope-v9`.
- `interfaces/IUniswapV3.sol`: 46 lines, 42 nSLOC. Only its ERC-20 interface is used.
- `cl/IRamsesV3.sol`: 44 lines, 34 nSLOC. Pool, pool factory, gauge and wrapped native token.

There are no other on-chain libraries. `forge-std` is used by tests and scripts only.

### What is live and what comes later

| | Live on Elysium | Later |
|---|---|---|
| Contracts | Everything in the table below | `PactolusRewardSeller`: one per vault that has rewards |
| Vaults | The first one opened on 24 December 2026: HYPE/USDC, range width 1200 ticks (about 6% to each side when it is made), band 3%, performance fee 10%, timelock 24 hours. It starts with a small deposit cap | Other pairs and other widths, up to 20,000 ticks |
| Rewards | Off. A new vault has no gauge and no seller | They need a claim right that Ramses gives to the vault, a seller, and a change behind the vault's timelock |

| Contract | Address |
|---|---|
| `PactolusFactoryCL` | `0x6E77Ba3468718e71609Aa8385A7DeeEB770a0011` |
| `PactolusVaultCL` (implementation) | `0xC3f1fD3D6E823580Ef6a4e2819f9AB1a9e8599AC` |
| `PactolusVaultCLModule` | `0x9fF3DBbF8459219a658857c93ab16A4f227b08BE` |
| `PactolusMathCL` | `0xAb1942AA086b3a4F24Dc84FE0b98F745447c858E` |
| `PactolusExitsCL` | `0x62f058236F070F920125937e1A78246a8515EeCd` |
| `PactolusOracleV9` for HYPE/USDC | `0x7519CB49F9293c8FEFCfA9468Ad042FD21465480` |
| `PactolusCheckV9` for HYPE/USDC | `0xB3D40B3308b72C95c318B6dD2bbbB8a945D5a36F` |
| `PactolusCheckV9` for other pairs, shared with V9 | `0x6D9cb11a2341Ac9eF64A7037f1375e9AB71B61cC` |
| Ramses pool HYPE/USDC (not ours) | `0xD329b88BA62483918c3F6c9421178345cF9EEBc2` |

The sources are verified on the explorer. A build of this branch gives the deployed code of the first seven, including the metadata hash, apart from the values of the immutables (see section 10).

## 3. Out of scope

- The V9 vaults on Uniswap v4 pools and all older versions. V9 has a branch of its own.
- The fee router that receives the performance fee (in scope of V9).
- The Ramses contracts: pools, pool factory, gauges, voter.
- The website and the indexer.
- Tests and deployment scripts (useful as reference).
- The off-chain programs:

| Program | What it does | What the contracts trust it with |
|---|---|---|
| Keeper | Posts reference prices, starts rebalances and redeploys, compounds, claims fees, arms and fires exit orders, later claims and sells rewards | Timing, and the reference price within the on-chain limits. It cannot send vault funds anywhere |
| Watcher (second key, other machine) | Confirms armed exit orders after its own look at the market | One yes or no per armed order |
| Price program (second key, same machine as the watcher, own address) | Posts a price for each official vault to the price check | That price. It lets deposits and moves happen or wait; it moves nothing by itself |

## 4. How the contracts fit together

```
 factory --creates--> vault clone --delegatecall--> module
                       |   |   |
     Ramses V3 pool <--+   |   +--view calls--> MathCL, CheckV9 --> OracleV9 (HYPE/USDC)
                           |
     performance fee --> fee recipient (the fee router of V9)

 Ramses gauge --rewards, claimed by the vault--> reward seller --proceeds over 3 days--> vault

 share holder --parks shares--> exits contract --withdraw--> vault, then swap in the same pool
```

- **Vault.** Each vault is a clone for one pool and one range width. It holds two positions directly in the pool, not as position NFTs: a base range centred on a slow price (the anchor), and a one-sided limit range for what does not fit. Pool and width are fixed at creation. Calls the vault does not know go to the module by delegatecall; both share the storage layout in `PactolusVaultCLBase`. There is no upgrade path.
- **Prices in the vault.** The keeper's reference moves only toward the pool price, in limited steps, and may leave the pool's own 30-minute average by at most the band, unless a step goes toward that average. The anchor follows the reference at a limited daily speed, and no further than the average has gone too. A recent low and high of the reference are kept as well; the far one closes in at four times the anchor's speed. All three follow a reference only if the price check accepts it. One reference counts for 15 minutes at most, and time without an accepted one is not made up for.
- **Price check.** `deposit`, `compound`, `rebalance` and `redeploy` ask the vault's check about the pool price and revert if it refuses. `PactolusCheckV9` accepts a price within 1% of the one the second key posted for this vault, for 15 minutes; behind it an oracle can have a veto. Withdrawals, fee claims, references and exits do not depend on it.
- **Deposits.** The part in the vault's own ratio is minted pro rata. The one-sided rest is valued at the worst of reference, pool, the second key's price, anchor and recent low and high. It pays 0.30% and shares a daily allowance of 20% of supply. HYPE can be sent as native coin; the vault wraps it.
- **Withdrawals.** `withdraw` pays the pro-rata part of both positions, idle tokens and net fees. It calls the pool and the two tokens, nothing else. `withdrawOne` is for the case that one of the two tokens cannot be transferred: it pays the other one and books the failing one for the caller, who can claim it with `claimHeld` if the token works again.
- **Exits.** Accepts vaults of the one factory named at its deployment. The vault's keeper arms, the confirmer confirms, the keeper fires.
- **Reward seller.** Receives a vault's claimed rewards, sells them through one fixed pool no lower than 3% below a slow price of its own, and releases the proceeds to the vault evenly over 3 days. The vault never holds, prices or counts reward tokens. Every deposit makes the vault collect first what is due.

## 5. What is different from V9

| | V9 | Here |
|---|---|---|
| Pool | Uniswap v4, through the PoolManager; hooks possible | Ramses V3 pool, called directly. Position key with an extra index. No hooks |
| Second source for the reference | None in the vault | The pool's 30-minute average, for the reference and for the slow prices |
| Swap fee of the pool | Fixed per pool, or set by its hook | Ramses can change it at any time. Above 0.5% the vault does not swap when it moves its range; exits read the fee at each sale |
| Who opens vaults | Anyone, closed until the owner sets a cap | The factory's owner only, on pools announced behind the timelock, with the pool's code hash as announced and at least 1,801 entries of price history |
| Income mode, creator fees | Yes | No |
| Rewards | None | Reward seller |
| One token cannot be moved | | `withdrawOne`, `claimHeld`, `fetchHeld` |
| Exits | Factories listed at deployment | One factory, fixed at deployment |

## 6. Roles

"Timelock" is the delay set at deployment, 1 to 30 days; it is 24 hours in the live factory. A change can be applied for 3 days after the delay, then it expires.

### Owner wallet

| Contract | At once | After the timelock | Cannot |
|---|---|---|---|
| Vault | `setCap`, `setPaused`, `revokeKeeper`, cancel a queued change | Keeper, performance fee (at most 20%), fee recipient, parameters within fixed bounds, another price check, rewards (gauge, token, seller), ownership (the new owner must accept) | Take deposits, block withdrawals, change pool or width, remove the price check, replace the code |
| Factory | Create vaults, mark official, remove a pool; another price check of a pair while there is no vault at all | Allow a pool, another price check for new vaults of a pair, ownership | Change existing vaults |
| Price check (`admin`) | Remove the second key | Another second key | Post a price, change its band, age or oracle |
| Exits, reward seller, maths, oracle | No owner | No owner | Everything is fixed at deployment |

### Keeper

- **Vault:** `postReferencePrice`, `rebalance`, `redeploy`, `claimRewards` (always to the reward seller). Default limits:

| Parameter | Default | Bounds for a timelocked change |
|---|---|---|
| Largest reference step | 0.50% | 0.05% to 1%, not above the band |
| Shortest time between references | 1 min | at least 1 min, below the oldest reference |
| Oldest reference for deposits and moves | 15 min | 5 min to 1 day |
| Band: pool against reference, and reference against average | 1% to 3%, chosen at creation (3% for the first vault) | 0.1% to 5% |
| Anchor speed per day | 5% | 0.5% to 20% |
| Swap limit against anchor, reference and pool | 0.5% | 0.04% to 2% |
| Largest part of the sold token per rebalance | 60% | 1% to 90% |
| Shortest time between rebalances or redeploys | 10 min | 5 min to 1 day |

- **Exits:** `arm`, `disarm`, `fire`, for orders on vaults where it is the keeper.
- **Reward seller:** `sell`.
- **Cannot:** withdraw, mint, choose the range or swap size, change settings, or send funds to an address of its choice.

### Second key

Two addresses on one machine, not the keeper's. The deployment scripts refuse one that is also an owner or a keeper, and one address for both.

- **`confirmer` of the exits contract.** Fixed at deployment; it cannot be replaced. Its only function there is `confirm`, for one numbered arm of one order. A yes counts for 5 minutes and ends when the order is armed again, updated, disarmed or cancelled. If it is also a vault's keeper, orders on that vault cannot be armed or fired.
- **`signer` of the price check.** As in V9: its only function is `post(vaults, prices, at)`. The admin removes it at once and names another behind a delay.

### Others

| Role | Can | Cannot |
|---|---|---|
| Fee recipient | Receives the performance fee. Anyone may trigger `claimFees`; the money always goes to the recipient | Anything else |
| Share holder | Withdraw at any time, transfer, place and cancel exit orders | Touch other holders' shares |
| Anyone | Deposit, `compound`, `claimFees`, `fetchHeld`, exits `follow` and `learn`, reward seller `release` and, after it was replaced, `handOver` | |

## 7. External dependencies

| Dependency | Use |
|---|---|
| Ramses V3 pool | All liquidity changes, swaps and the price history. The factory accepts a pool only if the Ramses pool factory `0x29cd8852FF040CfE74fb20277A121eD1293AFb41` names it and its code hash is still the one recorded when it was announced |
| Ramses, as the operator of its pools | Can change the pool's swap fee and the exchange's share of swap fees at any time |
| Ramses gauge | Only for `claimRewards`. The vault must be on the gauge's list of authorised claimers |
| Position manager, routers, Permit2 | **Not used.** Plain ERC-20 approvals; the contracts call the pool directly |
| Price feeds, Chainlink style | The five feeds and settings of V9 for HYPE/USDC (band 1.5%, three of five must agree) |
| Tokens | WHYPE, USDC and the tokens of each pool. Neither factory nor vault checks how a token behaves; the owner reviews a pool before announcing it. Both WHYPE and USDC are proxies whose code their operators can change |

## 8. Trust assumptions and accepted limits

These are design limits we know and accept. Points 1 to 3 and 5 are as in V9.

1. **Keeper.** Without it no reference is posted. After 15 minutes (default) deposits, moves and stop orders wait. Withdrawals go on.
2. **A stolen keeper key.** The reference must move toward the pool and stay near the pool's 30-minute average. Someone with the key and enough capital can influence both by holding the pool price away from the market, and pays for it. The on-chain limits slow this down, they do not stop it. The second key is what stops it: the slow prices do not follow, and nothing is placed, while the check refuses. If both keys are stolen, only the on-chain limits are left, and the outside feeds where a pair has them; holders can then lose part of their funds. Our own estimates go to the auditor directly.
3. **Both keys must be online for deposits and moves.** 15 minutes after the last price of the second key they revert, and funds stay where they are. The same holds while the pool is more than 1% from that price.
4. **Pairs without an outside price.** The opening script refuses them. The contracts do not enforce it.
5. **Exits need two independent keys and both programs online.** Someone who holds both keys can trigger an order and sell within its cost limit against the reference of that moment. If either is offline, nothing sells; cancelling still works.
6. **An exit is not a guaranteed price.** The reference and the slow price of the exits contract move at a limited speed. In a fast fall, or right after a sudden drop, an order sells later and lower than its line, or not at all if that is below the owner's minimum.
7. **Swap fee.** Ramses can raise the pool's swap fee. Then the vault moves its range without a swap, and an exit whose cost limit is below the fee waits. Fees already credited to the vault's position do not change.
8. **Slow ranges.** The base range is centred on the anchor, which moves at most 5% a day by default. After a large move the vault can be out of range for days and earns nothing in that time. A narrow range, as in the first vault, is out of range sooner.
9. **Deposit cap.** It counts shares, not value. Tokens given to a vault make each share worth more, so the cap then allows more value. That matters while a vault is nearly empty; a vault therefore opens with a small cap, which is raised in steps.
10. **One token alone** can be refused, or receive fewer shares, when the daily allowance is used or prices moved fast.
11. **`withdrawOne` does not book everything.** Uncollected pool fees in the failing token stay with the vault, and so does the idle part of that token if even its balance cannot be read. The second case is announced by an event.
12. **Rewards.** A holder who leaves gives up what is not yet sold or released. If Ramses withdraws the claim right, rewards stop; nothing else in the vault changes. The seller has no outside price: it relies on the average of its market, a slow price and a fixed fee limit.
13. **A seller's code is not checked on chain.** The vault checks that a new seller names this vault and this token, not what it does otherwise. Deposits call it with limited gas and ignore the result. `script/CheckSellerCL.s.sol` compares its code before it is announced.
14. **Tokens that take a fee on transfer, change balances or call back** are not supported.
15. **Stablecoin.** The oracle takes USDC as one dollar.

## 9. Properties that must hold

**Vault**

1. A holder can always withdraw their share of both positions, idle tokens and net fees. Pause, keeper, second key, reference, average, oracle, rewards, gauge and owner do not matter.
2. A deposit never lowers the value of the other holders' shares, at any price between the bounds used, apart from rounding.
3. No sequence of deposit, withdrawal and pool trades within one transaction takes value from other holders.
4. Fees owed to the fee recipient, and amounts booked by `withdrawOne`, are never counted as holders' money, and the other way round.
5. The performance fee is never above 20% and is taken from swap fees (and from sold rewards) only, never from deposits.
6. A rebalance swap never goes past the tightest of the limits around anchor, reference and pool.
7. What `withdrawOne` books for one holder is paid to nobody else.
8. A vault is initialised once. The implementation and the module cannot be initialised.
9. No deposit, compound, rebalance or redeploy goes through while the vault's price check refuses the pool price. No vault made by the factory is ever without a check.
10. Vault and module use the same storage layout. The callbacks work only for the vault's own pool during the vault's own call, and pay at most what that call planned.

**Factory**

11. No timelocked change takes effect early, or later than 3 days after its delay.
12. Vaults open only on pools of the one Ramses factory that were announced, with unchanged code.

**Exits**

13. Parked shares leave only to the order's owner, or in a fire that pays the order's owner.
14. Cancelling needs no price, key, open pool or unpaused vault.
15. No order fires without keeper and confirmer, for the same arm and the same line.
16. The sold part brings at least its reference value less `maxCostBps`, the pool's fee included, and the whole exit at least the order's minimum.

**Reward seller**

17. Reward tokens leave only to the fixed pool in a sale, or to the vault's next seller. Proceeds leave only to the vault, to the next seller, or as performance fee to the fee recipient.
18. A sale brings at least the slow price less 3% and the pool's swap fee, which is limited.
19. Nothing in the seller or the gauge can block a deposit or a withdrawal.

## 10. Build and test

Used: Foundry 1.5.1 and `forge-std` 1.17.0. `forge-std` is not in the repository.

```bash
forge install foundry-rs/forge-std --no-git
forge build src --sizes
```

To compare with the chain: `forge inspect <contract> deployedBytecode` against `cast code <address>`. They differ only where immutables are written in.

Tests, 130 in this branch, including fuzz and invariant tests (we have more, which go to the auditor directly):

```bash
CL_BAND=300 forge test
```

`CL_BAND` is the band of the vaults under test in 0.01% (300 as in the first vault; without it 150), `CL_WIDTH` their width in ticks (1200 if not set). All 130 passed on this code with both bands at a width of 1200, and with 300 at a width of 3000.

The tests fork Elysium at a fixed block through the RPC address in `foundry.toml` and need an RPC that answers for past blocks. The first run loads that state and takes some minutes; if a public RPC refuses requests, run the files one by one with `--match-path`. The scripts are unchanged; comments in them and in the contracts name off-chain programs that are not part of this branch.

## 11. Deployment order

1. `DeployCL`: maths, module, vault implementation, factory; oracle and check for HYPE/USDC. It takes the general price check of V9 and refuses one with other settings or keys. It stops if fewer than four of the five feeds agree with the pool. Done.
2. `DeployExitsCL`: with the factory and the confirmer. Both are final. Done.
3. The owner announces the pool (`proposePool`) and applies it after the timelock (`applyPool`).
4. `OpenVaultCL`, three times with the same description of the vault. First it creates the vault, official and closed. Once the second key and the feeds agree with the pool, it makes room for one small first deposit. Then it looks at what came in and sets the cap for everybody, at most 50 times what the vault holds. It lists announced changes and refuses if there are any that were not agreed to.
5. Later, for rewards: a `PactolusRewardSeller`, checked with `CheckSellerCL`, then a queued change of the vault.

## 12. Compiler and sizes

Solidity 0.8.28, optimizer on with 200 runs, `via_ir = true`, EVM version `cancun`. The limit for deployed code is 24,576 bytes.

| Contract | Runtime (bytes) | Init code (bytes) |
|---|---:|---:|
| `PactolusVaultCL` | 23,073 | 23,507 |
| `PactolusVaultCLModule` | 15,753 | 15,914 |
| `PactolusExitsCL` | 14,174 | 15,046 |
| `PactolusRewardSeller` | 7,257 | 9,395 |
| `PactolusFactoryCL` | 6,969 | 7,433 |
| `PactolusMathCL` | 4,466 | 4,492 |
| `PactolusCheckV9` | 3,652 | 4,336 |
| `PactolusOracleV9` | 2,016 | 3,359 |

The vault has 1,503 bytes left below the limit.
