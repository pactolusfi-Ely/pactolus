import test from "node:test"; import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { generatePrivateKey } from "viem/accounts";
import { USER, Crash, config, world } from "./fake.js";
import { accountOf } from "../sign.js";
import { e8, usd, wire } from "../rules.js";
import { unspentOf } from "../engine.js";

const run = (name, fn, o) => test(name, async () => { const w = await world(o); try { await fn(w); } finally { w.end(); } });
const lives = async (e, w, n = 1, ms = 5_000) => { let s; for (let i = 0; i < n; i++) { w.t += ms; s = await e.tick(); } return s; };
/** always true: the exchange and the ledger agree, and no more was spent than collected */
const sound = (w, s) => { assert.equal(wire(s.size), w.held()); assert.ok(unspentOf(s) >= 0n, "spent more than the fees"); };

run("waits for the fees, sets 1x isolated once, buys, adds, and keeps it over a restart", async (w) => {
  const e = w.start(); let s = await lives(e, w); assert.equal(w.orders, 0); assert.match(s.note, /Waiting for fees/);
  await e.addFees("11"); s = await lives(e, w); assert.equal(w.orders, 1); assert.equal(w.held(), "0.21"); sound(w, s);
  assert.deepEqual(w.acts[0], { type: "updateLeverage", asset: 1, isCross: false, leverage: 1 });
  const o = w.acts[1].orders[0]; assert.equal(o.r, false); assert.deepEqual(o.t, { limit: { tif: "Ioc" } }); assert.match(o.c, /^0x[0-9a-f]{32}$/);
  await e.addFees("20"); s = await lives(w.start(), w, 2); assert.equal(w.orders, 2); assert.equal(w.acts.filter((a) => a.type === "updateLeverage").length, 1); sound(w, s);
  assert.equal(s.trades.length, 2);
});
for (const place of ["accrued", "leverage-set", "written", "sent", "entered", "saved"]) run(`crash at "${place}": one order, right books`, async (w) => {
  await w.start().addFees("12"); let armed = true;
  await assert.rejects(lives(w.start({ hook: (n) => { if (armed && n === place) { armed = false; throw new Crash(n); } } }), w), Crash);
  const s = await lives(w.start(), w, 20); assert.equal(w.orders, 1); assert.equal(s.pending, null); assert.equal(s.trades.length, 1); assert.equal(s.halted, null); sound(w, s);
});
for (const f of ["filled-no-answer", "filled-502", "filled-silent"]) run(`order fills but the answer is missing (${f}): not bought again`, async (w) => {
  const e = w.start(); await e.addFees("25"); w.fault = f; const s = await lives(e, w, 5); assert.equal(w.orders, 1); assert.equal(s.trades.length, 1); sound(w, s);
});
run("filled, no answer, and the exchange does not know the order for a while: still not bought again", async (w) => {
  const e = w.start(); await e.addFees("25"); w.fault = "filled-no-answer"; w.statusUnknown = 7;
  let s = await lives(e, w); assert.ok(s.pending); assert.equal(s.size, 0n); s = await lives(w.start(), w, 3); assert.equal(w.orders, 1); sound(w, s);
});
run("an order that never arrives is only given up long after it expired", async (w) => {
  const e = w.start(); await e.addFees("12"); w.fault = "lost"; let s = await lives(e, w); assert.ok(s.pending);
  s = await lives(e, w, 3); assert.ok(s.pending); assert.equal(w.orders, 0);
  s = await lives(e, w, 20); assert.equal(w.orders, 1); assert.equal(s.trades.length, 1); sound(w, s);
});
run("an order that is delayed cannot come through after it was given up", async (w) => {
  const e = w.start(); await e.addFees("12"); w.fault = "late"; await lives(e, w, 1);
  while ((await lives(e, w)).pending); assert.deepEqual(await w.deliverLate(), { status: "err", response: "expired" });
  const s = await lives(e, w, 20); assert.equal(w.orders, 1); sound(w, s);
});
run("a delayed order that still comes in time is booked once", async (w) => {
  const e = w.start(); await e.addFees("12"); w.fault = "late"; let s = await lives(e, w, 1, 1_000); assert.ok(s.pending); await w.deliverLate();
  s = await lives(e, w, 5); assert.equal(w.orders, 1); assert.equal(s.trades.length, 1); sound(w, s);
});
run("fills that show up late", async (w) => {
  const e = w.start(); await e.addFees("12"); w.noFills = 6; let s = await lives(e, w); assert.ok(s.pending); s = await lives(e, w); assert.equal(s.pending, null); assert.equal(w.orders, 1); sound(w, s);
});
run("partial fill: only that part is spent, the rest is used later", async (w) => {
  const e = w.start(); await e.addFees("30"); let cut = true;
  w.market.asks = [["50.01", "0.3"]]; e.hook = (n) => { if (n === "written" && cut) { cut = false; w.market.asks = [["50.01", "0.05"]]; } };
  let s = await lives(e, w); assert.equal(wire(s.size), "0.05"); sound(w, s); assert.match(s.note, /part/);
  w.market.asks = [["50.01", "9"]]; s = await lives(e, w); assert.equal(w.orders, 2); assert.equal(wire(s.size), "0.59"); sound(w, s);
});
run("no sellers left when the order arrives: nothing spent, waits longer each time, then stops", async (w) => {
  const e = w.start({ hook: (n) => { if (n === "written") w.market.asks = [["51", "9"]]; if (n === "accrued") w.market.asks = [["50.01", "9"]]; } });
  await e.addFees("12"); let s = await lives(e, w); assert.equal(s.spent, 0n); assert.equal(w.orders, 1); s = await lives(e, w, 2); assert.equal(w.orders, 1);
  s = await lives(e, w, 200); assert.equal(w.orders, 5); assert.match(s.halted, /5 orders/); s = await lives(w.start(), w, 5); assert.equal(w.orders, 5);
  const ok = w.start(); await ok.resume(); s = await lives(ok, w); assert.equal(w.orders, 6); sound(w, s);
});
run("a refusal is reported and never counted as bought", async (w) => {
  const e = w.start(); await e.addFees("12"); w.fault = { reply: { status: "ok", response: { type: "order", data: { statuses: [{ error: "Insufficient margin to place order." }] } } } };
  let s = await lives(e, w); assert.match(s.note, /Insufficient margin/); while ((s = await lives(e, w)).pending); assert.equal(s.size, 0n); assert.equal(s.spent, 0n);
});
run("a lying answer does not count: it says filled, the exchange knows nothing", async (w) => {
  const e = w.start(); await e.addFees("12"); w.fault = { reply: { status: "ok", response: { type: "order", data: { statuses: [{ filled: { totalSz: "0.2", avgPx: "50", oid: 1 } }] } } } };
  const s = await lives(e, w); assert.equal(s.size, 0n); assert.ok(s.pending);
});
run("a key that is not approved can do nothing", async (w) => {
  const e = w.start({}); w.agent = accountOf(generatePrivateKey()).address.toLowerCase(); await e.addFees("50"); const s = await lives(e, w, 3); assert.match(s.problem, /not approved/); assert.equal(w.acts.length, 0);
});
run("exchange down: nothing lost, goes on later", async (w) => {
  const e = w.start(); await e.addFees("12"); w.down = true; let s = await lives(e, w, 2); assert.match(s.problem, /502/); w.down = false; s = await lives(e, w); assert.equal(s.problem, null); assert.equal(w.orders, 1); sound(w, s);
});
run("somebody else trades on the account: stops, and closing sells only our part", async (w) => {
  const e = w.start(); await e.addFees("12"); await lives(e, w); const ours = w.paper.s.pos.HYPE.sz; w.paper.s.pos.HYPE.sz += e8("1"); await e.addFees("50");
  let s = await lives(e, w, 3); assert.match(s.halted, /another size|exchange shows/); assert.equal(w.orders, 1);
  w.store.askClose(); s = await lives(e, w, 3); assert.equal(s.closing, false); assert.equal(s.size, 0n); assert.equal(w.held(), "1"); assert.ok(ours > 0n);
});
run("one odd look is not enough to stop", async (w) => {
  const e = w.start(); await e.addFees("12"); await lives(e, w); const p = w.paper.s.pos.HYPE, sz = p.sz; p.sz = 0n; await lives(e, w); p.sz = sz; const s = await lives(e, w); assert.equal(s.halted, null); assert.equal(s.mismatch, 0); sound(w, s);
});
run("long gone on the exchange (liquidated): stops, close clears it as a loss", async (w) => {
  const e = w.start(); await e.addFees("12"); let s = await lives(e, w); const lost = s.cost + s.buyFees; w.paper.s.pos.HYPE.sz = 0n; s = await lives(e, w, 2); assert.ok(s.halted);
  w.store.askClose(); s = await lives(e, w, 2); assert.equal(s.size, 0n); assert.equal(s.realised, -lost); assert.equal(w.orders, 1); assert.match(s.note, /full loss/);
});
run("a long that was there before is not ours: no order at all", async (w) => {
  w.paper.s.pos.HYPE = { sz: e8("3") }; const e = w.start(); await e.addFees("50"); const s = await lives(e, w, 3); assert.ok(s.halted); assert.equal(w.acts.length, 0);
});
run("leverage changed by hand: stops buying", async (w) => {
  const e = w.start(); await e.addFees("12"); await lives(e, w); w.paper.s.lev.HYPE = { type: "cross", value: 5 }; await e.addFees("12"); const s = await lives(e, w); assert.match(s.halted, /1x/); assert.equal(w.orders, 1);
});
run("testnet price far from the oracle: no order", async (w) => {
  Object.assign(w.market, { mark: "63.6", oracle: "101", bids: [["63.5", "9"]], asks: [["63.6", "9"]] }); const e = w.start(); await e.addFees("50"); const s = await lives(e, w, 3); assert.match(s.note, /away from the real-world price/); assert.equal(w.acts.length, 0);
});
run("the limit on the whole long holds", async (w) => {
  const e = w.start(); await e.addFees("500"); const s = await lives(e, w, 10); assert.ok(s.cost <= usd("100") && s.cost > usd("89")); assert.match(s.note, /limit/); sound(w, s);
});
run("pause: no order, also when it comes at the last moment; resume goes on", async (w) => {
  const e = w.start(); await e.addFees("12"); w.store.pause(); await lives(e, w, 3); assert.equal(w.orders, 0);
  await e.resume(); e.hook = (n) => { if (n === "written") w.store.pause(); }; let s = await lives(e, w); assert.equal(w.orders, 0); assert.equal(s.pending, null);
  e.hook = () => {}; await e.resume(); s = await lives(e, w); assert.equal(w.orders, 1); sound(w, s);
});
run("close: sells all, reduce-only, books the result, stays paused and does not use the money again", async (w) => {
  const e = w.start(); await e.addFees("30"); let s = await lives(e, w); w.price("60"); await lives(e, w); w.store.askClose(); s = await lives(e, w);
  assert.equal(s.size, 0n); assert.equal(s.closing, false); assert.ok(s.realised > usd("5") && s.realised < usd("6")); assert.equal(w.acts.at(-1).orders[0].r, true); assert.equal(w.acts.at(-1).orders[0].b, false); sound(w, s);
  const n = w.orders; assert.ok(w.store.paused); await lives(e, w, 5); assert.equal(w.orders, n); await e.resume(); s = await lives(e, w, 3); assert.equal(w.orders, n); assert.ok(unspentOf(s) < usd("10"));
});
run("close in parts: a rest under $10 is sold too", async (w) => {
  const e = w.start(); await e.addFees("30"); await lives(e, w); w.market.bids = [["49.99", "0.5"]]; w.store.askClose(); const s = await lives(e, w); assert.equal(s.size, 0n); assert.equal(w.orders, 3);
  assert.ok(Number(w.acts.at(-1).orders[0].s) * 50 < 10); sound(w, s);
});
run("close without buyers waits, and finishes when they are back; crash and lost answer on the way", async (w) => {
  const e = w.start(); await e.addFees("30"); await lives(e, w); const bids = w.market.bids; w.market.bids = [["40", "9"]]; w.store.askClose(); let s = await lives(e, w); assert.ok(s.closing); assert.ok(s.size > 0n);
  await assert.rejects(e.resume(), /still closing/); w.market.bids = bids; w.fault = "filled-no-answer"; let armed = true;
  await assert.rejects(lives(w.start({ hook: (n) => { if (armed && n === "sent") { armed = false; throw new Crash(); } } }), w, 9), Crash); s = await lives(w.start(), w, 3); assert.equal(s.size, 0n); assert.equal(s.closing, false); sound(w, s);
});
run("close asked while a buy is still unclear: first the buy, then all of it", async (w) => {
  const e = w.start(); await e.addFees("12"); w.fault = "filled-no-answer"; w.statusUnknown = 6; await lives(e, w); w.store.askClose(); const s = await lives(e, w, 5); assert.equal(s.size, 0n); assert.equal(w.held(), "0"); assert.equal(s.closing, false);
});
run("funding: paid counts as a cost, received as a gain, each hour once", async (w) => {
  const e = w.start(); await e.addFees("12"); await lives(e, w); const pay = (h, usdc, coin = "HYPE") => w.paper.s.funding.push({ time: w.t + h, delta: { type: "funding", coin, usdc } });
  pay(1000, "-0.012"); pay(2000, "0.002"); pay(3000, "-9", "BTC"); let s = await lives(e, w, 3, 301_000); assert.equal(s.funding, 10_000n); assert.equal(s.view.page.funding, "$0.01");
  w.store.askClose(); s = await lives(e, w); assert.equal(s.funding, 0n); assert.ok(s.realised < -10_000n);
});
run("a damaged ledger stops everything instead of starting over", async (w) => {
  const e = w.start(); await e.addFees("12"); await lives(e, w); const t = readFileSync(w.store.file, "utf8"); writeFileSync(w.store.file, t.slice(0, 50)); await assert.rejects(e.tick(), /damaged/); assert.equal(w.orders, 1);
});
run("two programs at once buy once", async (w) => {
  await w.start().addFees("12"); const a = w.start(), b = w.start(); await Promise.all([a.tick(), b.tick(), a.tick()]); assert.equal(w.orders, 1); sound(w, w.store.load());
});
run("a lock left by a crash is taken over, a live one is respected", async (w) => {
  writeFileSync(w.store.lockFile, JSON.stringify({ pid: process.pid, me: "an earlier program with the same number" })); await w.start().tick();
  writeFileSync(w.store.lockFile, JSON.stringify({ pid: process.ppid, me: "x" })); await assert.rejects(w.store.locked(() => {}, 120), /Another program/);
});
run("another market or account is refused while a long is open", async (w) => {
  const e = w.start(); await e.addFees("12"); await lives(e, w); const cfg = config({ market: "BTC" }); assert.throws(() => w.start({ cfg }).load(), /open HYPE long/);
  assert.throws(() => w.start({ user: { ...w.cfg.users[0], address: USER.replaceAll("ab", "cd") } }).load(), /open HYPE long/); assert.throws(() => w.start({ mode: "dry" }).load(), /another user or mode/);
});
