// Take profit and the safety brake: the REAL LongBox on a pretend Elysium, the engine, and the fake exchange.
import test from "node:test"; import assert from "node:assert/strict";
import { elysium, ready } from "./chain.js"; import { Crash } from "./fake.js";
import { feesOf, unspentOf } from "../engine.js"; import { book, e8, usd, wire, worth } from "../rules.js";

const run = (name, fn, o) => test(name, { skip: ready ? false : "needs Foundry and contracts/lib/forge-std" }, async () => { const w = await elysium(o); try { await fn(w); } finally { w.end(); } });
const lives = async (e, w, n = 1, ms = 20_000) => { let s; for (let i = 0; i < n; i++) { w.t += ms; s = await e.tick(); } return s; };
const free = (w) => usd(w.withdrawable());
/** The books fit the exchange, and unspent fees are really there. */
const sound = (w, s) => { assert.equal(s.problem, null); assert.equal(s.halted, null); assert.equal(wire(s.size), w.held()); assert.ok(unspentOf(s) >= 0n); assert.ok(unspentOf(s) <= free(w) + 20_000n, `${unspentOf(s)} unspent, ${free(w)} free`); };
const kinds = (s) => s.trades.map((t) => t.kind).join(" ");
const opened = async (w, lev, fees = "20") => { if (lev > 1) await w.owner("setLeverage", [lev]); const e = w.start(); await e.addFees(fees); const s = await lives(e, w); sound(w, s); assert.equal(kinds(s), "buy"); return e; };

