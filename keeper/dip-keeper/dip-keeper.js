// Pactolus dip-keeper: keeps the Buy-the-dip / Take-profit vault (PactolusRangeOrders) up to date, every block.
//
//   1. SETTLE: every new block, reads the pool tick and every open order; any order whose band the price has fully
//      crossed (dip: tick < lower, take-profit: tick >= upper) is settled at once, the largest first, with settleMany() ("exit on
//      fill"). settle() is permissionless; the keeper
//      just makes sure nobody has to wait for it.
//   2. POKE + TRAIL: the contract measures trails against an observation window (obs.low/high of ticks seen by
//      poke/place/trail since obs.start; trail needs it >= minObsAge old; a new one starts after maxObsAge). The
//      keeper keeps it up to date: it starts a new window (poke) once the old one is stale, but only when the
//      price passes the checks below, and widens a live window (poke) when the tick goes below low (dips) / above
//      high (take-profits) (always safe: widening only restricts trailing). Opted-in orders that are still 100% input token are moved (same
//      width) toward a reference price, by at most what the contract allows (the order's drift snapshot pro rata,
//      never past capTick, never closer than the order's trailBuffer to obs.low (dip) / obs.high (take profit)). Reference = median pool tick over the last REF_SAMPLES blocks; the live tick must agree with it
//      (STABLE_TICKS) and, if HL_CHECK=1, the Hyperliquid HYPE mid must agree with the pool (HL_MAX_DEV_BPS).
//      Dip orders trail by default; take-profit orders only with TRAIL_TP=1.
//   3. HEALTH: STATUS_FILE holds {ok, updated, problems, ...}: `updated` is the time of the last block that was fully
//      worked through, so it stands still when the bot or its node does. HEALTH_PORT serves the same, 503 while not ok.
//      `node health.js` reads the file. Alerts (Telegram like alerts.js, or printed) come for every problem on its own,
//      again every ALERT_REPEAT_S while it lasts, and once when it is over.
//
//   RPC_URL=... VAULT=0x... node dip-keeper.js                      (dry run: reads, simulates, sends nothing)
//   RPC_URL=... VAULT=0x... KEEPER_PRIVATE_KEY=0x... DRY_RUN=0 node dip-keeper.js
//
// Env (optional unless noted):
//   DRY_RUN (1)              anything but "0" = never send; simulations run as KEEPER_PRIVATE_KEY's / KEEPER_ADDRESS
//   KEEPER_ADDRESS           identity for dry-run simulations when no key is given (default: vault.keeper())
//   POLL_MS (1000)           how often to ask for a new block
//   START_BLOCK              block of the vault deploy (used only to find placement prices of old orders)
//   BATCH_MAX (40)           orders per settleMany
//   TRAIL (1)                0 = never trail
//   TRAIL_TP (0)             1 = also trail opted-in take-profit orders
//   TRAIL_MIN_TICKS (60)     smallest move worth a tx (rounded to tickSpacing)
//   TRAIL_COOLDOWN_S (1800)  per order, between trails (chain time)
//   POKE_WIDEN_S (600)       at most this often, poke a live window when the tick is below obs.low (dips) / above obs.high (TPs)
//   POKE_WIDEN_TICKS (10)    and only when it is at least this far outside of the window
//   OBS_END_MARGIN_S (15)    don't trail this close to the window's expiry (the next block could start a new one)
//   DEFAULT_GAP_TICKS (120)  distance kept between price and band when the placement price is unknown
//   REF_SAMPLES (60)         blocks in the reference median;  STABLE_TICKS (50): live vs median tolerance (~0.5%)
//   HL_CHECK (1)             compare with Hyperliquid allMids before trailing; HL_URL, HL_COIN (HYPE), HL_MAX_DEV_BPS (150)
//   MAX_GAS_GWEI (100)       above this gas price only settles go out (and at most SETTLE_MAX_GAS_GWEI, default 1000)
//   STALL_S (60)             no block worked through for this long = not ok;  ALERT_REPEAT_S (21600)
//   MIN_BALANCE (0.05)       HYPE; below it trailing stops (settles continue) and an alert fires
//   SETTLE_RESERVE (0.015)   HYPE kept for larger orders: settling never takes the wallet below it for orders under SMALL_USD (10)
//   UNREAD_S (60)            an order that could not be read for this long = not ok
//   TRAIL_GAS_BUDGET (0.5)   HYPE per rolling 24h spent on trails; settles are not budgeted
//   STATUS_FILE (/var/lib/pactolus/dip-keeper.json), HEALTH_PORT (off), STATE_FILE (/var/lib/pactolus/dip-keeper-state.json)
//   TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID   alerts (without them alerts are only printed), ALERT_ACTIVITY (0)

