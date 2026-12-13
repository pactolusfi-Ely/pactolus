// Pactolus alerts: watches the vault factories and vaults on Elysium and posts what matters to a Telegram chat.
//
//   RPC_URL=...  FACTORIES=0x..,0x..  LAUNCH_FACTORIES=0x..  KEEPER=0x..  node alerts.js
//   TELEGRAM_BOT_TOKEN=... TELEGRAM_CHAT_ID=...   (without them, messages are only printed: a dry run)
//   Optional: POLL_MS (60000), START_BLOCK, STATE_FILE (/var/lib/pactolus/alerts.json), KEEPER_STATUS (keeper.json path),
//             SITE (https://pactolus.fun), EXPLORER (https://elysium.kinetiq.xyz), MIN_GAS (0.05)
//
// Alerts:
//   - a new vault was opened (community vaults need a review before others can deposit)
//   - a single-sided vault moved up with the price (trail), or locked in its proceeds (close)
//   - deposits and withdrawals
//   - the keeper wallet runs low on HYPE, or the keeper stops posting
//   - a two-sided vault has been out of range for a while

import { createPublicClient, http, parseAbi, parseAbiItem, defineChain, formatEther } from "viem";
import { readFileSync, writeFileSync, mkdirSync } from "node:fs";
import { dirname } from "node:path";

const env = process.env;
if (!env.RPC_URL) { console.error("Set RPC_URL (and FACTORIES / LAUNCH_FACTORIES)."); process.exit(1); }
const list = (s) => (s || "").split(",").map((a) => a.trim()).filter(Boolean);
const FACTORIES = list(env.FACTORIES);
const LAUNCH_FACTORIES = list(env.LAUNCH_FACTORIES);
const POLL_MS = Number(env.POLL_MS ?? 60_000);
const STATE_FILE = env.STATE_FILE ?? "/var/lib/pactolus/alerts.json";
const SITE = env.SITE ?? "https://pactolus.fun";
const EXPLORER = env.EXPLORER ?? "https://elysium.kinetiq.xyz";
const MIN_GAS = Number(env.MIN_GAS ?? 0.05);
const OUT_OF_RANGE_MIN = Number(env.OUT_OF_RANGE_MIN ?? 30);
const DRY = !env.TELEGRAM_BOT_TOKEN || !env.TELEGRAM_CHAT_ID;

const chain = defineChain({ id: 99901, name: "Elysium", nativeCurrency: { name: "HYPE", symbol: "HYPE", decimals: 18 },
  rpcUrls: { default: { http: [env.RPC_URL] } }, contracts: { multicall3: { address: "0xcA11bde05977b3631167028862bE2a173976CA11" } } });
const pub = createPublicClient({ chain, transport: http(env.RPC_URL) });

const factoryAbi = parseAbi(["function allVaults() view returns (address[])"]);
const vaultAbi = parseAbi([
  "function symbol() view returns (string)", "function lower() view returns (int24)", "function upper() view returns (int24)",
  "function sqrtPrice() view returns (uint160, int24)", "function decimals() view returns (uint8)",
]);
const EV = {
  created4: parseAbiItem("event VaultCreated(address indexed vault, bytes32 indexed poolId, address indexed creator, int24 lower, int24 upper)"),
  created5: parseAbiItem("event VaultCreated(address indexed vault, bytes32 indexed poolId, address indexed creator, uint8 side, int24 lower, int24 upper, address partner, bool trailing)"),
  created52: parseAbiItem("event VaultCreated(address indexed vault, bytes32 indexed poolId, address indexed creator, uint8 side, int24 lower, int24 upper, address partner, uint8 mode)"),
  deposit: parseAbiItem("event Deposit(address indexed sender, address indexed to, uint256 shares, uint256 amount0, uint256 amount1)"),
  withdraw: parseAbiItem("event Withdraw(address indexed sender, address indexed to, uint256 shares, uint256 amount0, uint256 amount1)"),
  trailed5: parseAbiItem("event Trailed(int24 lower, int24 upper, uint128 liquidity)"),
  trailed52: parseAbiItem("event Trailed(int24 lower, int24 upper, int24 buyLower, int24 buyUpper)"),
  closed: parseAbiItem("event Closed(uint256 amount0, uint256 amount1)"),
};
const MODE = ["stays put", "sells, then locks in", "rises with the price", "grows into a pool"];

const log = (...a) => console.log(new Date().toISOString(), ...a);
const short = (a) => a.slice(0, 6) + "…" + a.slice(-4);
const tx = (h) => `${EXPLORER}/tx/${h}`;
let state = { last: 0, outSince: {}, warned: {} };
try { state = { ...state, ...JSON.parse(readFileSync(STATE_FILE, "utf8")) }; } catch {}
const save = () => { try { mkdirSync(dirname(STATE_FILE), { recursive: true }); writeFileSync(STATE_FILE, JSON.stringify(state)); } catch (e) { log("state:", e.message); } };

async function send(text) {
  if (DRY) { log("[alert]", text.replace(/\n/g, " | ")); return; }
  try {
    const r = await fetch(`https://api.telegram.org/bot${env.TELEGRAM_BOT_TOKEN}/sendMessage`, {
      method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ chat_id: env.TELEGRAM_CHAT_ID, text, disable_web_page_preview: true }),
    });
    if (!r.ok) log("telegram:", r.status, await r.text());
  } catch (e) { log("telegram:", e.message); }
}

const symCache = new Map();
async function sym(v) {
  if (!symCache.has(v)) {
    try { symCache.set(v, await pub.readContract({ address: v, abi: vaultAbi, functionName: "symbol" })); } catch { symCache.set(v, short(v)); }
  }
  return symCache.get(v);
}

