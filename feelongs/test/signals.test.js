// Fees that wait for a lower price, and the trend: the REAL LongBox on a pretend Elysium, the engine, and the fake exchange.
import test from "node:test"; import assert from "node:assert/strict";
import { elysium, ready } from "./chain.js"; import { Crash } from "./fake.js";
import { unspentOf } from "../engine.js"; import { usd, wire } from "../rules.js";

const run = (name, fn) => test(name, { skip: ready ? false : "needs Foundry and contracts/lib/forge-std" }, async () => { const w = await elysium(); try { await fn(w); } finally { w.end(); } });
const lives = async (e, w, n = 1, ms = 20_000) => { let s; for (let i = 0; i < n; i++) { w.t += ms; s = await e.tick(); } return s; };
/** An hour and a bit, so that the shortest average is there. */
const hour = (e, w) => lives(e, w, 42, 90_000);
const kinds = (s) => s.trades.map((t) => t.kind).join(" ");
const sound = (w, s) => { assert.equal(s.problem, null); assert.equal(s.halted, null); assert.equal(wire(s.size), w.held()); assert.ok(unspentOf(s) >= 0n); assert.ok(unspentOf(s) <= usd(w.withdrawable()) + 20_000n); };

run("dip: the owner's part waits, is bought only under his price, and never by a normal buy", async (w) => {
  await w.owner("setLeverage", [2]); await w.owner("setAverage", [1]); await w.owner("setDip", [1_000, 5_000]);
  const e = w.start(); await e.addFees("40"); let s = await lives(e, w); assert.equal(kinds(s), "buy", "before the average is known the other part buys as always"); assert.ok(s.spent > usd("19") && s.spent <= usd("20"), String(s.spent));
  assert.match(s.view.page.rules.dip, /50% of new fees waits until the price is 10% under its average of 1 hours \(not known yet/);
  s = await hour(e, w); assert.equal(kinds(s), "buy"); assert.match(s.note, /The rest waits for a lower price/); assert.match(s.view.page.rules.dip, /\(about 45\)\. Waiting now: \$(19|20)/); sound(w, s);
  w.price("45.2"); s = await lives(e, w, 2); assert.equal(kinds(s), "buy");
  w.price("44.2"); s = await lives(e, w); assert.equal(kinds(s), "buy dip"); assert.match(s.note, /The price is low enough\. Bought/); assert.ok(unspentOf(s) < usd("6"), `${unspentOf(s)}: what is left is only what a losing long may be asked for again`); sound(w, s);
  s = await lives(e, w, 3); assert.equal(kinds(s), "buy dip"); assert.equal(s.fails, 0); sound(w, s);
});
run("dip: with all of it waiting nothing is bought before, and the order never costs more than his price", async (w) => {
  await w.owner("setAverage", [1]); await w.owner("setDip", [1_000, 10_000]); const e = w.start(); await e.addFees("30"); let s = await hour(e, w); assert.equal(kinds(s), "");
  w.price("44.85"); w.market.asks = [["44.86", "0.3"], ["45.05", "100"]]; s = await lives(e, w); assert.equal(kinds(s), "dip"); assert.ok(s.trades[0].price <= 4_500_000_000n); assert.equal(s.trades[0].size, 30_000_000n); sound(w, s);
});
run("dip: a crash after sending buys once", async (w) => {
  await w.owner("setAverage", [1]); await w.owner("setDip", [1_000, 10_000]); const e = w.start(); await e.addFees("15"); await hour(e, w); w.price("44"); let armed = true;
  await assert.rejects(lives(w.start({ hook: (n) => { if (armed && n === "sent") { armed = false; throw new Crash(n); } } }), w), Crash);
  const s = await lives(w.start(), w, 4); assert.equal(kinds(s), "dip"); sound(w, s);
});
run("trend: waits in dollars, buys over the average, sells all under it, rests, and buys with what is left", async (w) => {
  await w.owner("setLeverage", [2]); await w.owner("setAverage", [1]); await w.owner("setTrend", [200, 1]); const e = w.start(); await e.addFees("30");
  let s = await lives(e, w); assert.equal(kinds(s), ""); assert.match(s.note, /The fees wait: the average is not ready/); s = await hour(e, w); assert.match(s.note, /the trend is not up/); assert.equal(s.fails, 0);
  w.price("51.5"); s = await lives(e, w); assert.equal(kinds(s), "buy"); assert.match(s.view.page.rules.trend, /buys only while the price is 2% over .* also at a loss/); sound(w, s);
  w.price("49.5"); s = await lives(e, w); assert.equal(kinds(s), "buy"); w.price("48.5"); s = await lives(e, w); assert.equal(kinds(s), "buy trend"); assert.equal(s.size, 0n); assert.ok(s.realised < 0n && s.hole > 0n); assert.match(s.note, /The trend is down/);
  w.price("60"); s = await lives(e, w, 5); assert.equal(kinds(s), "buy trend"); assert.match(s.note, /resting after a sale/); assert.equal(s.closed, ""); sound(w, s);
  for (let i = 0; i < 40; i++) { w.price(String(60 + i)); s = await lives(e, w, 1, 90_000); } assert.equal(kinds(s), "buy trend buy"); assert.equal(w.store.paused, false); sound(w, s);
});
run("the average is kept going at most about 48 times in a window, also while the bot is paused, and not at all when off", async (w) => {
  const e = w.start(); let s = await lives(e, w, 5, 90_000); assert.equal(w.txs, undefined); await w.owner("setAverage", [1]); w.store.pause(); s = await lives(e, w, 60, 25_000); assert.ok(w.txs.length > 15 && w.txs.length <= 20, String(w.txs.length)); assert.equal(s.problem, null);
});