import { BaseError, ContractFunctionRevertedError, createPublicClient, createWalletClient, defineChain, formatEther, formatGwei, http, parseAbi, parseEventLogs } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { readFileSync } from "node:fs";
import { Alarms, Book, canFollow, jsonText, patiently, serveHealth, shortError, some, teller, writeWhole } from "./common.js";

const env = process.env;
const { RPC_URL, VAULT } = env;
if (!RPC_URL || !VAULT) { console.error("Set RPC_URL and VAULT (and KEEPER_PRIVATE_KEY + DRY_RUN=0 to send)."); process.exit(1); }
const num = (k, d) => (env[k] === undefined || env[k] === "" ? d : Number(env[k]));
const DRY = env.DRY_RUN !== "0";
const POLL_MS = num("POLL_MS", 1000);
const BATCH_MAX = num("BATCH_MAX", 40);
const TRAIL = env.TRAIL !== "0";
const TRAIL_TP = env.TRAIL_TP === "1";
const TRAIL_MIN_TICKS = num("TRAIL_MIN_TICKS", 60);
const TRAIL_COOLDOWN_S = num("TRAIL_COOLDOWN_S", 1800);
const DEFAULT_GAP_TICKS = num("DEFAULT_GAP_TICKS", 120);
const POKE_WIDEN_S = num("POKE_WIDEN_S", 600);
const POKE_WIDEN_TICKS = num("POKE_WIDEN_TICKS", 10);
const STALL_S = num("STALL_S", 60);
const ALERT_REPEAT_S = num("ALERT_REPEAT_S", 21_600);
const OBS_END_MARGIN_S = num("OBS_END_MARGIN_S", 15);
const REF_SAMPLES = num("REF_SAMPLES", 60);
const STABLE_TICKS = num("STABLE_TICKS", 50);
const HL_CHECK = env.HL_CHECK !== "0";
const HL_URL = env.HL_URL ?? "https://api.hyperliquid.xyz/info";
const HL_COIN = env.HL_COIN ?? "HYPE";
const HL_MAX_DEV_BPS = num("HL_MAX_DEV_BPS", 150);
const MAX_GAS_GWEI = num("MAX_GAS_GWEI", 100);
const SETTLE_MAX_GAS_GWEI = num("SETTLE_MAX_GAS_GWEI", 1000);
const MIN_BALANCE = num("MIN_BALANCE", 0.05);
const TRAIL_GAS_BUDGET = num("TRAIL_GAS_BUDGET", 0.5);
const SETTLE_RESERVE = num("SETTLE_RESERVE", 0.015);
const SMALL_USD = num("SMALL_USD", 10);
const UNREAD_S = num("UNREAD_S", 60);
const STATUS_FILE = env.STATUS_FILE ?? "/var/lib/pactolus/dip-keeper.json";
const STATE_FILE = env.STATE_FILE ?? "/var/lib/pactolus/dip-keeper-state.json";
const HEALTH_PORT = env.HEALTH_PORT ? Number(env.HEALTH_PORT) : 0;
const ALERT_ACTIVITY = env.ALERT_ACTIVITY === "1";

