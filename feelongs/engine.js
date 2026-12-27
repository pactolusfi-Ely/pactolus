// One user's fee-funded long or short. `short` says which, it is fixed, and a short has a ledger of another kind, which a bot for longs only
// refuses. "buy" is the order that opens or adds: for a short that is a sale. Sizes here are above zero in both directions, so a position in
// the other direction shows as one below zero, and is never touched.
// Every look at it (`tick`) loads the ledger, settles what is open, compares with the exchange, and then does at most one thing: close a
// part or add margin by the owner's rules, open or add with unspent fees, or go on closing.
//
// How it never buys twice: the order, with a random id of its own (cloid), is written to disk BEFORE it is sent, and it is sent once.
// While it stands there nothing else is ordered. What the exchange replies is only used as a text for people. What counts is
// asked afterwards with that id: the order's status and its fills. An order the exchange has never heard of is only given up
// once its own expiry (expiresAfter) is long past on the exchange's clock, because then it can no longer arrive.

import { randomBytes } from "node:crypto";
import { setTimeout as pauseFor } from "node:timers/promises";
import { DEFAULT_LEVERAGE, LIMITS, RULES, accrue, book, buyLimit, ceilDiv, checkLeverage, dollars, e8, fallBps, liquidationPrice, max, maxLeverage, min, needed, pct, planBuy, planClose, planShort, riseBps, risk, roundPrice, sellLimit, shortLiquidationPrice, usd, wire, worth } from "./rules.js";
import { readMarket } from "./paper.js";

export const TIMES = { expires: 15_000, dead: 30_000, polls: 5, pollMs: 400, funding: 300_000, lateFills: 120_000, takeAgain: 60_000, backoff: 15_000, backoffMax: 600_000 };
const FAILS = 5, KEEP = 200;
const NOT_YET = /those fees have to wait|the price is not low enough|the trend is not up|resting after a sale|the average is not ready|the price is not high enough|the trend is not down|resting after a purchase/;

export const fresh = ({ mode, user, address, market }) => ({
  version: 1, mode, user, address, market, earned: 0n, added: 0n, carry: 0n, seen: null, spent: 0n,
  arrived: 0n, road: null, tripsSeen: 0, awaiting: [], credits: [], hole: 0n, nextTake: 0,
  leverage: DEFAULT_LEVERAGE, margin: 0n, openedAt: null, liqSeen: [], liquidated: null,
  size: 0n, cost: 0n, buyFees: 0n, funding: 0n, fundingFrom: null, fundingAt: 0, realised: 0n, sold: 0n,
  pending: null, closing: false, halted: null, mismatch: 0, nonce: 0, fails: 0, nextTry: 0, trades: [], note: "", closed: "", lost: false, box: null, closesSeen: 0, problem: null, view: null,
});
/** Its mode is one that no bot for longs knows: such a bot stops at this ledger instead of reading it the wrong way round. */
export const SHORT_MODE = "elysium-short";
export const freshShort = (want) => ({ ...fresh({ ...want, mode: SHORT_MODE }), side: "short" });
/** A ledger from before there was leverage: everything in it was 1x, so the fees in the long are what it cost. */
export function upgrade(s) {
  if (s.arrived === undefined) {                               // from before real fees: what was bought stays paid for, and pretend fees that are left buy nothing real
    s = { ...s, arrived: 0n, road: null, tripsSeen: 0, awaiting: [], credits: [] };
    if (s.mode !== "dry") Object.assign(s, { arrived: s.spent, earned: 0n, added: 0n, carry: 0n });
  }
  if (s.hole === undefined) s = { ...s, hole: 0n, nextTake: 0 };
  if (s.margin !== undefined) return s;
  const last = s.trades.findLastIndex((t) => t.kind === "close");
  return { ...s, leverage: DEFAULT_LEVERAGE, margin: s.cost, liqSeen: [], liquidated: null, openedAt: s.size > 0n ? s.trades[last + 1]?.time ?? s.pending?.created ?? null : null };
}
/** earned and added: pretend fees, only in the dry run. arrived: USDC that came over the road and stands on Hyperliquid. */
export const feesOf = (s) => s.earned + s.added + s.arrived;
export const unspentOf = (s) => feesOf(s) - s.spent;
const short = (x) => String(x?.message ?? x).replace(/0x[0-9a-fA-F]{64,}/g, "[hidden]").replace(/\s+/g, " ").slice(0, 200);

export class Engine {
  /** percent: the part of all fees that this coin of a basket gets.
   *  client: Client (testnet), ElysiumClient (elysium: through the user's contract) or PaperClient (dry run). `hook` is only for the tests: it can stop the program at a named place. */
  constructor({ store, client, arrivals = null, cfg, user, mode, short = false, percent = 100, speed = 1n, looks = 48, now = Date.now, sleep = pauseFor, hook = () => {}, log = () => {} }) {
    if (!["dry", "testnet", "elysium"].includes(mode)) throw new Error("mode must be dry, testnet or elysium");
    if (short && (mode !== "elysium" || client.short !== true)) throw new Error("A short needs a ShortBox on Elysium's testnet.");
    if (speed < 1n || speed > LIMITS.maxSpeed) throw new Error(`speed must be from 1 to ${LIMITS.maxSpeed}`);
    if (mode !== "dry" && !user.address) throw new Error("Put the address of your testnet account into the config first.");
    if (mode !== "dry" && !arrivals) throw new Error("Real orders need the road: only money that arrived counts.");
    Object.assign(this, { store, client, arrivals, cfg, user, mode, short, percent, speed, looks, now, sleep, hook, log }); this.approved = false; this.word = short ? "short" : "long";
  }

