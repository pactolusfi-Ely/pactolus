// A fake exchange on this machine. It checks signatures, nonces and expiry like the real one should, and can misbehave on order.
import { createServer } from "node:http";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { recoverTypedDataAddress, serializeSignature } from "viem";
import { generatePrivateKey } from "viem/accounts";
import { Client } from "../exchange.js";
import { Engine } from "../engine.js";
import { Arrivals } from "../road.js";
import { PaperAccount } from "../paper.js";
import { e8, readConfig, usd, wire, worth } from "../rules.js";
import { accountOf, actionHash, typedAgent } from "../sign.js";
import { Store } from "../store.js";

export const USER = `0x${"ab".repeat(20)}`;
export const config = (more = {}) => readConfig({ exchange: "https://api.hyperliquid-testnet.xyz", market: "HYPE", slippageBps: 50, closeSlippageBps: 100, maxOracleGapBps: 200, maxFeesInLongUsd: "100", tickSeconds: 5, users: [{ id: "t", address: USER, depositUsd: "1500", assumedYearlyPct: "60" }], ...more });

export class Crash extends Error { crash = true; }

export async function world({ cfg = config(), account = accountOf(generatePrivateKey()) } = {}) {
  const w = { t: 1_800_000_000_000, orders: 0, acts: [], fault: null, market: { mark: "50", oracle: "50", bids: [["49.99", "100"]], asks: [["50.01", "100"]], szDecimals: 2, funding: "0.0000125" }, statusUnknown: 0, noFills: 0, agent: account.address.toLowerCase(), table: { id: 10, max: 10, tiers: null } };
  const now = () => w.t, paper = new PaperAccount({ now }); w.paper = paper;
  /** More accounts than the one of USER: w.join(address, agent), w.fund(address, dollars). */
  w.people = new Map([[USER, { paper, get credits() { return w.credits; } }]]); w.agents = new Map();
  w.join = (address, agent) => { w.people.set(address, { paper: new PaperAccount({ now }), credits: [] }); if (agent) w.agents.set(agent, address); };
  const m = () => ({ coin: "HYPE", asset: 1, tiers: w.table.tiers?.map((t) => ({ from: usd(t.lowerBound), max: t.maxLeverage })) ?? [{ from: 0n, max: w.table.max }], szDecimals: w.market.szDecimals, mark: e8(w.market.mark), oracle: e8(w.market.oracle), funding: w.market.funding, bids: w.market.bids.map((x) => x.map((y) => e8(y))), asks: w.market.asks.map((x) => x.map((y) => e8(y))) });
  w.marketNow = m;
  const nonces = new Set();
  async function exchange(b) {
    const signature = serializeSignature({ r: b.signature.r, s: b.signature.s, v: BigInt(b.signature.v) });
    const who = (await recoverTypedDataAddress({ ...typedAgent(actionHash(b.action, b.nonce, b.expiresAfter, b.vaultAddress)), signature })).toLowerCase();
    if (who !== w.agent) return { status: "err", response: `User or API Wallet ${who} does not exist.` };
    if (nonces.has(b.nonce)) return { status: "err", response: "duplicate nonce" };
    nonces.add(b.nonce);
    if (b.expiresAfter < w.t) return { status: "err", response: "expired" };
    w.acts.push(b.action); if (b.action.type === "order") w.orders += 1;
    return paper.act(b.action, m());
  }
  const level = (l) => l.map(([px, sz]) => ({ px, sz, n: 1 }));
  function info(q) {
    const other = w.other?.(q); if (other !== undefined) return other;
    if (q.type === "metaAndAssetCtxs") return [{ universe: [{ name: "X", szDecimals: 0 }, { name: "HYPE", szDecimals: w.market.szDecimals, maxLeverage: w.table.max, marginTableId: w.table.id }], marginTables: w.table.tiers ? [[w.table.id, { marginTiers: w.table.tiers }]] : [] }, [{}, { markPx: w.market.mark, oraclePx: w.market.oracle, funding: w.market.funding }]];
    if (q.type === "l2Book") for (const p of w.people.values()) p.paper.check(m());
    if (q.type === "l2Book") return { coin: q.coin, time: w.t, levels: [level(w.market.bids), level(w.market.asks)] };
    if (q.type === "userRole") return q.user === w.agent ? { role: "agent", data: { user: USER } } : w.agents.has(q.user) ? { role: "agent", data: { user: w.agents.get(q.user) } } : { role: "missing" };
    const who = w.people.get(q.user); if (!who) return {};
    if (q.type === "userNonFundingLedgerUpdates") return who.credits.filter((c) => c.time >= q.startTime);
    if (q.type === "orderStatus" && w.statusUnknown > 0) { w.statusUnknown -= 1; return { status: "unknownOid" }; }
    if (q.type === "userFillsByTime" && w.noFills > 0) { w.noFills -= 1; return []; }
    const a = who.paper.info(q, m()); return q.type === "clearinghouseState" ? { ...a, withdrawable: w.withdrawable(q.user) } : a;
  }
  /** Free money on the account: what came over the road, and what trading made of it, less what is in the long. */
  w.withdrawable = (user = USER) => {
    const { paper, credits } = w.people.get(user), p = paper.s.pos.HYPE ?? {}; let n = credits.reduce((x, c) => x + (c.delta.type === "send" ? usd(c.delta.amount) : 0n), 0n) - (p.raw ?? 0n);
    for (const f of paper.s.fills) { const v = worth(e8(f.sz), e8(f.px), f.side === "B"); n += (f.side === "B" ? -v : v) - usd(f.fee); }
    for (const f of paper.s.funding) n += usd(f.delta.usdc, { signed: true }); return wire(n > 0n ? n : 0n, 6);
  };
  const server = createServer(async (req, res) => {
    let text = ""; for await (const c of req) text += c;
    const b = JSON.parse(text); if (w.lag && await w.lag(b, res)) return;
    if (w.down) return res.writeHead(502).end();
    if (req.url === "/info") return res.end(JSON.stringify(info(b)));
    const f = b.action.type === "order" ? w.fault : null; if (f) w.fault = null;
    if (f === "lost") return req.socket.destroy();                       // never arrives
    if (f?.reply) return res.end(JSON.stringify(f.reply));
    if (f === "late") { w.late = b; return req.socket.destroy(); }       // still on its way
    const a = await exchange(b);
    if (f === "filled-no-answer") return req.socket.destroy();
    if (f === "filled-502") return res.writeHead(502).end();
    if (f === "filled-silent") return;                                   // until the client gives up
    res.end(JSON.stringify(a));
  });
  await new Promise((ok) => server.listen(0, "127.0.0.1", ok));
  // The road as HyperEVM shows it, and Hyperliquid's record of what came in. w.trip: a push, w.credit: the deposit that belongs to it.
  w.trips = []; w.credits = []; let hashes = 0;
  w.trip = (amount) => { w.trips.push([usd(amount), BigInt(Math.floor(w.t / 1000))]); };
  w.credit = (amount, more = {}, time = w.t, list = w.credits) => { list.push({ time, hash: `0x${(hashes += 1).toString(16).padStart(64, "0")}`, delta: { type: "send", user: "0x0b80659a4076e9e93c7dbe0f10675a16a3e5c206", destination: USER, sourceDex: "spot", destinationDex: "", token: "USDC", amount, ...more } }); };
  w.fund = (address, amount) => w.credit(amount, { destination: address }, w.t, w.people.get(address).credits);
  const evm = { there: async () => true, read: async (_, name, [i] = []) => { if (w.blind) throw new Error("HyperEVM is down"); return name === "tripCount" ? BigInt(w.trips.length) : w.trips[Number(i)]; } };
  w.arrivals = (more = {}) => new Arrivals({ hyper: evm, api: new Client({ url: w.url, account, local: true, timeoutMs: 300 }), account: USER, now, ...more });
  const dir = mkdtempSync(join(tmpdir(), "feelongs-")), url = `http://127.0.0.1:${server.address().port}`;
  w.deliverLate = () => exchange(w.late);
  w.store = new Store(dir, "x"); w.dir = dir; w.cfg = cfg; w.url = url;
  // A new engine is a restart: only the files stay
  // addFees here means: that much came over the road
  const real = (e) => { if (e.mode !== "dry") e.addFees = async (amount) => { await e.begin(); w.trip(amount); w.credit(amount); }; return e; };
  w.start = (more = {}) => real(new Engine({ arrivals: w.arrivals(), store: new Store(dir, "x"), client: new Client({ url, account, local: true, timeoutMs: 300 }), cfg, user: cfg.users[0], mode: "testnet", now, sleep: async () => { w.t += 400; }, ...more }));
  w.price = (p, spread = 0.0002) => { const n = Number(p); Object.assign(w.market, { mark: p, oracle: p, bids: [[wire(e8((n * (1 - spread)).toFixed(3))), "100"]], asks: [[wire(e8((n * (1 + spread)).toFixed(3))), "100"]] }); };
  w.end = () => { server.closeAllConnections(); server.close(); rmSync(dir, { recursive: true, force: true }); };
  w.held = () => wire(paper.size("HYPE"));
  return w;
}