const vaultAbi = parseAbi([
  "function poolId() view returns (bytes32)",
  "function stateView() view returns (address)",
  "function tickSpacing() view returns (int24)",
  "function keeper() view returns (address)",
  "function paused() view returns (bool)",
  "function obs() view returns (int24 low, int24 high, uint64 start)",
  "function minObsAge() view returns (uint32)",
  "function maxObsAge() view returns (uint32)",
  "function settleMany(uint256[]) returns (uint256)",
  "function trail(uint256, int24)",
  "function poke()",
  "event ObservationWindow(int24 tick, uint64 start)",
  "event OrderPlaced(uint256 indexed id, address indexed owner, bool sell0, int24 lower, int24 upper, uint256 amountIn, uint128 liquidity, bool trail, int24 capTick)",
  "event OrderSettled(uint256 indexed id, address indexed caller, uint256 owed0, uint256 owed1)",
  "error NotFilled()", "error NotTrailable()", "error NotKeeper()", "error IsPaused()", "error BadRange()", "error Locked()", "error ObsNotReady()",
]);
const svAbi = parseAbi(["function getSlot0(bytes32) view returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee)"]);

// ------------------------------------------------------------------ logging, alerts, state
const log = (event, data = {}) => console.log(jsonText({ t: new Date().toISOString(), event, ...data }));
const alert = teller(log, env);
const alarms = new Alarms(alert, { after: 5, lastMs: STALL_S * 1000, repeatMs: ALERT_REPEAT_S * 1000 });
const cannotWrite = new Set();
function writeJson(file, obj) {
  try { writeWhole(file, obj); cannotWrite.delete(file); }
  catch (e) { if (!cannotWrite.has(file)) log("write_error", { file, error: e.code ?? shortError(e) }); cannotWrite.add(file); }
}
// persisted: per-order gap (ticks between price and band at placement), last trail time, trail gas spent
let saved = { gaps: {}, trailSpend: [] };
try { saved = { ...saved, ...JSON.parse(readFileSync(STATE_FILE, "utf8")) }; } catch {}

// ------------------------------------------------------------------ chain
const boot = createPublicClient({ transport: http(RPC_URL) });
const chainId = await patiently("Range Orders keeper", () => boot.getChainId(), alarms);
const chain = defineChain({ id: chainId, name: "Elysium", nativeCurrency: { name: "HYPE", symbol: "HYPE", decimals: 18 },
  rpcUrls: { default: { http: [RPC_URL] } }, contracts: { multicall3: { address: "0xcA11bde05977b3631167028862bE2a173976CA11" } } });
const pub = createPublicClient({ chain, transport: http(RPC_URL), pollingInterval: Math.min(POLL_MS, 1000), cacheTime: 0 });
const account = env.KEEPER_PRIVATE_KEY ? privateKeyToAccount(env.KEEPER_PRIVATE_KEY) : null;
if (!DRY && !account) { console.error("DRY_RUN=0 needs KEEPER_PRIVATE_KEY."); process.exit(1); }
const wallet = account ? createWalletClient({ chain, transport: http(RPC_URL), account, pollingInterval: Math.min(POLL_MS, 1000) }) : null;
const V = { address: VAULT, abi: vaultAbi };
const [poolId, stateView, spacingRaw, onchainKeeper] = await patiently("Range Orders keeper", () => Promise.all(
  ["poolId", "stateView", "tickSpacing", "keeper"].map((functionName) => pub.readContract({ ...V, functionName }))), alarms);
const SPACING = Number(spacingRaw);
const me = account?.address ?? env.KEEPER_ADDRESS ?? onchainKeeper;
if (me.toLowerCase() !== onchainKeeper.toLowerCase()) log("warn", { msg: "this wallet is not vault.keeper(): it can settle but trail() will revert", me, keeper: onchainKeeper });

