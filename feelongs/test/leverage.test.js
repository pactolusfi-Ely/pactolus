import test from "node:test"; import assert from "node:assert/strict";
import { Crash, USER, config, world } from "./fake.js";
import { book, buyLimit, checkLeverage, costOf, e8, fallBps, liquidationPrice, maintenance, maxLeverage, planBuy, risk, smallest, usd, wire, worth } from "../rules.js";
import { PaperAccount, readMarket } from "../paper.js";
import { unspentOf } from "../engine.js";

const HYPE = [{ from: 0n, max: 10 }], BTC = [{ from: 0n, max: 40 }, { from: usd("10000"), max: 25 }, { from: usd("50000"), max: 10 }];   // testnet, 2026-12-26
const mk = (o = {}) => ({ coin: "HYPE", szDecimals: 2, tiers: HYPE, mark: e8("50"), oracle: e8("50"), bid: e8("50"), ask: e8("50"), asks: [[e8("50"), e8("100000")]], ...o });
const cfg = config(), near = (a, b, by) => assert.ok(Math.abs(Number(a) - Number(b)) <= by, `${a} is not near ${b}`);
const run = (name, fn) => test(name, async () => { const w = await world(); try { await fn(w); } finally { w.end(); } });
const lives = async (e, w, n = 1) => { let s; for (let i = 0; i < n; i++) { w.t += 5_000; s = await e.tick(); } return s; };
const sound = (w, s) => { assert.equal(wire(s.size), w.held()); assert.ok(unspentOf(s) >= 0n); };
/** a long at `lev`, opened with `fees` */
const opened = async (w, lev, fees = "20", more) => { const e = w.start(more); await e.setLeverage(lev, true); await e.addFees(fees); const s = await lives(e, w); assert.ok(s.size > 0n); sound(w, s); return { e, s }; };

