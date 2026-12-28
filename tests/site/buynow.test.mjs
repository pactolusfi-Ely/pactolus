// node --test tests/site/buynow.test.mjs   Checks site/js/buynow.js ("Buy now" of Auto-buy), and that a swap never pays less or spends more than what was shown (site/js/swap.js).
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import vm from "node:vm";

const file = (f) => readFileSync(new URL("../../site/js/" + f, import.meta.url), "utf8");
const store = { map: new Map(), full: false, getItem: (k) => store.map.get(k) ?? null, setItem(k, v) { if (store.full) throw new Error("no room"); store.map.set(k, String(v)); } };
const ctx = { window: {}, localStorage: store };
vm.runInNewContext(file("buynow.js"), ctx);
const B = ctx.window.BUYNOW, same = (a, b, m) => assert.deepEqual(JSON.parse(JSON.stringify(a, (k, v) => (typeof v === "bigint" ? String(v) : v))), b, m);

const ZERO = "0x" + "0".repeat(40), USDC = "0x" + "b4".repeat(20), COIN = "0x" + "dc".repeat(20), ME = "0x" + "11".repeat(20), OTHER = "0x" + "22".repeat(20), HOOK = "0x" + "6b".repeat(20);
const w = (x) => BigInt.asUintN(256, BigInt(x)).toString(16).padStart(64, "0"), sqrt = (per) => BigInt(Math.round(Math.sqrt(per) * 2 ** 96));
const NOW = 1_800_000_000, E = 10n ** 18n;

// ---- when the button is offered
const usdc = { step: 100, agree: 5, ref: sqrt(68e-12), refAt: NOW - 1200 }, coin = { step: 200, agree: 0, ref: sqrt(1_550_000), refAt: NOW - 300 };
const base = () => ({ p: { target: COIN, due: [[ZERO, 66n * E / 1000n], [USDC, 1_700_000n]], box: [] }, tokens: [ZERO, USDC], routes: { [USDC]: { ...usdc }, [COIN]: { ...coin } }, pools: { [USDC]: sqrt(68e-12), [COIN]: sqrt(812_000) }, now: NOW, gasPrice: 500_000_000n, measured: false, bot: true });
const offer = (f = () => {}) => { const x = base(); f(x); return B.offer(x); };

test("offered while the token's price is what holds the bot up", () => {
  const x = offer();
  assert.equal(x.ok, true); assert.ok(Math.abs(x.worth / 1e18 - 0.091) < 0.001); assert.ok(Math.abs(x.gap - 0.909) < 0.01);
  assert.ok(offer((y) => { y.pools[COIN] = sqrt(2_000_000); }).gap < 0);       // it fell: the bot waits as well
});
test("not offered when it would not help", () => {
  const no = (f, m) => assert.equal(offer(f).ok, false, m);
  no((x) => { x.p.target = ZERO; }, "buys HYPE already"); no((x) => { x.p.any = true; }, "a pasted token"); no((x) => { x.bot = false; }, "the bot is off");
  no((x) => { x.pools[COIN] = sqrt(1_550_000 * 1.03); }, "the bot buys by itself soon"); no((x) => { delete x.routes[COIN]; }, "no swap for the token"); no((x) => { x.pools[COIN] = 0n; }, "price not read");
  no((x) => { x.p.due = null; }, "fees not read"); no((x) => { x.p.due = [[ZERO, 29n * E / 1000n], [USDC, 0n]]; }, "below the bot's least amount"); no((x) => { x.gasPrice = 10_000_000_000n; }, "gas costs too much for the bot");
  no((x) => { x.routes[USDC].agree = 1; }, "USDC not ready"); no((x) => { x.routes[USDC].refAt = NOW - 7_100; }, "USDC's price too old"); no((x) => { x.pools[USDC] = sqrt(72e-12); }, "USDC moved, too"); no((x) => { delete x.routes[USDC]; }, "no swap for USDC");
  no((x) => { x.tokens = [ZERO, COIN]; x.p.due = [[ZERO, E], [COIN, 0n]]; }, "the vault itself holds the token");
});
test("what lies in the box counts, small unclaimed fees do not", () => {
  assert.equal(offer((x) => { x.p.due = [[ZERO, 0n], [USDC, 0n]]; x.p.box = [[ZERO, 4n * E / 100n]]; }).worth, 0.04e18);
  assert.equal(offer((x) => { x.p.due = [[ZERO, 4n * E / 1000n], [USDC, 0n]]; x.p.box = [[ZERO, 28n * E / 1000n]]; }).ok, false);
  assert.equal(offer((x) => { x.p.due = [[ZERO, 0n], [USDC, 0n]]; x.p.box = [[COIN, 10n ** 30n]]; }).ok, false);
});
test("a route as the contract gives it", () => {
  const hex = "0x" + [ZERO, COIN, 8388608, 200, HOOK, 30000, 200, 3, 0, 3n * E / 10n, 99, 12345, NOW, 777, NOW].map(w).join(""), r = B.route(hex);
  same(r, { key: { c0: ZERO, c1: COIN, fee: 8388608, tick: 200, hooks: HOOK }, step: 200, agree: 0, ref: "12345", refAt: NOW });
  assert.equal(B.route("0x" + w(0).repeat(15)), null); assert.equal(B.route(null), null);
});