  load() {
    const want = { mode: this.short ? SHORT_MODE : this.mode, user: this.user.id, address: this.mode === "dry" ? "" : this.user.address, market: this.cfg.market }, had = this.store.load(), s = had ? upgrade(had) : this.short ? freshShort(want) : fresh(want);
    if (s.mode !== want.mode || s.user !== want.user || (s.side === "short") !== this.short) throw new Error("This ledger belongs to another user or mode.");
    if (s.address !== want.address || s.market !== want.market) {
      if (s.size || s.pending || s.closing) throw new Error(`This ledger has an open ${s.market} ${this.word}. Close it before changing the market or the account.`);
      Object.assign(s, { address: want.address, market: want.market, view: null, leverage: DEFAULT_LEVERAGE, ...(s.address !== want.address ? { arrived: s.spent, road: null, awaiting: [] } : {}) });   // money on another account is not here; the risk of a leverage is another one on another market
    }
    return s;
  }
  part(amount) { return (amount * BigInt(this.percent)) / 100n; }
  who() { return this.mode === "dry" ? "0x0000000000000000000000000000000000000000" : this.user.address; }
  info(type, more = {}) { return this.client.info({ type, user: this.who(), ...more }); }

  addFees(text) {
    if (this.mode !== "dry") throw new Error("Pretend fees are for the dry run only. Here only USDC counts that arrived on Hyperliquid over the road.");
    const amount = usd(text);
    if (amount <= 0n || amount > 10_000n * 1_000_000n) throw new Error("Add between $0.01 and $10,000 of pretend fees.");
    return this.store.locked(() => { const s = this.load(), part = this.part(amount); s.added += part; s.note = `${dollars(part)} of pretend fees added.`; this.refresh(s); this.store.save(s); return s; });
  }
  resume() {
    return this.store.locked(() => {
      const s = this.load();
      if (s.closing || this.store.closeAsked) throw new Error("It is still closing. Try again when that is done.");
      Object.assign(s, { halted: null, mismatch: 0, fails: 0, nextTry: 0, closed: "", liquidated: null, note: "Running again." });
      this.store.save(s); this.store.resume(); return s;
    });
  }

  /** Without `confirmed` nothing changes and the risk comes back. Only while no long is open: that keeps every number of a long simple. */
  setLeverage(lev, confirmed = false) {
    return this.store.locked(async () => {
      const s = this.load();
      if (s.size || s.pending || s.closing || this.store.closeAsked) throw new Error(`Leverage can only be changed while no ${this.word} is open. Close it first.`);
      const m = this.m = await this.market(s.market); checkLeverage(m, lev);
      const r = risk(m, lev, this.short);
      if (this.mode === "elysium") throw new Error(`${r.text} Only you can set it, in your contract: setLeverage(${lev}), see the README.`);
      const done = lev === 1 || confirmed === true;
      if (done) { s.leverage = lev; s.fails = 0; s.nextTry = 0; s.note = `Leverage is ${lev}x now.`; this.refresh(s); this.store.save(s); }
      return { done, leverage: lev, text: r.text };
    });
  }

  /** Puts every new push of the road on file, and counts it once its credit stands on Hyperliquid. All of it is one save: a crash
   *  before that only means doing it again, and what is on file is never looked at twice. */
  async arrive(s) {
    if (this.arrivals.free) { if (!s.pending) s.arrived = s.spent + max(await this.arrivals.free() - (this.arrivals.clean ? 0n : max(s.realised, 0n)), 0n); return; }   // the shared bot (shared.js): what is free on the account now, but the profit of its sales stays there. An order on file was paid from what was free before it. clean: that profit is taken off already (homes.js)
    if (s.road !== this.arrivals.address) Object.assign(s, { road: this.arrivals.address, tripsSeen: await this.arrivals.count(), awaiting: [] });   // a new ledger does not know what older trips were spent on
    for (const n = await this.arrivals.count(); s.tripsSeen < n; s.tripsSeen += 1) s.awaiting = [...s.awaiting, await this.arrivals.trip(s.tripsSeen)];
    for (const t of s.awaiting) {
      const hash = await this.arrivals.credit(t, s.credits); if (!hash) continue;
      Object.assign(s, { arrived: s.arrived + this.part(t.amount), credits: [...s.credits, hash].slice(-1_000), awaiting: s.awaiting.filter((x) => x.n !== t.n) });
      this.log(`${dollars(this.part(t.amount))} of fees arrived on Hyperliquid.`); this.hook("arrived"); this.store.save(s);
    }
  }
  /** Before money is sent on its way: from here on the ledger knows which trips are new. */
  begin() { return this.store.locked(async () => { const s = this.load(); await this.arrive(s); this.refresh(s); this.store.save(s); return s; }); }

  tick() { return this.store.locked(() => this.look()); }
  async look() {
    const s = this.load(), t = this.now();
    if (this.store.closeAsked) { s.closing = true; s.fails = 0; s.nextTry = 0; this.store.save(s); this.store.closeTaken(); }
    let blind = null;
    if (this.mode === "dry") { const a = accrue(s, { deposit: this.part(this.user.deposit), aprBps: this.user.aprBps, speed: this.speed }, s.seen === null ? 0 : t - s.seen); s.earned += a.add; s.carry = a.carry; }
    else try { await this.arrive(s); } catch (e) { if (e?.crash) throw e; blind = `Cannot see whether new fees arrived: ${short(e)}`; }
    s.seen = t; this.store.save(s); this.hook("accrued");
    try { await this.act(s); s.problem = blind; }
    catch (e) { if (e?.crash) throw e; s.problem = short(e); this.log(`problem: ${s.problem}`); }
    this.refresh(s); this.store.save(s);
    return s;
  }

