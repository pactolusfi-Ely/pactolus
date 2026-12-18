// Pactolus keeper. Every TICK_MS, for each vault in the factory:
//   1. samples the pool price and keeps a rolling median (the "settled" price);
//   2. posts that median as the vault's reference price when it's getting old or has moved,
//      but only while the live price agrees with it (so a manipulated block never becomes the reference);
//   3. (v3) when the pool nears an edge, calls rebalance(): the vault itself picks the new range (centred on its
//      slow anchor), the swap size and the worst swap price; the keeper only decides *when*;
//   4. keeps posting while the anchor lags the reference so the anchor can catch up (it leaks ≤ maxDailyDriftBps/day);
//   5. claims performance fees daily and compounds every COMPOUND_HOURS;
//   6. (v4) calls redeploy() when too much sits idle or the limit range drifted away from the price, so the
//      leftover goes back to work without a swap (the vault places it; the keeper only picks *when*).
//
//   RPC_URL=...  FACTORY=0x...[,0x...]  KEEPER_PRIVATE_KEY=0x...  node keeper.js
//   FACTORY may list several factories (e.g. v3 and v4); one keeper runs every vault of all of them.
//   Optional: TICK_MS (30000), DRY_RUN=1, STATUS_FILE (/var/lib/pactolus/keeper.json),
//             IDLE_BPS (200 = redeploy when >2% of a v4 vault is idle), REDEPLOY_COOLDOWN_MS (30 min)
//   V7 extras (all optional):
//     EXITS=0x...       PactolusExits: arm / disarm / fire stop-loss and take-profit orders (anyone may call these)
//     FEE_ROUTER=0x...  PCTLS staking fee router: poke + convert fee tokens, distribute HYPE/USDC to stakers
//     INCOME_DAYS (7)   pay income-mode holders of V7 vaults every N days
//     V7_FROM_BLOCK     block to start scanning IncomeMode events from (the V7 factory's deploy block)

import { createPublicClient, createWalletClient, http, parseAbi, defineChain } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { writeFileSync, mkdirSync } from "node:fs";
import { dirname } from "node:path";

const { RPC_URL, FACTORY, KEEPER_PRIVATE_KEY } = process.env;
if (!RPC_URL || !FACTORY || !KEEPER_PRIVATE_KEY) {
  console.error("Set RPC_URL, FACTORY and KEEPER_PRIVATE_KEY.");
  process.exit(1);
}
const TICK_MS = Number(process.env.TICK_MS ?? 30_000);
const DRY = process.env.DRY_RUN === "1";
const STATUS_FILE = process.env.STATUS_FILE ?? "/var/lib/pactolus/keeper.json";
const SAMPLES = 10;                 // median over the last ~5 minutes
const REBALANCE_COOLDOWN_MS = Number(process.env.REBALANCE_COOLDOWN_MS ?? 10 * 60_000);
const CLAIM_HOURS = Number(process.env.CLAIM_HOURS ?? 24);
const COMPOUND_HOURS = Number(process.env.COMPOUND_HOURS ?? 6);
const STABLE_BPS = 50;              // live price must be within 0.5% of the median to act
const IDLE_BPS = Number(process.env.IDLE_BPS ?? 200);
const REDEPLOY_COOLDOWN_MS = Number(process.env.REDEPLOY_COOLDOWN_MS ?? 30 * 60_000);
const FACTORIES = FACTORY.split(",").map((a) => a.trim()).filter(Boolean);
// single-sided (launch) vault factories: the keeper only calls trail() on trailing vaults when it is due
const LAUNCH_FACTORIES = (process.env.LAUNCH_FACTORY || "").split(",").map((a) => a.trim()).filter(Boolean);
const TRAIL_COOLDOWN_MS = Number(process.env.TRAIL_COOLDOWN_MS ?? 5 * 60_000);
// permissionless community vaults (PactolusCommunityFactory): kept like the others while alive, plus open() after the
// warm-up and an hourly syncCap(). Vaults nobody uses go dormant so spam vaults cannot burn the keeper's gas:
// not opened within COMMUNITY_IDLE_DAYS of creation, or opened and still empty after that long.
const COMMUNITY_FACTORIES = (process.env.COMMUNITY_FACTORY || "").split(",").map((a) => a.trim()).filter(Boolean);
const COMMUNITY_IDLE_DAYS = Number(process.env.COMMUNITY_IDLE_DAYS ?? 3);
// Nest factories (PactolusFactoryNest): V8 vaults on Nest's Uniswap v4 pools, kept like the others. Every
// NEST_GUARD_MS the keeper also checks whether Nest upgraded a vault's pool hook to an implementation Pactolus has
// not approved, and if so calls pauseIfHookChanged (deposits / keeper moves stop, withdrawals stay open).
const NEST_FACTORIES = (process.env.NEST_FACTORY || "").split(",").map((a) => a.trim()).filter(Boolean);
const NEST_GUARD_MS = Number(process.env.NEST_GUARD_MS ?? 5 * 60_000);
const nestAbi = parseAbi(["function allVaults() view returns (address[])", "function hookChanged(address) view returns (bool)",
  "function pauseIfHookChanged(address)"]);
