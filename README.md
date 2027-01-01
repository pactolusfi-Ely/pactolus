<p align="center">
  <img src="assets/logo.png" width="160" alt="Pactolus" />
</p>

<h1 align="center">Pactolus ($PCTLS)</h1>

<p align="center">
  Find, read and LP any Uniswap v4 pool in a few clicks.<br/>
  Vaults that keep your range centred and compound the fees.
</p>

<p align="center">
  <a href="https://pactolus.fun">pactolus.fun</a> · <a href="https://x.com/pactolus_fi">@pactolus_fi</a>
</p>

---

## What it does

- **Vaults:** deposit once, and a keeper moves the range back around the price when it drifts and folds the fees back in. Vaults run on Uniswap v4 and Nest.
- **Your fees, your way:** let them compound, take them as income, or have Auto-buy turn them into another token.
- **Stop-loss / take-profit:** orders on your vault shares. They are not a guaranteed price.
- **Staking:** stake $PCTLS and share the vaults' performance fee, paid in HYPE and USDC.
- **Swap, pools and direct LP:** swap, browse any Uniswap v4 pool, see where its liquidity sits, and add liquidity through Uniswap's own contracts.

User docs: [pactolus.fun/docs](https://pactolus.fun/docs)

## Contracts (Elysium, chain 99901)

The live vaults are **V9**. Their source is on the branch [`v9-fixes`](https://github.com/pactolusfi-Ely/pactolus/tree/v9-fixes), commit `8757a47`. The `contracts/` folder on this branch holds the earlier versions, staking and Range Orders.

| Vault | Range | Address |
|---|---|---|
| HYPE/USDC on Uniswap v4 | about ±6% | `0x394Dbcb7e6325768351847589C162BC8c918EA92` |
| HYPE/KNTQ on Uniswap v4 | about ±6% | `0xb038B7bA841F29a9Ed8BCa816321050d556A2eA3` |
| HYPE/USDC on Nest | about ±6% | `0x572b370FF12461fcFC172c4096a4A170E0cD45Df` |
| HYPE/KNTQ on Nest | about -16% to +20% | `0x7c377f927cC312A99CF5e1ee8966971fC12cEc74` |

| Contract | Address |
|---|---|
| PactolusFactoryV9 (Uniswap v4) | `0x0BD65Ee841FB1e30756634d7E941eA7A80c6A0A5` |
| PactolusFactoryNestV9 (Nest) | `0xdF069d0df7ad0909c450DdFc7cD76C9eE503C775` |
| PactolusExitsV9 (stop-loss / take-profit) | `0xF140DA41231fa37cb4d43e972BF27E6F7F1bBCF2` |
| PactolusFeeRouterV3 | `0xCe611B01FE8c6d6dAbe177A9270Ad87D95cbF654` |
| PactolusStaking | `0xcFBAC9C54005E0A9d548FD5a5F4bBB717c9FAC40` |
| $PCTLS token | `0xdcF07e937fc04aC32CA58d5C580753497451e4c0` |
| Treasury | `0x4e431A0b9be857419C26bD6fFFC9966b9cB7a639` |

All other addresses, earlier vaults included, are in the [docs](https://pactolus.fun/docs). Earlier vaults are closed to deposits; withdrawals stay open.

## Security

Zero Cool audited the V9 vault contracts in December 2026 and reviewed our fixes. Every finding, with our comments: [pactolus.fun/audit](https://pactolus.fun/audit).

Auto-buy, Range Orders, staking, the keeper programs and the earlier vaults were **not** part of the audit. An audit lowers the risk but does not remove it, so every vault has a deposit cap.

Found something? Reach us on X at [@pactolus_fi](https://x.com/pactolus_fi).

### Trust model

- **Withdrawals** need no keeper, no fresh price and no owner, and work while deposits are paused. Vaults on Nest also depend on Nest's pool hook, which Nest can replace.
- **The keeper** only decides *when* to act. The contract picks the range, centred on a slow on-chain anchor with a daily limit, and limits every swap.
- **A second key** on another machine posts its own price. Deposits, compounding and re-centring need both prices to be fresh and to agree, and every stop-loss sale needs both keys.
- **The owner** can pause deposits, change the cap and remove a keeper at once. New keepers, fee changes (hard maximum 20%), the price check, safety settings and ownership wait 24 hours in public.

Neither key nor the owner can withdraw user funds. More in the [docs](https://pactolus.fun/docs#risks).

---

# For developers

## Repository layout

| Path | What it is |
|---|---|
| [`contracts/`](contracts/) | Foundry project: the earlier vault versions, staking and Range Orders, with fork tests and deploy scripts. The live V9 contracts are on [`v9-fixes`](https://github.com/pactolusfi-Ely/pactolus/tree/v9-fixes). |
| [`keeper/`](keeper/) | Node.js bot (viem) that posts reference prices, re-centres, redeploys leftovers and compounds. This is the version for the vaults before V9; the V9 bots are not published here yet. |
| [`indexer/`](indexer/) | Python (stdlib only) indexer that writes rolling 24h stats for every Uniswap pool to `pools.json`, and tick-level liquidity plus each hour's price range and fees for every active v4 pool (up to 200) to `depth.json`. |
| [`site/`](site/) | Static site with no build step: home page (`index.html`), the dApp (`app.html`), docs (`docs.html`), audit (`audit.html`) and the partner page (`embed.html`). Direct liquidity goes through Uniswap's own v4 PositionManager, Permit2 and Universal Router (`js/lp.js`). |

## How the pieces fit

```
                 ┌──────────────────────── Elysium (chain 99901) ────────────────────────┐
                 │  Uniswap v4 PoolManager ◄── modifyLiquidity / swap ── PactolusVault(s) │
                 │          ▲                                               ▲    ▲        │
                 │          │ Swap events                 postReferencePrice │    │ deposit│
                 └──────────┼───────────────────────────── rebalance/compound┼────┼withdraw┘
                            │                                                │    │
   indexer.py (every 3 min) ┘                                   keeper.js ───┘    │
        │ pools.json                                         │ keeper.json        │
        ▼                                                    ▼                    │
   nginx /data/pools.json ─────────► site (browser) ◄── /data/keeper.json        │
                                         └──── wallet (EIP-6963) ─────────────────┘
```

- The **site** reads vault state straight from the chain over JSON-RPC, and reads pool stats from `pools.json`.
- The **indexer** never touches the vaults. It only follows the swap events of Uniswap v3 and v4.
- The **keeper** sends transactions only to vaults listed by the factories. For V9 vaults a second key posts its own price as well; it is not in the picture.

## Quick start (local)

Requirements: [Foundry](https://book.getfoundry.sh/), Node 18+ and Python 3.10+. Install the test library once with `cd contracts && forge install foundry-rs/forge-std --no-git`.

```bash
# contracts: build and run the fork tests against Elysium mainnet
cd contracts && forge test -vv
```

```bash
# indexer: the first run backfills 24h (about 5 minutes on the public RPC)
python3 indexer/indexer.py --out site/data
```

```bash
# site: any static server works
python3 -m http.server 5181 --directory site
```

### Full rehearsal on a local fork

```bash
anvil --fork-url https://rpc.elysium.kinetiq.xyz --chain-id 99901
```

```bash
cd contracts && KEEPER=<anvil account 1 address> forge script script/LocalSetup.s.sol \
  --rpc-url http://127.0.0.1:8545 --broadcast --private-key <anvil account 0 key>
```

```bash
cd keeper && npm install && RPC_URL=http://127.0.0.1:8545 FACTORY=<printed FACTORY> \
  KEEPER_PRIVATE_KEY=<anvil account 1 key> STATUS_FILE=./keeper.json TICK_MS=5000 node keeper.js
```

`LocalSetup` creates a HYPE/GOLD test pool with background liquidity, a factory, a vault and a first deposit. To watch the keeper re-centre, push the price with a large swap through the printed `ROUTER`.

## Configuration

| Component | Settings |
|---|---|
| Site | `site/js/config.js`: chain, RPC, explorer, factories, vaults and the other contract addresses. |
| Indexer | `PACTOLUS_RPC` env var (defaults to the public RPC); `--out` and `--state` directories. |
| Keeper | `RPC_URL`, `FACTORY`, `KEEPER_PRIVATE_KEY` (required); `TICK_MS` (30000), `COMPOUND_HOURS` (6), `DRY_RUN=1`, `STATUS_FILE`. |
| Contracts | `foundry.toml` has the `elysium` RPC endpoint. Deploy parameters are env vars, see [contracts/README.md](contracts/README.md#deploying). |

## Elysium notes

- The public RPC `https://rpc.elysium.kinetiq.xyz` (Conduit) rate-limits to about 7 calls per burst. Everything here batches reads through **Multicall3** (`0xcA11bde05977b3631167028862bE2a173976CA11`) or small JSON-RPC batches with retry.
- `eth_getLogs` is capped at 10,000 logs per call.
- Blocks come about 9.5 per second, so 24 hours is roughly 820,000 blocks.
- Uniswap v3 on Elysium is nearly empty. Almost all volume is on v4, with native HYPE as `currency0 = address(0)`.
