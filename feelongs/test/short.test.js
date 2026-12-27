// The short: its numbers, and then the REAL ShortBox on a pretend Elysium, the engine, and the fake exchange. Everything the long has, mirrored.
import test from "node:test"; import assert from "node:assert/strict"; import { readFileSync } from "node:fs";
import { elysium, ready } from "./chain.js"; import { Crash, config } from "./fake.js";
import { SHORT_MODE, feesOf, unspentOf } from "../engine.js"; import { PaperAccount } from "../paper.js"; import { Store } from "../store.js";
import { book, costOfShort, e8, maintenance, needed, planClose, planShort, risk, riseBps, sellLimit, shortLiquidationPrice, smallest, usd, wire, worth } from "../rules.js";

const HYPE = [{ from: 0n, max: 10 }], BTC = [{ from: 0n, max: 40 }, { from: usd("10000"), max: 25 }, { from: usd("50000"), max: 10 }];
const mk = (o = {}) => ({ coin: "HYPE", szDecimals: 2, tiers: HYPE, mark: e8("50"), oracle: e8("50"), bid: e8("50"), ask: e8("50"), bids: [[e8("50"), e8("100000")]], asks: [[e8("50"), e8("100000")]], ...o });
const cfg = config(), near = (a, b, by) => assert.ok(Math.abs(Number(a) - Number(b)) <= by, `${a} is not near ${b}`);
const run = (name, fn, o) => test(name, { skip: ready ? false : "needs Foundry and contracts/lib/forge-std" }, async () => { const w = await elysium({ short: true, ...o }); try { await fn(w); } finally { w.end(); } });
const lives = async (e, w, n = 1, ms = 20_000) => { let s; for (let i = 0; i < n; i++) { w.t += ms; s = await e.tick(); } return s; };
const hour = (e, w) => lives(e, w, 42, 90_000);
/** The books fit the exchange, the position is a short, and unspent fees are really there. */
const sound = (w, s) => { assert.equal(s.problem, null); assert.equal(s.halted, null); assert.equal(wire(-s.size), s.size ? w.held() : "0"); assert.equal(w.paper.size("HYPE"), -s.size); assert.ok(unspentOf(s) >= 0n, String(unspentOf(s))); assert.ok(unspentOf(s) <= usd(w.withdrawable()) + 20_000n, `${unspentOf(s)} unspent, ${w.withdrawable()} free`); };
const kinds = (s) => s.trades.map((t) => t.kind).join(" ");
const opened = async (w, lev = 1, fees = "20") => { if (lev > 1) await w.owner("setLeverage", [lev]); const e = w.start(); await e.addFees(fees); const s = await lives(e, w); sound(w, s); assert.equal(kinds(s), "buy"); return e; };
const noise = (seed) => () => (seed = (seed * 1_103_515_245 + 12_345) % 2_147_483_648) / 2_147_483_648;

