// Long and short boxes side by side: one shared bot, the REAL LongBox, ShortBox, HomeAccount and HomeAccount2 on pretend chains (homeworld.js).
import test from "node:test"; import assert from "node:assert/strict"; import { existsSync, readFileSync } from "node:fs"; import { join } from "node:path";
import { home2Code, home2Creation, shortCode } from "../contracts/box-code.mjs"; import { ready } from "./chain.js"; import { own, setup, usd } from "./homeworld.js";
import { homeOf } from "../home.js"; import { roadOf } from "../road.js"; import { WHY, main, readCode, readHome } from "../shared.js"; import { Store, fromText } from "../store.js"; import { wire } from "../rules.js";

const run = (name, fn) => test(name, { skip: ready ? false : "needs Foundry and contracts/lib/forge-std" }, async () => { const w = await setup(); try { await fn(w); } catch (e) { e.message += `\n--- the bot said ---\n${w.said.slice(-12).join("\n")}`; throw e; } finally { w.close(); } });
const file = (f) => JSON.parse(readFileSync(new URL(`../${f}.json`, import.meta.url), "utf8")), held = (w, o) => w.people.get(o.account).paper.size("HYPE"), ledger = (w, o) => new Store(join(w.dir, "boxes"), o.box).load();
const why = (l) => Object.fromEntries(l.map((x) => [x.box, x.why])), kinds = (w, o) => ledger(w, o).trades.map((t) => t.kind).join(" ");
const opposite = (w, o, b, s) => w.people.get(o.account).paper.act({ type: "order", orders: [{ b, r: false, p: b ? "55" : "45", s, c: `x${s}` }] }, w.marketNow());