  async act(s) {
    let m = this.m = await this.market(s.market);
    if (this.mode !== "dry" && !this.approved) await this.checkAgent(m);
    if (s.pending && !(await this.settle(s))) return;
    if (this.mode === "elysium" && await this.observe(s, m)) m = this.m = await this.market(s.market);   // that took seconds: an order needs a fresh price and clock
    if (this.mode === "elysium" && !(await this.followBox(s))) return;
    if (!(await this.reconcile(s))) return;
    if (s.closing) await this.close(s, m); else if (!(await this.byRule(s, m))) await this.buy(s, m);
    await this.readFunding(s);
  }

  async market(coin) {
    const [ctxs, l2] = this.mode === "dry" ? [await this.client.info({ type: "metaAndAssetCtxs" }), await this.client.info({ type: "l2Book", coin })] : await Promise.all([this.client.info({ type: "metaAndAssetCtxs" }), this.client.info({ type: "l2Book", coin })]), m = readMarket(ctxs, l2, coin);
    if (Math.abs(m.time - this.now()) > LIMITS.clockMs) throw new Error("The prices are old, or this computer's clock is wrong.");
    return m;
  }
  async checkAgent(m) {
    if (this.mode === "elysium") { await this.client.check(m); this.approved = true; return; }
    const r = await this.client.info({ type: "userRole", user: this.client.agent });
    if (r?.role !== "agent" || r.data?.user?.toLowerCase() !== this.user.address) throw new Error("This agent key is not approved for your account. See the README, step 3.");
    this.approved = true;
  }
  /** Keeps the box's average going while the owner wants one: 48 looks in a window (the shared bot: fewer). If one fails the next look tries again. */
  async observe(s, m) {
    const g = this.signals = await this.client.signals();
    if (!g.hours || m.time - g.at < (g.hours * 3_600_000) / this.looks) return false;
    try { await this.client.act({ type: "observe", asset: m.asset }); this.signals = await this.client.signals(); return true; }
    catch (e) { if (e?.crash) throw e; this.log(`The average was not updated: ${short(e)}`); return true; }
  }
  /** The owner sets the leverage and closes in the contract, without asking us. Here the ledger follows: a close there is an order like
   *  any other, with an id that is known, and is booked by what became of it. */
  async followBox(s) {
    const b = this.boxState = await this.client.state();
    if (s.box !== this.client.box) {
      if (s.size) throw new Error(`This ledger has a ${this.word} from another box. Put the old box back into config.json and close it first.`);
      s.box = this.client.box; s.closesSeen = Number(b.closes);
    }
    while (s.closesSeen < Number(b.closes)) {
      const c = await this.client.closeAt(s.closesSeen);
      s.pending = { kind: "close", owner: true, cloid: c.cloid, sz: c.size, limit: 0n, reserve: 0n, created: c.sentAt, expires: c.deadline, said: "" };
      s.closesSeen += 1; this.store.save(s); this.hook("followed");
      if (!(await this.settle(s))) return false;
    }
    if (s.size === 0n && s.fundingFrom !== null) {             // all sold: the last funding bill, then the long is over
      const own = !RULES.includes(s.trades.at(-1)?.kind);
      await this.readFunding(s, true); this.finish(s); if (own) { s.note = s.closed = `Closed by you, in the contract. It ${this.short ? "opens" : "buys"} nothing until you call resume there.`; this.log(s.note); }
    }
    if (s.size === 0n) s.leverage = b.leverage;
    return true;
  }
  async position(s) {
    const a = await this.info("clearinghouseState");
    if (!Number.isSafeInteger(a?.time) || !Array.isArray(a.assetPositions)) throw new Error("the exchange's answer about the account makes no sense");
    const p = a.assetPositions.find((x) => x.position.coin === s.market)?.position;
    const raw = p?.leverage?.rawUsd === undefined ? null : usd(p.leverage.rawUsd, { signed: true, up: true });
    return { time: a.time, held: p ? e8(p.szi, { signed: true }) * (this.short ? -1n : 1n) : 0n, leverage: p?.leverage ?? null, raw, liq: p?.liquidationPx ? e8(p.liquidationPx, { up: true }) : null };
  }

  /** Does the exchange show what the ledger holds? A liquidation explains less. Otherwise one odd look only waits, two in a row stop the bot. */
  async reconcile(s) {
    const p = this.p = await this.position(s);
    if (p.held >= 0n && p.held < s.size) {
      const list = await this.liquidations(s), sum = list.reduce((n, f) => n + f.sz, 0n);
      if (sum > 0n && s.size - sum === p.held) {
        if (s.mismatch >= 2) s.halted = null;                  // that was the reason for the stop
        await this.liquidate(s, list); s.mismatch = 0; return s.closing;
      }
    }
    if (p.held !== s.size) {
      s.mismatch += 1; s.note = "The exchange shows another size than the ledger. Checking again.";
      if (s.mismatch < 2) return false;
      s.halted ??= `The exchange shows ${wire(this.short ? -p.held : p.held)} ${s.market}, the ledger ${wire(this.short ? -s.size : s.size)}. Somebody traded on this account. ${this.no}`;
      return s.closing;
    }
    s.mismatch = 0;
    if (s.size > 0n && !s.closing && !this.isSet(s, p.leverage)) { s.halted ??= `The ${this.word} is no longer isolated at ${s.leverage}x: somebody changed it on the exchange. ${this.no}`; }
    if (s.size > 0n) await this.trueUp(s, p);
    return true;
  }
  /** What the exchange's rawUsd should be, by the ledger. */
  raw(s) { return s.margin + (this.short ? s.cost : -s.cost) - s.buyFees - s.funding; }
  get none() { return this.short ? "Nothing is sold short." : "Nothing is bought."; }
  get no() { return this.short ? "Nothing more is sold short." : "Nothing more is bought."; }
  isSet(s, l) { return l?.type === "isolated" && l.value === s.leverage; }