const communityAbi = parseAbi(["function allVaults() view returns (address[])", "function opened(address) view returns (bool)",
  "function createdAt(address) view returns (uint64)", "function capFor(address) view returns (uint256)",
  "function WARMUP() view returns (uint32)", "function open(address)", "function syncCap(address)"]);
const communityTry = new Map();   // vault -> last open/sync attempt (ms)
const launchAbi = parseAbi(["function trailDue() view returns (bool)", "function trail()",
  "function closeDue() view returns (bool)", "function close()"]);   // closeDue/close: V5.2 LOCK vaults only
const lastTrail = new Map();

const EXITS = process.env.EXITS || "";
const FEE_ROUTER = process.env.FEE_ROUTER || "";
const INCOME_DAYS = Number(process.env.INCOME_DAYS ?? 7);
const V7_FROM_BLOCK = BigInt(process.env.V7_FROM_BLOCK ?? 0);   // deploy block of the V7 factory (event scan start)
const ZERO = "0x0000000000000000000000000000000000000000";
const exitsAbi = parseAbi([
  "function orderCount() view returns (uint256)",
  "function orders(uint256) view returns (address owner, address vault, uint256 shares, uint160 lowerSqrtPriceX96, uint160 upperSqrtPriceX96, bool toToken1, uint16 slippageBps, uint64 armedAt)",
  "function triggered(uint256) view returns (uint8)",
  "function arm(uint256)", "function disarm(uint256)", "function fire(uint256) returns (uint256, uint256)",
  "function ARM_DELAY() view returns (uint32)",
]);
const routerAbi = parseAbi([
  "function getRoutedTokens() view returns (address[])",
  "function routes(address) view returns (address currency0, address currency1, uint24 fee, int24 tickSpacing, uint160 refSqrtPriceX96, uint64 refUpdatedAt, uint64 lastSwapAt, uint8 agree, uint256 maxSwap)",
  "function usdc() view returns (address)",
  "function collect(address[])", "function distribute(address) returns (uint256)", "function poke(address)",
  "function convert(address,uint256,uint256) returns (uint256,uint256)",
  "function staking() view returns (address)", "function harvest()",
]);
const v7Abi = parseAbi([
  "function module() view returns (address)",
  "function incomeOf(address) view returns (uint256, uint256)",
  "function payIncome(address) returns (uint256, uint256)",
  "function trialAt() view returns (uint64)", "function trialFee() view returns (uint24)", "function trialTickSpacing() view returns (int24)",
  "function trialYields() view returns (uint256 cur, uint256 cand)",
  "function startTrial(uint24, int24)", "function migrate()",
  "function fee() view returns (uint24)",
  "function approvedFee() view returns (uint24)", "function approvedTickSpacing() view returns (int24)",
  "function MIN_TRIAL() view returns (uint32)", "function MAX_TRIAL() view returns (uint32)",
  "event IncomeMode(address indexed holder, bool on)",
]);

const elysium = defineChain({
  id: 99901, name: "Elysium", nativeCurrency: { name: "HYPE", symbol: "HYPE", decimals: 18 },
  rpcUrls: { default: { http: [RPC_URL] } },
  contracts: { multicall3: { address: "0xcA11bde05977b3631167028862bE2a173976CA11" } },
});
const account = privateKeyToAccount(KEEPER_PRIVATE_KEY);
const pub = createPublicClient({ chain: elysium, transport: http(RPC_URL) });
const wallet = createWalletClient({ chain: elysium, transport: http(RPC_URL), account });