const floorTo = (t, s) => Math.floor(t / s) * s;
const ceilTo = (t, s) => Math.ceil(t / s) * s;
const slot0 = async (blockNumber) => {
  const [sp, tick] = await pub.readContract({ address: stateView, abi: svAbi, functionName: "getSlot0", args: [poolId], blockNumber });
  return { sp, tick: Number(tick) };
};
// pool price in USDC per HYPE (token0 = HYPE 18 dec, token1 = USDC 6 dec)
const tickToUsd = (t) => Math.pow(1.0001, t) * 1e12;

// ------------------------------------------------------------------ order book (open orders only)
const book = new Book(pub, VAULT, { unreadMs: UNREAD_S * 1000 }), orders = book.orders;

/** ticks between the price and the near edge of the band when the order was placed (the owner's chosen offset) */
async function gapOf(o, tickNow, chainNow) {
  if (saved.gaps[o.id] !== undefined) return saved.gaps[o.id];
  let gap;
  const near = (t) => (o.sell0 ? o.lower - floorTo(t, SPACING) - SPACING : floorTo(t, SPACING) - o.upper);
  if (chainNow - o.movedAt < 120) gap = near(tickNow);                // just placed: the price now is the price then
  else {
    try {                                                            // find the placement block, read the price there
      const from = env.START_BLOCK ? BigInt(env.START_BLOCK) : 0n;
      const [l] = await pub.getLogs({ address: VAULT, event: vaultAbi.find((x) => x.name === "OrderPlaced"), args: { id: o.id }, fromBlock: from, toBlock: "latest" });
      if (l) gap = near((await slot0(l.blockNumber)).tick);
    } catch {}
  }
  if (gap === undefined || !Number.isFinite(gap)) gap = DEFAULT_GAP_TICKS;
  gap = Math.max(0, gap);
  saved.gaps[o.id] = gap;
  return gap;
}

// ------------------------------------------------------------------ reference price
const samples = [];
const median = (a) => { const b = [...a].sort((x, y) => x - y); return b[Math.floor(b.length / 2)]; };
let hlCache = { at: 0, px: 0 };
async function hlMid() {
  if (Date.now() - hlCache.at < 5000) return hlCache.px;
  const r = await fetch(HL_URL, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ type: "allMids" }), signal: AbortSignal.timeout(4000) });
  const px = Number((await r.json())[HL_COIN]);
  if (!(px > 0)) throw new Error(`no ${HL_COIN} mid`);
  hlCache = { at: Date.now(), px };
  return px;
}
/** the tick trailing aims at, or null (with a reason) when the price can't be trusted right now */
async function reference(tick) {
  if (samples.length < Math.min(REF_SAMPLES, 5)) return { ref: null, why: "warming up" };
  const med = median(samples);
  if (Math.abs(tick - med) > STABLE_TICKS) return { ref: null, why: `live tick ${tick} vs median ${med}` };
  if (HL_CHECK) {
    try {
      const hl = await hlMid(), pool = tickToUsd(med);
      const dev = Math.abs(pool / hl - 1) * 10_000;
      if (dev > HL_MAX_DEV_BPS) return { ref: null, why: `pool ${pool.toFixed(4)} vs hyperliquid ${hl} (${dev.toFixed(0)} bps)` };
    } catch (e) { return { ref: null, why: `hyperliquid: ${e.message}` }; }
  }
  return { ref: Math.min(med, tick) };   // dip bands follow the lower of the two (never chase a spike)
}

// ------------------------------------------------------------------ sending, gas guard
let busy = false;
const dryLogged = new Map();
const stats = { settled: 0, trailed: 0, settleTxs: 0, trailTxs: 0, smallWaiting: 0, pokes: 0, lastSettleBlock: null, lastError: null, obs: null };