  /** The exchange may take a little more margin than 1/leverage of what was paid (it counts at the mark price). Then that is what was used. */
  async trueUp(s, p) {
    const more = () => (p.raw === null ? 0n : p.raw - this.raw(s));
    if (more() <= 10_000n) return;
    await this.readFunding(s, true); let extra = more(); if (extra <= 10_000n) return;
    if (this.arrivals?.free) s.arrived += extra;               // it is gone from what is free already
    // All unspent fees went in as margin, and up to a cent of rounding was there already: that cent is not a riddle
    if (this.short && extra > unspentOf(s) && extra <= unspentOf(s) + 10_000n) extra = unspentOf(s);
    if (extra > unspentOf(s)) { s.halted ??= `The ${this.word} holds ${dollars(extra)} more margin than the fees explain. ${this.no}`; return; }
    s.margin += extra; s.spent += extra; this.log(`The exchange holds ${dollars(extra)} more margin: counted as used fees.`);
  }

  /** Fills of this account in which the exchange closed our long by force and that are not in the books yet. */
  async liquidations(s, before = Infinity) {
    const out = new Map(); let from = (s.openedAt ?? 0) - 2_000; if (from < 0) from = 0;
    for (let i = 0; i < 10; i++) {
      const list = await this.info("userFillsByTime", { startTime: from });
      for (const f of list) {
        const id = `${f.time}-${f.tid}`;
        if (f.coin !== s.market || f.side !== (this.short ? "B" : "A") || f.liquidation?.liquidatedUser?.toLowerCase() !== this.who() || f.time >= before || s.liqSeen.includes(id)) continue;   // the other side of somebody's liquidation carries this mark too
        out.set(id, { id, time: f.time, sz: e8(f.sz), px: e8(f.px), fee: usd(f.fee, { signed: true, up: true }), kind: f.liquidation.method === "backstop" ? "backstop" : "close" });
      }
      const last = list.at(-1)?.time; if (list.length < 2_000 || last <= from) break; from = last;
    }
    return [...out.values()].sort((a, b) => a.time - b.time);
  }
  /** Books it with what the fills say, and pauses: after a liquidation nothing is bought until the owner resumes. */
  async liquidate(s, list) {
    await this.readFunding(s, true);
    this.store.pause();                                        // first: a crash right after this must not leave the bot buying
    const before = s.realised, sum = list.reduce((n, f) => n + f.sz, 0n), price = list.reduce((n, f) => n + f.sz * f.px, 0n) / sum;
    for (const f of list) { const b = book(s, f.kind, [f]); Object.assign(s, b, { sold: s.sold + b.sold }); }
    s.liqSeen = [...s.liqSeen, ...list.map((f) => f.id)].slice(-1_000);
    const all = s.size === 0n; if (all) this.finish(s);
    s.trades = [...s.trades, { time: list.at(-1).time, kind: "liquidated", size: sum, price, dollars: worth(sum, price), cloid: null }].slice(-KEEP);
    s.liquidated = `Liquidated. The price ${this.short ? "rose" : "fell"} too far and the exchange closed ${all ? "the whole" : "a part of the"} ${this.word} by force at about ${wire(roundPrice(price, this.m.szDecimals, false))}. Result: ${dollars(s.realised - before)}. The bot is paused and ${this.short ? "opens" : "buys"} nothing until you resume it.`;
    s.note = s.closed = s.liquidated; this.log(s.liquidated); this.hook("liquidated"); this.store.save(s);
  }
  finish(s) { s.realised -= s.funding; Object.assign(s, { closing: false, margin: 0n, funding: 0n, fundingFrom: null, fundingAt: 0, openedAt: null, fails: 0, nextTry: 0 }); }

  stop(s, text) { s.halted ??= text; s.note = text; this.log(`stopped: ${text}`); }
  /** later: nothing was sent, and it was not the order's fault: no answer, asked too often, today's gas is used up. That never stops the bot. */
  failed(s, text, kind, later = false) {
    if (RULES.includes(kind) || NOT_YET.test(text)) { s.note = text; this.log(text); return; }   // a sale by rule is tried again at the next price, and never stops the bot
    if (later) { s.nextTry = this.now() + TIMES.backoff; s.note = text; this.log(text); return; }
    s.fails += 1; s.nextTry = this.now() + Math.min(TIMES.backoff * 2 ** (s.fails - 1), TIMES.backoffMax); s.note = text; this.log(text);
    if (s.fails >= FAILS && !s.closing) this.stop(s, `Stopped after ${FAILS} orders in a row that did not work. Last: ${text}`);
  }

