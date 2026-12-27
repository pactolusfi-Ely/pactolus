# Fee-funded longs (play money)

The swap fees of a deposit are collected. Once they are enough for the exchange's $10 minimum they buy a little more of a HYPE long on
Hyperliquid. The user picks the leverage, from 1x to 5x. It starts at 1x and is always isolated. **This is play money on Hyperliquid's testnet.** In the dry run the fees
are pretend; with real test orders only USDC counts that really arrived over the road. It refuses any
other address, and its signatures are made for the testnet only.

A long can lose money, up to all the fees put into it. The higher the leverage, the smaller the fall that does it. Past prices promise nothing.

## Show it today, without test money

    cd feelongs
    node cli.js run --market BTC --speed 5000

Then open http://127.0.0.1:4317. This is a dry run: live testnet prices, pretend fills, no key, nothing sent but questions about
prices. The first order comes after about a minute and a quarter. Stop with Ctrl+C; the ledger stays in `data/`.

Why BTC? On the testnet the HYPE price is often far from the real one it should follow (on 2026-12-26: 58.40 against 114). The bot
buys nothing while that gap is over 2% (`maxOracleGapBps`, at most 1000 = 10%). BTC's gap was 0.04%.

Other commands: `node cli.js help`. `status`, `add-fees 12` (dry run only), `leverage 3`, `pause`, `resume`, `close`. All of them mean the dry run unless
`--testnet` or `--elysium` is added.

## Leverage

`node cli.js leverage 3` shows what 3x means for the market now; the same with `--yes` uses it. On the page it is Set and then a second click.

- The most is 5x, on BTC too, or less where Hyperliquid allows less for that market and size. Its limits are read live.
- It can only be changed while no long is open. Another market starts at 1x again.
- Fees are the margin. A $10 order at 5x takes about $2 of fees, plus the trading fee, which is charged on the whole $10. A little
  more is set aside in case the price moves, or when the long is already losing.