test("the most leverage: ours is 5, the exchange's tier counts when it is lower", () => {
  const b = mk({ coin: "BTC", tiers: BTC }), h = mk();
  assert.equal(BTC[0].max, 40); assert.equal(checkLeverage(b, 5), 5); assert.throws(() => checkLeverage(b, 6), /6x is too much: at most 5x is possible for BTC/); assert.throws(() => checkLeverage(b, 40)); assert.throws(() => checkLeverage(h, 6), /at most 5x/); assert.throws(() => checkLeverage(h, 10));
  for (const bad of [0, -1, 1.5, "3", null, undefined, NaN, Infinity]) assert.throws(() => checkLeverage(h, bad), /whole number/);
  const t = mk({ tiers: [{ from: 0n, max: 10 }, { from: usd("20000"), max: 3 }] }); assert.equal(maxLeverage(t, usd("19999")), 5); assert.equal(maxLeverage(t, usd("20000")), 3);
  assert.throws(() => checkLeverage(mk({ tiers: [{ from: 0n, max: 3 }] }), 4), /at most 3x/);
});
test("an order stays inside its tier, and one above is refused with a plain text", () => {
  const m = mk({ tiers: [{ from: 0n, max: 10 }, { from: usd("200"), max: 3 }] }), at = (leverage, pos) => planBuy({ m, unspent: usd("90"), margin: 0n, cfg, leverage, pos });
  const p = at(5); assert.ok(worth(p.sz, p.limit, true) < usd("200") && worth(p.sz, p.limit) > usd("198")); assert.ok(worth(at(3).sz, m.mark) > usd("250"));
  assert.match(at(5, { size: e8("6"), raw: -usd("270") }).text, /5x is not possible for a HYPE long of this size. The most is 3x/);
});
test("limits are read from the exchange's own tables", () => {
  const ctx = [{ markPx: "50", oraclePx: "50", funding: "0" }], book = { coin: "BTC", time: 1, levels: [[], []] }, meta = (u, marginTables) => [{ universe: [{ name: "BTC", szDecimals: 5, ...u }], marginTables }, ctx];
  assert.deepEqual(readMarket(meta({ maxLeverage: 40, marginTableId: 54 }, [[54, { marginTiers: [{ lowerBound: "0.0", maxLeverage: 40 }, { lowerBound: "10000.0", maxLeverage: 25 }] }]]), book, "BTC").tiers, BTC.slice(0, 2));
  assert.deepEqual(readMarket(meta({ maxLeverage: 10, marginTableId: 10 }, []), book, "BTC").tiers, HYPE);
  assert.throws(() => readMarket(meta({ maxLeverage: 40, marginTableId: 54 }, []), book, "BTC"), /limits look wrong/); assert.throws(() => readMarket(meta({ maxLeverage: 40, marginTableId: 10 }, []), book, "BTC"), /limits look wrong/);
});
test("fees needed: a part of the size as margin, but the trading fee on all of it", () => {
  // 0.21 HYPE at 50 = $10.50; fee set aside 0.05% = $0.00525
  for (const [lev, want] of [[1, "10.50525"], [2, "5.25525"], [3, "3.50525"], [5, "2.10525"], [10, "1.05525"]]) assert.equal(costOf(e8("0.21"), e8("50"), e8("50"), lev), usd(want));
  // paying 50.25 while the mark is 50: the $0.0525 above the mark is not multiplied. Fee on $10.5525
  assert.equal(costOf(e8("0.21"), e8("50.25"), e8("50"), 5), usd("2.1") + usd("0.0525") + usd("0.005277"));
  // a losing long: 1 HYPE bought at 60 with 5x, raw -48, mark 50, so $2 left. All of it at 5x would need $10 + 2.1, $2 is there
  assert.equal(costOf(e8("0.21"), e8("50"), e8("50"), 5, { size: e8("1"), raw: -usd("48") }), usd("10.10525"));
});
test("the $10 minimum is the size: at 5x about $2.15 of fees start it, one step less does not", () => {
  const m = mk(), sz = smallest(m); assert.equal(sz, e8("0.21"));
  for (const lev of [1, 2, 3, 5]) {
    const need = costOf(sz, buyLimit(m.mark, 50n, 2), m.mark, lev), ask = (unspent) => planBuy({ m, unspent, margin: 0n, cfg, leverage: lev });
    assert.equal(ask(need - 1n).no, "wait"); assert.equal(ask(need).sz, sz); assert.ok(ask(usd("50")).reserve <= usd("50"));
    near(need, usd("10.5") / BigInt(lev), 60_000);
  }
  const p = planBuy({ m, unspent: usd("900"), margin: usd("60"), cfg, leverage: 5 }); assert.ok(p.reserve <= usd("40")); assert.ok(worth(p.sz, m.mark) > usd("185"));   // the limit is on fees, not on size
});
test("liquidation price: open positions seen on the testnet, by hand, and the formula of the docs", () => {
  // read from the testnet on 2026-12-26: size, rawUsd and the exchange's own liquidationPx, both with 10x as the highest leverage
  near(liquidationPrice(e8("1.66"), usd("-86.804415", { signed: true }), HYPE), e8("55.0440171211", { up: true }), 1); near(liquidationPrice(e8("0.55"), usd("-0.014807", { signed: true }), HYPE), e8("0.028338756", { up: true }), 1);
  // 0.4 BTC bought at 50000 with 10x: $2000 margin, 18000 borrowed. Tier 2: 1/50 less a deduction of 10000 x (1/50 - 1/80) = 75. (18000 - 75) / (0.4 x 0.98) = 45727.0408...
  near(liquidationPrice(e8("0.4"), -usd("18000"), BTC), e8("45727.04081633"), 1); assert.equal(maintenance(usd("20000"), BTC), usd("325"));
  // https://hyperliquid.gitbook.io/hyperliquid-docs/trading/liquidations : price - margin_available / size / (1 - l), margin_available = isolated margin - maintenance margin
  for (const [max, lev, sz, px] of [[10, 2, 3, 60], [10, 3, 0.5, 58.4], [10, 5, 7, 114], [10, 10, 1, 60], [40, 10, 0.01, 49000]]) {
    const n = sz * px, l = 1 / (2 * max), docs = px - (n / lev - n * l) / sz / (1 - l);
    near(Number(liquidationPrice(e8(sz), usd((n / lev - n).toFixed(6), { signed: true }), [{ from: 0n, max }])) / 1e8, docs, docs * 1e-6);
  }
  assert.equal(liquidationPrice(e8("1"), 0n, HYPE), 0n); assert.equal(liquidationPrice(0n, -1n, HYPE), 0n);
});
test("how far the price may fall on HYPE, with the fee out of the margin, and what people are told", () => {
  for (const [lev, want] of [[1, 9994], [2, 4731], [3, 2977], [5, 1573], [10, 521]]) near(risk(mk(), lev).fall, want, 3);
  near(risk(mk({ coin: "BTC", tiers: BTC }), 10).fall, 881, 3);
  assert.match(risk(mk(), 5).text, /^HYPE at 5x: if the price falls about 15\.7% \(from 50 to about 42\.1\d*\), .*All fees in the long can be lost\.$/);
});
test("books of a liquidation: sold on the book gives the rest back, taken over by the liquidator loses all margin", () => {
  const s = book({ leverage: 5, margin: 0n, funding: 0n, size: 0n, cost: 0n, buyFees: 0n, spent: 0n, realised: 0n }, "buy", [{ sz: e8("1"), px: e8("50"), fee: 22_500n }]);
  assert.equal(s.margin, usd("10")); assert.equal(s.spent, usd("10.0225"));
  assert.equal(book(s, "close", [{ sz: e8("1"), px: e8("42"), fee: 18_900n }]).realised, -usd("8") - 22_500n - 18_900n);
  const b = book({ ...s, funding: 40_000n }, "backstop", [{ sz: e8("1"), px: e8("42"), fee: 0n }]); assert.equal(b.realised, -usd("10.0225")); assert.deepEqual([b.size, b.margin, b.funding, b.cost], [0n, 0n, 0n, 0n]);
});