test("what liquidates a short: open positions seen on the testnet, by hand, and the formula of the docs", () => {
  // read from the testnet on 2026-12-27: size, rawUsd and the exchange's own liquidationPx, with 10x as the highest leverage. The last one is at 1x
  for (const [sz, raw, want] of [["1.44", "130.652389", "86.4103101852"], ["0.16", "13.917102", "82.8398928571"], ["0.89", "134.787937", "144.235352595"]]) near(shortLiquidationPrice(e8(sz), usd(raw), HYPE), e8(want, { up: true }), 1);
  // https://hyperliquid.gitbook.io/hyperliquid-docs/trading/liquidations : price + margin_available / size / (1 + l)
  for (const [max, lev, sz, px] of [[10, 1, 2, 50], [10, 2, 3, 60], [10, 5, 7, 114], [40, 5, 0.01, 49_000]]) {
    const n = sz * px, l = 1 / (2 * max), docs = px + (n / lev - n * l) / sz / (1 + l); near(Number(shortLiquidationPrice(e8(sz), usd((n / lev + n).toFixed(6)), [{ from: 0n, max }])) / 1e8, docs, docs * 1e-6);
  }
  // Tier 2 of BTC: the worth at that price decides, and its deduction of 75 counts. (22000 + 75) x 50 / 51 / 0.4
  near(shortLiquidationPrice(e8("0.4"), usd("22000"), BTC), e8("54105.39215686"), 1); assert.equal(shortLiquidationPrice(0n, 1n, HYPE), 0n); assert.ok(shortLiquidationPrice(e8("1"), -usd("5"), HYPE) > 0n);
});
test("at that price, and not before it, what is left is less than the exchange asks for, in every tier", () => {
  const r = noise(3);
  for (let i = 0; i < 3_000; i++) {
    const sz = e8((0.001 + r() * 3).toFixed(5)), px = e8((20_000 + r() * 60_000).toFixed(1)), n = worth(sz, px), raw = n + n / BigInt(1 + Math.floor(r() * 5)), p = shortLiquidationPrice(sz, raw, BTC), left = (at) => raw - worth(sz, at, true) - maintenance(worth(sz, at), BTC);
    assert.ok(left(p + e8("1")) < 0n && left(p - e8("1")) > 0n, `${sz} ${px}`);
  }
});
test("how far the price may rise, also at 1x, and what people are told", () => {
  for (const [lev, want] of [[1, 9042], [2, 4281], [3, 2693], [5, 1424]]) near(risk(mk(), lev, true).rise, want, 6);
  assert.match(risk(mk(), 5, true).text, /^HYPE short at 5x: if the price rises about 14\.2% \(from 50 to about 57\.1\d*\), the exchange closes the short by force\. A price can rise without a ceiling\. All fees in the short can be lost\.$/);
  assert.match(risk(mk(), 1, true).text, /rises about 90\.\d%/); assert.equal(riseBps(e8("50"), e8("40")), 0n);
});
test("fees needed: margin at the mark, and what it is sold for under the mark on top", () => {
  for (const [lev, want] of [[1, "10.50525"], [2, "5.25525"], [5, "2.10525"]]) assert.equal(costOfShort(e8("0.21"), e8("50"), e8("50"), lev), usd(want));
  assert.equal(costOfShort(e8("0.21"), e8("49.75"), e8("50"), 5), usd("2.1") + usd("0.0525") + usd("0.00525"));
  // a losing short: 1 HYPE sold at 40 with 5x, raw 48 less 0, mark 46: $2 left. All of it at 5x would need 9.2 + 1.932, 2 is there
  assert.equal(costOfShort(e8("0.21"), e8("46"), e8("46"), 5, { size: e8("1"), raw: usd("48") }), usd("9.132") + usd("0.00483"));
});
test("the smallest order is worth $10 at its own limit, and a plan never costs more than there is, at any fill", () => {
  const r = noise(5);
  for (let i = 0; i < 4_000; i++) {
    const d = Math.floor(r() * 4), mark = e8((1 + r() * 200).toFixed(3)), bid = (mark * BigInt(9_960 + Math.floor(r() * 80))) / 10_000n, m = mk({ szDecimals: d, mark, oracle: mark, bid, bids: [[bid, e8("1000000")]] }), leverage = 1 + Math.floor(r() * 5), unspent = usd((r() * 90).toFixed(6)), most = usd((r() * 400).toFixed(6));
    const p = planShort({ m, unspent, margin: 0n, cfg, leverage, most }); if (p.no) { assert.ok(["wait", "allowance", "thin", "cap"].includes(p.no), p.no); continue; }
    assert.ok(worth(p.sz, p.limit) >= usd("10")); assert.ok(p.reserve <= unspent); assert.ok(p.limit * 10_000n >= mark * 9_950n, "never more than the slippage under the mark"); assert.ok(worth(p.sz, mark > p.limit ? mark : p.limit, true) <= most);
    for (const px of [p.limit, bid > p.limit ? bid : p.limit]) {           // sold at the limit or at the best buyer's price, in the ledger and on the exchange
      const v = worth(p.sz, px), b = book({ side: "short", leverage, size: 0n, cost: 0n, margin: 0n, buyFees: 0n, spent: 0n }, "buy", [{ sz: p.sz, px, fee: (v * 45n) / 100_000n }]); assert.ok(b.spent <= p.reserve + 2n, `${b.spent} of ${p.reserve}`);
      assert.ok(worth(p.sz, mark, true) / BigInt(leverage) + worth(p.sz, mark, true) - v <= p.reserve + 2n);
    }
  }
});
test("a plan for a short: the price it may not go under, thin books, the cap, the tier, the allowance", () => {
  const ask = (more) => planShort({ m: mk(), unspent: usd("50"), margin: 0n, cfg, ...more });
  assert.equal(ask().limit, e8("49.75")); assert.equal(ask({ atLeast: e8("55.0001") }).no, "thin"); assert.equal(ask({ m: mk({ bids: [[e8("56"), e8("9")]], bid: e8("56") }), atLeast: e8("55.00001") }).limit, e8("55.001"), "rounded up, never under it"); assert.equal(ask({ atLeast: e8("40") }).limit, e8("49.75"));
  assert.match(ask({ m: mk({ bids: [[e8("49.7"), e8("99")]], bid: e8("49.7") }) }).text, /Too few buyers/); assert.equal(ask({ margin: usd("95") }).no, "cap"); assert.match(ask({ margin: usd("95") }).text, /The short is at its limit/);
  assert.match(ask({ m: mk({ oracle: e8("52") }) }).text, /nothing is sold short/); assert.match(ask({ leverage: 4, m: mk({ tiers: [{ from: 0n, max: 3 }] }) }).text, /4x is not possible for a HYPE short/); assert.equal(ask({ most: usd("10.5") }).no, "allowance");
  assert.equal(smallest(mk(), sellLimit(e8("50"), 50n, 2)), e8("0.21")); assert.equal(smallest(mk(), e8("48.5")), e8("0.22"), "it counts at its own limit");
  assert.equal(planShort({ m: mk(), unspent: usd("40"), margin: 0n, cfg: { ...cfg, slippageBps: 100n }, most: usd("10.55") }).no, "allowance", "the box counts at the mark when that is higher");
});
test("closing a short buys with a limit over the price, and never more than is there", () => {
  assert.deepEqual(planClose({ m: mk(), sz: e8("2"), held: e8("1"), cfg, short: true }), { sz: e8("1"), limit: e8("50.5") }); assert.equal(planClose({ m: mk(), sz: e8("2"), held: -e8("1"), cfg, short: true }).no, "gone");
});
test("the books of a short: a fall is the gain, fees stay, a loss is filled up first, funding can come in", () => {
  const f = (sz, px, fee = 0n) => [{ sz: e8(sz), px: e8(px), fee }], s = { side: "short", leverage: 2, size: 0n, cost: 0n, margin: 0n, buyFees: 0n, spent: 0n, funding: 0n, realised: 0n, sold: 0n, hole: 0n };
  const b = book(s, "buy", f("1", "100", 45_000n)); assert.deepEqual([b.spent, b.margin, b.cost], [50_045_000n, 50_000_000n, 100_000_000n]); b.funding = -10_000n;   // received
  let t = book(b, "take", f("0.5", "80", 18_000n)); assert.equal(t.realised, 10_000_000n - 18_000n - 22_500n + 5_000n); assert.equal(t.spent, b.spent - 25_022_500n); assert.deepEqual([t.margin, t.funding, t.hole, t.sold], [25_000_000n, -5_000n, 0n, 40_000_000n]);
  t = book({ ...b, funding: 10_000n }, "brake", f("0.5", "110")); assert.equal(t.hole, 5_027_500n); assert.equal(t.spent, b.spent - 25_022_500n + 5_027_500n); const u = book(t, "take", f("0.5", "80")); assert.equal(u.hole, 0n); assert.equal(u.spent, 0n);
  t = book(b, "brake", f("1", "300")); assert.equal(t.spent, b.spent, "not more than all of it is lost"); t = book({ ...b, funding: 0n }, "backstop", f("1", "149")); assert.equal(t.realised, -b.spent); assert.throws(() => book(b, "close", f("2", "80")), /bought back more/);
});
test("rounding is never in the owner's favour: what a short brings is rounded down, what it costs to buy back up", () => {
  const f = (sz) => [{ sz: e8(sz), px: e8("50.00001"), fee: 0n, funding: 0n }], s0 = { side: "short", leverage: 1, size: 0n, cost: 0n, margin: 0n, buyFees: 0n, spent: 0n, funding: 0n, realised: 0n };
  const s = book(s0, "buy", f("0.01")); assert.equal(s.cost, 500_000n); assert.equal(book(s, "close", f("0.01")).realised, -1n);
});
test("the pretend exchange has one position for each coin: a long and a short cancel each other out", () => {
  const p = new PaperAccount({ now: () => 1 }), m = { ...mk(), bids: [[e8("50"), e8("99")]], asks: [[e8("50"), e8("99")]] }, o = (b, s, r) => p.act({ type: "order", orders: [{ b, r, p: "50", s, c: `${Math.random()}` }] }, m).response.data.statuses[0];
  o(false, "1", false); assert.equal(p.size("HYPE"), -e8("1")); assert.match(o(false, "1", true).error, /Reduce only/); o(true, "3", false); assert.equal(p.size("HYPE"), e8("2")); assert.match(o(true, "1", true).error, /Reduce only/); o(false, "9", true); assert.equal(p.size("HYPE"), 0n);
});