async function send(functionName, args, what, kind) {
  const gasPrice = await pub.getGasPrice();
  const gwei = Number(formatGwei(gasPrice));
  if (gwei > (kind === "settle" ? SETTLE_MAX_GAS_GWEI : MAX_GAS_GWEI)) {
    log("gas_guard", { what, gwei });
    if (kind === "settle") alarms.bad("gasprice", `Range Orders keeper: gas costs ${gwei} gwei, settling waits`);
    return null;
  }
  if (kind === "settle") alarms.good("gasprice");
  const { request } = await pub.simulateContract({ account: account ?? me, ...V, functionName, args });
  if (DRY) {   // nothing changes on-chain, so the same action comes up every block: log it once a minute
    const k = what.replace(/\(.*\)/, "");
    if (Date.now() - (dryLogged.get(k) ?? 0) > 60_000) { dryLogged.set(k, Date.now()); log("dry_run", { what, functionName, args }); }
    return null;
  }
  const hash = await wallet.writeContract(request);
  const rc = await pub.waitForTransactionReceipt({ hash, timeout: 60_000 });
  const cost = rc.gasUsed * rc.effectiveGasPrice;
  log("tx", { what, status: rc.status, hash, block: rc.blockNumber, gasUsed: rc.gasUsed, costHype: formatEther(cost) });
  if (rc.status !== "success") throw new Error(`${what} reverted (${hash})`);
  return { rc, cost };
}

// ------------------------------------------------------------------ settling
const putOff = new Map();   // id -> { until, wait }: orders whose settling is refused, tried again later and alone
const refused = (e) => e instanceof BaseError && !!e.walk((x) => x instanceof ContractFunctionRevertedError);

const usdOf = (o, tick) => (o.sell0 ? (Number(o.amountIn) / 1e18) * tickToUsd(tick) : Number(o.amountIn) / 1e6);
const GAS_BASE = 80_000, GAS_EACH = 130_000;      // settleMany, a little above what it takes
/** which filled orders go out now: the largest first, as many as the gas in the wallet is good for. Small ones only as long
 *  as SETTLE_RESERVE stays for the others. */
function choose(filled, tick, hype, gasPrice) {
  const list = filled.map((o) => ({ id: o.id, usd: usdOf(o, tick) })).sort((a, b) => b.usd - a.usd || (a.id < b.id ? -1 : 1));
  const cost = (n) => (GAS_BASE + n * GAS_EACH) * Number(gasPrice) / 1e18, ids = [];
  let kept = 0;
  for (const { id, usd } of list) {
    if (usd < SMALL_USD && hype - cost(ids.length + 1) < SETTLE_RESERVE) { kept++; continue; }
    if (ids.length < BATCH_MAX && (!ids.length || cost(ids.length + 1) * 1.5 <= hype)) ids.push(id);      // half as much again: a node wants the fee limit covered
  }
  return { ids, kept };
}

async function settleBatch(batch, seen, tick) {
  let ids = batch, r;
  try { r = await send("settleMany", [ids], `settle ${ids.join(",")} (tick ${tick})`, "settle"); }
  catch (e) {
    if (!refused(e)) throw e;                       // node or gas: nothing to do with a single order
    ids = [];
    for (const id of batch) {                       // one of them holds up the others: find it, settle the rest
      try { await pub.simulateContract({ account: account ?? me, ...V, functionName: "settleMany", args: [[id]] }); ids.push(id); putOff.delete(id); }
      catch (x) {
        if (!refused(x)) throw x;
        const wait = Math.min(3600_000, (putOff.get(id)?.wait ?? 30_000) * 2);
        putOff.set(id, { until: Date.now() + wait, wait });
        log("refused", { id, error: shortError(x), nextTryS: wait / 1000 });
      }
    }
    if (ids.length) r = await send("settleMany", [ids], `settle ${ids.join(",")} (tick ${tick})`, "settle");
  }
  if (putOff.size) alarms.bad("refused", `Range Orders keeper: order ${[...putOff.keys()].join(", ")} cannot be settled`, { atOnce: true }); else alarms.good("refused");
  if (!r) return;
  // only what the contract says it settled: the price may have come back before the transaction
  const done = parseEventLogs({ abi: vaultAbi, eventName: "OrderSettled", logs: r.rc.logs.filter((l) => l.address.toLowerCase() === VAULT.toLowerCase()) }).map((l) => l.args.id);
  const skipped = ids.filter((id) => !done.includes(id));
  stats.settleTxs++;
  if (skipped.length) log("not_filled_any_more", { ids: skipped, tick });
  if (!done.length) return;
  stats.settled += done.length; stats.lastSettleBlock = r.rc.blockNumber;
  log("settled", { ids: done, seenBlock: seen, minedBlock: r.rc.blockNumber, tick });
  if (ALERT_ACTIVITY) await alert(`Range Orders: settled order${done.length > 1 ? "s" : ""} ${done.join(", ")} at tick ${tick} (~$${tickToUsd(tick).toFixed(3)}).`);
}