  /** The owner's rules in the contract: the safety brake first, then the trend, then take profit. True if there is nothing more to do in this look.
   *  Only the contract judges whether it is time and how much. They go on while buying is paused here; a pause in the contract stops them. */
  async byRule(s, m) {
    const b = this.boxState; if (this.mode !== "elysium" || !b) return false;
    if (m.time <= b.lastDeadline + 1_000) { s.note = s.size ? s.note : "Waiting until the time of the last order is over."; return true; }   // the box refuses anything before that
    if (!s.size || s.halted || b.paused) return false;
    if (b.brakeBps) {
      const q = await this.client.sellable("brake");
      if (!q.no) { if (await this.sellBy(s, m, "brake", q)) return true; s.note = `Close to liquidation. ${s.note}`; return true; }
      if (!["far enough from liquidation", `no ${this.word} is open`].includes(q.no)) {
        const { dollars: missing, no } = await this.client.missingMargin();
        if (no) { s.note = `Safety brake: ${no}. ${this.none}`; return true; }
        const free = usd((await this.info("clearinghouseState")).withdrawable ?? "0", { up: false }), add = [missing, b.marginAllowance, free, unspentOf(s)].reduce(min);
        if (add < 100_000n) { s.note = `Close to liquidation: ${dollars(missing)} of margin is missing and no fees are free for it. ${this.none}`; return true; }
        try { await this.client.act({ type: "addMargin", asset: m.asset, dollars: add }); s.note = `${dollars(add)} added as margin.`; }   // the books follow when the exchange shows it: trueUp
        catch (e) { if (e?.crash) throw e; s.note = `Margin not added yet: ${short(e)}`; }
        this.hook("margin"); this.log(s.note); return true;
      }
    }
    if (this.signals.trend) { const q = await this.client.sellable("trend"); if (!q.no) { await this.sellBy(s, m, "trend", q); return true; } }
    if (b.targetBps && this.now() >= s.nextTake) { const q = await this.client.sellable("take"); if (!q.no) { await this.sellBy(s, m, "take", q); return true; } }
    return false;
  }
  async sellBy(s, m, kind, { size, limit }) {
    if (kind === "take") s.nextTake = this.now() + TIMES.takeAgain;
    // The shared bot keeps prices for some seconds. In a fall, or a rise for a short, that is too old to get out: then the box's own limit counts, 1% off the price it sees now
    const old = this.arrivals?.free && kind !== "take", own = old ? limit : (this.short ? buyLimit : sellLimit)(m.mark, this.cfg.closeSlippageBps, m.szDecimals);
    const done = await this.order(s, m, { kind, sz: min(size, s.size), limit: this.short ? min(own, limit) : max(own, limit) });
    if (done) this.p = await this.position(s); return done;
  }

  async buy(s, m) {
    if (s.halted) { s.note = s.halted; return; }
    if (this.store.paused) { s.note = s.closed || `Paused. ${this.none}`; return; }
    if (this.boxState?.paused) { s.note = s.closed || `Paused in the contract. Nothing is ${this.short ? "sold short" : "bought"} until you call resume there.`; return; }
    s.closed = "";
    const planned = async () => {
      const g = this.signals, all = unspentOf(s), plan = (unspent, edge) => (this.short ? planShort : planBuy)({ most: this.boxState?.allowance, m, unspent, ...(this.short ? { atLeast: edge } : { atMost: edge }), margin: s.margin, cfg: this.cfg, leverage: s.leverage, pos: this.pos(s) });
      if (!g?.dip && !g?.trend) return plan(all);
      if (g.dip && this.percent < 100) return { no: "basket", text: `${this.none.slice(0, -1)}: waiting for a ${this.short ? "higher" : "lower"} price does not work in a basket, because one box cannot keep the others from the money that waits. Switch it off with setDip(0, 0).` };
      if (g.trend) { const q = await this.client.buyable(false); return q.no ? { no: "trend", text: `The fees wait: ${q.no}.` } : plan(all); }
      const low = await this.client.buyable(true);             // first what waited for this price, then the usual part of what is new
      if (!low.no) { const p = plan(min(all, low.dollars), this.short ? ceilDiv(g.average * BigInt(10_000 + g.dip), 10_000n) : (g.average * BigInt(10_000 - g.dip)) / 10_000n); if (!p.no) return { ...p, dip: true }; }
      const q = await this.client.buyable(false), fresh = max(all - g.waiting, 0n) * BigInt(10_000 - g.hold) / 10_000n;   // the box sees all free money of the account, the ledger knows what of it is fees
      const p = q.no ? { no: "dip", text: `The fees wait: ${q.no}.` } : plan(min(fresh, q.dollars));
      return p.no === "wait" ? { ...p, text: `${p.text} The rest waits for a ${this.short ? "higher" : "lower"} price.` } : p;
    };
    let plan = await planned();
    if (plan.no) { s.note = plan.text; return; }
    if (this.now() < s.nextTry) return;
    const set = await this.makeLeverage(s, m); if (!set) return;
    if (set === "new") {                                       // that took seconds: the price and the clock of the order must be fresh
      m = this.m = await this.market(s.market); plan = await planned();
      if (plan.no) { s.note = plan.text; return; }
    }
    if (await this.order(s, m, { kind: "buy", sz: plan.sz, limit: plan.limit, reserve: plan.reserve, dip: plan.dip })) this.p = await this.position(s);
  }
  /** The position as the exchange has it, or as the ledger would expect it. */
  pos(s) { return { size: s.size, raw: this.p?.held === s.size && this.p.raw !== null ? this.p.raw : this.raw(s) }; }

  /** Sets isolated and the chosen leverage, and only goes on once the exchange shows it. */
  async makeLeverage(s, m) {
    const read = async () => this.isSet(s, (await this.info("activeAssetData", { coin: s.market })).leverage);
    if (await read()) return true;
    const t = Math.max(s.nonce + 1, m.time); s.nonce = t; this.store.save(s);
    let said = ""; try { const r = await this.client.act({ type: "updateLeverage", asset: m.asset, isCross: false, leverage: s.leverage }, t, t + TIMES.expires); if (r?.status !== "ok") said = short(r?.response); } catch (e) { if (e?.crash) throw e; said = short(e); if (e?.later) { this.failed(s, said, null, true); return false; } }
    this.hook("leverage-set");
    for (let i = 0; i < (this.mode === "elysium" ? 15 : 1); i++) { if (i) await this.sleep(1_000); if (await read()) return "new"; }   // through the contract it takes a few seconds
    this.failed(s, `Could not set ${s.leverage}x isolated. ${said}`); return false;
  }

