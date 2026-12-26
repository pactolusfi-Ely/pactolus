// A pretend account. It answers like Hyperliquid's API does and fills orders against a book it is given: the live testnet's
// in a dry run, an invented one in the tests. It has no idea of margin or liquidation.

import { ceilDiv, e8, min, usd, wire, worth } from "./rules.js";
import { fromText, toText, writeSafely } from "./store.js";
import { existsSync, readFileSync } from "node:fs";

const HOUR = 3_600_000;
export class PaperAccount {
  /** market(): { coin, asset, mark, oracle, funding, szDecimals, bids, asks }, prices and sizes in e8 */
  constructor({ file = null, now = Date.now } = {}) {
    this.file = file; this.now = now;
    this.s = file && existsSync(file) ? fromText(readFileSync(file, "utf8")) : { orders: {}, fills: [], funding: [], pos: {}, lev: {}, oid: 1, hour: Math.floor(now() / HOUR) };
  }
  save() { if (this.file) writeSafely(this.file, toText(this.s)); }
  size(coin) { return this.s.pos[coin]?.sz ?? 0n; }

  act(action, m) {
    const ok = (response) => ({ status: "ok", response });
    if (action.type === "updateLeverage") { this.s.lev[m.coin] = { type: action.isCross ? "cross" : "isolated", value: action.leverage }; this.save(); return ok({ type: "default" }); }
    if (action.type !== "order") return { status: "err", response: "unknown action" };
    const status = this.order(action.orders[0], m); this.save();
    return ok({ type: "order", data: { statuses: [status] } });
  }
  order(o, m) {
    const px = e8(o.p), sz = e8(o.s), oid = this.s.oid++, held = this.size(m.coin), time = this.now();
    const done = (status, left, answer) => { this.s.orders[o.c] = { order: { coin: m.coin, side: o.b ? "B" : "A", limitPx: o.p, sz: wire(left), oid, timestamp: time, reduceOnly: o.r, origSz: o.s, tif: "Ioc", cloid: o.c }, status, statusTimestamp: time }; return answer; };
    if (this.s.orders[o.c]) return { error: "Duplicate cloid" };
    if (!o.r && worth(sz, px) < 10_000_000n) return done("minTradeNtlRejected", sz, { error: "Order must have minimum value of $10." });
    if (o.r && (o.b || held <= 0n)) return done("reduceOnlyRejected", sz, { error: "Reduce only order would increase position." });
    let left = o.r ? min(sz, held) : sz; const wanted = left; let value = 0n;
    for (const [p, have] of o.b ? m.asks : m.bids) {
      if (left === 0n || (o.b ? p > px : p < px)) break;
      const n = min(left, have), v = worth(n, p, true); left -= n; value += n * p;
      this.s.fills.push({ coin: m.coin, px: wire(p), sz: wire(n), side: o.b ? "B" : "A", time, oid, cloid: o.c, fee: wire(ceilDiv(v * 45n, 100_000n), 6), feeToken: "USDC", tid: this.s.fills.length + 1 });
    }
    const filled = wanted - left;
    if (filled === 0n) return done("iocCancelRejected", sz, { error: "Order could not immediately match against any resting orders." });
    this.s.pos[m.coin] = { sz: o.b ? held + filled : held - filled };
    return done("filled", sz - filled, { filled: { totalSz: wire(filled), avgPx: wire(value / filled), oid } });
  }
  /** Once an hour like the real one, with the live rate. */
  fund(m) {
    const hour = Math.floor(this.now() / HOUR), sz = this.size(m.coin);
    if (hour <= this.s.hour) return;
    this.s.hour = hour;
    if (sz > 0n && m.funding) {
      const rate = e8(m.funding, { signed: true, up: true }), pay = (worth(sz, m.oracle) * rate) / 100_000_000n;
      this.s.funding.push({ time: hour * HOUR, delta: { type: "funding", coin: m.coin, usdc: wire(-pay, 6), szi: wire(sz), fundingRate: m.funding } });
    }
    this.save();
  }
  info(q, m) {
    switch (q.type) {
      case "clearinghouseState": return { time: this.now(), assetPositions: Object.entries(this.s.pos).filter(([, p]) => p.sz !== 0n).map(([coin, p]) => ({ type: "oneWay", position: { coin, szi: wire(p.sz), leverage: this.s.lev[coin] } })) };
      case "activeAssetData": return { user: q.user, coin: q.coin, leverage: this.s.lev[q.coin] ?? { type: "isolated", value: 10 }, markPx: m ? wire(m.mark) : undefined };
      case "orderStatus": { const o = this.s.orders[q.oid]; return o ? { status: "order", order: o } : { status: "unknownOid" }; }
      case "userFillsByTime": return this.s.fills.filter((f) => f.time >= q.startTime);
      case "userFunding": return this.s.funding.filter((f) => f.time >= q.startTime);
      default: throw new Error(`paper account: unknown question ${q.type}`);
    }
  }
}

const levels = (l) => l.map((x) => [e8(x.px), e8(x.sz)]);
/** The live book and prices of one coin, checked. */
export function readMarket([meta, ctxs], book, coin) {
  const asset = meta.universe.findIndex((x) => x.name === coin), u = meta.universe[asset], c = ctxs[asset];
  if (!u || u.isDelisted || !c || book.coin !== coin) throw new Error(`${coin} is not on this exchange`);
  if (!Number.isInteger(u.szDecimals) || u.szDecimals < 0 || u.szDecimals > 5) throw new Error("size decimals look wrong");
  const [bids, asks] = book.levels.map(levels);
  return { coin, asset, szDecimals: u.szDecimals, mark: e8(c.markPx), oracle: e8(c.oraclePx), funding: c.funding, bids, asks, bid: bids[0]?.[0] ?? 0n, ask: asks[0]?.[0] ?? 0n, time: book.time };
}

/** Dry run: prices are read live from the testnet, everything else happens on the pretend account. Holds no key and signs nothing. */
export class PaperClient {
  constructor(reader, account) { this.reader = reader; this.account = account; this.market = null; }
  async info(q) {
    if (!["metaAndAssetCtxs", "l2Book"].includes(q.type)) return this.account.info(q, this.market);
    const a = await this.reader.info(q);
    if (q.type === "metaAndAssetCtxs") this.ctxs = a;
    else { this.market = readMarket(this.ctxs, a, q.coin); this.account.fund(this.market); }
    return a;
  }
  async act(action) {
    if (!this.market) throw new Error("no prices yet");
    return this.account.act(action, this.market);
  }
}
