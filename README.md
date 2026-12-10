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

- **Pools:** browse any Uniswap v4 pool and see where its liquidity sits.
- **Range check:** see how a range would have done before you add a dollar.
- **Direct LP:** add liquidity straight through Uniswap v4's own contracts. Your position stays in your wallet.
- **Vaults:** deposit once, and a keeper moves the range back around the price when it drifts and folds the fees back in.

## Contracts (Elysium, chain 99901)

| Contract | Address (verified on [the explorer](https://elysium.kinetiq.xyz)) |
|---|---|
| PactolusFactoryV4 (open: anyone can create a vault) | `0x404cDED4099020B772Be60C1353daBf40a3eFB38` |
| PactolusVaultV4 implementation | `0xB1661208eeD9320549A6c2b295314e521eb8C55E` |
| Vault pHYPE-KNTQ (0.3%, official) | `0xd4B9825a3f166A8021739d53C74c8730B320Ce51` |
| Vault pHYPE-USDC (0.3%, official) | `0xC8bB2D09438dFC69292969aE07e8B3E48e054f55` |
| $PCTLS token | `0xdcF07e937fc04aC32CA58d5C580753497451e4c0` |
| Treasury (fee address) | `0x4e431A0b9be857419C26bD6fFFC9966b9cB7a639` |

All contracts are verified on the [Elysium explorer](https://elysium.kinetiq.xyz); vaults are EIP-1167 clones of the verified implementation. The v1 and v3 vaults are retired and empty. User docs: [pactolus.fun/docs.html](https://pactolus.fun/docs.html).

## Security

The vaults are tested on a fork of mainnet but are **not audited**, so each vault has a small deposit cap. Direct liquidity uses only Uniswap's own contracts.

Found something? Reach us on X at [@pactolus_fi](https://x.com/pactolus_fi).

### Trust model

Withdrawals depend on nothing but the vault contract and Uniswap, and work even while deposits are paused. The **keeper** only decides *when* to act: it posts a reference price and calls `rebalance` or `redeploy`, but the vault centres the new range on a slow on-chain anchor (it can drift at most 5% a day) and only swaps near it, so a compromised keeper cannot move the range or trade far from the market. Whatever does not fit the range's ratio goes into a one-sided reserve range next to the price (no swap), so it keeps earning. Anyone can open a vault for a hookless pool; community vaults get the same keeper and owner controls and only take deposits once the owner sets a cap. The **owner** can pause deposits, change the cap and fee recipient, and remove the keeper at once; adding a keeper, raising the performance fee (hard max 20%), changing safety settings and handing over ownership wait 24 hours in public. Neither role can move user funds. Hooked pools are refused, since a hook could block withdrawals. Details in [contracts/README.md](contracts/README.md#roles-and-trust).

---

# For developers

## Repository layout

| Path | What it is |
|---|---|
| [`contracts/`](contracts/) | Foundry project: `PactolusVaultV4` / `PactolusFactoryV4` (live), the retired v1–v3, fork tests and deploy scripts. See [contracts/README.md](contracts/README.md). |
| [`keeper/`](keeper/) | Node.js bot (viem) that posts reference prices, re-centres, redeploys leftovers and compounds, for every vault of one or more factories. |
| [`indexer/`](indexer/) | Python (stdlib only) indexer that writes rolling 24h stats for every Uniswap pool to `pools.json`, and tick-level liquidity plus each hour's price range and fees for every active v4 pool (up to 200) to `depth.json`. |
| [`site/`](site/) | Static site with no build step and no dependencies: home page (`index.html`), pools list (`pools.html`), vaults (`vaults.html`), one page per pool with liquidity map and add-liquidity (`pool.html?id=…`), your positions (`positions.html`) and docs (`docs.html`). Direct liquidity goes through Uniswap's own v4 PositionManager, Permit2 and (for one-token deposits) Universal Router (`js/lp.js`); `depth.html` only redirects old links. |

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
- The **keeper** is the only component that sends transactions, and only to vaults listed by the factory.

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
| Site | `site/js/config.js`: chain, RPC, explorer and `factory` (`null` shows the "Opening soon" card). |
| Indexer | `PACTOLUS_RPC` env var (defaults to the public RPC); `--out` and `--state` directories. |
| Keeper | `RPC_URL`, `FACTORY`, `KEEPER_PRIVATE_KEY` (required); `TICK_MS` (30000), `COMPOUND_HOURS` (6), `DRY_RUN=1`, `STATUS_FILE`. |
| Contracts | `foundry.toml` has the `elysium` RPC endpoint. Deploy parameters are env vars, see [contracts/README.md](contracts/README.md#deploying). |

## Elysium notes

- The public RPC `https://rpc.elysium.kinetiq.xyz` (Conduit) rate-limits to about 7 calls per burst. Everything here batches reads through **Multicall3** (`0xcA11bde05977b3631167028862bE2a173976CA11`) or small JSON-RPC batches with retry.
- `eth_getLogs` is capped at 10,000 logs per call.
- Blocks come about 9.5 per second, so 24 hours is roughly 820,000 blocks.
- Uniswap v3 on Elysium is nearly empty. Almost all volume is on v4, with native HYPE as `currency0 = address(0)`.