const factoryAbi = parseAbi(["function allVaults() view returns (address[])"]);
const vaultAbi = parseAbi([
  "function sqrtPrice() view returns (uint160 sqrtP, int24 tick)",
  "function lower() view returns (int24)",
  "function upper() view returns (int24)",
  "function tickSpacing() view returns (int24)",
  "function positionLiquidity() view returns (uint128)",
  "function getTotalAmounts() view returns (uint256, uint256)",
  "function refSqrtPriceX96() view returns (uint160)",
  "function refUpdatedAt() view returns (uint64)",
  "function maxRefAge() view returns (uint32)",
  "function maxDeviationBps() view returns (uint16)",
  "function paused() view returns (bool)",
  "function totalSupply() view returns (uint256)",
  "function poolId() view returns (bytes32)",
  "function stateView() view returns (address)",
  "function maxRefStepBps() view returns (uint16)",
  "function minRefInterval() view returns (uint32)",
  "function maxSwapImpactBps() view returns (uint16)",
  "function maxSwapShareBps() view returns (uint16)",
  "function minRebalanceInterval() view returns (uint32)",
  "function lastRebalance() view returns (uint64)",
  "function owed0() view returns (uint256)",
  "function owed1() view returns (uint256)",
  "function claimFees()",
  "function postReferencePrice(uint160)",
  "function rebalance()",
  "function anchorSqrtPriceX96() view returns (uint160)",
  "function edgeTicks() view returns (int24)",
  "function compound()",
  "function redeploy()",
  "function limitLower() view returns (int24)",
  "function limitUpper() view returns (int24)",
  "function limitLiquidity() view returns (uint128)",
  "function rangeWidth() view returns (int24)",
  "function currency0() view returns (address)",
  "function currency1() view returns (address)",
  "function creatorOwed0() view returns (uint256)",
  "function creatorOwed1() view returns (uint256)",
  "error BadRange()", "error NotNeeded()", "error TooSoon()", "error StaleReference()",
  "error PriceDeviation()", "error ReferenceStep()", "error IsPaused()", "error NotKeeper()",
]);
const svAbi = parseAbi(["function getLiquidity(bytes32) view returns (uint128)"]);
const balAbi = parseAbi(["function balanceOf(address) view returns (uint256)", "function getEthBalance(address) view returns (uint256)"]);
const MULTICALL3 = "0xcA11bde05977b3631167028862bE2a173976CA11";
const V4_NAMES = ["limitLower", "limitUpper", "limitLiquidity", "rangeWidth", "currency0", "currency1", "creatorOwed0", "creatorOwed1"];

const log = (...a) => console.log(new Date().toISOString(), ...a);
const Q96 = 2n ** 96n;
const state = new Map(); // vault -> { samples: [], lastRebalance, lastCompound, last }

const sqrtToF = (s) => Number(s) / 2 ** 96;                 // sqrt(price), raw units
const tickToSqrt = (t) => Math.pow(1.0001, t / 2);
const ref0 = (v) => v.refSqrtPriceX96 === 0n ? 0 : sqrtToF(v.refSqrtPriceX96);
const median = (a) => { const b = [...a].sort((x, y) => x - y); return b[Math.floor(b.length / 2)]; };

async function read(vault) {
  const c = { address: vault, abi: vaultAbi };
  const names = ["sqrtPrice", "lower", "upper", "tickSpacing", "positionLiquidity", "getTotalAmounts",
    "refSqrtPriceX96", "refUpdatedAt", "maxRefAge", "maxDeviationBps", "paused", "totalSupply", "poolId", "stateView",
    "maxRefStepBps", "minRefInterval", "minRebalanceInterval", "lastRebalance", "owed0", "owed1", "anchorSqrtPriceX96", "edgeTicks"];
  const r = await pub.multicall({ contracts: names.map((functionName) => ({ ...c, functionName })), allowFailure: false });
  const v = Object.fromEntries(names.map((n, i) => [n, r[i]]));
  v.poolL = await pub.readContract({ address: v.stateView, abi: svAbi, functionName: "getLiquidity", args: [v.poolId] });
  // v4 vaults have a limit range; v3 vaults revert on these reads
  const r4 = await pub.multicall({ contracts: V4_NAMES.map((functionName) => ({ ...c, functionName })), allowFailure: true });
  v.v4 = r4.every((x) => x.status === "success");
  if (v.v4) {
    V4_NAMES.forEach((n, i) => { v[n] = r4[i].result; });
    const bal = (t) => t === "0x0000000000000000000000000000000000000000"
      ? { address: MULTICALL3, abi: balAbi, functionName: "getEthBalance", args: [vault] }
      : { address: t, abi: balAbi, functionName: "balanceOf", args: [vault] };
    const [b0, b1] = await pub.multicall({ contracts: [bal(v.currency0), bal(v.currency1)], allowFailure: false });
    const sub = (a, b) => (a > b ? a - b : 0n);
    v.idle0 = sub(b0, v.owed0 + v.creatorOwed0);
    v.idle1 = sub(b1, v.owed1 + v.creatorOwed1);
  }
  return v;
}

/** simulate, send and wait for any contract (abi given) */
async function sendTo(address, abi, functionName, args, what) {
  if (DRY) { log(`[dry] ${address} ${what}`); return; }
  const { request } = await pub.simulateContract({ account, address, abi, functionName, args });
  const hash = await wallet.writeContract(request);
  const rc = await pub.waitForTransactionReceipt({ hash, timeout: 60_000 });
  log(`${address} ${what}: ${rc.status} ${hash}`);
  if (rc.status !== "success") throw new Error(`${what} reverted`);
}

async function send(vault, functionName, args, what) {
  if (DRY) { log(`[dry] ${vault} ${what}`); return; }
  // simulate first: a revert here costs nothing
  const { request } = await pub.simulateContract({ account, address: vault, abi: vaultAbi, functionName, args });
  const hash = await wallet.writeContract(request);
  const rc = await pub.waitForTransactionReceipt({ hash, timeout: 60_000 });
  log(`${vault} ${what}: ${rc.status} ${hash}`);
  if (rc.status !== "success") throw new Error(`${what} reverted`);
}