// ---- where somebody stands
let n = 0;
const log = (topic, topics, data, block, id = 0) => ({ topics: [topic, "0x" + w(id), ...topics.map((t) => "0x" + w(t))], data: "0x" + data.map(w).join(""), blockNumber: "0x" + block.toString(16), logIndex: "0x" + (n++).toString(16), blockTimestamp: "0x" + (NOW + block).toString(16) });
const opened = (t, b, id) => log(B.T.opened, [ME, OTHER], [t, OTHER, 5], b, id), set = (t, b, id) => log(B.T.target, [t], [3], b, id), got = (t, x, b, id) => log(B.T.delivered, [t], [x], b, id);

test("only HYPE of this position, after the change, counts", () => {
  const before = [opened(COIN, 1), got(ZERO, 9, 2), got(COIN, 1000, 3)], start = [set(ZERO, 10), got(ZERO, 5, 10)];
  assert.equal(B.span(before, 0), null);
  const s = B.span([...before, ...start, got(ZERO, 60, 12), got(ZERO, 24, 13), got(COIN, 7, 13), opened(ZERO, 1, 1), got(ZERO, 1_000_000, 14, 1)].reverse(), 0);
  assert.equal(s.arrived, 89n); assert.equal(s.back, COIN); assert.equal(s.block, 10); assert.equal(s.at, NOW + 10); assert.equal(s.lastAt, NOW + 13);
  assert.equal(B.span([...before, ...start, set(COIN, 20)], 0), null);                                   // switched back
  const second = B.span([...before, ...start, set(COIN, 20), set(ZERO, 30), got(ZERO, 3, 31)], 0);
  assert.equal(second.arrived, 3n); assert.notEqual(second.start, s.start);                              // an earlier round is over
  assert.equal(B.span([...before, ...start, set(ZERO, 15), got(ZERO, 1, 16)], 0).arrived, 6n);           // HYPE picked twice is one span
  assert.equal(B.span([opened(ZERO, 1), got(ZERO, 4, 2)], 0), null);                                     // always was on HYPE
});
test("the steps", () => {
  const s = { start: "10:1", back: COIN, block: 10, at: NOW, arrived: 0n, lastAt: 0 }, at = (o, x = s) => B.step({ s: x, rest: 0.09e18, note: { start: "10:1" }, now: NOW + 60, ...o });
  same(at({}), { step: "wait", late: false }); same(at({ now: NOW + 301 }), { step: "wait", late: true });
  const some = { ...s, arrived: 5n, lastAt: NOW + 50 };
  assert.equal(at({}, some).step, "wait"); assert.equal(at({ rest: null }, some).step, "wait");                                  // more is on its way
  assert.equal(at({ rest: 0.004e18 }, some).step, "buy"); assert.equal(at({ now: NOW + 240 }, some).step, "buy"); assert.equal(at({ rest: 0 }).step, "wait");
  const asked = { start: "10:1", asked: { at: NOW + 100, block: 12, amount: "5" } };
  same(at({ note: asked, now: NOW + 200 }, some), { step: "unsure", left: 320 });
  assert.equal(at({ note: asked, now: NOW + 521 }, some).step, "buy");                                                           // its deadline is over
  assert.equal(at({ note: { start: "10:1", bought: { hash: "0x1" } } }, some).step, "back");
  assert.equal(at({ rest: 0, note: { start: "3:1", bought: { hash: "0x1" } } }, some).step, "buy");                              // a purchase of an earlier round says nothing
});
test("never more than what arrived, and something stays for the network", () => {
  const gas = 500_000_000n, keep = 3_000_000_000_000_000n;
  same(B.spend(84n * E / 1000n, 5n * E, gas), { amount: String(84n * E / 1000n), keep: String(keep), less: false });
  same(B.spend(84n * E / 1000n, 84n * E / 1000n, gas), { amount: String(81n * E / 1000n), keep: String(keep), less: true });
  assert.equal(B.spend(E, keep, gas).amount, 0n); assert.equal(B.spend(E, 0n, gas).amount, 0n); assert.equal(B.spend(E, E, 0n).keep, 2_000_000_000_000_000n);
});
test("what the browser keeps", () => {
  const p = { key: "0xAA:0" }, s = { start: "10:1", at: NOW }, kind = (now = NOW + 60) => B.kind(p, ME, s, now);
  assert.equal(kind(), "hint"); assert.equal(kind(NOW + 15 * 86_400), "");
  B.set(p, ME, { begun: NOW }); assert.equal(kind(), "flow"); same(B.get(p, ME), { start: "10:1" }); assert.equal(kind(NOW + 99 * 86_400), "flow");
  assert.equal(B.get(p, OTHER), null); assert.equal(B.get({ key: "0xAA:1" }, ME), null);
  B.set(p, ME, { chosen: 1 }); assert.equal(kind(), "");
  B.set(p, ME, { start: "3:1" }); assert.equal(kind(), "hint");
  B.set(p, ME, null); assert.equal(B.get(p, ME), null);
  store.full = true; assert.equal(B.set(p, ME, { begun: 1 }), false); store.full = false;
  store.map.set("pactolus.buynow", "not json"); assert.equal(B.get(p, ME), null); assert.equal(B.set(p, ME, { begun: 1 }), true); store.map.clear();
});
test("the purchase is found by who paid how much", () => {
  const tx = (from, value, hash) => ({ from, value: "0x" + BigInt(value).toString(16), hash }), a = { amount: "500" };
  assert.equal(B.landed([tx(ME, 499, "0x1"), tx(OTHER, 500, "0x2"), tx(ME.toUpperCase().replace("X", "x"), 500, "0x3")], a, ME), "0x3");
  assert.equal(B.landed([tx(ME, 499, "0x1"), tx(OTHER, 500, "0x2"), null], a, ME), null); assert.equal(B.landed([], a, ME), null);
});