run("opens, adds, a restart changes nothing, and the page shows a short", async (w) => {
  const e = await opened(w, 1); let s = w.store.load(); assert.deepEqual([s.mode, s.side], [SHORT_MODE, "short"]); assert.equal(w.orders, 1); assert.match(s.note, /^Sold short 0\.\d+ HYPE\.$/);
  const v = s.view.page; assert.deepEqual([v.mode, v.side, v.liquidationFall], ["elysium", "short", null]); assert.ok(Number(v.liquidation) > 90 && Number(v.liquidation) < 100); assert.match(v.liquidationRise, /^9\d\.\d%$/);
  await e.addFees("15"); s = await lives(w.start(), w, 3); assert.equal(kinds(s), "buy buy"); sound(w, s); w.price("45"); s = await lives(e, w); assert.equal(s.view.page.profitSign, 1); w.price("55"); s = await lives(e, w); assert.equal(s.view.page.profitSign, -1); assert.equal(w.orders, 2);
});
for (const place of ["leverage-set", "written", "sent", "entered", "saved"]) run(`crash at "${place}": one sale, right books`, async (w) => {
  const e = w.start(); await e.addFees("20"); let armed = true; await assert.rejects(lives(w.start({ hook: (n) => { if (armed && n === place) { armed = false; throw new Crash(n); } } }), w), Crash);
  const s = await lives(w.start(), w, 8); assert.equal(kinds(s), "buy"); assert.equal(w.orders, 1); sound(w, s);
});
run("a better price than planned is no reason to stop", async (w) => { w.market.bids = [["50.9", "100"]]; const e = await opened(w, 1, "40"); await e.addFees("20"); w.market.bids = [["50.3", "0.2"], ["50.1", "100"]]; const s = await lives(e, w, 3); assert.equal(kinds(s), "buy buy"); sound(w, s); });
run("funding is received while longs pay, and paid when it turns around", async (w) => {
  const e = await opened(w, 2, "40"); const fund = () => { w.t += 3_600_000; w.paper.fund(w.marketNow()); }; w.market.funding = "0.001"; fund(); let s = await lives(e, w, 2); assert.ok(s.funding < 0n, String(s.funding)); assert.match(s.view.page.funding, /^-\$/); sound(w, s); const got = s.funding;
  w.market.funding = "-0.004"; fund(); s = await lives(e, w, 2); assert.ok(s.funding > got && s.funding > 0n); sound(w, s);
});
run("take profit: not before the target, then the part, then not again until the price has fallen as much once more", async (w) => {
  const e = await opened(w, 2, "40"); await w.owner("setTakeProfit", [2_000, 5_000]); w.price("45.1"); let s = await lives(e, w, 3); assert.equal(kinds(s), "buy"); assert.match(s.view.page.rules.take, /buys back 50% of the short at 20% gain on the fees in it, 10% on the price, so from about 44\.9\d+ down/);
  const all = s.size, spent = s.spent; w.price("44.8"); s = await lives(e, w); assert.equal(kinds(s), "buy take"); assert.ok(s.size >= all / 2n && s.size <= all / 2n + e8("0.01")); assert.ok(s.realised > 0n); assert.ok(s.spent < spent); sound(w, s); assert.match(s.note, /Your target is reached\. Bought back/);
  s = await lives(e, w, 4); assert.equal(kinds(s), "buy take buy", "the fees of that part open again, the profit does not"); sound(w, s); assert.ok(usd(w.withdrawable()) - unspentOf(s) >= s.realised - 60_000n, "the profit is free money that the bot never spends");
});
run("take profit with all of it: profit only, the fees go back into a new short, nothing is paused", async (w) => {
  const e = await opened(w, 2); await w.owner("setTakeProfit", [2_000, 10_000]); w.price("44"); let s = await lives(e, w); assert.equal(s.size, 0n); assert.equal(w.held(), "0"); const fees = feesOf(s); assert.ok(unspentOf(s) >= fees - 10_000n);
  s = await lives(e, w, 2); assert.equal(kinds(s), "buy take buy"); sound(w, s); assert.equal(feesOf(s), fees); assert.equal(s.closed, ""); assert.ok(s.cost <= 2n * fees + 10_000n);
});
for (const place of ["written", "sent", "entered", "saved"]) run(`take profit, crash at "${place}": bought back once, right books`, async (w) => {
  await opened(w, 2); await w.owner("setTakeProfit", [2_000, 10_000]); w.price("44"); let armed = true; await assert.rejects(lives(w.start({ hook: (n) => { if (armed && n === place) { armed = false; throw new Crash(n); } } }), w), Crash);
  const s = await lives(w.start(), w, 10); assert.equal(s.trades.filter((t) => t.kind === "take").length, 1); sound(w, s);
});
run("nobody sells at the price: nothing is bought back at a worse one, it is tried again, and the bot does not stop", async (w) => {
  const e = await opened(w, 2); await w.owner("setTakeProfit", [2_000, 10_000]); w.price("44"); w.market.asks = [["50", "100"]]; let s = await lives(e, w, 30); assert.equal(kinds(s), "buy"); assert.equal(s.halted, null); assert.equal(s.fails, 0); assert.ok(w.orders > 3 && w.orders < 15);
  w.price("44"); s = await lives(e, w, 4); assert.ok(kinds(s).startsWith("buy take")); sound(w, s);
});
run("the brake: buys back at a loss when the price rises, puts margin in, opens nothing in danger, and does it once", async (w) => {
  const e = await opened(w, 5, "30"); await w.owner("setBrake", [6_700, usd("50")]); let s = await lives(e, w, 2); assert.equal(kinds(s), "buy"); const all = s.size, liq = s.view.page.liquidation;
  w.price("53.5"); s = await lives(e, w); assert.equal(kinds(s), "buy brake"); assert.ok(s.size < all && s.size > 0n); assert.ok(s.realised < 0n && s.hole > 0n); assert.match(s.note, /Safety brake\. Bought back/); sound(w, s);
  s = await lives(e, w); assert.ok(w.added > 0n, "margin added"); s = await lives(e, w, 4); sound(w, s); assert.ok(Number(s.view.page.liquidation) > Number(liq) + 1, `${liq} to ${s.view.page.liquidation}`); assert.equal(s.trades.filter((t) => t.kind === "brake").length, 1);
});
run("the brake without an allowance for margin still buys back, and then waits", async (w) => { const e = await opened(w, 5, "30"); await w.owner("setBrake", [6_700, 0n]); w.price("53.5"); const s = await lives(e, w, 4); assert.equal(kinds(s), "buy brake"); assert.equal(w.added, undefined); assert.match(s.note, /Nothing is sold short/); assert.equal(s.fails, 0); assert.equal(s.halted, null); });
run("the brake works at 1x too: a price that nearly doubles would liquidate", async (w) => { const e = await opened(w, 1, "40"); await w.owner("setBrake", [5_000, usd("50")]); w.price("65"); let s = await lives(e, w, 2); assert.equal(kinds(s), "buy"); w.price("67"); s = await lives(e, w); assert.equal(kinds(s), "buy brake"); s = await lives(e, w, 5); assert.equal(s.liquidated, null); sound(w, s); });
run("crash after margin was added: added once, and counted as used fees", async (w) => {
  await opened(w, 5, "30"); await w.owner("setBrake", [6_700, usd("50")]); w.price("53.5"); await lives(w.start(), w); let armed = true;
  await assert.rejects(lives(w.start({ hook: (n) => { if (armed && n === "margin") { armed = false; throw new Crash(n); } } }), w, 5), Crash); const once = w.added; const s = await lives(w.start(), w, 1, 2_000); assert.equal(w.added, once); sound(w, s); sound(w, await lives(w.start(), w, 4));
});
run("waiting for a rise: the owner's part is opened only over his price, and never by a normal order", async (w) => {
  await w.owner("setLeverage", [2]); await w.owner("setAverage", [1]); await w.owner("setDip", [1_000, 5_000]); const e = w.start(); await e.addFees("40"); let s = await lives(e, w); assert.equal(kinds(s), "buy"); assert.ok(s.spent > usd("19") && s.spent <= usd("20.01"), String(s.spent));
  assert.match(s.view.page.rules.dip, /50% of new fees waits until the price is 10% over its average of 1 hours \(not known yet/); s = await hour(e, w); assert.equal(kinds(s), "buy"); assert.match(s.note, /The rest waits for a higher price/); assert.match(s.view.page.rules.dip, /\(about 55\)\. Waiting now: \$(19|20)/); sound(w, s);
  w.price("54.8"); s = await lives(e, w, 2); assert.equal(kinds(s), "buy"); w.price("55.6"); s = await lives(e, w); assert.equal(kinds(s), "buy dip"); assert.match(s.note, /The price is high enough\. Sold short/); sound(w, s); s = await lives(e, w, 3); assert.equal(s.fails, 0); sound(w, s);
});
run("waiting for a rise: the order never gets less than his price, and a crash after sending opens once", async (w) => {
  await w.owner("setAverage", [1]); await w.owner("setDip", [1_000, 10_000]); const e = w.start(); await e.addFees("30"); let s = await hour(e, w); assert.equal(kinds(s), ""); w.price("55.2"); w.market.bids = [["55.19", "0.3"], ["54.95", "100"]]; let armed = true;
  await assert.rejects(lives(w.start({ hook: (n) => { if (armed && n === "sent") { armed = false; throw new Crash(n); } } }), w), Crash); w.market.bids = [["54.95", "100"]]; s = await lives(w.start(), w, 4); assert.equal(kinds(s), "dip"); assert.ok(s.trades[0].price >= e8("55")); assert.equal(s.trades[0].size, 30_000_000n); sound(w, s);
});
run("trend: opens under the average, buys all back over it, rests, and opens with what is left", async (w) => {
  await w.owner("setLeverage", [2]); await w.owner("setAverage", [1]); await w.owner("setTrend", [200, 1]); const e = w.start(); await e.addFees("40"); let s = await lives(e, w); assert.equal(kinds(s), ""); assert.match(s.note, /The fees wait: the average is not ready/); s = await hour(e, w); assert.match(s.note, /the trend is not down/); assert.equal(s.fails, 0);
  w.price("48.5"); s = await lives(e, w); assert.equal(kinds(s), "buy"); assert.match(s.view.page.rules.trend, /opens only while the price is 2% under .* also at a loss/); sound(w, s); w.price("50.5"); s = await lives(e, w); assert.equal(kinds(s), "buy"); w.price("51.5"); s = await lives(e, w); assert.equal(kinds(s), "buy trend"); assert.equal(s.size, 0n); assert.ok(s.realised < 0n && s.hole > 0n); assert.match(s.note, /The trend is up\. Bought back/);
  w.price("42"); s = await lives(e, w, 5); assert.equal(kinds(s), "buy trend"); assert.match(s.note, /resting after a purchase/); assert.equal(s.closed, ""); sound(w, s); for (let i = 0; i < 40; i++) { w.price(String(42 - i / 4)); s = await lives(e, w, 1, 90_000); } assert.equal(kinds(s), "buy trend buy"); assert.equal(w.store.paused, false); sound(w, s);
});
run("liquidated by a rise: booked from the fills, told plainly, paused until resumed", async (w) => {
  const e = await opened(w, 5); const a = w.store.load(); w.price("57.3"); let s = await lives(e, w); assert.equal(s.size, 0n); assert.equal(s.halted, null); assert.match(s.liquidated, /^Liquidated\. The price rose too far and the exchange closed the whole short by force .*Result: -\$1\d\.\d\d\. The bot is paused and opens nothing/); assert.ok(w.store.paused);
  const back = a.margin + a.buyFees + s.realised; assert.ok(back > 0n && back < usd("6"), String(back)); w.price("50"); s = await lives(w.start(), w, 5); assert.equal(w.orders, 1); assert.ok(s.liquidated);
});
run("jumped through at once: the liquidator takes all margin, and that is the result", async (w) => { const e = await opened(w, 5); const a = w.store.load(); w.price("90"); const s = await lives(e, w); assert.equal(s.realised, -(a.margin + a.buyFees)); assert.ok(s.liquidated); });
run("a close by the owner is a reduce-only purchase, and the ledger follows it", async (w) => {
  const e = await opened(w, 3), size = w.store.load().size; w.price("48"); await w.owner("close", [size, e8("48.4")]); let s = await lives(e, w); assert.equal(s.size, 0n); assert.equal(w.held(), "0"); assert.equal(kinds(s), "buy close"); assert.ok(s.realised > 0n); assert.match(s.note, /Closed by you, in the contract\. It opens nothing/); s = await lives(e, w, 5); assert.equal(w.orders, 2);
});
run("a long on the account: the bot stops, sends nothing, and never touches it, whatever the rules say", async (w) => {
  const e = await opened(w, 5, "30"); await w.owner("setTakeProfit", [1, 10_000]); await w.owner("setBrake", [9_000, usd("50")]); const p = w.paper.s.pos.HYPE, n = w.orders, acts = w.acts.length; p.sz = -p.sz; p.raw = -p.raw / 2n;
  for (const px of ["40", "50", "60"]) { w.price(px); await lives(e, w, 3); } const s = await lives(e, w); assert.match(s.halted, /The exchange shows \d.* HYPE, the ledger -\d.*Nothing more is sold short/); assert.equal(w.orders, n); assert.equal(w.acts.length, acts); assert.ok(w.paper.size("HYPE") > 0n);
});
test("a long and a short box on one account: the second one never trades, in both directions", { skip: !ready }, async () => {
  for (const short of [true, false]) { const w = await elysium({ short }); try { const e = w.start(); w.paper.act({ type: "order", orders: [{ b: short, r: false, p: short ? "51" : "49", s: "1", c: "other" }] }, w.marketNow()); await e.addFees("40"); const s = await lives(e, w, 6); assert.match(s.halted, /Somebody traded on this account/); assert.equal(w.orders, 0); assert.equal(w.paper.size("HYPE"), short ? e8("1") : -e8("1")); } finally { w.end(); } }
});
run("the client signs no purchase without a rule, nothing in the wrong direction, and no box of the other kind", async (w) => {
  await opened(w, 2); const o = { a: 1, b: true, p: "50", s: "0.1", r: true, c: "0x1" }, c = w.client();
  for (const [order, rule] of [[o, undefined], [o, "close"], [{ ...o, b: false, r: false }, "take"], [{ ...o, r: false }, "brake"], [{ ...o, r: false }, undefined], [{ ...o, b: false }, undefined]]) await assert.rejects(c.act({ type: "order", orders: [order], rule }), (x) => x.unsent && /only sell short, and buy back/.test(x.message));
  await assert.rejects(w.client({ short: false }).check({ asset: 1, szDecimals: 2 }), /This box is for a short\. This bot works for longs only/); await c.check({ asset: 1, szDecimals: 2, coin: "HYPE" });
  const l = await elysium(); try { await assert.rejects(l.client({ short: true }).check({ asset: 1, szDecimals: 2 }), /for a long and not for a short/); } finally { l.end(); }
});
run("a rule that is not met yet is no failed order, and the page works out the liquidation when the exchange says none", async (w) => {
  const e = await opened(w, 2), s = w.store.load(), said = Number(s.view.page.liquidation); e.p = null; e.refresh(s); assert.ok(said > 70 && Math.abs(Number(s.view.page.liquidation) - said) < 0.1, `${said}, ${s.view.page.liquidation}`);
  assert.equal(s.view.needMicro, needed(e.m, e.cfg, 2, e.pos(s), true)); assert.notEqual(s.view.needMicro, needed(e.m, e.cfg, 2, e.pos(s)));
  const code = readFileSync(new URL("../contracts/src/ShortBox.sol", import.meta.url), "utf8"); for (const no of ["the price is not high enough", "the trend is not down", "resting after a purchase"]) { assert.ok(code.includes(`"${no}"`), no); e.failed(s, no, "buy"); assert.equal(s.fails, 0); } e.failed(s, "price too low", "buy"); assert.equal(s.fails, 1);
});
run("more margin than the ledger knows: up to a cent of rounding is no riddle when all fees went in, anything above it is", async (w) => {
  const e = await opened(w, 2, "20"); e.readFunding = async () => {};
  for (const [over, ok] of [[-1n, true], [0n, true], [1n, true], [10_000n, true], [10_001n, false], [usd("3"), false]]) {
    const s = structuredClone(w.store.load()), m = s.margin; s.arrived += usd("5"); const left = unspentOf(s); assert.ok(left > usd("1")); await e.trueUp(s, { raw: e.raw(s) + left + over });
    assert.equal(!s.halted, ok, String(over)); if (ok) { assert.equal(s.margin, m + left + (over < 0n ? over : 0n)); assert.equal(unspentOf(s), over < 0n ? -over : 0n); } else { assert.match(s.halted, /The short holds .* more margin than the fees explain/); assert.equal(s.margin, m); }
  }
});
run("a ledger of a short is refused by a bot for longs, and the other way round", async (w) => {
  await opened(w, 2); const had = w.store.load(), long = w.start({ short: false, client: w.client({ short: false }) }); await assert.rejects(async () => long.tick(), /belongs to another user or mode/); assert.deepEqual(w.store.load(), had);
  const x = new Store(w.dir, "long"); x.save({ ...had, mode: "elysium", side: undefined }); await assert.rejects(async () => w.start({ store: new Store(w.dir, "long") }).tick(), /belongs to another user or mode/);
  new Store(w.dir, "odd").save({ ...had, side: undefined }); await assert.rejects(async () => w.start({ store: new Store(w.dir, "odd") }).tick(), /belongs to another user or mode/);
  for (const more of [{ mode: "testnet" }, { mode: "dry" }, { client: w.client({ short: false }) }]) assert.throws(() => w.start({ short: true, ...more }), /needs a ShortBox/);
});
for (const [seed, drift, want] of [[5, 0.53, "take"], [11, 0.47, "brake"], [23, 0.48, "brake"], [42, 0.5, "take"]]) run(`a wild market with both rules on, path ${seed}: the books always fit`, async (w) => {
  const r = noise(seed); await w.owner("setLeverage", [4]); await w.owner("setTakeProfit", [1_500, 6_000]); await w.owner("setBrake", [6_700, usd("500")]); let e = w.start(), p = 50, s; await e.addFees("25"); await lives(e, w);
  for (let i = 0; i < 60; i++) { p = Math.max(20, p * (1 + (r() - drift) * 0.05)); w.price(p.toFixed(3)); if (r() < 0.15) await e.addFees("7"); if (r() < 0.1) e = w.start(); s = await lives(e, w); if (s.liquidated) break; if (!s.pending && !/added as margin/.test(s.note)) sound(w, s); }
  assert.ok(!s.liquidated); assert.ok(kinds(s).includes(want), kinds(s));
});