test("the books: fees stay, profit is what is above them, and a loss is filled up first", () => {
  const s = { leverage: 2, size: 0n, cost: 0n, margin: 0n, buyFees: 0n, spent: 0n, funding: 0n, realised: 0n, sold: 0n, hole: 0n }, f = (sz, px, fee = 0n) => [{ sz: e8(sz), px: e8(px), fee }];
  let b = book(s, "buy", f("1", "100", 45_000n)); assert.deepEqual([b.spent, b.margin], [50_045_000n, 50_000_000n]); b.funding = 10_000n;
  let t = book(b, "take", f("0.5", "120", 27_000n)); assert.equal(t.spent, b.spent - 25_022_500n); assert.equal(t.realised, 10_000_000n - 27_000n - 22_500n - 5_000n); assert.deepEqual([t.margin, t.funding, t.hole], [25_000_000n, 5_000n, 0n]);
  t = book(b, "brake", f("0.5", "90")); assert.equal(t.hole, 5_027_500n); assert.equal(t.spent, b.spent - 25_022_500n + 5_027_500n);
  const u = book(t, "take", f("0.5", "120")); assert.equal(u.hole, 0n); assert.equal(u.spent, 0n, "everything is back"); assert.ok(u.realised > 4_900_000n && u.realised < 5_000_000n);
  t = book(b, "brake", f("1", "10")); assert.equal(t.spent, b.spent, "not more than all of it is lost"); assert.equal(book(b, "close", f("1", "120")).spent, b.spent, "a close by the owner buys nothing again");
});
run("both rules are off until the owner sets them", async (w) => {
  const e = await opened(w, 3); w.price("80"); let s = await lives(e, w, 3); assert.equal(kinds(s), "buy"); w.price("36"); s = await lives(e, w, 3); assert.equal(kinds(s), "buy"); assert.deepEqual(s.view.page.rules, { take: "off", brake: "off", dip: "off", trend: "off" });
});
run("take profit: not before the target, then the part, then not again until the price has risen as much once more", async (w) => {
  const e = await opened(w, 2, "40"); await w.owner("setTakeProfit", [2_000, 5_000]); w.price("54.9"); let s = await lives(e, w, 3); assert.equal(kinds(s), "buy"); assert.match(s.view.page.rules.take, /sells 50% of the long at 20% gain on the fees in it, 10% on the price, so from about 55/);
  const all = s.size, spent = s.spent; w.price("55.2"); s = await lives(e, w); assert.equal(kinds(s), "buy take"); assert.ok(s.size >= all / 2n && s.size <= all / 2n + e8("0.01")); assert.ok(s.realised > 0n); assert.ok(s.spent < spent); sound(w, s); assert.match(s.note, /Your target is reached/);
  s = await lives(e, w, 4); assert.equal(kinds(s), "buy take buy", "the fees of the sold part buy again, the profit does not"); assert.equal(w.store.paused, false); sound(w, s); assert.ok(free(w) - unspentOf(s) >= s.realised - 60_000n, "the profit is free money that the bot never spends");
});
run("take profit with all of it: profit only, the fees go back into a new long, nothing is paused", async (w) => {
  const e = await opened(w, 2); await w.owner("setTakeProfit", [2_000, 10_000]); w.price("56"); let s = await lives(e, w); assert.equal(s.size, 0n); assert.equal(w.held(), "0"); const fees = feesOf(s); assert.ok(unspentOf(s) >= fees - 10_000n, "all fees are there again");
  s = await lives(e, w, 2); assert.equal(kinds(s), "buy take buy"); sound(w, s); assert.equal(feesOf(s), fees); assert.equal(s.closed, ""); assert.ok(s.cost <= 2n * fees + 10_000n, "bought with the fees, not with the profit");
});
run("the target is on the fees in the long, and never under 0.2% of the price", async (w) => { const e = await opened(w, 5); await w.owner("setTakeProfit", [1, 10_000]); w.price("50.05"); let s = await lives(e, w, 2); assert.equal(kinds(s), "buy"); w.price("50.3"); s = await lives(e, w); assert.equal(kinds(s), "buy take"); assert.ok(s.realised > 0n); sound(w, s); });
for (const place of ["written", "sent", "entered", "saved"]) run(`take profit, crash at "${place}": one sale, right books`, async (w) => {
  await opened(w, 2); await w.owner("setTakeProfit", [2_000, 10_000]); w.price("56"); let armed = true;
  await assert.rejects(lives(w.start({ hook: (n) => { if (armed && n === place) { armed = false; throw new Crash(n); } } }), w), Crash);
  const s = await lives(w.start(), w, 10); assert.equal(s.trades.filter((t) => t.kind === "take").length, 1); sound(w, s);
});
run("a sale whose transaction got no answer is looked up, not repeated", async (w) => {
  const e = await opened(w, 2); await w.owner("setTakeProfit", [2_000, 10_000]); w.price("56"); w.core.hide = 12; e.hook = (n) => { if (n === "written") { e.hook = () => {}; w.txFault = "no-answer"; } }; const n = w.orders;
  let s = await lives(e, w); assert.ok(s.pending); for (let i = 0; i < 6 && s.pending; i++) s = await lives(w.start(), w, 1, 3_000); assert.equal(kinds(s), "buy take"); assert.equal(w.orders, n + 1); sound(w, s);
});
run("nobody buys at the price: nothing is sold at a worse one, it is tried again, and the bot does not stop", async (w) => {
  const e = await opened(w, 2); await w.owner("setTakeProfit", [2_000, 10_000]); w.price("56"); w.market.bids = [["50", "100"]]; let s = await lives(e, w, 30); assert.equal(kinds(s), "buy"); assert.equal(s.halted, null); assert.equal(s.fails, 0); assert.ok(w.orders > 3 && w.orders < 15);
  w.price("56"); s = await lives(e, w, 4); assert.ok(kinds(s).startsWith("buy take")); sound(w, s);
});
run("the brake: sells at a loss, puts margin back, buys nothing in danger, and does it once", async (w) => {
  const e = await opened(w, 5, "30"); await w.owner("setBrake", [6_700, usd("50")]); let s = await lives(e, w, 2); assert.equal(kinds(s), "buy"); const all = s.size, liq = s.view.page.liquidation;
  w.price("46.5"); s = await lives(e, w); assert.equal(kinds(s), "buy brake"); assert.ok(s.size < all && s.size > 0n); assert.ok(s.realised < 0n && s.hole > 0n); assert.match(s.note, /Safety brake/); sound(w, s);
  s = await lives(e, w); assert.ok(w.added > 0n, "margin added"); s = await lives(e, w, 4); sound(w, s); assert.ok(Number(s.view.page.liquidation) < Number(liq) - 1, `${liq} to ${s.view.page.liquidation}`); assert.equal(s.trades.filter((t) => t.kind === "brake").length, 1);
  const equity = s.view.markE8 && worth(s.size, e8("46.5")) - s.cost + s.margin; assert.ok(worth(s.size, e8("46.5")) <= equity * 53n / 10n, "at most about 5x again");
});
run("the brake without an allowance for margin still sells, and then waits instead of buying", async (w) => {
  const e = await opened(w, 5, "30"); await w.owner("setBrake", [6_700, 0n]); w.price("46.5"); const s = await lives(e, w, 6); assert.equal(kinds(s), "buy brake"); assert.equal(w.added, undefined); assert.match(s.note, /Nothing is bought/); assert.equal(s.fails, 0); assert.equal(s.halted, null);
});
run("the brake has no effect at 1x", async (w) => { const e = await opened(w, 1); await w.owner("setBrake", [9_000, usd("50")]); w.price("20"); const s = await lives(e, w, 3); assert.equal(kinds(s), "buy"); assert.match(s.view.page.rules.brake, /no effect at 1x/); });
run("crash after margin was added: added once, and counted as used fees", async (w) => {
  await opened(w, 5, "30"); await w.owner("setBrake", [6_700, usd("50")]); w.price("46.5"); await lives(w.start(), w); let armed = true;
  await assert.rejects(lives(w.start({ hook: (n) => { if (armed && n === "margin") { armed = false; throw new Crash(n); } } }), w, 5), Crash); const once = w.added; const s = await lives(w.start(), w, 1, 2_000); assert.equal(w.added, once); sound(w, s); sound(w, await lives(w.start(), w, 4));
});
run("paused here, the rules go on; paused in the contract, nothing does", async (w) => {
  const e = await opened(w, 2); await w.owner("setTakeProfit", [2_000, 10_000]); await w.owner("pause"); w.price("56"); let s = await lives(e, w, 3); assert.equal(kinds(s), "buy"); w.store.pause(); await w.owner("resume"); s = await lives(e, w, 5); assert.equal(kinds(s), "buy take"); assert.match(s.note, /Paused/); sound(w, s);
});
run("the client signs no sale without a rule, no buy as a sale, and an old box is refused", async (w) => {
  await opened(w, 2); const o = { a: 1, b: false, p: "50", s: "0.1", r: true, c: "0x1" }, c = w.client();
  for (const [order, rule] of [[o, undefined], [o, "close"], [{ ...o, b: true, r: false }, "take"], [{ ...o, r: false }, "brake"]]) await assert.rejects(c.act({ type: "order", orders: [order], rule }), (x) => x.unsent && /only buy/.test(x.message));
  await assert.rejects(w.rpc("eth_call", [{ from: w.txs[0].from, to: w.box, data: "0x12345678" }, "latest"])); await w.rpc("anvil_setCode", [w.box, "0x6000"]); await assert.rejects(w.client().check({ asset: 1, szDecimals: 2 }), /older one/);
});
for (const [seed0, drift, want] of [[7, 0.49, "take"], [11, 0.53, "brake"], [23, 0.52, "brake"], [42, 0.5, "take"]]) run(`a wild market with both rules on, path ${seed0}: the books always fit`, async (w) => {
  let seed = seed0; const r = () => (seed = (seed * 1_103_515_245 + 12_345) % 2_147_483_648) / 2_147_483_648; await w.owner("setLeverage", [4]); await w.owner("setTakeProfit", [1_500, 6_000]); await w.owner("setBrake", [6_700, usd("500")]);
  let e = w.start(), p = 50, s; await e.addFees("25"); await lives(e, w);
  for (let i = 0; i < 60; i++) { p = Math.max(20, p * (1 + (r() - drift) * 0.05)); w.price(p.toFixed(3)); if (r() < 0.15) await e.addFees("7"); if (r() < 0.1) e = w.start(); s = await lives(e, w); if (s.liquidated) break; if (!s.pending && !/added as margin/.test(s.note)) sound(w, s); }   // margin just added is in the books from the next look on
  assert.ok(!s.liquidated); assert.ok(kinds(s).includes(want), kinds(s));
});