  async order(s, m, { kind, sz, limit, reserve = 0n, dip = false }) {
    const t = Math.max(s.nonce + 1, m.time), id = this.mode === "elysium" ? await this.client.next(kind) : { cloid: `0x${randomBytes(16).toString("hex")}` }, { cloid } = id;
    s.nonce = t; s.pending = { kind, dip, ...id, sz, limit, reserve, created: m.time, expires: t + TIMES.expires, said: "" };
    this.store.save(s); this.hook("written");
    if (kind === "buy" && this.store.paused) { s.pending = null; s.note = `Paused. ${this.none}`; this.store.save(s); return false; }   // it was never sent
    const order = { a: m.asset, b: (kind === "buy") !== this.short, p: wire(limit), s: wire(sz), r: kind !== "buy", t: { limit: { tif: "Ioc" } }, c: cloid };
    this.log(`${this.short ? "short: " : ""}${kind} ${order.s} ${s.market}, at worst ${order.p}`);
    try {
      const r = await this.client.act({ type: "order", orders: [order], grouping: "na", ...(RULES.includes(kind) ? { rule: kind } : {}), ...(dip ? { dip } : {}) }, t, t + TIMES.expires), one = r?.response?.data?.statuses?.[0];
      if (r?.status !== "ok") s.pending.said = short(r?.response); else if (one?.error) s.pending.said = short(one.error);
    } catch (e) {
      if (e?.crash) throw e;
      if (e?.unsent) { s.pending = null; this.failed(s, short(e), kind, e.later); this.store.save(s); return false; }   // nothing was signed and sent
      s.pending.said = `No clear answer (${short(e)}).`;
    }
    this.hook("sent");
    return this.settle(s);
  }

  /** What became of the order on file? True once it is in the books or certainly dead. */
  async settle(s) {
    const p = s.pending; let why = "";
    for (let i = 0; i < TIMES.polls; i++) {
      if (i) await this.sleep(TIMES.pollMs);
      const { time } = await this.position(s);                 // the clock first, the order after it: not the other way round
      const st = this.mode === "elysium" ? await this.client.status(p) : await this.info("orderStatus", { oid: p.cloid });
      if (st?.status === "wait") { why = st.text; continue; }
      if (st?.status === "unknownOid") {
        if (time <= p.expires + TIMES.dead) { if (p.said && !p.said.startsWith("No clear")) break; continue; }
        if ((await this.fills(p)).length) continue;            // unknown and filled cannot both be: wait
        s.pending = null;
        if (p.owner) s.note = "Your close never arrived at the exchange. Close again."; else this.failed(s, `The order never arrived. ${p.said}`, p.kind); this.store.save(s); return true;
      }
      const o = st?.order?.order, what = st?.order?.status;
      if (st?.status !== "order" || o?.cloid !== p.cloid || o.coin !== s.market || typeof what !== "string") throw new Error("the exchange's answer about the order makes no sense");
      if (what === "open") continue;                           // IOC orders do not rest, so this is over in a moment
      const fills = await this.fills(p), sum = fills.reduce((n, f) => n + f.sz, 0n), filled = what.endsWith("Rejected") ? 0n : e8(o.origSz) - e8(o.sz);
      if (sum !== filled || sum > p.sz) {
        if (time > p.created + TIMES.lateFills) this.stop(s, "The exchange's list of trades does not match the order. Look at the account on the testnet site.");
        continue;
      }
      if (s.size > 0n && sum > 0n) {                           // liquidated before this order filled? Then that comes first in the books
        const early = await this.liquidations(s, Math.min(...fills.map((f) => f.time)));
        if (early.length && early.reduce((n, f) => n + f.sz, 0n) <= s.size) await this.liquidate(s, early);
      }
      this.enter(s, p, fills, sum, what); this.hook("entered"); this.store.save(s); this.hook("saved");
      return true;
    }
    s.note = `Waiting to hear what became of the last order. ${p.said} ${why}`.trim(); return false;
  }
  async fills(p) {
    const all = await this.info("userFillsByTime", { startTime: p.created - 2_000 });
    return all.filter((f) => f.cloid === p.cloid).map((f) => { if (f.feeToken !== "USDC") throw new Error("a fee in another coin than USDC"); return { time: f.time, sz: e8(f.sz), px: e8(f.px), fee: usd(f.fee, { signed: true, up: true }) }; });
  }
  enter(s, p, fills, sum, what) {
    s.pending = null;
    if (sum === 0n && p.owner) { s.note = `Your close was not filled (${what}). Close again.`; return; }
    if (p.owner && sum > s.size) {                             // more than the bot bought: only our part belongs in the books
      this.log(`Your close ${this.short ? "bought back" : "sold"} more than the ledger holds.`); let left = s.size;
      fills = fills.map((f) => { const sz = min(left, f.sz); left -= sz; return { ...f, sz, fee: (f.fee * sz) / f.sz }; }).filter((f) => f.sz > 0n); sum = s.size;
      if (sum === 0n) return;
    }
    if (sum === 0n) return this.failed(s, `The order was not filled (${what}). ${p.said}`.trim(), p.kind);
    const before = s.spent, b = book(s, p.kind, fills), sold = b.sold;
    Object.assign(s, b, { sold: s.sold + sold, fails: 0, nextTry: 0 });
    if (p.kind === "buy") { s.fundingFrom ??= p.created; s.openedAt ??= p.created; }
    const used = s.spent - before, value = p.kind === "buy" ? fills.reduce((n, f) => n + worth(f.sz, f.px, !this.short), 0n) : sold;
    s.trades = [...s.trades, { time: p.created, kind: p.dip ? "dip" : p.kind, size: sum, price: (fills.reduce((n, f) => n + f.sz * f.px, 0n)) / sum, dollars: value, cloid: p.cloid }].slice(-KEEP);
    const words = this.short ? { buy: "Sold short", take: "Your target is reached. Bought back", brake: "Safety brake. Bought back", trend: "The trend is up. Bought back", dip: "The price is high enough. Sold short", close: "Bought back" } : { buy: "Bought", take: "Your target is reached. Sold", brake: "Safety brake. Sold", trend: "The trend is down. Sold", dip: "The price is low enough. Bought", close: "Sold" };
    s.note = `${words[p.dip ? "dip" : p.kind]} ${wire(sum)} ${s.market}${sum < p.sz ? " (a part of the order)" : ""}.`; this.log(s.note);
    // A short sold for more than planned is no harm: its margin and fee grow with the price it got, and that is not a cost.
    const planned = this.short ? max(p.reserve, ceilDiv(value, BigInt(s.leverage)) + ceilDiv(value * LIMITS.feeBps, 10_000n) + 2n * BigInt(fills.length)) : p.reserve;
    if (p.kind === "buy" && used > planned) this.stop(s, `The order cost more than was set aside for it. ${this.no}`);
  }

