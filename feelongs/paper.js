// A pretend account. It answers like Hyperliquid's API does and fills orders against a book it is given: the live testnet's
// in a dry run, an invented one in the tests. Margin and liquidation are simulated at the mark price each time it is asked, so only roughly: what happens between two
// looks is not seen. It never runs out of money. A short is a size below zero, with what it was sold for as its cost.

import { ceilDiv, e8, liquidationPrice, maintenance, max, min, shortLiquidationPrice, usd, wire, worth } from "./rules.js";
import { fromText, toText, writeSafely } from "./store.js";
import { existsSync, readFileSync } from "node:fs";

const HOUR = 3_600_000;
export class PaperAccount {
  /** market(): { coin, asset, mark, oracle, funding, szDecimals, bids, asks }, prices and sizes in e8 */
  constructor({ file = null, now = Date.now } = {}) {
    this.file = file; this.now = now;
    this.s = file && existsSync(file) ? fromText(readFileSync(file, "utf8")) : { orders: {}, fills: [], funding: [], pos: {}, lev: {}, oid: 1, hour: Math.floor(now() / HOUR) };
    for (const [coin, p] of Object.entries(this.s.pos)) if (p.raw === undefined) this.upgrade(coin, p);
  }
  /** A file from before there was leverage: all of it 1x, so the margin is what was paid. Average entry from its fills. */
  upgrade(coin, p) {
    let sz = 0n, cost = 0n, fees = 0n;
    for (const f of this.s.fills.filter((x) => x.coin === coin)) { const n = e8(f.sz); if (f.side === "B") { sz += n; cost += worth(n, e8(f.px), true); fees += usd(f.fee); } else { cost -= (cost * n) / sz; fees -= (fees * n) / sz; sz -= n; } }
    p.cost = cost; p.raw = -fees;
  }
  save() { if (this.file) writeSafely(this.file, toText(this.s)); }
  leverage(coin) { return this.s.lev[coin] ?? { type: "isolated", value: 10 }; }
  size(coin) { return this.s.pos[coin]?.sz ?? 0n; }