// ------------------------------------------------------------------ one block
let lastBlock = -1n, lastGood = 0, chainNow = 0, balance = 0;
async function onBlock(bn) {
  const [{ tick }, block] = await Promise.all([slot0(bn), pub.getBlock({ blockNumber: bn })]);
  if (block.number !== bn) throw new Error(`asked for block ${bn}, got ${block.number}`);
  const behind = Date.now() / 1000 - Number(block.timestamp);
  if (behind > STALL_S) alarms.bad("behind", `Range Orders keeper: its node is ${Math.round(behind)} s behind`, { atOnce: true }); else alarms.good("behind");
  chainNow = Number(block.timestamp);
  samples.push(tick); if (samples.length > REF_SAMPLES) samples.shift();
  const unread = await book.refresh(bn);
  for (const id of Object.keys(saved.gaps)) if (book.gone.has(BigInt(id))) delete saved.gaps[id];
  if (unread) fail("orders", unread); else alarms.good("orders");
  const overdue = book.overdue();
  if (overdue.length) alarms.bad("unread", `Range Orders keeper: ${some(overdue)} could not be read for more than ${UNREAD_S} s`, { atOnce: true }); else alarms.good("unread");
  balance = Number(formatEther(await pub.getBalance({ address: me })));

  // 1. settle everything filled, at once
  const at = Date.now();
  for (const id of putOff.keys()) if (!orders.has(id)) putOff.delete(id);
  if (!putOff.size) alarms.good("refused");
  const filled = [...orders.values()].filter((o) => (o.sell0 ? tick >= o.upper : tick < o.lower) && !(putOff.get(o.id)?.until > at));
  let kept = 0;
  if (filled.length) {
    try {
      const pick = choose(filled, tick, balance, await pub.getGasPrice());
      kept = pick.kept;
      if (pick.ids.length) { await settleBatch(pick.ids, bn, tick); balance = Number(formatEther(await pub.getBalance({ address: me }))); }
      alarms.good("settle");
    } catch (e) { fail("settle", e); }
  } else alarms.good("settle");
  stats.smallWaiting = kept;
  if (kept) alarms.bad("small", `Range Orders keeper: filled orders under $${SMALL_USD} wait, the last ${SETTLE_RESERVE} HYPE of gas are kept for larger ones`, { atOnce: true }); else alarms.good("small");

  if (balance < MIN_BALANCE) alarms.bad("gas", `Range Orders keeper ${me.slice(0, 6)}…${me.slice(-4)} is low on gas: ${balance.toFixed(4)} HYPE. It follows no prices; it settles as long as the gas lasts.`, { atOnce: true });
  else alarms.good("gas");

  // 2. poke / trail (one tx per block at most; settles always go first)
  if (TRAIL && !busy && balance >= MIN_BALANCE && !(await pokeIfNeeded(tick))) await trailOne(tick);
  return !unread;
}

