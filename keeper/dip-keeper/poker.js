// Pactolus Range Orders: independent observer. It has its own key and shares no state with dip-keeper.js.
//
// "Follow the price" moves a band only up to `trailBuffer` ticks short of the lowest (Buy Orders) / highest (Sell Orders)
// tick of the contract's observation window. poke() records the current tick there. Inside an open window it can only
// widen it, which only makes following stricter.
//
//   - No open order that can still follow the price: nothing is sent.
//   - Window open: whenever the pool is STEP_TICKS outside of what the window has recorded, on a side that matters to an
//     open order, that is recorded. Always, whatever other markets say. A tick the window already covers is not sent,
//     because it would change nothing.
//   - Window over: a new one is opened, but only while the pool agrees with Hyperliquid.
//
// It looks every CHECK_S seconds (reads only) and sends only then. It never trails, settles or touches orders.
//
//   RPC_URL=...  VAULT=0x<PactolusRangeOrders>  POKER_PRIVATE_KEY=0x...  DRY_RUN=0  node poker.js
// Env: CHECK_S (60), STEP_TICKS (10 = 0.1 %), HL_URL, HL_COIN (HYPE), HL_MAX_DEV_BPS (150), MIN_BALANCE (0.002 HYPE),
//      MAX_GAS_GWEI (5; above this gas price nothing is sent), UNREAD_S (60; an order not read for this long = not ok),
//      STATUS_FILE (/var/lib/pactolus/dip-poker.json), HEALTH_PORT (off), DRY_RUN (1 = log only), STALL_S (180),
//      TELEGRAM_BOT_TOKEN + TELEGRAM_CHAT_ID. INTERVAL_S of earlier versions is no longer used.
import { createPublicClient, createWalletClient, http, parseAbi, defineChain, parseEther, formatEther, formatGwei } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { Alarms, Book, canFollow, jsonText, patiently, serveHealth, shortError, some, teller, writeWhole } from "./common.js";

const env = process.env;
const { RPC_URL, VAULT } = env;
if (!RPC_URL || !VAULT) { console.error("Set RPC_URL and VAULT (and POKER_PRIVATE_KEY + DRY_RUN=0 to send)."); process.exit(1); }
const num = (k, d) => (env[k] === undefined || env[k] === "" ? d : Number(env[k]));
const DRY = env.DRY_RUN !== "0";
const CHECK_S = num("CHECK_S", 60);
const STEP_TICKS = num("STEP_TICKS", 10);
const STALL_S = num("STALL_S", 180);
const HL_URL = env.HL_URL ?? "https://api.hyperliquid.xyz/info";
const HL_COIN = env.HL_COIN ?? "HYPE";
const HL_MAX_DEV_BPS = num("HL_MAX_DEV_BPS", 150);
const MIN_BALANCE = parseEther(env.MIN_BALANCE || "0.002");
const MAX_GAS_GWEI = num("MAX_GAS_GWEI", 5);
const UNREAD_S = num("UNREAD_S", 60);
const STATUS_FILE = env.STATUS_FILE ?? "/var/lib/pactolus/dip-poker.json";

const chain = defineChain({ id: 99901, name: "Elysium", nativeCurrency: { name: "HYPE", symbol: "HYPE", decimals: 18 }, rpcUrls: { default: { http: [RPC_URL] } },
  contracts: { multicall3: { address: "0xcA11bde05977b3631167028862bE2a173976CA11" } } });
const pub = createPublicClient({ chain, transport: http(RPC_URL), cacheTime: 0 });
const account = env.POKER_PRIVATE_KEY ? privateKeyToAccount(env.POKER_PRIVATE_KEY) : null;
if (!DRY && !account) { console.error("DRY_RUN=0 needs POKER_PRIVATE_KEY."); process.exit(1); }
const wallet = account ? createWalletClient({ chain, transport: http(RPC_URL), account }) : null;
const abi = parseAbi([
  "function poke()",
  "function sqrtPrice() view returns (uint160, int24)",
  "function obs() view returns (int24 low, int24 high, uint64 start)",
  "function maxObsAge() view returns (uint32)",
]);
const log = (ev, o = {}) => console.log(jsonText({ t: new Date().toISOString(), ev, ...o }));
const alarms = new Alarms(teller(log, env), { after: 3, lastMs: STALL_S * 1000 });
const book = new Book(pub, VAULT, { unreadMs: UNREAD_S * 1000 });
const read = (functionName, blockNumber) => pub.readContract({ address: VAULT, abi, functionName, blockNumber });

// pool price in USDC per HYPE: currency0 = native HYPE (18 dec), currency1 = USDC (6 dec)
const poolPrice = (sp) => { const r = Number(sp) / 2 ** 96; return r * r * 1e12; };

async function hlMid() {
  const r = await fetch(HL_URL, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ type: "allMids" }), signal: AbortSignal.timeout(4000) });
  if (!r.ok) throw new Error(`hyperliquid HTTP ${r.status}`);
  const m = Number((await r.json())[HL_COIN]);
  if (!(m > 0)) throw new Error("no hyperliquid mid");
  return m;
}

const stats = { block: null, tick: null, openOrders: 0, following: 0, posts: 0, spentHype: 0, balance: null, lastPost: null };
let lastGood = 0;