- About how far HYPE may fall before a new long is liquidated (Hyperliquid's highest leverage there is 10x):

  | 1x | 2x | 3x | 4x | 5x |
  |---|---|---|---|---|
  | 99.9% | 47.3% | 29.7% | 21.0% | 15.7% |

  Funding brings it closer over time, and every new buy moves it. While a long is open the exchange's own liquidation price is shown.
  The rule: https://hyperliquid.gitbook.io/hyperliquid-docs/trading/liquidations and /trading/margin-tiers.
- After a liquidation the bot books what the exchange's trades say, tells you, and stays paused until you resume it.
- The dry run checks margin and liquidation only at the mark price of each look, so it is approximate.

## Two ways to send real test orders

- `--elysium`: through your own contract on Elysium's testnet. The bot's key can buy within the limits you set in the contract, and sell only by a rule you switched on there.
- `--testnet`: straight to Hyperliquid with an agent key. Simpler, but that key can trade anything on the account.

## A first order through a contract on Elysium's testnet (you do this)

**Testnet, play money, not audited.** The contract is `contracts/src/LongBox.sol`. Every user has their own, linked to their own HyperCore
account, so nobody's liquidation touches anybody else. (A link belongs to the contract that sends, so a shared one would have one account for all.)

You need [Foundry](https://getfoundry.sh), `contracts/lib/forge-std` (`git clone --depth 1 https://github.com/foundry-rs/forge-std contracts/lib/forge-std`),
**0.05 test HYPE on Elysium's testnet** in your wallet (0.02 of it goes to the bot; all steps together use far less than 0.01), and
**20 test USDC on Hyperliquid's testnet** in the perp balance (the first order takes about $10.30 at 1x). No HYPE on HyperEVM is needed.
Commands below ask for your key when they run (`--interactive`). Use a wallet that only holds test money.

    export RPC=https://testnet-rpc.elysium.kinetiq.xyz

1. **Test USDC.** As in step 1 of the next section. The account must exist on Hyperliquid's testnet before step 5.
2. **Address and bot key.** Put your account's address into `address` in `config.json`. Then `node cli.js new-agent --elysium` makes the
   bot's key and prints its address. Send it 0.02 test HYPE: `cast send BOT --value 0.02ether --rpc-url $RPC --interactive`
3. **Deploy.** `node cli.js box --elysium --market BTC` prints the command. Run it, and put "Deployed to" into `box` in `config.json`.
   Below, `BOX` stands for that address.
4. **Ask who signs, three times.** `cast send BOX "ask()" --value 0.0001ether --rpc-url $RPC --interactive`, three times. Wait a minute, then
   `node cli.js agent --elysium`. It prints the agent's address only when there are three answers, the last question is a minute old, one
   address signed them all, and it is the one that Kinetiq's published keys give (`keys.js`). "Not submitted" is the expected answer at this point. If it warns of two signers, approve neither.
5. **Approve that agent.** On https://app.hyperliquid-testnet.xyz/API with the wallet of step 1: any name, the address of step 4. It can trade
   on the account but not withdraw.
6. **Leverage, if you want more than 1x.** `cast send BOX "setLeverage(uint32)" 3 --access-list --rpc-url $RPC --interactive`. Only while no long is open.
7. **Go.** `node cli.js add-fees 12 --elysium --market BTC`, then `node cli.js run --elysium --market BTC`. It sets isolated and the leverage, checks that
   HyperCore shows it, and sends one order of about $10.30. "Bought" appears only once Elysium and Hyperliquid both show the order.
8. **Close**, without the bot. Look first, then use the two numbers it gives (100 = at most 1% under the price):

       cast call BOX "closeQuote(uint256)(uint64,uint64)" 100 --rpc-url $RPC
       cast send BOX "close(uint64,uint64)" SIZE PRICE --rpc-url $RPC --interactive

   It is reduce-only and also pauses the bot. Look at the position afterwards: a sale without buyers is not filled, then close again. If Elysium does
   not work, close on Hyperliquid's own page; the account is yours. `pause()` and `resume()` stop and start the buying.

### The road: USDC from Elysium to your Hyperliquid account

`contracts/src/FeeRoad.sol`, one per account, at the same address on both chains. USDC sent to it on Elysium can only end up in that account's perp
balance, unless you take it out yourself. The bot carries the money but never holds it. **Send it only the bridged USDC.**

    node cli.js road --elysium                  where it is, and how much is on the way
    node cli.js move --elysium --seconds 1500   carry it: leave Elysium, wait, claim on HyperEVM, hand over

- The bot's address needs a little test HYPE on **both** chains (0.005 each is plenty). The first `move` builds the road where it is missing.
- It leaves from $5. On the testnet a trip waits up to about 17 minutes, because Elysium's state is confirmed about every 15. On mainnet it would be about 24 hours.
- The Hyperliquid account must exist first. Circle's contract accepts money for an account that does not exist, and then nobody is credited.
  The road refuses that and keeps the USDC until the account is there.
- Nothing is written down about a trip. Every look reads the chains, so after a crash just run it again. Anybody may push or claim; it always goes to you.
- **The safety exit.** `exit(token, to)` takes everything the road holds of one token on that chain (`0x000...0` is HYPE), also things sent there
  by mistake. Only your account can call it, with its own key, on either chain. It asks no bridge, no Circle deposit contract and no Hyperliquid account.
  You name the receiver, because an account that Circle has blocked cannot receive USDC itself. So whoever has your key has the money, as with any wallet.
- `stop(true)` holds the road still on that chain until `stop(false)`. Without it, anybody could push before your exit gets through. That push still pays only you.
- The exit cannot help with money that is inside the bridge (it comes to the road when it is claimed, and can leave there), when Circle blocks the
  road itself or pauses USDC, or after Circle took it over.
- Your account must be an ordinary wallet. A contract (a multisig, for example) may not exist on the other chain, and then nobody could use the exit there.
- The first road (`0xa1ebb4E9...6b64`) has no exit. It is empty and not used any more; the program works out the new address from the new code.
- `node contracts/road-check.mjs` asks the real testnets, without sending, whether a real withdrawal would be paid with our proof.
  `FORK=1 forge test --match-contract FeeRoadFork` in `contracts/` runs the contract against the real bridge and Circle contracts.

### Vault fees: from your shares to the road

`contracts/src/FeeBox.sol`, one per user, holds your shares of a Pactolus V9 HYPE/USDC vault and sends only what they **earn** to your road.

    node cli.js fee-box VAULT --elysium     prints the command that deploys it; put its address into feeBox in config.json
    node cli.js fees --elysium              your shares and the new fees

Approve your shares to the box and call `park(shares)` with your wallet. From then on `move` and `run --elysium` collect too.

- The bot can only say "collect now, and not for less than this". The vault pays out the fees with its own income function (the live Auto-buy uses the same one),
  the HYPE of it is sold in the vault's pool, and the USDC can go only to your road.
- The box has no function that turns parked shares into money. It also checks the vault's sum: if more shares were burned than the fees are worth, all of it is undone.
- The sale needs a vault price under 15 minutes old, the pool within 1% of it, and a yes from the vault's second price key. It stops 1% lower. HYPE that does not fit waits in the box.
- `leave(to)` gives you everything back at once, `take(token, to)` one thing. No bot, price or open vault is needed.
- It collects from $0.50 and lets the USDC wait on the road for the $5 of a trip. An order needs $10 (at 5x about $2 of fees), so small fees simply wait.
- Your shares can lose value when the price moves, with or without the box. Fees are not profit.

**What counts as fees.** With real orders: every push the road wrote down on HyperEVM, once its credit stands in Hyperliquid's own record. Each push and each credit
counts once. Your own deposits never count, nor trips from before the ledger was made (nobody knows what those were spent on). If a credit cannot be matched it is not used.
Circle's testnet can also refuse a deposit without a word, even for a wallet whose earlier ones came: on 2026-12-27 $5.98 of ours was taken and never credited
(Hyperliquid's explorer says "Can only transfer up to 1000 USDC to HyperCore per mainnet user"; we had sent far less that way). The program then hands nothing more over until that credit is there.

### What the contract allows

| Who | What |
|---|---|
| Bot | Sell by a rule you switched on, and add margin while the brake acts. Watch the price for the average. Buy the one market: at once or not at all, $10 or more, at most 1% over the mark price, only while mark and oracle are within 2% and the data is under 5 seconds old, only at your leverage and isolated. One order at a time. |
| You | Leverage 1 to 5, pause, close, all the rules, another bot, and the allowance: dollars of **orders** the bot may send in all (not of fees: $100 of fees at 5x are $500 of orders). An order that is not filled uses it up too. |
| Nobody | Move money out of the account. There is no function for it. Another chain than 99801 is refused. |

- Each buy has a number and the contract takes it once, so a repeated transaction cannot buy twice. Every order expires within 30 seconds.
- **A transaction that went through is not a filled order.** The bot reads the order (by its id) and the position from Elysium's view of HyperCore and
  from Hyperliquid's public API. While they disagree it waits. An order nobody knows is given up only when it can no longer arrive.
- The contract takes answers only from EL1Write's dispatcher and only to its own questions, and still believes none: on a local copy of the testnet
  a stranger's false answer went straight through the dispatcher. Only step 4 uses answers, to learn an address, and a false one could make you
  approve a stranger's agent. So the address is worked out from the 32 keys Kinetiq publishes in `elysium-lib` (`keys.js`, testnet, epoch 0),
  and the signed answers are only the second check. If the two differ, nothing is approved and the bot does not start.
- The fees, fills and funding in the ledger come from Hyperliquid's API, not from Elysium.
- What was seen on the live testnet and what only in tests: `node contracts/live-check.mjs` asks the real system contracts what they would say to this
  contract (after `forge build` in `contracts/`; nothing is sent). The first real order
  went through on 2026-12-26: 0.00024 BTC, the same on Elysium and on Hyperliquid.

### Your rules: take profit and safety brake

Both are off until you switch them on in the contract with your wallet. The bot only decides when to look. The contract works out from HyperCore's own numbers whether
a sale is allowed, how much, and the lowest price. Every sale is reduce-only. Neither rule promises a better result than doing nothing: that depends on the prices to come.

- **Take profit:** `setTakeProfit(uint32 targetBps, uint16 partBps)`. The target is the gain on the margin put in, as Hyperliquid shows it: at 2x, 2000 (20%) is a
  price 10% over the average entry. The part is how much of the long is sold, 10000 = all. You choose both; there is no recommended value. It never sells
  below your target, so never at a loss. After a sale the price has to rise by the same gain again.
- **Safety brake:** `setBrake(uint16 brakeBps, uint256 dollars)`. It acts while the distance to liquidation is under this part of a fresh long's distance (6700 = 67%).
  It sells down to the size your leverage allows for what is left. **This one can sell at a loss. That is what it is for.** At 1x it does nothing.
  The exchange frees the margin of what is sold, so a sale alone does not move the liquidation price. The bot then adds free money of the account to the long as margin,
  never more than a fresh long would have and never more than `dollars` in all. It cannot take margin out.
- (0, 0) switches a rule off. Pausing with your wallet (`pause()`) stops the rules too. Pausing the bot on its page stops only the buying.
- A sale under $10 is refused by Hyperliquid, unless it is the whole long. So a part of a small long may be too small to sell.
- The brake needs the bot, Elysium and buyers. In a fast fall the exchange can still be quicker.

### More rules: a lower price, a trend, several coins

All of this is off until you switch it on. You choose every number, there are no recommended ones, and nothing here was tuned.
**We do not claim that any of it brings more than simply buying when fees arrive.** Each can do worse, for example by waiting for a price that never comes.

**The average.** Two of the rules compare the price with a slow average, and no contract can look into the past. So your box keeps its own: `setAverage(uint32 hours)`, 1 to
2400 hours, 0 = off. Anybody may call `observe()`, which adds HyperCore's oracle price of that moment, at most 50 times in a window. The bot does it while it runs.
The average counts only after one whole window, and it starts from nothing again if nobody looked for a tenth of the window (a bot that was off, for example).

- **A lower price:** `setDip(uint16 below, uint16 hold)`. With 1000 and 5000, half of the new fees waits until the price is 10% under the average; the other half buys as always.
  The contract keeps the count (`waiting`) and refuses a normal buy that would touch that money. Mark price, oracle price and the order's own limit all have to be low enough.
  An order counts when it is sent, filled or not. A bad bot could use that to end the waiting early, but only while the price is that low. Setting the rule again starts the count anew.
- **Trend:** `setTrend(uint16 band, uint32 rest)`. With 200 and 24, it buys only while the price is 2% or more over the average. Once it is 2% under, it may sell all of the long,
  and then buys nothing for 24 hours. **This one sells at a loss when the price turned against you.** It only goes from long to dollars and back. (In a [short box](#short-instead-of-long) from short to dollars and back.) A box never changes its direction.
  The band is at least 1% and the rest at least one hour, so that a bad bot cannot buy and sell in turns to burn the money. It cannot be used together with the lower price.
- **Several coins:** instead of `box`, put a `basket` into your user in `config.json`. Each coin needs its own box, with its own allowance, leverage, rules and agent. Give each agent
  another name when you approve it, or it replaces the one before:

      "basket": [{ "market": "BTC", "box": "0x...", "percent": 50 }, { "market": "ETH", "box": "0x...", "percent": 50 }]

  HYPE, BTC and ETH are possible, whole percent, 100 together. Only the bot does this split, no contract checks it: a box knows its own coin only, and its limit is its allowance.
  Every order still needs $10 or more, so with several coins it takes longer until something is bought. `maxFeesInLongUsd` is for each coin. Nothing is moved between the coins later.
  Every coin has its own ledger and its own page (4317, 4318, ...), and starts with the fees that arrive from then on. Commands work for all, or for one with `--market`.
  A box with the lower-price rule buys nothing in a basket, because it could not keep the other boxes from the money that waits.
- **Not here:** putting waiting dollars into Hyperliquid's vault (HLP) or into staking. Elysium's way of sending actions refuses those actions, so a contract cannot do them.
  Lending waiting dollars on Hyperliquid is possible: we tried it by hand on the testnet with $1.25 and got it back. It is not built in: it has a minimum of $1 in both directions,
  the money first has to leave the trading balance, and getting it back depends on what others have borrowed.

### Short instead of long

`contracts/src/ShortBox.sol` is the same box in the other direction: it earns when the price **falls**. You choose the direction by choosing the contract, and nobody can change it afterwards.
Deploy it like the other one, with `SIDE=short` in front of `contracts/deploy.sh`, and check it with `node contracts/live-check.mjs short`. It works with the shared bot below;
`node cli.js` buys longs only and refuses to run it, but steps 1, 3, 4, 5 and 8 [above](#a-first-order-through-a-contract-on-elysiums-testnet-you-do-this) are the same for a short. Give it the
shared bot's address as `BOT`; the money in the account is then used up to `ALLOWANCE_USD` dollars of orders. `closeQuote` gives a price over the mark here, because closing buys. Testnet, play money, not audited, like everything here.

**What is different for a short:**

- **The price can rise without a ceiling.** A long's price cannot fall below zero. The exchange closes a short by force before it costs more than its margin, so all fees in it can be lost.
- **Liquidation lies above the price, and there is one at 1x too:** about 90% higher for HYPE, at 5x about 14%. So the safety brake does something at 1x here.
- **Funding** is paid between longs and shorts every hour. A short receives it while the rate is above zero and pays while it is below. Both can last long.
- A gain makes the position smaller in dollars, a loss makes it bigger. A price can fall by 100% at most, so `setTakeProfit` refuses a target that would need more than that at your leverage.

**The rules, mirrored.** The functions have the same names as in the LongBox. `buy` is the order that opens or adds (here it sells short), `sell` is the one that closes (here it buys back, reduce-only).

- Opening: at most 1% **under** the mark price. Closing by a rule: with a highest price instead of a lowest one.
- **Take profit** buys back after a **fall**, never above your target. **The safety brake** buys back, or adds margin, after a **rise**, and that can be at a loss.
  It lowers the risk and does not remove it: after a step it acts again only when the margin was added or the price went 5% further. Once your margin limit is used up,
  the last piece can still be liquidated, also in a steady rise. A long has the same rule in a fall.
- **"A lower price" becomes a higher one:** with `setDip` a part of the fees waits until the price is that far **above** your average entry.
- **The trend is turned around:** it opens while the price is under its average, and buys everything back once it is over it.

**Never both directions for one coin on one account.** Hyperliquid keeps one position for each coin and account: a long and a short there cancel each other out.
The ShortBox opens nothing while a long is there, and a LongBox nothing while a short is there. The bot serves only one box for each coin and account, stops when it finds a position in the other
direction, and never touches that. What nothing can rule out: two boxes with two **different** bots that both see an empty account and send in the same moment. Then they cancel each other out, and both bots stop.
For both directions use two wallets, or two coins.

**On a home account** a short needs the second version, `contracts/src/HomeAccount2.sol`: `VERSION=2` in front of `contracts/deploy-home.sh`. It counts the profit of shorts rightly and has `closeShort` beside
`close`. The first version can only sell, so its owner could not close a short alone, and the shared bot refuses a short there. The second one takes longs too. It has another address than the first.

### Profit comes home by itself: the home account

`contracts/src/HomeAccount.sol`, one per owner, at the same address on both chains. It is optional and has to be chosen **before** the first long.

An agent key can trade but not withdraw, so from an ordinary account the way home takes your signature every time. Here a small contract *is* the Hyperliquid account. It can
ask for a withdrawal by itself, but only to itself, then send it only to itself on Elysium, and there put it only into the vault, as shares of your fee box.

    node cli.js home --elysium     prints the steps to deploy it; afterwards shows the profit and where it is

- **Only realised profit goes home:** all that is in the account, with open longs at what they cost, minus every dollar of fees that came in and minus what you say you put in
  yourself (`setKept`). So the fees stay for the long, and earlier losses, trading fees and funding are made good first. A gift to the account counts as profit.
- The bot can only say "now", for each of the three steps. It names no receiver and no price. The bot pays the gas.
- **What you give up:** the account is a contract, so you cannot log in with it on Hyperliquid's website. With your wallet you call `core` (move money in or out),
  `close` (sell) and `exit` (take tokens from the contract) instead. They need no bot, vault or bridge. If you lose your wallet's key, all of it is lost.
- **On the testnet fees cannot reach a new home account.** Circle's testnet passes a deposit on only to addresses that also exist on Hyperliquid's mainnet. For all others the money is
  gone without an error (seen by us, and in Circle's documentation under "Testnet recipient address limitations"). So the road hands nothing to a home account until you
  have sent a small deposit through Circle's contract, seen it arrive, and said so with `setProven(true)` on the road, on HyperEVM. Until then the fees wait and `exit` returns them.
- It goes home from $1 (`setLeast`). The vault takes USDC alone only up to a fifth of its size a day, so a large amount goes in parts.
- The vault's price must be fresh, the pool near it, the second price key must agree, and the shares must be worth the money within 1.5%. Otherwise the USDC waits in the contract.
- What we measured on the testnet on 2026-12-27: Hyperliquid to HyperEVM half a second and $0.002, HyperEVM to Elysium 73 seconds, the vault one transaction. Mainnet was not tried.

## One bot for many boxes

**Testnet, play money, not audited.** `shared.js` is one program with one key of its own that looks after the boxes of many people. An owner opts in with
one transaction in their own box, `setBot(ADDRESS OF THE BOT)`, and out again with `setBot` to any other address (`0x0000000000000000000000000000000000000000` = no bot) or `pause()`.
It uses the same engine as above: it buys, waits for a lower price, takes profit, follows the trend and brakes, each only as the box's own rules say. One bot serves long and
[short](#short-instead-of-long) boxes. Which one a box is stands in its code, not in a setting.

    node shared.js new-key       # its own key, only for this. Send its address a little test HYPE
    node shared.js run           # Ctrl+C stops it. pause and resume work while it runs
    node shared.js check 0x...   # would it serve this box? Only reads
    node shared.js health        # ends with an error if it has not looked for five minutes or gas runs low

`--data FOLDER` puts the ledgers somewhere else, `--public FILE` the status for everybody, `--key FILE` names the key.

**What it may spend.** It knows no vault, no fees and no road, and home accounts only if they are switched on (below). It may use **whatever is free in your Hyperliquid testnet account**,
up to the allowance you set in the box, and at most $100 in one long or short. It cannot tell fees from other money. What the box's own sales earned is not used again.

**Which boxes it serves.** Only those whose code on the chain is our `LongBox` or our `ShortBox` byte by byte (`longbox.json`, `shortbox.json`, checked against the source by a test), whose owner is
also the account it trades on, which the owner's own wallet created, for BTC, ETH or HYPE, and whose signer the owner approved on Hyperliquid's testnet. One box for each coin and wallet, long **or** short.
Everything else is ignored, with a line in the log. The account must not have a position in that coin already: what the bot did not buy it does not touch, and it stops there.

**What keeps the boxes apart.**

- Four boxes are looked at side by side, each look with a time limit; transactions still go one after the other, and a sale or more margin goes before everything else that waits.
  A box where something fails is looked at less often, the others are not.
- One queue: a transaction is tried out first, then written to disk, then sent, and nothing else is sent until the chain says what became of it. After a crash
  or a lost answer the same bytes are sent again, which can only go in once. If they do not go in within a minute, an empty transaction takes their place.
- At most 10 boxes a day, each with its own share of the day's gas. All shares together are the day's limit, so no box can use up another one's. The average may use
  three quarters of a share, so that something is left for a sale. Under 0.005 test HYPE the bot stops itself.
- Answers that are too long are cut off. "Asked too often" makes the whole bot wait. A transaction is only sent again after looking whether it was taken.
- False answers in a box's log do not matter: the published keys say who the signer has to be.

**What it does not protect from.** It believes one node of Elysium's testnet and Hyperliquid's own answers. Somebody with many wallets can take all places, or make the search for new
boxes slow; boxes that have a place are still served. When the bot stands still, is paused or a box's gas for the day is used up, nothing
takes profit and **the safety brake does not work either**. A look at every box takes a while, and when all need the brake at once
the last one waits longest, so a fast fall can be faster than the brake.

**If somebody steals the bot's key**, they can do in every box what the bot can: open up to its allowance at a price at most 1% worse than the mark, close when one of the owner's
rules allows it, add margin within the owner's limit, and use up the bot's test HYPE. They cannot withdraw, send money anywhere, change a rule or choose
another bot. Then every owner has to call `setBot` or `pause()`; the bot cannot do that for them.

**Going on after a stop.** After a liquidation, five failed orders, or a position that is not the one in the ledger, the bot does nothing more in that box. Call `setBot` with its address once more to go on.
If the account holds a position the bot does not know, close it first.

**The status for everybody**, `data/shared/public.json` or where `--public` says. It holds nothing secret, and only words from a fixed list, never the text of an error:

| Field | Meaning |
|---|---|
| `time`, `staleAfter` | When it was written, and for how long that counts (milliseconds). Older: the bot does not run, whatever else the file says |
| `running`, `paused` | `running: false`: it was stopped or ran out of gas. `paused: true`: it does not run, or all boxes are paused |
| `looked` | The last look that worked. Old while `time` is new: it runs but cannot reach the networks |
| `gas` | `ok`, `low` (send some, it still works), `out` (it stopped) |
| `maxFeesInLongUsd` | How much money the bot puts into one long, or one short, at most, in dollars |
| `places`, `free` | How many boxes it takes, and how many places are left |
| `boxes` | Served: `box`, `coin`, `side` (`long` or `short`), `lastLook` (0: not yet), `paused`, `why` (null: all is well) |
| `waiting` | Known but not served: `box`, `coin`, `side`, `why` |
| `refused` | The last ones it does not serve at all: `box`, `why` |

`why`: `code` not our LongBox or ShortBox, `oldhome` a short on a home account of the first version, `account` it trades on an account that is not its owner's, `coin` or `numbers` not those of the testnet, `creator` its owner did not create it, `unreadable`, `new` not looked at yet,
`double` its owner has another box for this coin here, in either direction, `signer` not approved on Hyperliquid's testnet, `full` no place free, `idle` it gave its place away because nothing happened,
`paused` by its owner, `liquidated`, `stopped` it needs its owner, `gas` its share of today is used up, `trouble` the last look failed.

### Boxes on a home account (off unless you start it with `--home on`)

With `node shared.js run --home on` the bot also serves boxes that trade on their owner's [home account](#profit-comes-home-by-itself-the-home-account), and takes the realised profit home:
out of Hyperliquid, over the bridge to the same address on Elysium, and into the vault as shares in the owner's fee box. Without it such a box is refused (`account`) and HyperEVM is never asked anything.

- **Which ones.** Only if the code on both chains is our `HomeAccount` or `HomeAccount2` byte by byte (`homeaccount.json`, `homeaccount2.json`), of the same owner as the box, and `setBot` names this bot there too, on both chains. It is looked up again every hour.
- **What is used for longs and shorts** is what is free but the realised profit, as the contract itself counts it. **Money you put in yourself counts as profit until you call `setKept`**, and then it goes home instead of into a long.
  While the profit is not known (HyperEVM does not answer, or the last trade is too fresh) nothing is bought. The brake, the trend and take profit go on.
- **Beside the rounds, not in them.** No box waits for HyperEVM. It has a queue of its own there with the same rules: tried out first, written down, sent, looked up, and after a crash the same bytes again.
  `invest` goes through the one queue on Elysium, behind every sale that waits there, and may use half of its own box's share of the day's gas.
- **Limits for each account and day** on HyperEVM: 0.0005 test HYPE of gas and 0.0021 to take along for the bridge (three trips; almost all of that comes back to the bot, but on Elysium).
  The bot needs test HYPE on HyperEVM too. Under 0.006 the health check fails, under 0.002 no profit moves; the boxes go on.
- **The status** then has `home`: `gas` as above, and `accounts` with `account`, `lastLook` and `why` (null, `setup` it does not fit on both chains, `waits` the next step is refused now, `gas`, `trouble`).
- Switching it off again leaves open positions in such boxes alone, **also without the safety brake**. The log says so.
- Whoever steals the bot's key can also choose the moment in which profit goes home, at up to 1.5% worse than the vault's price. Where it goes the contract decides, not the key.

### Around the clock on a server

`systemd/` holds what a Linux server with systemd 250 or newer and Node 20.18 or newer (tested with 20.18 and 25) needs: the service with a user of its own that can write only to its own two folders and does not see the data of other services,
limits for memory and restarts, a log of its own with a limit, and a health check every two minutes. As root:

1. `useradd --system --no-create-home --shell /usr/sbin/nologin pactolus-longbot`
2. Put the program into `/opt/pactolus-longbot`, owned by root: the `.js` files, `longbox.json`, `shortbox.json`, `homeaccount.json`, `homeaccount2.json`, `road.json`, `package.json` and `package-lock.json` of this folder. **Not** `data/`. There: `npm ci --omit=dev --ignore-scripts`.
3. Stop the bot where it ran until now. **One key, one program:** two with the same key get in each other's way, and each has its own ledger. Then move, do not copy:
   the key to `/etc/pactolus-longbot/bot.key` (folder 700, file 600, both root), and `book.json` and `boxes/` to `/var/lib/pactolus-longbot` (700, all of it owned by `pactolus-longbot`). Without the ledgers the bot stops at every open position, because it does not know it.
   An older version of this program does not know shorts: going back to one leaves them alone, **also without the safety brake**, and the newer one finds them again.
4. Copy the two services and the timer to `/etc/systemd/system/` and `journald@pactolus-longbot.conf` to `/etc/systemd/`. Then `systemctl daemon-reload` and `systemd-analyze verify pactolus-longbot.service pactolus-longbot-health.timer`.
5. `systemctl enable --now pactolus-longbot.service pactolus-longbot-health.timer`
6. Look: `journalctl --namespace=pactolus-longbot -f`, `systemctl start pactolus-longbot-health` (an error means: not well), `systemd-analyze security pactolus-longbot`.
7. The web server may serve exactly one file, `/run/pactolus-longbot-public/public.json`, never a folder, and with `Cache-Control: no-store`.

The health check only fails; to be told, give it an `OnFailure=` of your own. If the service ended because gas ran out, send test HYPE and start it again: it does not do that alone.
Home accounts stay off; `--home on` at the end of `ExecStart` switches them on.
To pause all boxes: `systemctl stop pactolus-longbot`. While it stands still the safety brake does not work.

## A first real testnet order without a contract (you do this)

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
  the pretend account. `store.js` is the ledger on disk. `elysium.js` talks to the contract. `road.js` carries the USDC and counts what arrived. `fees.js` collects from the vault. `home.js` brings the profit back. `server.js` and `page/` are the page.
- Pretend income (dry run): `depositUsd` x `assumedYearlyPct`, times `--speed`. It only grows while the bot runs.
- Never twice: an order is written to disk with its own id before it is sent once. Afterwards the exchange is asked what became of it.
  An order nobody knows is given up only when its expiry has long passed.
- Each look compares the long with the exchange. Two differences in a row stop the bot until you press Resume.
- Buying stops when `maxFeesInLongUsd` of fees are in the long (at most $1,000). This limits the fees, which are what can be lost, not
  the size: $100 of fees at 5x is a long of about $500. The old name `maxLongUsd` still works.
- Close sells everything the bot bought, reduce-only, and pauses the bot. Without buyers within `closeSlippageBps` it keeps trying.
  What your own close brings stays on the account and is not used for new longs. After a sale by a rule, the fees that were in the sold part may buy again,
  less what was lost; the profit may go home.
- `cli.js` is one bot per user; each needs its own agent key. `shared.js` is one bot for many boxes; `sender.js` is its queue and `lines.js` how it asks.
- The page is served to this computer only. Its buttons check Host, Origin and a header of their own, so other websites cannot press them.

## Not solved

- Nothing here is audited, and nothing is made for real money. Mainnet needs other addresses, a wait of about 24 hours per trip, and its own review.
- There is no public Pactolus vault on the testnet. We tried the box with a small one of our own there, and against the real vault on a local copy of mainnet.
- From an ordinary account nothing carries the money of a sale back to Elysium. Only a home account does, and on the testnet that one cannot get fees (see above).
- Hyperliquid's approval of an agent runs out after some months. Then the long cannot be sold through Elysium until you approve it again.
- A credit is matched by sender, receiver, amount and time, because Circle's credits carry no number of ours.

## Tests

    npm test
    cd contracts && forge test

`FORK=1 forge test --match-contract 'FeeBoxLive|FeeRoadFork' -j 3` runs the box against the real live V9 vault, and the road against the real bridge and Circle, on local
copies of the chains. Nothing is sent. The keeper's keys, the trades and the time are pretended there. In `npm test` the vault, its pool, the bridge and Circle are stand-ins.
The tests of the Elysium way run the real contract on a local chain (anvil), with stand-ins for Elysium's system contracts and the fake exchange behind
them. Without Foundry they are skipped. The orders' bytes are compared with a published example of the testnet's own encoder.
They run against a fake exchange on this computer. Signatures are compared with the published vectors of Hyperliquid's Python SDK.
Those have none with an expiry (`expiresAfter`), which every order here carries; that part follows the SDK's source code.
`node_modules` is a link to the keeper's; without it, `npm install`.