// ------------------------------------------------------------------ observation window
let obsCfg = null, lastWidenPoke = 0;
async function readObs() {
  if (!obsCfg || Date.now() - obsCfg.at > 600_000) {   // owner may change the guard: re-read every 10 min
    const [minAge, maxAge] = await Promise.all(["minObsAge", "maxObsAge"].map((functionName) => pub.readContract({ ...V, functionName })));
    obsCfg = { minAge: Number(minAge), maxAge: Number(maxAge), at: Date.now() };
  }
  const [low, high, start] = await pub.readContract({ ...V, functionName: "obs" });
  const w = { low: Number(low), high: Number(high), start: Number(start), minAge: obsCfg.minAge, maxAge: obsCfg.maxAge };
  w.stale = chainNow > w.start + w.maxAge;
  w.ready = !w.stale && chainNow - w.start >= w.minAge && chainNow + OBS_END_MARGIN_S <= w.start + w.maxAge;
  stats.obs = w;
  return w;
}

/** start a new window (only at a trusted price) or widen the live one; returns true if a tx went out */
async function pokeIfNeeded(tick) {
  const tr = [...orders.values()].filter((o) => canFollow(o) && (!o.sell0 || TRAIL_TP));
  if (!tr.length) { alarms.good("poke"); alarms.good("trail"); return false; }
  const dips = tr.some((o) => !o.sell0), tps = tr.some((o) => o.sell0);
  const w = await readObs();
  let why = null;
  if (w.stale) {
    const { ref, why: hold } = await reference(tick);
    if (ref === null) { log("poke_hold", { why: hold }); return false; }   // a new window starts at a confirmed price
    why = "new window";
  } else if (((dips && tick <= w.low - POKE_WIDEN_TICKS) || (tps && tick >= w.high + POKE_WIDEN_TICKS)) && chainNow - lastWidenPoke >= POKE_WIDEN_S) {
    // only the side that binds a trailing order: obs.low for dips, obs.high for take-profits
    why = `widen [${w.low}, ${w.high}] by ${tick}`;
  }
  if (!why) return false;
  if (trailSpent24h() >= TRAIL_GAS_BUDGET) { log("trail_budget", { spent: trailSpent24h() }); return false; }
  busy = true;
  try {
    const r = await send("poke", [], `poke (${why}, tick ${tick})`, "trail");
    if (r) { stats.pokes++; saved.trailSpend.push([Date.now(), Number(formatEther(r.cost))]); }
    if (!w.stale) lastWidenPoke = chainNow;
    alarms.good("poke");
    return !!r;
  } catch (e) { fail("poke", e); return false; }
  finally { busy = false; }
}

function trailSpent24h() {
  const cut = Date.now() - 86400_000;
  saved.trailSpend = saved.trailSpend.filter((x) => x[0] > cut);
  return saved.trailSpend.reduce((a, x) => a + x[1], 0);
}