async function handle(vault) {
  const s = state.get(vault) ?? { samples: [], lastRebalance: 0, lastCompound: Date.now(), last: null };
  state.set(vault, s);
  const v = await read(vault);
  const now = Date.now();
  const anchor = v.anchorSqrtPriceX96 === 0n ? 0 : sqrtToF(v.anchorSqrtPriceX96);
  const live = sqrtToF(v.sqrtPrice[0]);
  const tick = v.sqrtPrice[1];
  s.samples.push(live);
  if (s.samples.length > SAMPLES) s.samples.shift();
  const med = median(s.samples);
  const stable = Math.abs(live / med - 1) * 2 * 10_000 < STABLE_BPS; // price = sqrt^2 -> ×2
  s.last = { tick, lower: v.lower, upper: v.upper, supply: v.totalSupply.toString(), stable, at: now,
    anchorLagBps: anchor && ref0(v) ? Math.round(Math.abs(anchor / ref0(v) - 1) * 2 * 10_000) : 0, waiting: s.waiting ?? null };
  let idleBps = 0, limitFar = false;
  if (v.v4) {
    const p = live * live;                                       // token1 per token0, raw units
    const [t0, t1] = v.getTotalAmounts;
    const total = Number(t0) * p + Number(t1);
    idleBps = total > 0 ? Math.round((Number(v.idle0) * p + Number(v.idle1)) / total * 10_000) : 0;
    const hasLimit = v.limitLiquidity > 0n;
    const dist = !hasLimit ? 0 : tick < v.limitLower ? v.limitLower - tick : tick >= v.limitUpper ? tick - v.limitUpper : 0;
    limitFar = hasLimit && dist > Math.max(Math.floor(v.rangeWidth / 4), 2 * v.tickSpacing);
    Object.assign(s.last, { v4: true, idleBps, limitLower: v.limitLower, limitUpper: v.limitUpper,
      limitLiquidity: v.limitLiquidity.toString(), limitFar });
  }
  if (v.paused) return;

  // ---- reference price
  const ref = v.refSqrtPriceX96 === 0n ? 0 : sqrtToF(v.refSqrtPriceX96);
  const refAge = chainNow - Number(v.refUpdatedAt);    // chain time, not this machine's clock
  const refOff = ref ? Math.abs(med / ref - 1) * 2 * 10_000 : Infinity;
  const anchorLag = anchor && ref ? Math.abs(anchor / ref - 1) * 2 * 10_000 : 0;
  const enoughSamples = s.samples.length >= Math.min(SAMPLES, 3);
  // post when the reference is ageing, the market moved, or the anchor is still catching up (it only leaks on posts)
  if (stable && enoughSamples && refAge >= v.minRefInterval &&
      (refAge > v.maxRefAge * 0.6 || refOff > 40 || (anchorLag > 10 && refAge >= 10 * 60))) {
    let target = med;
    if (ref) {   // v3: always a step toward the pool (the owner seeds the first reference)
      // move toward the live pool price only, never past it, at most ~90% of maxRefStepBps per post
      // stay a little inside the live price so a tiny nudge of the pool cannot make the post "past" it
      const inside = ref + (live - ref) * 0.97;
      const lo = Math.min(ref, inside), hi = Math.max(ref, inside);
      target = Math.min(hi, Math.max(lo, target));
      const f = Math.sqrt(1 + 0.9 * v.maxRefStepBps / 10_000), g = Math.sqrt(1 - 0.9 * v.maxRefStepBps / 10_000);
      target = Math.min(ref * f, Math.max(ref * g, target));
    }
    // float -> Q96 can round a hair past the pool; the vault refuses that, so clamp exactly between ref and pool
    let tX96 = BigInt(Math.round(target * 2 ** 96));
    if (v.refSqrtPriceX96 !== 0n) {
      const P = v.sqrtPrice[0], Rf = v.refSqrtPriceX96, lo = P < Rf ? P : Rf, hi = P < Rf ? Rf : P;
      tX96 = tX96 < lo ? lo : tX96 > hi ? hi : tX96;
    }
    await send(vault, "postReferencePrice", [tX96],
      `reference -> ${refOff === Infinity ? "set" : `step (${refOff.toFixed(0)} bps off, anchor lag ${anchorLag.toFixed(0)} bps)`} at tick ${tick}`);
    return; // act on the fresh reference next tick
  }

  // only move funds on a settled price with a current reference
  if (v.totalSupply === 0n || !stable || s.samples.length < 5 || refOff > 40) return;

  // ---- rebalance: the vault decides range, swap and limit; we only pick the moment
  const nearEdge = tick < v.lower + v.edgeTicks || tick >= v.upper - v.edgeTicks;
  const sinceRebalance = chainNow - Number(v.lastRebalance);
  if (nearEdge && now - s.lastRebalance > REBALANCE_COOLDOWN_MS && sinceRebalance >= v.minRebalanceInterval) {
    try {
      await send(vault, "rebalance", [], `rebalance [${v.lower},${v.upper}] at tick ${tick}`);
      s.lastRebalance = now; s.waiting = null;
    } catch (e) {
      const m = String(e.shortMessage || "") + String(e.message || e);
      // BadRange: the anchor-centred range doesn't contain the price yet; it catches up as the anchor leaks
      const why = /BadRange|0x9aab2bb0/.test(m) ? "anchor catching up" : /NotNeeded|0xfe9e99a1/.test(m) ? "not needed" : /TooSoon|0x6fed7d85/.test(m) ? "too soon" : null;
      if (!why) throw e;
      if (s.waiting !== why) log(`${vault} rebalance waits: ${why} (tick ${tick}, range [${v.lower},${v.upper}])`);
      s.waiting = why; s.lastRebalance = now - REBALANCE_COOLDOWN_MS + 2 * 60_000;   // retry in ~2 min
      if (!v.v4) return;
      // v4: while the base waits for the anchor, the leftover can still go next to the price (below)
    }
    if (!v.v4 || !s.waiting) return;
  }

  // ---- v4: put idle tokens / a drifted limit back next to the price (no swap; the vault picks the ranges)
  if (v.v4 && (idleBps > IDLE_BPS || limitFar) && now - (s.lastRedeploy || 0) > REDEPLOY_COOLDOWN_MS &&
      sinceRebalance >= v.minRebalanceInterval) {
    s.lastRedeploy = now;
    try {
      await send(vault, "redeploy", [], `redeploy (${(idleBps / 100).toFixed(1)}% idle${limitFar ? ", limit drifted" : ""}) at tick ${tick}`);
    } catch (e) {
      const m = String(e.shortMessage || "") + String(e.message || e);
      if (!/TooSoon|0x6fed7d85|StaleReference|0x84a3d11a|PriceDeviation|0x94e8dec3/.test(m)) throw e;
      log(`${vault} redeploy waits: ${m.match(/TooSoon|StaleReference|PriceDeviation/)?.[0] ?? "guard"}`);
    }
    return;
  }

  // ---- send accrued performance fees to the fee recipient once a day (anyone may call claimFees)
  if ((v.owed0 > 0n || v.owed1 > 0n) && now - (s.lastClaim || 0) > CLAIM_HOURS * 3600_000) {
    s.lastClaim = now;
    await send(vault, "claimFees", [], "claim performance fees");
    return;
  }

  // ---- compound
  if (now - s.lastCompound > COMPOUND_HOURS * 3600_000) {
    await send(vault, "compound", [], "compound");
    s.lastCompound = now;
  }
}