  async close(s, m) {
    for (let i = 0; i < 3 && s.size > 0n; i++) {
      if (this.now() < s.nextTry) return;
      const plan = planClose({ m, sz: s.size, held: this.p.held, cfg: this.cfg, short: this.short });
      if (plan.no) {                                           // seen twice: reconcile() lets us here only then
        Object.assign(s, { realised: s.realised - s.margin - s.buyFees, size: 0n, cost: 0n, margin: 0n, buyFees: 0n, funding: 0n, fundingFrom: null, note: "", lost: true }); this.store.save(s); break;
      }
      if (this.mode === "elysium") { s.closing = false; s.note = s.closed = `The bot cannot ${this.short ? "buy back" : "sell"} and is paused. Only you can close, in your contract: see the README, step 8.`; return; }
      if (!(await this.order(s, m, { kind: "close", ...plan }))) return;
      if (s.fails) { s.note += ` Trying again. Without buyers within the allowed slippage it stays open.`; return; }
      this.p = await this.position(s);
      if (this.p.held !== s.size && s.size > 0n) return;
      if (s.size > 0n) this.m = m = await this.market(s.market);
    }
    if (s.size > 0n) return;
    await this.readFunding(s, true);                           // the last bill of this long; if that fails, the next look does it
    this.finish(s);
    Object.assign(s, { note: s.lost ? "The long was already gone on the exchange. The ledger counts it as a full loss, because what it sold for is not known here." : "Closed. The bot stays paused until you resume it." });
    s.closed = s.note; s.lost = false; this.log(s.note);
    if (this.p.held === 0n) s.halted = null;                   // nothing odd is left; the pause stays
  }

  /** Funding since the first buy of this long. Positive here means paid; the exchange writes payments as negative. */
  async readFunding(s, now = false) {
    if (s.fundingFrom === null || (!now && this.now() - s.fundingAt < TIMES.funding)) return;
    for (let i = 0; i < 20; i++) {
      const list = await this.info("userFunding", { startTime: s.fundingFrom });
      let last = s.fundingFrom - 1, paid = 0n;
      for (const f of list) { if (f.time < s.fundingFrom) continue; last = Math.max(last, f.time); if (f.delta?.type === "funding" && f.delta.coin === s.market) paid -= usd(f.delta.usdc, { signed: true }); }
      s.funding += paid; s.fundingFrom = last + 1; s.fundingAt = this.now();
      if (list.length < 500) return;
    }
  }

  /** The owner's rules in words. A target is a wish, not a forecast. */
  rulesText(s, m, old) {
    const b = this.boxState; if (this.mode !== "elysium") return null; if (!b) return old?.page?.rules ?? null;
    if (this.short) return this.shortRulesText(s, m, b);
    const gain = max(BigInt(b.targetBps) / BigInt(s.leverage), 20n), at = s.size && m ? ceilDiv(s.cost * 10_000_000_000n * (10_000n + gain), s.size * 10_000n) : null;
    const g = this.signals, mean = g?.hours && `its average of ${g.hours} hours${g.ready ? "" : " (not known yet, it has to be watched that long first)"}`, edge = (bps) => (g.ready && m ? ` (about ${wire(roundPrice((g.average * BigInt(bps)) / 10_000n, m.szDecimals, false))})` : "");
    return {
      take: b.targetBps ? `sells ${pct(b.partBps)} of the long at ${pct(b.targetBps)} gain on the fees in it, ${pct(gain)} on the price${at ? `, so from about ${wire(roundPrice(at, m.szDecimals, true))}` : ""}. After a sale the price has to rise as much again` : "off",
      brake: b.brakeBps ? `${s.leverage === 1 ? "has no effect at 1x" : `sells a part, also at a loss, when the way to liquidation is under ${pct(b.brakeBps)} of a fresh long's`}. May add ${dollars(b.marginAllowance)} of margin` : "off",
      dip: g?.dip ? `${pct(g.hold)} of new fees waits until the price is ${pct(g.dip)} under ${mean}${edge(10_000 - g.dip)}. Waiting now: ${dollars(g.hold === 10_000 ? unspentOf(s) : min(g.waiting, unspentOf(s)))}` : "off",
      trend: g?.trend ? `buys only while the price is ${pct(g.trend)} over ${mean}${edge(10_000 + g.trend)}. Sells all of the long, also at a loss, when it is ${pct(g.trend)} under it${edge(10_000 - g.trend)}, and then buys nothing for ${g.rest} hours` : "off",
    };
  }

