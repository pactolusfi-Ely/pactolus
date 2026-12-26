# Fee-funded longs (play money)

The swap fees of a deposit are collected. Once they are enough for the exchange's $10 minimum they buy a little more of a HYPE long on
Hyperliquid. The user picks the leverage, from 1x to 10x. It starts at 1x and is always isolated. **This is play money on Hyperliquid's testnet, and the fees are pretend.** It refuses any
other address, and its signatures are made for the testnet only.

A long can lose money, up to all the fees put into it. The higher the leverage, the smaller the fall that does it. Past prices promise nothing.

## Show it today, without test money

    cd feelongs
    node cli.js run --market BTC --speed 5000

Then open http://127.0.0.1:4317. This is a dry run: live testnet prices, pretend fills, no key, nothing sent but questions about
prices. The first order comes after about a minute and a quarter. Stop with Ctrl+C; the ledger stays in `data/`.

Why BTC? On the testnet the HYPE price is often far from the real one it should follow (on 2026-12-26: 58.40 against 114). The bot
buys nothing while that gap is over 2% (`maxOracleGapBps`, at most 1000 = 10%). BTC's gap was 0.04%.

Other commands: `node cli.js help`. `status`, `add-fees 12`, `leverage 3`, `pause`, `resume`, `close`. All of them mean the dry run unless
`--testnet` is added.

## Leverage

`node cli.js leverage 3` shows what 3x means for the market now; the same with `--yes` uses it. On the page it is Set and then a second click.

- The most is 10x, on BTC too, or less where Hyperliquid allows less for that market and size. Its limits are read live.
- It can only be changed while no long is open. Another market starts at 1x again.
- Fees are the margin. A $10 order at 5x takes about $2 of fees, plus the trading fee, which is charged on the whole $10. A little
  more is set aside in case the price moves, or when the long is already losing.
- About how far HYPE may fall before a new long is liquidated (Hyperliquid's highest leverage there is 10x):

  | 1x | 2x | 3x | 5x | 10x |
  |---|---|---|---|---|
  | 99.9% | 47.3% | 29.7% | 15.7% | 5.2% |

  Funding brings it closer over time, and every new buy moves it. While a long is open the exchange's own liquidation price is shown.
  The rule: https://hyperliquid.gitbook.io/hyperliquid-docs/trading/liquidations and /trading/margin-tiers.
- After a liquidation the bot books what the exchange's trades say, tells you, and stays paused until you resume it.
- The dry run checks margin and liquidation only at the mark price of each look, so it is approximate.

## A first real testnet order (you do this)

1. **Test money.** Hyperliquid gives 1,000 mock USDC at https://app.hyperliquid-testnet.xyz/drip, but only to an address that has
   deposited on the real Hyperliquid before (source: https://hyperliquid.gitbook.io/hyperliquid-docs/onboarding/testnet-faucet).
   With an email login the testnet address is another one; that page explains what to do. Use an account without a position in the
   same coin: the bot stops when it sees something it did not buy.
2. **Your address.** Put that account's address into `address` in `config.json`. Never a key.
3. **Approve the agent, once.** `node cli.js new-agent` makes a key in `data/`, readable by you alone, and prints its *address*.
   Open https://app.hyperliquid-testnet.xyz/API with the wallet of step 1, enter the name `feelongs` and that address, choose how
   long it is valid, and confirm in your wallet. Your wallet signs this (an `ApproveAgent` message whose `hyperliquidChain` must
   say `Testnet`), not the bot. (The labels on that page were not checked by us.) An agent can trade for the account but
   has no permission to transfer or withdraw (source: `examples/basic_agent.py` in hyperliquid-python-sdk). It can trade
   anything there, though, so treat its key with care.
4. **Go.** `node cli.js add-fees 12 --testnet --market BTC`, then `node cli.js run --testnet --market BTC`. This sends an order with
   test money, about $11. It is 1x unless you set another leverage with `--testnet` too. `node cli.js close --testnet` sells it again.

## How it works

- `rules.js` decides, with whole numbers only. `engine.js` does it. `sign.js` signs. `exchange.js` talks to the testnet. `paper.js` is
  the pretend account. `store.js` is the ledger on disk. `server.js` and `page/` are the page.
- Pretend income: `depositUsd` x `assumedYearlyPct`, times `--speed`. It only grows while the bot runs.
- Never twice: an order is written to disk with its own id before it is sent once. Afterwards the exchange is asked what became of it.
  An order nobody knows is given up only when its expiry has long passed.
- Each look compares the long with the exchange. Two differences in a row stop the bot until you press Resume.
- Buying stops when `maxFeesInLongUsd` of fees are in the long (at most $1,000). This limits the fees, which are what can be lost, not
  the size: $100 of fees at 10x is a long of about $1,000. The old name `maxLongUsd` still works.
- Close sells everything the bot bought, reduce-only, and pauses the bot. Without buyers within `closeSlippageBps` it keeps trying.
  What a sale brings stays on the account and is not used for new longs.
- One bot per user; each needs its own agent key.
- The page is served to this computer only. Its buttons check Host, Origin and a header of their own, so other websites cannot press them.

## Not solved: real fees

Fees are earned on Elysium, the long is on Hyperliquid. Nothing here moves money between the two. Before any of this could use real fees
these need an answer: who moves them and with whose permission, what the bridge costs next to a $10 order, how long it takes, what
happens when it stops half way, and how the money comes back after a close. The test account's own test USDC pays for the orders here;
the pretend fees only decide when and how much.

## Tests

    npm test

They run against a fake exchange on this computer. Signatures are compared with the published vectors of Hyperliquid's Python SDK.
Those have none with an expiry (`expiresAfter`), which every order here carries; that part follows the SDK's source code.
`node_modules` is a link to the keeper's; without it, `npm install`.