function writeStatus() {
  try {
    mkdirSync(dirname(STATUS_FILE), { recursive: true });
    writeFileSync(STATUS_FILE, JSON.stringify({
      updated: Math.floor(Date.now() / 1000), keeper: account.address,
      vaults: Object.fromEntries([...state].map(([k, s]) => [k, s.last])),
    }));
  } catch (e) { log("status write failed:", e.message); }
}

const factoryErr = new Map();
let chainNow = Math.floor(Date.now() / 1000);   // latest block timestamp, refreshed every loop

async function loop() {
  try {
    const vaults = [];
    for (const f of FACTORIES) {
      try { vaults.push(...await pub.readContract({ address: f, abi: factoryAbi, functionName: "allVaults" })); }
      catch (e) {   // log a broken factory once, not every tick
        const m = e.shortMessage ?? e.message;
        if (factoryErr.get(f) !== m) { factoryErr.set(f, m); log(`factory ${f}: ${m}`); }
      }
    }
    try { chainNow = Number((await pub.getBlock()).timestamp); } catch {}
    const community = [];
    for (const f of COMMUNITY_FACTORIES) {
      try { community.push(...await liveCommunity(f)); }
      catch (e) { const m = e.shortMessage ?? e.message; if (factoryErr.get(f) !== m) { factoryErr.set(f, m); log(`community ${f}: ${m}`); } }
    }
    vaults.push(...community.map((c) => c.vault));
    const nest = [];
    for (const f of NEST_FACTORIES) {
      try { for (const v of await pub.readContract({ address: f, abi: nestAbi, functionName: "allVaults" })) nest.push({ factory: f, vault: v }); }
      catch (e) { const m = e.shortMessage ?? e.message; if (factoryErr.get(f) !== m) { factoryErr.set(f, m); log(`nest ${f}: ${m}`); } }
    }
    try { await guardNest(nest); } catch (e) { log(`nest guard: ${(e.shortMessage ?? e.message).slice(0, 120)}`); }
    vaults.push(...nest.map((n) => n.vault));
    for (const v of vaults) {
      try { await handle(v); } catch (e) { log(`${v}: ${e.shortMessage ?? e.message}`); }
    }
    for (const c of community) {
      try { await tendCommunity(c); } catch (e) { log(`${c.vault} community: ${(e.shortMessage ?? e.message).slice(0, 120)}`); }
    }
    await trailLaunchVaults();
    for (const [name, fn] of [["exits", () => runExits()], ["router", () => runRouter(vaults)], ["v7", () => runV7(vaults)]]) {
      try { await fn(); } catch (e) { log(`${name}: ${e.shortMessage ?? e.message}`); }
    }
    writeStatus();
  } catch (e) {
    log("loop:", e.shortMessage ?? e.message);
  }
  setTimeout(loop, TICK_MS);
}