  act(action, m) {
    const ok = (response) => ({ status: "ok", response });
    if (action.type === "updateLeverage") {
      if (action.leverage > m.tiers[0].max) return { status: "err", response: "Invalid leverage value" };
      if (this.size(m.coin) !== 0n) return { status: "err", response: "Cannot change leverage of an open position" }; this.s.lev[m.coin] = { type: action.isCross ? "cross" : "isolated", value: action.leverage }; this.save(); return ok({ type: "default" }); }
    if (action.type !== "order") return { status: "err", response: "unknown action" };
    const status = this.order(action.orders[0], m); this.save();
    return ok({ type: "order", data: { statuses: [status] } });
  }
  order(o, m) {
    const px = e8(o.p), sz = e8(o.s), oid = this.s.oid++, held = this.size(m.coin), time = this.now();
    const done = (status, left, answer) => { this.s.orders[o.c] = { order: { coin: m.coin, side: o.b ? "B" : "A", limitPx: o.p, sz: wire(left), oid, timestamp: time, reduceOnly: o.r, origSz: o.s, tif: "Ioc", cloid: o.c }, status, statusTimestamp: time }; return answer; };
    if (this.s.orders[o.c]) return { error: "Duplicate cloid" };
    if (!o.r && worth(sz, px) < 10_000_000n) return done("minTradeNtlRejected", sz, { error: "Order must have minimum value of $10." });
    if (o.r && (o.b ? held >= 0n : held <= 0n)) return done("reduceOnlyRejected", sz, { error: "Reduce only order would increase position." });
    let left = o.r ? min(sz, held < 0n ? -held : held) : sz; const wanted = left; let value = 0n;
    for (const [p, have] of o.b ? m.asks : m.bids) {
      if (left === 0n || (o.b ? p > px : p < px)) break;
      const n = min(left, have), v = worth(n, p, true); left -= n; value += n * p;
      this.s.fills.push({ coin: m.coin, px: wire(p), sz: wire(n), side: o.b ? "B" : "A", time, oid, cloid: o.c, fee: wire(ceilDiv(v * 45n, 100_000n), 6), feeToken: "USDC", tid: this.s.fills.length + 1 });
    }
    const filled = wanted - left;
    if (filled === 0n) return done("iocCancelRejected", sz, { error: "Order could not immediately match against any resting orders." });
    this.move(m, o.b, filled, value);
    return done("filled", sz - filled, { filled: { totalSz: wire(filled), avgPx: wire(value / filled), oid } });
  }
  /** The margin follows the mark price, as seen on the testnet: 1/leverage of the size at the mark, and the fee comes out of it. */
  move(m, buy, filled, value) {
    const p = (this.s.pos[m.coin] ??= { sz: 0n, cost: 0n, raw: 0n }), paid = ceilDiv(value, 10_000_000_000n), fee = ceilDiv(paid * 45n, 100_000n);
    p.cost ??= 0n; p.raw ??= 0n;
    if (buy ? p.sz < 0n : p.sz > 0n) {                          // against what is there: one position for each coin
      const size = p.sz < 0n ? -p.sz : p.sz, n = min(size, filled); p.cost -= (p.cost * n) / size; p.raw -= (p.raw * n) / size; p.sz += buy ? n : -n;
      if (filled > n) this.move(m, buy, filled - n, (value * (filled - n)) / filled);
    } else if (!buy) { const at = worth(filled, m.mark, true), lev = BigInt(this.leverage(m.coin).value); p.sz -= filled; p.cost += value / 10_000_000_000n; p.raw += at / lev + at - fee; }
    else { const at = worth(filled, m.mark), lev = BigInt(this.leverage(m.coin).value); p.sz += filled; p.cost += paid; p.raw += at / lev - at - fee; }
  }
  /** Liquidates when the mark price says so: first against the book, and what does not sell there the liquidator takes with all margin. */
  check(m) {
    const p = this.s.pos[m.coin]; if (!p || !p.sz || !p.raw) return;
    if (p.sz < 0n) return this.checkShort(m, p);
    const value = worth(p.sz, m.mark), equity = p.raw + value, least = maintenance(value, m.tiers);
    if (equity >= least) return;
    const oid = this.s.oid++, time = this.now(), broke = ceilDiv(-p.raw * 10_000_000_000n, p.sz);
    const add = (n, px, method) => this.s.fills.push({ coin: m.coin, px: wire(px), sz: wire(n), side: "A", time, oid, fee: method === "market" ? wire(ceilDiv(worth(n, px, true) * 45n, 100_000n), 6) : "0.0", feeToken: "USDC", tid: this.s.fills.length + 1, liquidation: { markPx: wire(m.mark), method } });
    if (equity * 3n >= least * 2n) for (const [px, have] of m.bids) { if (p.sz === 0n || px < broke) break; const n = min(p.sz, have); add(n, px, "market"); this.move(m, false, n, n * px); }
    if (p.sz > 0n) { add(p.sz, m.mark, "backstop"); this.move(m, false, p.sz, p.sz * m.mark); }
    this.save();
  }
  checkShort(m, p) {
    const value = worth(-p.sz, m.mark, true), equity = p.raw - value, least = maintenance(value, m.tiers);
    if (equity >= least) return;
    const oid = this.s.oid++, time = this.now(), broke = max(p.raw, 0n) * 10_000_000_000n / -p.sz;
    const add = (n, px, method) => this.s.fills.push({ coin: m.coin, px: wire(px), sz: wire(n), side: "B", time, oid, fee: method === "market" ? wire(ceilDiv(worth(n, px, true) * 45n, 100_000n), 6) : "0.0", feeToken: "USDC", tid: this.s.fills.length + 1, liquidation: { markPx: wire(m.mark), method } });
    if (equity * 3n >= least * 2n) for (const [px, have] of m.asks) { if (p.sz === 0n || px > broke) break; const n = min(-p.sz, have); add(n, px, "market"); this.move(m, true, n, n * px); }
    if (p.sz < 0n) { add(-p.sz, m.mark, "backstop"); this.move(m, true, -p.sz, -p.sz * m.mark); }
    this.save();
  }
  /** Once an hour like the real one, with the live rate. */
  fund(m) {
    const hour = Math.floor(this.now() / HOUR), sz = this.size(m.coin);
    if (hour <= this.s.hour) return;
    this.s.hour = hour;
    if (sz && m.funding) {
      const rate = e8(m.funding, { signed: true, up: true }), pay = (worth(sz, m.oracle) * rate) / 100_000_000n;
      const p = this.s.pos[m.coin]; if (p.raw !== undefined) p.raw -= pay;
      this.s.funding.push({ time: hour * HOUR, delta: { type: "funding", coin: m.coin, usdc: wire(-pay, 6), szi: wire(sz), fundingRate: m.funding } });
    }
    this.save();
  }
  info(q, m) {
    switch (q.type) {
      case "clearinghouseState": return { time: this.now(), assetPositions: Object.entries(this.s.pos).filter(([, p]) => p.sz !== 0n).map(([coin, p]) => ({ type: "oneWay", position: { coin, szi: wire(p.sz), leverage: { ...this.leverage(coin), rawUsd: wire(p.raw ?? 0n, 6) }, liquidationPx: m?.coin !== coin ? null : p.sz < 0n ? wire(shortLiquidationPrice(-p.sz, p.raw, m.tiers)) : p.raw < 0n ? wire(liquidationPrice(p.sz, p.raw, m.tiers)) : null } })) };
      case "activeAssetData": return { user: q.user, coin: q.coin, leverage: this.leverage(q.coin), markPx: m ? wire(m.mark) : undefined };
      case "orderStatus": { const o = this.s.orders[q.oid]; return o ? { status: "order", order: o } : { status: "unknownOid" }; }
      case "userFillsByTime": return this.s.fills.filter((f) => f.time >= q.startTime).map((f) => (f.liquidation ? { ...f, liquidation: { ...f.liquidation, liquidatedUser: q.user } } : f));
      case "userFunding": return this.s.funding.filter((f) => f.time >= q.startTime);
      default: throw new Error(`paper account: unknown question ${q.type}`);
    }
  }
}