/** what has to be recorded now: "open" a new window, "widen" the open one, or null */
function wanted({ tick, low, high, over, orders }) {
  if (!orders.length) return null;
  if (over) return "open";
  const buys = orders.some((o) => !o.sell0), sells = orders.some((o) => o.sell0);
  return (buys && tick <= low - STEP_TICKS) || (sells && tick >= high + STEP_TICKS) ? "widen" : null;
}

async function round() {
  try {
    const bn = await pub.getBlockNumber(), block = await pub.getBlock({ blockNumber: bn });
    const behind = Date.now() / 1000 - Number(block.timestamp);
    if (behind > STALL_S) throw new Error(`the node is ${Math.round(behind)} s behind`);
    const unread = await book.refresh(bn);
    const orders = [...book.orders.values()].filter(canFollow), overdue = book.overdue();
    if (overdue.length) alarms.bad("unread", `Range Orders observer: ${some(overdue)} could not be read for more than ${UNREAD_S} s`, { atOnce: true }); else alarms.good("unread");
    const [[sp, t], [low, high, start], maxAge] = [await read("sqrtPrice", bn), await read("obs", bn), await read("maxObsAge", bn)];
    const tick = Number(t);
    Object.assign(stats, { block: bn, tick, openOrders: book.orders.size, following: orders.length });
    if (account) {
      const bal = await pub.getBalance({ address: account.address });
      stats.balance = Number(formatEther(bal));
      if (bal < MIN_BALANCE) alarms.bad("gas", `Range Orders observer ${account.address.slice(0, 6)}…${account.address.slice(-4)} is out of gas: ${formatEther(bal)} HYPE. It records no prices.`, { atOnce: true });
      else alarms.good("gas");
      if (bal < MIN_BALANCE) { done(unread); return; }
    }
    const what = wanted({ tick, low: Number(low), high: Number(high), over: Number(block.timestamp) > Number(start) + Number(maxAge), orders });
    if (what === "open") {                              // only here do other markets have a say
      let hold = null;
      try {
        const pool = poolPrice(sp), hl = await hlMid(), dev = Math.abs(pool / hl - 1) * 1e4;
        if (dev > HL_MAX_DEV_BPS) hold = `pool ${pool.toFixed(4)} vs hyperliquid ${hl} (${dev.toFixed(0)} bps)`;
        alarms.good("outside");
      } catch (e) { hold = shortError(e); alarms.bad("outside", `Range Orders observer: no outside price (${hold}). No new window is opened.`); }
      if (hold) { log("hold", { why: hold }); done(unread); return; }
    }
    if (what) await post(what, tick); else alarms.good("gasprice");
    done(unread);
  } catch (e) {
    log("error", { msg: shortError(e) });
    alarms.bad("round", `Range Orders observer: cannot read or send (${shortError(e)})`);
  }
}

function done(unread) {
  if (unread) { log("error", { msg: `orders not read: ${shortError(unread)}` }); alarms.bad("round", `Range Orders observer: some orders could not be read (${shortError(unread)})`); }
  else { alarms.good("round"); lastGood = Date.now(); }
}

async function post(what, tick) {
  if (DRY || !wallet) { log("would_poke", { what, tick }); return; }
  const gwei = Number(formatGwei(await pub.getGasPrice()));
  if (gwei > MAX_GAS_GWEI) {
    log("gas_guard", { what, gwei });
    alarms.bad("gasprice", `Range Orders observer: gas costs ${gwei} gwei, more than ${MAX_GAS_GWEI}. It records no prices.`, { atOnce: true });
    return;
  }
  alarms.good("gasprice");
  const hash = await wallet.writeContract({ address: VAULT, abi, functionName: "poke" });
  const rc = await pub.waitForTransactionReceipt({ hash, timeout: 60_000 });
  const cost = Number(formatEther(rc.gasUsed * rc.effectiveGasPrice));
  if (rc.status !== "success") throw new Error(`poke reverted (${hash})`);
  stats.posts++; stats.spentHype += cost; stats.lastPost = Math.floor(Date.now() / 1000);
  log("poke", { what, tick, status: rc.status, hash, costHype: cost });
}

const born = Date.now();
function status() {
  const stalled = Date.now() - (lastGood || born) > STALL_S * 1000;
  return { ok: !stalled && !alarms.list().length, updated: Math.floor(lastGood / 1000), written: Math.floor(Date.now() / 1000), poker: account?.address ?? null,
    vault: VAULT, dryRun: DRY, problems: alarms.list(), ...stats };
}
let writeFailed = false;
function writeStatus() {
  try { writeWhole(STATUS_FILE, status()); writeFailed = false; }
  catch (e) { if (!writeFailed) log("write_error", { file: STATUS_FILE, error: e.code ?? shortError(e) }); writeFailed = true; }
}

log("start", { vault: VAULT, poker: account?.address ?? null, dry: DRY, checkS: CHECK_S, stepTicks: STEP_TICKS });
serveHealth(num("HEALTH_PORT", 0), status);
setInterval(writeStatus, Math.min(15, CHECK_S) * 1000);
await patiently("Range Orders observer", async () => {
  const id = await pub.getChainId();
  if (id !== chain.id) throw new Error(`chain ${id} instead of ${chain.id}`);
}, alarms);
for (;;) { await round(); writeStatus(); await new Promise((r) => setTimeout(r, CHECK_S * 1000)); }