/** pause Nest vaults whose pool hook was upgraded to an implementation Pactolus has not approved */
let nestGuardAt = 0;
async function guardNest(nest) {
  if (!nest.length || Date.now() - nestGuardAt < NEST_GUARD_MS) return;
  nestGuardAt = Date.now();
  for (const { factory, vault } of nest) {
    const changed = await pub.readContract({ address: factory, abi: nestAbi, functionName: "hookChanged", args: [vault] });
    if (!changed) continue;
    const paused = await pub.readContract({ address: vault, abi: vaultAbi, functionName: "paused" });
    if (paused) continue;
    log(`${vault} nest hook upgraded to an unapproved implementation: pausing deposits`);
    await sendTo(factory, nestAbi, "pauseIfHookChanged", [vault], "nest pauseIfHookChanged");
  }
}

/** community vaults worth keeping: young, or opened and holding deposits */
async function liveCommunity(f) {
  const list = await pub.readContract({ address: f, abi: communityAbi, functionName: "allVaults" });
  if (!list.length) return [];
  const r = await pub.multicall({ allowFailure: true, contracts: list.flatMap((v) => [
    { address: f, abi: communityAbi, functionName: "opened", args: [v] },
    { address: f, abi: communityAbi, functionName: "createdAt", args: [v] },
    { address: v, abi: vaultAbi, functionName: "totalSupply" }]) });
  const out = [];
  list.forEach((vault, i) => {
    const [o, c, s] = [r[3 * i], r[3 * i + 1], r[3 * i + 2]].map((x) => x.result);
    const young = chainNow - Number(c ?? 0) < COMMUNITY_IDLE_DAYS * 86_400;
    if (young || (o && s > 0n)) out.push({ factory: f, vault, opened: !!o, createdAt: Number(c ?? 0) });
  });
  return out;
}

/** open() once the warm-up is over (it checks the price band itself), then keep the cap in step every hour */
async function tendCommunity({ factory, vault, opened, createdAt }) {
  const last = communityTry.get(vault) || 0;
  if (!opened) {
    if (Date.now() - last < 2 * 60_000) return;
    const [warm, refAt, maxAge] = await Promise.all([
      pub.readContract({ address: factory, abi: communityAbi, functionName: "WARMUP" }),
      pub.readContract({ address: vault, abi: vaultAbi, functionName: "refUpdatedAt" }),
      pub.readContract({ address: vault, abi: vaultAbi, functionName: "maxRefAge" })]);
    if (chainNow < createdAt + Number(warm) || chainNow > Number(refAt) + Number(maxAge) - 60) return; // wait for a fresh reference
    communityTry.set(vault, Date.now());
    return sendTo(factory, communityAbi, "open", [vault], "community open");
  }
  if (Date.now() - last < 60 * 60_000) return;
  communityTry.set(vault, Date.now());
  const [want, cap] = await Promise.all([
    pub.readContract({ address: factory, abi: communityAbi, functionName: "capFor", args: [vault] }),
    pub.readContract({ address: vault, abi: parseAbi(["function maxTotalSupply() view returns (uint256)"]), functionName: "maxTotalSupply" })]);
  if (want === 0n) return;
  const diff = want > cap ? want - cap : cap - want;
  if (diff * 100n > cap) await sendTo(factory, communityAbi, "syncCap", [vault], `community cap ${cap} -> ${want}`);
}