/** The leverage limits by size. Tables under 50 have one tier, with that number as its limit (docs: trading/margin-tiers). */
function tiersOf(meta, u) {
  const table = meta.marginTables?.find(([id]) => id === u.marginTableId)?.[1]?.marginTiers ?? (u.marginTableId < 50 ? [{ lowerBound: "0", maxLeverage: u.marginTableId }] : []);
  const tiers = table.map((t) => ({ from: usd(t.lowerBound), max: t.maxLeverage }));
  if (!tiers.length || tiers[0].from !== 0n || tiers[0].max !== u.maxLeverage || tiers.some((t, i) => !Number.isInteger(t.max) || t.max < 1 || (i && (t.from <= tiers[i - 1].from || t.max >= tiers[i - 1].max)))) throw new Error("the exchange's leverage limits look wrong");
  return tiers;
}
const levels = (l) => l.map((x) => [e8(x.px), e8(x.sz)]);
/** The live book and prices of one coin, checked. */
export function readMarket([meta, ctxs], book, coin) {
  const asset = meta.universe.findIndex((x) => x.name === coin), u = meta.universe[asset], c = ctxs[asset];
  if (!u || u.isDelisted || !c || book.coin !== coin) throw new Error(`${coin} is not on this exchange`);
  if (!Number.isInteger(u.szDecimals) || u.szDecimals < 0 || u.szDecimals > 5) throw new Error("size decimals look wrong");
  const [bids, asks] = book.levels.map(levels);
  return { coin, asset, tiers: tiersOf(meta, u), szDecimals: u.szDecimals, mark: e8(c.markPx), oracle: e8(c.oraclePx), funding: c.funding, bids, asks, bid: bids[0]?.[0] ?? 0n, ask: asks[0]?.[0] ?? 0n, time: book.time };
}

/** Dry run: prices are read live from the testnet, everything else happens on the pretend account. Holds no key and signs nothing. */
export class PaperClient {
  constructor(reader, account) { this.reader = reader; this.account = account; this.market = null; }
  async info(q) {
    if (!["metaAndAssetCtxs", "l2Book"].includes(q.type)) return this.account.info(q, this.market);
    const a = await this.reader.info(q);
    if (q.type === "metaAndAssetCtxs") this.ctxs = a;
    else { this.market = readMarket(this.ctxs, a, q.coin); this.account.fund(this.market); this.account.check(this.market); }
    return a;
  }
  async act(action) {
    if (!this.market) throw new Error("no prices yet");
    return this.account.act(action, this.market);
  }
}