test("shortbox.json, homeaccount2.json and home2.json are what the source gives", { skip: !ready }, () => { assert.deepEqual(file("shortbox"), shortCode()); assert.deepEqual(file("homeaccount2"), home2Code()); assert.deepEqual(file("home2"), home2Creation()); });
run("both boxes and both home accounts are known by their code, byte by byte, and never taken for each other", async (w) => {
  const l = await w.plain(1), s = await w.plain(2, { side: "short" }), h1 = await w.home(3), h2 = await w.home(4, { version: 2 }), code = (a) => w.rpc("eth_getCode", [a, "latest"]), flip = (c, i) => `${c.slice(0, i)}${c[i] === "0" ? "1" : "0"}${c.slice(i + 1)}`;
  const long = readCode(await code(l.box)), short = readCode(await code(s.box)); assert.equal(long.side, undefined); assert.equal(short.side, "short"); assert.equal(short.owner, s.owner); assert.equal(short.account, s.owner); assert.equal(short.asset, 1); assert.equal(short.toE8, long.toE8); assert.equal(short.maxLeverage, long.maxLeverage);
  const c = await code(s.box); for (const i of [3, 400, 3_000, 9_000, 20_000, 30_000, c.length - 1]) assert.equal(readCode(flip(c, i)), null, String(i)); assert.equal(readCode(`${c}00`), null); assert.equal(readCode(c.slice(0, -2)), null); assert.equal(readCode(c, file("longbox")), null);
  const v1 = readHome(await code(h1.account)), d = await code(h2.account), v2 = readHome(d); assert.equal(v1.version, undefined); assert.equal(v2.version, 2); assert.equal(v2.owner, h2.owner); assert.equal(readCode(d), null); for (const i of [3, 900, 5_000, d.length - 1]) assert.equal(readHome(flip(d, i)), null, String(i));
  assert.notEqual(homeOf(own(4), w.key.address, [1]), homeOf(own(4), w.key.address, [1], 2)); assert.equal(homeOf(own(4), w.key.address, [1], 2).toLowerCase(), h2.account);
});
run("one bot serves both: a rise takes the long's profit and brakes the short, a fall the other way round", async (w) => {
  const rules = [["setLeverage", [2]], ["setTakeProfit", [2_000, 10_000]], ["setBrake", [6_000, 0n]]], l = await w.plain(1, { dollars: "25", rules }), s = await w.plain(2, { dollars: "25", rules, side: "short" }), bot = w.shared(); await w.rounds(bot, 6);
  assert.ok(held(w, l) > 0n && held(w, s) < 0n); for (const o of [l, s]) assert.equal(kinds(w, o), "buy"); assert.equal(ledger(w, l).side, undefined); assert.equal(ledger(w, l).mode, "elysium"); assert.equal(ledger(w, s).side, "short"); assert.equal(ledger(w, s).mode, "elysium-short"); assert.equal(wire(ledger(w, s).size), wire(-held(w, s)));
  const p = w.pub(); assert.deepEqual(Object.fromEntries(p.boxes.map((x) => [x.box, x.side])), { [l.box]: "long", [s.box]: "short" }); assert.deepEqual(Object.keys(p.boxes[0]).sort(), ["box", "coin", "lastLook", "paused", "side", "why"]); assert.ok(w.said.some((t) => t.includes(`${s.box} (HYPE, short) is served now`)));
  await l.rule("setAllowance", [0n]); await s.rule("setAllowance", [0n]); const first = held(w, s); w.price("67"); await w.rounds(bot, 4); assert.equal(kinds(w, l), "buy take"); assert.equal(held(w, l), 0n); assert.equal(kinds(w, s), "buy brake"); assert.ok(held(w, s) > first && held(w, s) < 0n, "only down to what its leverage allows, never through zero");
  assert.ok(ledger(w, l).realised > 0n && ledger(w, s).realised < 0n); for (const o of [l, s]) assert.equal(ledger(w, o).halted, null);
  w.price("50"); const a = await w.plain(3, { dollars: "25", rules }), b = await w.plain(4, { dollars: "25", rules, side: "short" }); await w.rounds(bot, 6); assert.ok(held(w, a) > 0n && held(w, b) < 0n); await a.rule("setAllowance", [0n]); await b.rule("setAllowance", [0n]); w.price("34"); await w.rounds(bot, 4);
  assert.equal(kinds(w, a), "buy brake"); assert.equal(kinds(w, b), "buy take"); assert.ok(ledger(w, a).realised < 0n && ledger(w, b).realised > 0n);
});
for (const [first, second] of [["long", "short"], ["short", "long"]]) run(`a ${second} for the coin in which the account has a ${first}: it waits, and when the first box goes it still touches nothing`, async (w) => {
  const a = await w.plain(1, { dollars: "40", side: first }), b = await w.plain(1, { side: second }), s = w.shared(); await w.rounds(s, 8); const has = held(w, a), n = w.orders; assert.ok(first === "long" ? has > 0n : has < 0n);
  assert.deepEqual(why(w.pub().boxes), { [a.box]: null }); assert.deepEqual(w.pub().waiting, [{ box: b.box, coin: "HYPE", side: second, why: "double" }]); assert.ok(w.said.some((t) => /a coin has only one position, long or short/.test(t)));
  await a.rule("setBot", [own(9)]); await b.rule("setBot", [w.key.address]); await b.rule("setTakeProfit", [1, 10_000]); await b.rule("setBrake", [9_000, usd(20)]); w.fund(a.account, "40"); for (const px of ["50", "58", "43"]) { w.price(px); await w.rounds(s, 5); }
  assert.equal(w.pub().boxes[0].box, b.box); assert.equal(w.pub().boxes[0].why, "stopped"); assert.equal(held(w, a), has, "never touched"); assert.equal(w.orders, n);
  // the owner wants to go on, but the other position is still there; then it is closed
  await b.rule("setBot", [w.key.address]); await w.rounds(s, 3); assert.ok(ledger(w, b).halted); assert.equal(w.orders, n); assert.ok(w.said.some((t) => /holds another position than the ledger/.test(t)));
  await b.rule("setBrake", [0, 0n]); await b.rule("setTakeProfit", [0, 0]); delete w.people.get(a.account).paper.s.pos.HYPE; w.price("50"); await b.rule("setBot", [w.key.address]); await w.rounds(s, 6); assert.equal(ledger(w, b).halted, null); assert.ok(second === "short" ? held(w, b) < 0n : held(w, b) > 0n);
});
run("somebody turns the short into a long by hand: the bot stops, and no rule sells or buys anything", async (w) => {
  const o = await w.plain(1, { dollars: "60", side: "short", rules: [["setAllowance", [usd(12)]], ["setTakeProfit", [1, 10_000]], ["setBrake", [9_000, usd(20)]]] }), s = w.shared(); await w.rounds(s, 5); assert.ok(held(w, o) < 0n); const n = w.orders; opposite(w, o, true, "0.6"); const has = held(w, o); assert.ok(has > 0n);
  for (const px of ["40", "50", "75"]) { w.price(px); await w.rounds(s, 4); } assert.equal(held(w, o), has); assert.equal(w.orders, n); assert.equal(w.pub().boxes[0].why, "stopped");
});
run("an older version of this program sees no short in the books, keeps their place, and finds no ledger it could take for a long's", async (w) => {
  const l = await w.plain(1, { dollars: "15" }), s = await w.plain(2, { side: "short" }), bot = w.shared(); await w.rounds(bot, 5);
  const b = w.book(); assert.deepEqual(Object.keys(b.boxes), [l.box]); assert.deepEqual(Object.keys(b.shorts), [s.box]); assert.equal(b.shorts[s.box].side, "short"); assert.equal(ledger(w, s).mode, "elysium-short", "there before the first order");
  const t = w.shared(); assert.deepEqual(Object.keys(t.data.boxes).sort(), [l.box, s.box].sort()); assert.equal(t.data.shorts, undefined); w.fund(s.account, "15"); await w.rounds(t, 5); assert.ok(held(w, s) < 0n);
  await s.rule("setBot", [own(9)]); await w.rounds(t, 3); assert.equal(w.book().shorts, undefined, "no short, no such place");
});
run("a ShortBox that an older version did not know is looked at again after a start", async (w) => {
  const o = await w.plain(1, { dollars: "15", side: "short" }), s = w.shared(); s.data.refused.push({ box: o.box, why: "code" }); s.data.from = BigInt(await w.rpc("eth_blockNumber")) + 1n; s.save();
  const t = w.shared(); await w.rounds(t, 6); assert.equal(w.pub().boxes[0]?.box, o.box); assert.deepEqual(w.pub().refused.filter((x) => x.box === o.box), []); assert.ok(held(w, o) < 0n);
});
run("a short on the first kind of home account is refused, because that one could not close it. The second kind takes both", async (w) => {
  const bad = await w.home(1, { side: "short", dollars: "25", kept: "25" }), s2 = await w.home(2, { side: "short", version: 2, dollars: "25", kept: "25" }), l2 = await w.home(3, { version: 2, dollars: "25", kept: "25" }), l1 = await w.home(4, { dollars: "25", kept: "25" }), s = w.shared();
  for (const o of [bad, s2, l2, l1]) await o.sync(); await w.rounds(s, 16); const p = w.pub(); assert.deepEqual(why(p.refused)[bad.box], "oldhome"); assert.ok(WHY.oldhome); assert.equal(held(w, bad), 0n); assert.deepEqual(new Set(p.boxes.map((x) => x.box)), new Set([s2, l2, l1].map((o) => o.box)));
  assert.ok(held(w, s2) < 0n); assert.ok(held(w, l2) > 0n); assert.ok(held(w, l1) > 0n);
});
run("not two kinds of home account at one address", async (w) => {
  const o = await w.home(1, { version: 2, dollars: "25", kept: "25" }), other = await w.home(1), get = (a) => w.hy.rpc("eth_getCode", [a, "latest"]), bare = (a) => roadOf(own(1), a).slice(2).toLowerCase(), code = (await get(other.account)).replaceAll(bare(other.account), bare(o.account));
  const v = readHome(code); assert.deepEqual([v.owner, v.road, v.version], [own(1), `0x${bare(o.account)}`, undefined]); await w.hy.rpc("anvil_setCode", [o.account, code]);
  const s = w.shared(); await w.rounds(s, 8); assert.equal(why(w.pub().waiting)[o.box], "home"); assert.equal(held(w, o), 0n); assert.equal(w.pub().boxes[0]?.box, other.box, "the other one is served");
});
run("the profit of a short goes home as shares, once, and the fees stay for the next one", async (w) => {
  const o = await w.home(1, { side: "short", version: 2, dollars: "25", kept: "25", rules: [["setTakeProfit", [2_000, 10_000]]] }), s = w.shared(); await o.sync(); await w.fresh(); await w.rounds(s, 9); assert.equal(w.orders, 1); assert.ok(held(w, o) < 0n); await o.sync(); await w.rounds(s, 6); assert.equal(await w.asked(), 0n, "fees are no profit, and neither is what it was sold for");
  w.price("39"); await o.sync(); await w.rounds(s, 1); assert.equal(await w.asked(), 0n, "a gain on paper is none either"); assert.equal(w.orders, 2, "bought back"); const all = usd(+w.withdrawable(o.account)); assert.ok(all > usd(28));
  await o.sync(); for (let i = 0; i < 12 && !(await w.asked()); i++) await w.rounds(s, 1); assert.equal(await w.asked(), 1n); const x = await w.obey(o); assert.ok(x > usd(3) && all - x >= usd(25) - 2n && all - x <= usd(25) + 2n, `${x} of ${all}`);
  for (let i = 0; i < 12 && await o.on998(); i++) await w.rounds(s, 1); assert.equal(await o.on998(), 0n); await w.bridge(o); await w.fresh(); for (let i = 0; i < 12 && !(await o.shares()); i++) await w.rounds(s, 1); assert.ok(await o.shares() >= (x * 10n ** 12n * 98n) / 100n);
  await w.rounds(s, 8); assert.equal(await w.asked(), 1n); assert.ok(held(w, o) < 0n, "and the fees are used again"); assert.equal(ledger(w, o).halted, null);
});
run("check says which kind of box it is", async (w) => {
  const o = await w.plain(1, { side: "short" }), l = await w.plain(2), said = []; for (const x of [o, l]) await main(["check", x.box], { dir: join(w.dir, "x"), out: (t) => said.push(t), make: (m) => w.shared({ home: false }) });
  assert.match(said.join("\n"), /Yes, a ShortBox for HYPE[\s\S]*Yes, a LongBox for HYPE/); assert.ok(!existsSync(join(w.dir, "x", "bot.key")));
});