// ---- the swap itself, as step 2 uses it
function swapper({ outs, balance = 10n * E }) {
  const sent = [], order = [], pools = { tokens: {}, pools: [{ venue: "Uniswap v4", liquidity: "1", t0: { addr: ZERO, sym: "HYPE", dec: 18 }, t1: { addr: COIN, sym: "COIN", dec: 18 }, fee: 3000, tickSpacing: 60, hooks: ZERO }] };
  const pad = (h) => String(h).replace(/^0x/, "").toLowerCase().padStart(64, "0");
  const c = { window: { PACTOLUS: { swapFeeBps: 15, swapFeeRecipient: OTHER, explorer: "" }, ETH: { W: { address: ME }, enc: { addr: pad, uint: (x) => pad(BigInt(x).toString(16)) }, dec: { uint: (h) => BigInt(h.slice(0, 66)) },
    batchCall: async (l) => l.map(() => "0x" + w(outs.length > 1 ? outs.shift() : outs[0])), rpc: async (m) => { order.push(m); return m === "eth_getBalance" ? "0x" + balance.toString(16) : "0x"; }, sendTx: async (tx) => { order.push("send"); sent.push(tx); return "0xhash"; } } },
    fetch: async () => ({ json: async () => pools }), document: {}, console };
  vm.runInNewContext(file("swap.js"), c);
  return { R: c.window.SWAPR, sent, order };
}
const say = () => {}, opts = { me: ME, say, sym: "HYPE", button: "Buy COIN" };
test("the swap spends the amount that was shown, with 1% slippage at most", async () => {
  const { R, sent, order } = swapper({ outs: [100_000n] }), q = await R.quote(ZERO, COIN, 84n);
  assert.equal(q.net, 99_850n); assert.equal(q.min, 98_851n);
  const r = await R.trade(q, { ...opts, before: () => order.push("before") });
  assert.equal(r.hash, "0xhash"); assert.equal(sent.length, 1); assert.equal(sent[0].value, 84n); assert.equal(sent[0].from, ME); assert.equal(sent[0].to, R.ROUTER);
  const word = (i) => BigInt("0x" + sent[0].data.slice(10 + 64 * i, 74 + 64 * i));
  assert.equal(word(1), 0n); assert.equal(word(2), BigInt(COIN)); assert.equal(word(3), 84n); assert.equal(word(4), 98_851n); assert.equal(word(5), BigInt(ME));
  same(order.slice(-3), ["eth_call", "before", "send"]);                                                 // dry run, then the note, then the wallet
});
test("a worse price needs a new yes, a better one raises the minimum", async () => {
  const bad = swapper({ outs: [100_000n, 98_000n] }), r = await bad.R.trade(await bad.R.quote(ZERO, COIN, 84n), opts);
  assert.equal(bad.sent.length, 0); assert.match(r.why, /press Buy COIN again/); assert.equal(r.again.net, 97_853n);
  const up = swapper({ outs: [100_000n, 110_000n] }); await up.R.trade(await up.R.quote(ZERO, COIN, 84n), opts);
  assert.equal(BigInt("0x" + up.sent[0].data.slice(10 + 256, 74 + 256)), 108_736n);
});
test("nothing is sent without enough HYPE, or when the note could not be kept", async () => {
  const poor = swapper({ outs: [100_000n], balance: 83n }); await assert.rejects(poor.R.trade(await poor.R.quote(ZERO, COIN, 84n), opts), /More than your wallet holds/); assert.equal(poor.sent.length, 0);
  const x = swapper({ outs: [100_000n] }); await assert.rejects(x.R.trade(await x.R.quote(ZERO, COIN, 84n), { ...opts, before: () => { throw new Error("Nothing was sent"); } })); assert.equal(x.sent.length, 0);
});
test("KyberSwap: its checked answer is used when it pays more, a wrong one never", async () => {
  const h = JSON.parse(readFileSync(new URL("kyber-honest.json", import.meta.url), "utf8")).find((x) => x.pair === "HYPE-PCTLS"), router = "0x6131B5fae19EA4f9D964eAc0408E4408b66337b5", amount = BigInt(h.amountIn), out = h.out;
  const go = async (built, direct) => {
    const sent = [], notes = [], hex = (x) => "0x" + w(x), pad = (y) => String(y).replace(/^0x/, "").toLowerCase().padStart(64, "0");
    const c = { AbortController, setTimeout, clearTimeout, URLSearchParams, console, document: {}, window: { PACTOLUS: { swapFeeBps: 15, swapFeeRecipient: "0x4e431A0b9be857419C26bD6fFFC9966b9cB7a639", explorer: "", kyber: { base: "/k", router, feeBps: 15 } },
      ETH: { W: { address: ME }, enc: { addr: pad, uint: (y) => pad(BigInt(y).toString(16)) }, dec: { uint: (y) => BigInt(y.slice(0, 66)) }, batchCall: async (l) => l.map(() => hex(direct)), rpc: async (m) => (m === "eth_getBalance" ? hex(10n * amount) : "0x"), sendTx: async (tx) => { sent.push(tx); return "0xhash"; } } },
      fetch: async (u) => ({ ok: true, json: async () => (u.startsWith("/k/routes") ? { code: 0, data: { routerAddress: router, routeSummary: { amountOut: h.quoted } } } : u.startsWith("/k/route/build") ? { code: 0, data: { ...h.built, ...built } }
        : { tokens: {}, pools: [{ venue: "Uniswap v4", liquidity: "1", t0: { addr: ZERO, sym: "HYPE", dec: 18 }, t1: { addr: out, sym: "PCTLS", dec: 18 }, fee: 3000, tickSpacing: 60, hooks: ZERO }] }) }) };
    vm.runInNewContext(file("kyber.js"), c); vm.runInNewContext(file("swap.js"), c);
    const R = c.window.SWAPR, seen = await R.quote(ZERO, out, amount), r = await R.trade(seen, { ...opts, before: (tx) => notes.push(tx) });
    return { sent, notes, seen, r, R, K: c.window.KYBER };
  };
  const good = await go({}, 1n);
  assert.equal(good.r.via, " via KyberSwap"); assert.equal(good.sent.length, 1); assert.equal(good.sent[0].to.toLowerCase(), router.toLowerCase()); assert.equal(good.sent[0].value, amount); assert.ok(good.K.isChecked(good.sent[0])); assert.equal(good.notes[0], good.sent[0]);
  const worse = await go({ routerAddress: OTHER }, 1n); assert.equal(worse.sent.length, 0); assert.match(worse.r.why, /press Buy COIN again/);      // the direct pool pays less than what was shown
  const near = await go({ routerAddress: OTHER }, BigInt(h.quoted)); assert.equal(near.sent.length, 1); assert.equal(near.sent[0].to, near.R.ROUTER); assert.equal(near.sent[0].value, amount);
});