  shortRulesText(s, m, b) {
    const gain = max(BigInt(b.targetBps) / BigInt(s.leverage), 20n), at = s.size && m ? (s.cost * 10_000_000_000n * (10_000n - gain)) / (s.size * 10_000n) : 0n;
    const g = this.signals, mean = g?.hours && `its average of ${g.hours} hours${g.ready ? "" : " (not known yet, it has to be watched that long first)"}`, edge = (bps) => (g.ready && m ? ` (about ${wire(roundPrice((g.average * BigInt(bps)) / 10_000n, m.szDecimals, false))})` : "");
    return {
      take: b.targetBps ? `buys back ${pct(b.partBps)} of the short at ${pct(b.targetBps)} gain on the fees in it, ${pct(gain)} on the price${at > 0n ? `, so from about ${wire(roundPrice(at, m.szDecimals, false))} down` : ""}. After that the price has to fall as much again` : "off",
      brake: b.brakeBps ? `buys back a part, also at a loss, when the way up to liquidation is under ${pct(b.brakeBps)} of a fresh short's. May add ${dollars(b.marginAllowance)} of margin` : "off",
      dip: g?.dip ? `${pct(g.hold)} of new fees waits until the price is ${pct(g.dip)} over ${mean}${edge(10_000 + g.dip)}. Waiting now: ${dollars(g.hold === 10_000 ? unspentOf(s) : min(g.waiting, unspentOf(s)))}` : "off",
      trend: g?.trend ? `opens only while the price is ${pct(g.trend)} under ${mean}${edge(10_000 - g.trend)}. Buys back all of the short, also at a loss, when it is ${pct(g.trend)} over it${edge(10_000 + g.trend)}, and then opens nothing for ${g.rest} hours` : "off",
    };
  }

  /** What the page and `status` show. Plain numbers as text; nothing secret is in here. */
  refresh(s) {
    const m = this.m?.coin === s.market ? this.m : null, unspent = unspentOf(s), old = s.view;
    const need = m ? needed(m, this.cfg, s.leverage, this.pos(s), this.short) : old?.needMicro ?? null, mark = m?.mark ?? old?.markE8 ?? null, value = mark === null ? null : worth(s.size, mark, this.short);
    const profit = value === null ? null : (this.short ? s.cost - value : value - s.cost) - s.buyFees - s.funding;
    const pos = this.pos(s), liq = !m || !s.size ? null : (this.p?.held === s.size && this.p.liq) || (this.short ? shortLiquidationPrice : liquidationPrice)(s.size, pos.raw, m.tiers);
    const tick = (px) => wire(roundPrice(px, m.szDecimals, !this.short));   // towards the price now: not further away than it is
    s.view = {
      time: this.now(), needMicro: need, markE8: mark,
      page: {
        mode: this.mode, ...(this.short ? { side: "short", liquidationRise: m && liq ? `${wire(riseBps(mark, liq) / 10n, 1)}%` : m || !s.size ? null : old?.page?.liquidationRise ?? null } : {}), user: s.user, market: s.market, speed: Number(this.speed), deposit: dollars(this.part(this.user.deposit)), yearly: `${wire(this.user.aprBps, 2)}%`,
        fees: dollars(feesOf(s)), pretend: this.mode === "dry", notCredited: s.awaiting.length ? dollars(s.awaiting.reduce((n, x) => n + this.part(x.amount), 0n)) : null, spent: dollars(s.spent), unspent: dollars(unspent),
        need: need === null ? null : dollars(need), progress: need ? Number((min(unspent, need) * 100n) / need) : 0,
        leverage: s.leverage, maxLeverage: m ? maxLeverage(m, LIMITS.minAim) : old?.page?.maxLeverage ?? null, margin: dollars(s.margin), liquidated: s.liquidated,
        liquidation: m ? (liq === null ? null : liq > 0n ? tick(liq) : "none") : s.size ? old?.page?.liquidation ?? null : null, liquidationFall: this.short ? null : m && liq ? `${wire(fallBps(mark, liq) / 10n, 1)}%` : m || !s.size ? null : old?.page?.liquidationFall ?? null,
        size: wire(s.size), entry: s.size ? wire((s.cost * 10_000_000_000n) / s.size / 1_000_000n * 1_000_000n) : null, mark: mark === null ? null : wire(mark),
        value: value === null ? null : dollars(value), profit: profit === null ? null : dollars(profit), profitSign: profit === null ? 0 : profit > 0n ? 1 : profit < 0n ? -1 : 0,
        tradingFees: dollars(s.buyFees), funding: dollars(s.funding), closedResult: dollars(s.realised), limit: dollars(this.cfg.maxLong),
        rules: this.rulesText(s, m, old),
        waiting: Boolean(s.pending), closing: s.closing, halted: s.halted, note: s.note, problem: s.problem,
        trades: s.trades.slice(-10).reverse().map((t) => ({ time: t.time, kind: t.kind, size: wire(t.size), price: wire(t.price), dollars: dollars(t.dollars) })),
      },
    };
  }
}