run("5x: shown first, used only when confirmed, set and seen on the exchange before the order", async (w) => {
  const e = w.start(), first = await e.setLeverage(5); assert.equal(first.done, false); assert.match(first.text, /All fees in the long can be lost/); assert.equal(w.store.load()?.leverage ?? 1, 1);
  await assert.rejects(e.setLeverage(6, true), /at most 5x/); assert.equal((await e.setLeverage(5, true)).done, true); assert.equal(w.acts.length, 0);
  await e.addFees("2.2"); const s = await lives(e, w); assert.deepEqual(w.acts.map((a) => a.type), ["updateLeverage", "order"]); assert.deepEqual([w.acts[0].leverage, w.acts[0].isCross], [5, false]);
  assert.equal(wire(s.size), "0.21"); near(s.margin, usd("2.1"), 5_000); sound(w, s); assert.equal(s.view.page.liquidation, "42.129"); assert.match(s.view.page.liquidationFall, /^15\.7%$/);
});
run("no order when the exchange does not take the leverage", async (w) => {
  const real = w.paper.act.bind(w.paper); w.paper.act = (a, m) => (a.type === "updateLeverage" ? { status: "err", response: "no" } : real(a, m));
  const e = w.start(); await e.setLeverage(3, true); await e.addFees("20"); let s = await lives(e, w); assert.match(s.note, /Could not set 3x/); s = await lives(e, w, 100); assert.equal(w.orders, 0); assert.ok(s.halted);
  w.paper.act = (a, m) => (a.type === "updateLeverage" ? { status: "ok", response: { type: "default" } } : real(a, m)); await e.resume(); await lives(e, w, 3); assert.equal(w.orders, 0);   // says yes, does nothing
});
run("leverage cannot change while a long is open, an order is unclear or it is closing", async (w) => {
  const { e } = await opened(w, 3); for (const c of [false, true]) await assert.rejects(e.setLeverage(2, c), /while no long is open. Close it first/); assert.equal(w.store.load().leverage, 3);
  w.store.askClose(); await assert.rejects(e.setLeverage(1), /Close it first/); await lives(e, w); await e.setLeverage(1); assert.equal(w.store.load().leverage, 1);
  await e.resume(); await e.addFees("20"); w.fault = "lost"; assert.ok((await lives(e, w)).pending); await assert.rejects(e.setLeverage(2, true), /Close it first/);
});
run("adding to a long shows the new entry and the new liquidation price", async (w) => {
  const { e, s: a } = await opened(w, 5, "10"); w.price("60"); await e.addFees("20"); const b = await lives(e, w); assert.equal(w.orders, 2); sound(w, b);
  assert.ok(Number(b.view.page.entry) > Number(a.view.page.entry)); assert.ok(Number(b.view.page.liquidation) > Number(a.view.page.liquidation)); assert.ok(b.margin + b.buyFees <= usd("30"));
});
run("a losing long asks more fees for the next buy, never more than there are", async (w) => {
  const { e } = await opened(w, 5, "10"); w.price("48.5"); await e.addFees("2.5"); let s = await lives(e, w, 3); assert.equal(w.orders, 1); assert.match(s.note, /Waiting for fees/); await e.addFees("6"); s = await lives(e, w, 3); assert.equal(w.orders, 2); assert.equal(s.halted, null); sound(w, s);
});
run("margin that the fees do not explain stops the bot", async (w) => {
  const { e } = await opened(w, 5); w.paper.s.pos.HYPE.raw += usd("50"); const s = await lives(e, w); assert.match(s.halted, /more margin than the fees explain/);
});
run("liquidated while running: real result, told plainly, paused, and never bought again until resumed", async (w) => {
  const { e, s: a } = await opened(w, 5); await e.addFees("50"); w.store.pause(); w.price("42"); let s = await lives(e, w);
  assert.equal(s.size, 0n); assert.equal(s.halted, null); assert.match(s.liquidated, /^Liquidated\. .*the whole long.*Result: -\$1\d\.\d\d\. The bot is paused/); assert.ok(w.store.paused);
  const back = a.margin + a.buyFees + s.realised; assert.ok(back > 0n && back < usd("4"), "sold on the book: a little margin comes back"); assert.equal(s.trades.at(-1).kind, "liquidated");
  w.price("50"); s = await lives(w.start(), w, 30); assert.equal(w.orders, 1); assert.ok(s.liquidated); assert.equal(s.view.page.liquidated, s.liquidated);
  await e.resume(); s = await lives(e, w); assert.equal(w.orders, 2); assert.equal(s.liquidated, null); sound(w, s);
});
run("liquidated between two looks without a pause before: the same look does not buy", async (w) => {
  const { e } = await opened(w, 5); await e.addFees("50"); w.price("40"); const s = await lives(e, w, 5); assert.equal(w.orders, 1); assert.ok(w.store.paused); assert.equal(s.size, 0n); assert.equal(unspentOf(s) > usd("49"), true);
});
run("fell through at once: the liquidator takes all margin, and that is the result", async (w) => {
  const { e, s: a } = await opened(w, 5); w.price("30"); const s = await lives(e, w); assert.equal(s.realised, -(a.margin + a.buyFees)); assert.equal(s.funding, 0n);
});
run("liquidated while the program was off, and a crash while booking it", async (w) => {
  await opened(w, 5); w.price("42"); w.paper.check({ ...mk(), mark: e8("42"), bids: [[e8("41.99"), e8("100")]] }); w.price("55"); w.t += 9_000_000;
  let armed = true; await assert.rejects(lives(w.start({ hook: (n) => { if (armed && n === "liquidated") { armed = false; throw new Crash(); } } }), w), Crash); assert.ok(w.store.paused);
  const s = await lives(w.start(), w, 3); assert.equal(s.trades.filter((t) => t.kind === "liquidated").length, 1); assert.equal(s.size, 0n); assert.ok(s.liquidated); assert.equal(w.orders, 1);
});
for (const [name, before] of [["before", true], ["after", false]]) run(`liquidated ${name} an order whose answer is missing had filled`, async (w) => {
  const { e, s: a } = await opened(w, 5); await e.addFees("15"); w.fault = "late"; assert.ok((await lives(e, w)).pending);
  const crash = () => { w.t += 100; w.paper.check({ ...mk(), mark: e8("42"), bids: [[e8("41.99"), e8("100")]] }); w.t += 100; };
  if (before) crash(); await w.deliverLate(); if (!before) crash();
  const s = await lives(w.start(), w, 3); assert.equal(s.pending, null); assert.equal(w.orders, 2); sound(w, s); assert.ok(s.liquidated); assert.ok(w.store.paused); assert.equal(s.halted, null);
  if (before) { assert.ok(s.size > 0n); near(s.cost, worth(s.size, e8("50.01")), 5); assert.ok(s.realised > -(a.margin + a.buyFees)); } else assert.equal(s.size, 0n);
  await lives(w.start(), w, 10); assert.equal(w.orders, 2);
});
run("a part liquidated: booked, paused, and the rest can be closed", async (w) => {
  const { e, s: a } = await opened(w, 5); const p = w.paper.s.pos.HYPE, n = e8("0.5"); w.t += 1000;
  w.paper.s.fills.push({ coin: "HYPE", px: "43", sz: "0.5", side: "A", time: w.t, oid: 99, fee: "0.01", feeToken: "USDC", tid: 99, liquidation: { markPx: "42", method: "market" } }); p.raw -= (p.raw * n) / p.sz; p.cost -= (p.cost * n) / p.sz; p.sz -= n;
  let s = await lives(e, w); assert.match(s.liquidated, /a part of the long/); assert.equal(s.size, a.size - n); sound(w, s); w.store.askClose(); s = await lives(e, w); assert.equal(s.size, 0n); assert.equal(w.held(), "0");
});
run("liquidated while closing: finished, booked once", async (w) => {
  const { e } = await opened(w, 5); w.market.bids = []; w.store.askClose(); assert.ok((await lives(e, w)).closing); w.price("42"); const s = await lives(e, w, 3); assert.equal(s.closing, false); assert.equal(s.size, 0n); assert.ok(s.liquidated); assert.equal(s.trades.filter((t) => t.kind === "liquidated").length, 1);
});
run("somebody else's liquidation in our trades is not ours", async (w) => {
  const { e } = await opened(w, 3); const real = w.paper.info.bind(w.paper); w.paper.info = (q, m) => { const a = real(q, m); return q.type === "userFillsByTime" ? [...a, { coin: "HYPE", px: "42", sz: wire(w.paper.size("HYPE") || e8("1")), side: "A", time: w.t, tid: 7, fee: "0", feeToken: "USDC", liquidation: { liquidatedUser: USER.replaceAll("ab", "cd"), method: "market" } }] : a; };
  const s0 = w.paper.s.pos.HYPE.sz; w.paper.s.pos.HYPE.sz = 0n; const s = await lives(e, w, 2); assert.equal(s.liquidated, null); assert.match(s.halted, /Somebody traded/); assert.ok(s0 > 0n);
});
run("a ledger from before leverage still loads, as 1x, and goes on", async (w) => {
  const { e, s } = await opened(w, 1); const old = { ...s, view: { time: s.view.time, needMicro: 1n, markE8: 1n, page: {} } }; for (const k of ["leverage", "margin", "openedAt", "liqSeen", "liquidated"]) delete old[k]; w.store.save(old);
  let n = await lives(w.start(), w); assert.equal(n.leverage, 1); assert.equal(n.margin, s.cost); assert.equal(n.openedAt, s.trades[0].time); assert.equal(n.halted, null); sound(w, n);
  await e.addFees("20"); n = await lives(w.start(), w); assert.equal(w.orders, 2); w.store.askClose(); n = await lives(w.start(), w); assert.equal(n.size, 0n); sound(w, n);
  const p = new PaperAccount({ now: () => w.t }); p.s.fills = [{ coin: "HYPE", px: "50", sz: "2", side: "B", fee: "0.045" }, { coin: "HYPE", px: "60", sz: "1", side: "A", fee: "0.02" }]; p.s.pos.HYPE = { sz: e8("1") }; p.upgrade("HYPE", p.s.pos.HYPE); assert.deepEqual([p.s.pos.HYPE.cost, p.s.pos.HYPE.raw], [usd("50"), -22_500n]);
});