/** single-sided vaults with trailing on: move the range up with a rising price (anyone may call trail()) */
async function trailLaunchVaults() {
  for (const f of LAUNCH_FACTORIES) {
    let list = [];
    try { list = await pub.readContract({ address: f, abi: factoryAbi, functionName: "allVaults" }); }
    catch (e) { const m = e.shortMessage ?? e.message; if (factoryErr.get(f) !== m) { factoryErr.set(f, m); log(`launch factory ${f}: ${m}`); } continue; }
    if (!list.length) continue;
    // trailDue on every launch vault; closeDue only exists on V5.2 vaults (a failed read just means "no")
    const due = await pub.multicall({ contracts: list.flatMap((address) => [
      { address, abi: launchAbi, functionName: "trailDue" }, { address, abi: launchAbi, functionName: "closeDue" }]), allowFailure: true });
    for (let i = 0; i < list.length; i++) {
      const v = list[i];
      const fn = due[2 * i].status === "success" && due[2 * i].result ? "trail"
        : due[2 * i + 1].status === "success" && due[2 * i + 1].result ? "close" : null;
      if (!fn) continue;
      if (Date.now() - (lastTrail.get(v) || 0) < TRAIL_COOLDOWN_MS) continue;
      lastTrail.set(v, Date.now());
      try {
        if (DRY) { log(`[dry] ${v} ${fn}`); continue; }
        const { request } = await pub.simulateContract({ account, address: v, abi: launchAbi, functionName: fn });
        const hash = await wallet.writeContract(request);
        const rc = await pub.waitForTransactionReceipt({ hash, timeout: 60_000 });
        log(`${v} ${fn}: ${rc.status} ${hash}`);
      } catch (e) { log(`${v} ${fn}: ${e.shortMessage ?? e.message}`); }
    }
  }
}

// ------------------------------------------------------------------ stop-loss / take-profit (PactolusExits)
/** every open order: arm when triggered, disarm when the price came back, fire after ARM_DELAY. The contract checks
 *  everything itself (reference + pool past the line, delay, band, price limit); the keeper only calls in time. */
async function runExits() {
  if (!EXITS) return;
  const n = Number(await pub.readContract({ address: EXITS, abi: exitsAbi, functionName: "orderCount" }));
  if (!n) return;
  const ids = [...Array(n).keys()];
  const reads = await pub.multicall({ contracts: ids.flatMap((i) => [
    { address: EXITS, abi: exitsAbi, functionName: "orders", args: [BigInt(i)] },
    { address: EXITS, abi: exitsAbi, functionName: "triggered", args: [BigInt(i)] }]), allowFailure: true });
  for (const i of ids) {
    const o = reads[2 * i], t = reads[2 * i + 1];
    if (o.status !== "success" || t.status !== "success") continue;
    const [, , shares, , , , , armedAt] = o.result;
    if (shares === 0n) continue;
    const trig = Number(t.result);
    try {
      const expired = armedAt !== 0n && chainNow > Number(armedAt) + 300 + 900; // ARM_DELAY + FIRE_WINDOW
      if ((armedAt === 0n || expired) && trig) await sendTo(EXITS, exitsAbi, "arm", [BigInt(i)], `arm exit #${i}`);
      else if (armedAt !== 0n && (!trig || expired)) await sendTo(EXITS, exitsAbi, "disarm", [BigInt(i)], `disarm exit #${i}`);
      else if (armedAt !== 0n && trig && chainNow >= Number(armedAt) + 300)
        await sendTo(EXITS, exitsAbi, "fire", [BigInt(i)], `fire exit #${i} (${trig === 1 ? "stop-loss" : "take-profit"})`);
    } catch (e) { log(`exit #${i}: ${e.shortMessage ?? e.message}`); }
  }
}

// ------------------------------------------------------------------ fee router (100% of the protocol fee -> PCTLS stakers)
let lastCollect = 0;
async function runRouter(vaults) {
  if (!FEE_ROUTER) return;
  // claim the performance fees of every vault that pays the router (failures are skipped on-chain), once a day
  if (Date.now() - lastCollect > CLAIM_HOURS * 3600_000 && vaults.length) {
    lastCollect = Date.now();
    await sendTo(FEE_ROUTER, routerAbi, "collect", [vaults], `collect fees from ${vaults.length} vaults`);
    // the HYPE that staked PCTLS earns as a PCTLS holder -> stakers' stream
    try {
      const staking = await pub.readContract({ address: FEE_ROUTER, abi: routerAbi, functionName: "staking" });
      await sendTo(staking, routerAbi, "harvest", [], "harvest PCTLS holder HYPE for stakers");
    } catch (e) { log(`harvest: ${(e.shortMessage ?? e.message).slice(0, 120)}`); }
  }
  const tokens = await pub.readContract({ address: FEE_ROUTER, abi: routerAbi, functionName: "getRoutedTokens" });
  for (const t of tokens) {
    const r = await pub.readContract({ address: FEE_ROUTER, abi: routerAbi, functionName: "routes", args: [t] });
    const [, , , , , refAt, lastSwapAt, agree] = r;
    try {
      // only routes with something to sell: no gas on pokes for tokens these vaults never pay
      const bal = await pub.readContract({ address: t, abi: balAbi, functionName: "balanceOf", args: [FEE_ROUTER] });
      if (bal === 0n) continue;
      if (chainNow >= Number(refAt) + 30 * 60) { await sendTo(FEE_ROUTER, routerAbi, "poke", [t], `poke ${t}`); continue; }
      if (agree >= 2 && chainNow >= Number(lastSwapAt) + 30 * 60)
        await sendTo(FEE_ROUTER, routerAbi, "convert", [t, bal, 1n], `convert ${t}`);
    } catch (e) { log(`router ${t}: ${(e.shortMessage ?? e.message).slice(0, 120)}`); }
  }
  const usdc = await pub.readContract({ address: FEE_ROUTER, abi: routerAbi, functionName: "usdc" });
  for (const t of [ZERO, usdc]) {
    const bal = t === ZERO ? await pub.getBalance({ address: FEE_ROUTER })
      : await pub.readContract({ address: t, abi: balAbi, functionName: "balanceOf", args: [FEE_ROUTER] });
    if (bal > 0n) {
      try { await sendTo(FEE_ROUTER, routerAbi, "distribute", [t], `distribute ${t === ZERO ? "HYPE" : "USDC"} ${bal}`); }
      catch (e) { log(`distribute: ${e.shortMessage ?? e.message}`); }
    }
  }
}

