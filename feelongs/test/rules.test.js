import test from "node:test"; import assert from "node:assert/strict";
import { LIMITS, accrue, book, buyLimit, costOf, dollars, e8, gapBps, parseAmount, planBuy, planClose, readConfig, roundPrice, sellLimit, smallest, usd, wire, worth } from "../rules.js";
import { config } from "./fake.js";
const cfg = config(), mk = (o = {}) => { const m = { mark: "50", oracle: "50", bid: "49.99", ask: "50.01", depth: "100", szDecimals: 2, ...o }; return { coin: "HYPE", tiers: [{ from: 0n, max: 10 }], szDecimals: m.szDecimals, mark: e8(m.mark), oracle: e8(m.oracle), bid: e8(m.bid), ask: e8(m.ask), asks: [[e8(m.ask), e8(m.depth)]] }; };

test("amounts are exact, both ways", () => {
  assert.equal(usd("10.000001"), 10_000_001n); assert.equal(e8("0.00000001"), 1n); assert.equal(wire(e8("49079.0")), "49079"); assert.equal(wire(-e8("0.5")), "-0.5");
  assert.equal(usd("0.0000001", { up: true }), 1n); assert.equal(usd("-0.0000019", { signed: true, up: true }), -1n);
  for (const x of ["", "1e3", "-1", ".5", "1.0000001", "NaN", "1,5", " 1"]) assert.throws(() => usd(x));
  assert.equal(dollars(-1_239_999n), "-$1.23"); assert.equal(dollars(0n), "$0.00"); assert.equal(dollars(-5_085n), "-$0.0050"); assert.equal(dollars(99n), "$0.00");
});
test("prices follow Hyperliquid's tick rule", () => {
  const r = (p, d, up = false) => wire(roundPrice(e8(p), d, up));
  assert.equal(r("1234.56", 1), "1234.5"); assert.equal(r("1234.56", 1, true), "1234.6"); assert.equal(r("123456.7", 0), "123456"); assert.equal(r("123456", 5), "123456");
  assert.equal(r("0.0012345", 0), "0.001234"); assert.equal(r("0.012345", 1), "0.01234"); assert.equal(r("58.40449", 2), "58.404"); assert.equal(r("49324.395", 5), "49324"); assert.equal(r("9.99999", 2, true), "10");
  assert.throws(() => roundPrice(0n, 2, false));
});
test("slippage is never more than allowed after rounding", () => {
  for (const [p, d] of [["58.404", 2], ["49079", 5], ["7.7777", 2], ["101.23", 2]]) { const m = e8(p); assert.ok(buyLimit(m, 50n, d) * 10_000n <= m * 10_050n); assert.ok(sellLimit(m, 100n, d) * 10_000n >= m * 9_900n); }
});
test("the smallest order is over $10 everywhere it could be measured", () => {
  for (const o of [{}, { mark: "58.404", bid: "55.927", ask: "58.41", oracle: "58" }, { mark: "49079", bid: "49074", ask: "49085", oracle: "49097", szDecimals: 5 }, { mark: "9999.9", bid: "9999", ask: "10000", oracle: "9999", szDecimals: 0 }]) {
    const m = mk(o), sz = smallest(m); assert.ok(worth(sz, m.bid) >= LIMITS.minOrder); assert.equal(sz % 10n ** BigInt(8 - m.szDecimals), 0n);
  }
  const weird = mk({ bid: "1" }); assert.ok(worth(smallest(weird), weird.mark) < usd("11.5"));
});
test("buys only what the fees cover, at the worst price and with the trading fee", () => {
  const m = mk(), need = costOf(smallest(m), buyLimit(m.mark, 50n, 2));
  assert.equal(planBuy({ m, unspent: need - 1n, margin: 0n, cfg }).no, "wait");
  const p = planBuy({ m, unspent: need, margin: 0n, cfg }); assert.equal(p.sz, smallest(m)); assert.equal(p.reserve, need);
  let x = 12345n;
  for (let i = 0; i < 400; i++) {                  // many amounts and prices: never over the fees, and one step more would be
    x = (x * 1103515245n + 12345n) % 2147483648n; const unspent = usd("10") + (x % usd("80")), mark = wire(e8("5") + (x * 7919n) % e8("90"));
    const mm = mk({ mark, oracle: mark, bid: mark, ask: mark, depth: "1000" }), q = planBuy({ m: mm, unspent, margin: 0n, cfg });
    if (q.no) { assert.equal(q.no, "wait"); assert.ok(unspent < q.need); continue; }
    assert.ok(q.reserve <= unspent); assert.ok(costOf(q.sz + 1_000_000n, q.limit) > unspent); assert.ok(worth(q.sz, mm.mark) >= LIMITS.minOrder);
  }
});
test("cap, thin book and a price far from the oracle", () => {
  const rich = usd("5000");
  const p = planBuy({ m: mk(), unspent: rich, margin: usd("60"), cfg }); assert.ok(p.reserve <= usd("40") && p.reserve > usd("39"));
  assert.equal(planBuy({ m: mk(), unspent: rich, margin: usd("95"), cfg }).no, "cap");
  assert.equal(planBuy({ m: mk({ ask: "50.3" }), unspent: rich, margin: 0n, cfg }).no, "thin"); assert.equal(planBuy({ m: mk({ depth: "0.1" }), unspent: rich, margin: 0n, cfg }).no, "thin");
  assert.equal(planBuy({ m: mk({ depth: "0.3" }), unspent: rich, margin: 0n, cfg }).sz, e8("0.3"));
  assert.equal(planBuy({ m: mk({ mark: "63.6", bid: "63.5", ask: "63.6", oracle: "101" }), unspent: rich, margin: 0n, cfg }).no, "gap");
  assert.equal(gapBps(98n, 100n), 200n); assert.equal(gapBps(1n, 0n), 1_000_000n);
});
test("closing never sells more than the exchange shows", () => {
  const m = mk(); assert.equal(planClose({ m, sz: 5n, held: 3n, cfg }).sz, 3n); assert.equal(planClose({ m, sz: 5n, held: 9n, cfg }).sz, 5n); assert.equal(planClose({ m, sz: 5n, held: -9n, cfg }).no, "gone");
});
test("pretend income: exact however often one looks, and none for the time the bot was off", () => {
  const u = { deposit: usd("1500"), aprBps: 6000n, speed: 1n }, day = 86_400_000;
  let s = { carry: 0n, sum: 0n }; for (let i = 0; i < day / 1000; i++) { const a = accrue(s, u, 1000); s = { carry: a.carry, sum: s.sum + a.add }; }
  assert.equal(s.sum, usd("900") / 365n);
  assert.equal(accrue({ carry: 0n }, u, 9 * day).add, accrue({ carry: 0n }, u, 120_000).add); assert.equal(accrue({ carry: 0n }, u, -5).add, 0n);
});
test("books: average entry, part sales, and nothing left after the last one", () => {
  let s = { leverage: 1, margin: 0n, funding: 0n, size: 0n, cost: 0n, buyFees: 0n, spent: 0n, realised: 0n };
  s = book(s, "buy", [{ sz: e8("0.2"), px: e8("50"), fee: 4_500n }]); s = book(s, "buy", [{ sz: e8("0.2"), px: e8("60"), fee: 5_400n }]);
  assert.equal(s.cost, usd("22")); assert.equal(s.spent, usd("22.0099"));
  s = book(s, "close", [{ sz: e8("0.1"), px: e8("70"), fee: 3_150n }]); assert.equal(s.cost, usd("16.5")); assert.equal(s.realised, usd("1.5") - 3_150n - 2_475n);
  s = book(s, "close", [{ sz: e8("0.3"), px: e8("40"), fee: 5_400n }]); assert.deepEqual([s.size, s.cost, s.buyFees], [0n, 0n, 0n]); assert.equal(s.spent, usd("22.0099"));
  assert.throws(() => book(s, "close", [{ sz: 1n, px: 1n, fee: 0n }]));
});
test("config: leverage is not set there, no unknown words, no higher ceiling", () => {
  assert.throws(() => config({ leverage: 3 }), /not set in the config/); assert.throws(() => config({ maxleverage: 1 }), /not set in the config/); assert.throws(() => config({ slipage: 1 }), /unknown/);
  assert.throws(() => config({ maxFeesInLongUsd: "1001" }), /at most/); assert.throws(() => config({ maxOracleGapBps: 5000 })); assert.throws(() => config({ slippageBps: 0.5 })); assert.throws(() => config({ market: "DOGE" }));
  assert.throws(() => config({ users: [{ id: "../x", depositUsd: "1", assumedYearlyPct: "1" }] })); assert.throws(() => parseAmount("1.234", 2));
});