/** logs in chunks (the RPC caps ranges) */
async function logs(address, events, from, to) {
  const out = [];
  for (let a = from; a <= to; a += 9_000n) {
    const b = a + 8_999n > to ? to : a + 8_999n;
    out.push(...await pub.getLogs({ address, events, fromBlock: a, toBlock: b }));
  }
  return out;
}

async function tick() {
  const head = await pub.getBlockNumber();
  const from = state.last ? BigInt(state.last) + 1n : (env.START_BLOCK ? BigInt(env.START_BLOCK) : head - 600n);
  if (from > head) return;

  // ---- new vaults
  for (const f of [...FACTORIES, ...LAUNCH_FACTORIES]) {
    for (const l of await logs(f, [EV.created4, EV.created5, EV.created52], from, head)) {
      const a = l.args, s = await sym(a.vault);
      const single = a.side !== undefined;
      const how = !single ? "two-sided, auto-ranging" : a.mode !== undefined ? `single-sided, ${MODE[a.mode] ?? "?"}` : `single-sided${a.trailing ? ", rises with the price" : ""}`;
      await send(`🏛️ New vault: ${s} (${how})\nOpened by ${short(a.creator)}${a.partner && a.partner !== "0x0000000000000000000000000000000000000000" ? ` via partner ${short(a.partner)}` : ""}.\nNeeds review before others can deposit.\n${SITE}/vaults\n${tx(l.transactionHash)}`);
    }
  }

  // ---- activity on every vault
  const vaults = [];
  for (const f of [...FACTORIES, ...LAUNCH_FACTORIES]) {
    try { vaults.push(...await pub.readContract({ address: f, abi: factoryAbi, functionName: "allVaults" })); } catch {}
  }
  if (vaults.length) {
    for (const l of await logs(vaults, [EV.deposit, EV.withdraw, EV.trailed5, EV.trailed52, EV.closed], from, head)) {
      const s = await sym(l.address), a = l.args;
      if (l.eventName === "Deposit") await send(`➕ Deposit into ${s}: ${short(a.to)} got ${fmt(a.shares)} shares.\n${tx(l.transactionHash)}`);
      else if (l.eventName === "Withdraw") await send(`➖ Withdrawal from ${s} by ${short(a.sender)}.\n${tx(l.transactionHash)}`);
      else if (l.eventName === "Trailed") await send(`📈 ${s} moved up with the price: range now ${a.lower} – ${a.upper}${a.buyUpper !== undefined && a.buyUpper > a.buyLower ? `, proceeds at work in ${a.buyLower} – ${a.buyUpper}` : ""}.\n${tx(l.transactionHash)}`);
      else if (l.eventName === "Closed") await send(`🔒 ${s} sold out and locked in its proceeds.\n${tx(l.transactionHash)}`);
    }
  }

  // ---- two-sided vaults out of range for a while
  for (const f of FACTORIES) {
    let vs = [];
    try { vs = await pub.readContract({ address: f, abi: factoryAbi, functionName: "allVaults" }); } catch {}
    if (!vs.length) continue;
    const r = await pub.multicall({ contracts: vs.flatMap((address) => ["lower", "upper", "sqrtPrice"].map((functionName) => ({ address, abi: vaultAbi, functionName }))), allowFailure: true });
    for (let i = 0; i < vs.length; i++) {
      const [lo, up, sp] = r.slice(3 * i, 3 * i + 3);
      if (lo.status !== "success" || up.status !== "success" || sp.status !== "success") continue;
      const t = sp.result[1], out = t < lo.result || t >= up.result, v = vs[i];
      if (!out) { delete state.outSince[v]; state.warned[v + ":out"] = false; continue; }
      state.outSince[v] ??= Date.now();
      if (Date.now() - state.outSince[v] > OUT_OF_RANGE_MIN * 60_000 && !state.warned[v + ":out"]) {
        state.warned[v + ":out"] = true;
        await send(`⚠️ ${await sym(v)} has been out of range for over ${OUT_OF_RANGE_MIN} min (tick ${t}, range ${lo.result} – ${up.result}). The keeper re-centres as the anchor catches up.`);
      }
    }
  }

  // ---- keeper health
  if (env.KEEPER) {
    const bal = Number(formatEther(await pub.getBalance({ address: env.KEEPER })));
    if (bal < MIN_GAS && !state.warned.gas) { state.warned.gas = true; await send(`⛽ Keeper ${short(env.KEEPER)} is low on gas: ${bal.toFixed(4)} HYPE. Top it up.`); }
    if (bal >= MIN_GAS * 2) state.warned.gas = false;
  }
  if (env.KEEPER_STATUS) {
    try {
      const k = JSON.parse(readFileSync(env.KEEPER_STATUS, "utf8"));
      const stale = Date.now() / 1000 - k.updated > 600;
      if (stale && !state.warned.keeper) { state.warned.keeper = true; await send(`🛑 The keeper hasn't reported for over 10 minutes. Check pactolus-keeper on the server.`); }
      if (!stale) state.warned.keeper = false;
    } catch {}
  }

  state.last = Number(head);
  save();
}

const fmt = (x) => { const n = Number(x) / 1e18; return n >= 1000 ? n.toLocaleString("en-US", { maximumFractionDigits: 0 }) : n.toPrecision(4); };

async function loop() {
  try { await tick(); } catch (e) { log("tick:", e.shortMessage ?? e.message); }
  setTimeout(loop, POLL_MS);
}

log(`pactolus alerts${DRY ? " (dry run: printing only)" : ""} · factories ${FACTORIES.join(", ") || "-"} · launch ${LAUNCH_FACTORIES.join(", ") || "-"}`);
loop();