// ------------------------------------------------------------------ V7: income payouts and the fee-tier trial
const incomeHolders = new Map();   // vault -> Set(holder), from IncomeMode events
const incomeScanned = new Map();   // vault -> last scanned block
const lastIncome = new Map();      // vault:holder -> ms
async function runV7(vaults) {
  for (const vault of vaults) {
    let isV7 = false;
    try { await pub.readContract({ address: vault, abi: v7Abi, functionName: "module" }); isV7 = true; } catch {}
    if (!isV7) continue;
    // income-mode holders: follow the events, pay each one every INCOME_DAYS
    const head = await pub.getBlockNumber();
    const from = incomeScanned.get(vault) ?? V7_FROM_BLOCK;
    if (head > from) {
      const to = head - from > 50_000n ? from + 50_000n : head;   // scan in chunks
      const logs = await pub.getLogs({ address: vault, event: v7Abi.find((x) => x.name === "IncomeMode"), fromBlock: from, toBlock: to });
      const set = incomeHolders.get(vault) ?? new Set();
      for (const l of logs) l.args.on ? set.add(l.args.holder) : set.delete(l.args.holder);
      incomeHolders.set(vault, set);
      incomeScanned.set(vault, to + 1n);
    }
    for (const h of incomeHolders.get(vault) ?? []) {
      const k = `${vault}:${h}`;
      if (Date.now() - (lastIncome.get(k) || 0) < INCOME_DAYS * 86400_000) continue;
      const [e0, e1] = await pub.readContract({ address: vault, abi: v7Abi, functionName: "incomeOf", args: [h] });
      lastIncome.set(k, Date.now());
      if (e0 === 0n && e1 === 0n) continue;
      try { await sendTo(vault, v7Abi, "payIncome", [h], `pay income to ${h}`); } catch (e) { log(`income ${h}: ${e.shortMessage ?? e.message}`); }
    }
    // fee-tier trial: measure one other tier at a time; move only when the vault itself agrees (>= 25% better)
    const [trialAt, fee, minT, maxT] = await Promise.all(["trialAt", "fee", "MIN_TRIAL", "MAX_TRIAL"].map((f) =>
      pub.readContract({ address: vault, abi: v7Abi, functionName: f })));
    const tAt = Number(trialAt);
    if (tAt && chainNow < tAt + Number(minT)) continue;                  // trial running
    if (tAt && chainNow <= tAt + Number(maxT)) {
      const [cur, cand] = await pub.readContract({ address: vault, abi: v7Abi, functionName: "trialYields" });
      if (cand > 0n && cand * 10_000n >= cur * 12_500n) {
        try { await sendTo(vault, v7Abi, "migrate", [], `migrate (candidate ${cand} vs ${cur} per L)`); continue; }
        catch (e) { log(`${vault} migrate waits: ${(e.shortMessage ?? e.message).slice(0, 100)}`); continue; }
      }
    }
    // (re)start the trial on the one tier the owner approved for this vault (timelocked on-chain); none = nothing to do
    const [af, ats] = await Promise.all(["approvedFee", "approvedTickSpacing"].map((f) => pub.readContract({ address: vault, abi: v7Abi, functionName: f })));
    if (!Number(ats)) continue;
    try { await sendTo(vault, v7Abi, "startTrial", [af, ats], `start fee-tier trial ${Number(af) / 10_000}%`); }
    catch (e) { log(`${vault} trial: ${(e.shortMessage ?? e.message).slice(0, 100)}`); }
  }
}

log(`pactolus keeper ${account.address} factories ${FACTORIES.join(", ")}${LAUNCH_FACTORIES.length ? ` · launch ${LAUNCH_FACTORIES.join(", ")}` : ""}${COMMUNITY_FACTORIES.length ? ` · community ${COMMUNITY_FACTORIES.join(", ")}` : ""}${NEST_FACTORIES.length ? ` · nest ${NEST_FACTORIES.join(", ")}` : ""}${DRY ? " (dry run)" : ""}`);
loop();