async function trailOne(tick) {
  const cands = [...orders.values()].filter((o) => canFollow(o) && (!o.sell0 || TRAIL_TP)
    && chainNow - o.movedAt >= TRAIL_COOLDOWN_S && (o.sell0 ? tick < o.lower : tick >= o.upper));
  if (!cands.length) return;
  if (trailSpent24h() >= TRAIL_GAS_BUDGET) { log("trail_budget", { spent: trailSpent24h() }); return; }
  const w = await readObs();
  if (!w.ready) { log("trail_hold", { why: w.stale ? "observation window stale (poke first)" : `observation window ${chainNow - w.start}s old, needs ${w.minAge}s`, candidates: cands.length }); return; }
  const { ref, why } = await reference(tick);
  if (ref === null) { log("trail_hold", { why, candidates: cands.length }); return; }
  if (await pub.readContract({ ...V, functionName: "paused" })) return;
  // trail() adds the live tick to the window before checking
  const low = Math.min(w.low, tick), high = Math.max(w.high, tick);
  for (const o of cands) {
    const gap = await gapOf(o, tick, chainNow);
    const allowed = floorTo(o.drift * Math.min(chainNow - o.movedAt, 86400) / 86400, SPACING);
    let step, newLower;
    if (!o.sell0) {
      // dip: upper edge to floor(ref) - gap, never above the live tick, capTick or obs.low - trailBuffer
      const target = Math.min(floorTo(ref, SPACING) - gap, floorTo(tick, SPACING), o.capTick, floorTo(low - o.trailBuffer, SPACING));
      step = Math.min(target - o.upper, allowed);
      step = floorTo(step, SPACING);
      newLower = o.lower + step;
    } else {
      // take-profit: lower edge down to floor(ref) + spacing + gap, never at/below the live tick or below capTick
      const refHigh = Math.max(ref, tick);
      const target = Math.max(floorTo(refHigh, SPACING) + SPACING + gap, floorTo(tick, SPACING) + SPACING, o.capTick,
        ceilTo(high + o.trailBuffer, SPACING));
      step = floorTo(Math.min(o.lower - target, allowed), SPACING);
      newLower = o.lower - step;
    }
    if (step < Math.max(TRAIL_MIN_TICKS, SPACING)) continue;
    busy = true;
    try {
      const r = await send("trail", [o.id, newLower], `trail ${o.id} ${o.lower}->${newLower} (ref ${ref}, gap ${gap})`, "trail");
      if (r) {
        stats.trailed++; stats.trailTxs++;
        saved.trailSpend.push([Date.now(), Number(formatEther(r.cost))]);
        if (ALERT_ACTIVITY) await alert(`Range Orders: order ${o.id} trailed ${o.sell0 ? "down" : "up"} ${step} ticks, band now ${newLower} – ${newLower + o.upper - o.lower}.`);
      }
      alarms.good("trail");
    } catch (e) { fail("trail", e, o.id); }
    finally { busy = false; }
    return; // one per block
  }
}

function fail(what, e, id) {
  stats.lastError = `${what}${id ? ` ${id}` : ""}: ${shortError(e)}`;
  const times = alarms.bad(what, `Range Orders keeper: ${stats.lastError}`);
  log("error", { what, error: stats.lastError, failures: times });
}

// ------------------------------------------------------------------ health
const born = Date.now();
const stalled = () => Date.now() - (lastGood || born) > STALL_S * 1000;
function status() {
  const problems = [...alarms.list(), ...[...cannotWrite].map((f) => `cannot write ${f}`)];
  return { ok: !stalled() && !problems.length, updated: Math.floor(lastGood / 1000), written: Math.floor(Date.now() / 1000), problems, keeper: me, vault: VAULT, dryRun: DRY, chainId,
    block: lastBlock, tick: samples.at(-1) ?? null, openOrders: orders.size, notRead: book.waiting.size, balance, ...stats };
}
serveHealth(HEALTH_PORT, status);
// on its own clock, so that it also says so when nothing moves any more
setInterval(() => {
  if (stalled()) alarms.bad("stalled", `Range Orders keeper: no block worked through for more than ${STALL_S} s`, { atOnce: true }); else alarms.good("stalled");
  writeJson(STATUS_FILE, status());
}, Math.min(5000, STALL_S * 500));

async function loop() {
  try {
    const bn = await pub.getBlockNumber();
    if (bn > lastBlock) {
      const whole = await onBlock(bn);
      lastBlock = bn;                                // only now: a block that failed is looked at again
      if (whole) lastGood = Date.now();
      alarms.good("block");
      writeJson(STATUS_FILE, status());
      writeJson(STATE_FILE, saved);
    }
  } catch (e) { fail("block", e); }
  setTimeout(loop, POLL_MS);
}

log("start", { vault: VAULT, keeper: me, chainId, dryRun: DRY, trail: TRAIL, trailTp: TRAIL_TP, hlCheck: HL_CHECK, spacing: SPACING });
loop();
