// From vault fees to the ledger. First the books alone, then the whole way with the real FeeBox and FeeRoad between two pretend chains.
import test from "node:test"; import assert from "node:assert/strict"; import { readFileSync } from "node:fs";
import { ready } from "./chain.js"; import { Crash, USER, config, world as exchange } from "./fake.js"; import { USER as WHO, at, world as chains } from "./two.js";
import { Arrivals, roadOf } from "../road.js"; import { carry } from "../fees.js"; import { fresh, unspentOf, upgrade } from "../engine.js"; import { usd, wire } from "../rules.js"; import { main } from "../cli.js"; import { Client } from "../exchange.js";

const run = (name, fn) => test(name, async () => { const w = await exchange(); try { await fn(w); } finally { w.end(); } });
const way = (name, fn) => test(name, { skip: ready ? false : "needs Foundry and contracts/lib/forge-std" }, async () => { const w = await chains(); try { await fn(w); } finally { w.end(); } });
const lives = async (e, w, n = 1, ms = 5_000) => { let s; for (let i = 0; i < n; i++) { w.t += ms; s = await e.tick(); } return s; };

// ---- the books ----
run("money the user deposits themself never buys: by bridge, from spot, from a friend, or through Circle", async (w) => {
  const e = w.start(); await lives(e, w); w.credits.push({ time: w.t, hash: "0x1", delta: { type: "deposit", usdc: "500.0" } }, { time: w.t, hash: "0x2", delta: { type: "accountClassTransfer", usdc: "500.0", toPerp: true } });
  w.credit("500.0"); w.credit("500.0", { user: `0x${"cd".repeat(20)}` }); const s = await lives(e, w, 4); assert.equal(s.arrived, 0n); assert.equal(w.orders, 0);
});
run("a trip counts only once its credit stands on the account: right money, right account, right amount, right time", async (w) => {
  const e = w.start(); await lives(e, w); w.trip("12"); let s = await lives(e, w); assert.equal(s.arrived, 0n); assert.equal(s.awaiting.length, 1); assert.equal(s.view.page.notCredited, "$12.00"); assert.equal(w.orders, 0);
  for (const wrong of [{ destinationDex: "spot" }, { user: USER }, { destination: `0x${"cd".repeat(20)}` }, { token: "USDT0" }, { type: "internalTransfer" }]) w.credit("12", wrong); w.credit("11.99"); w.credit("12", {}, w.t - 3_600_000);
  s = await lives(e, w, 2); assert.equal(s.arrived, 0n); assert.equal(w.orders, 0);
  w.credit("12.0"); s = await lives(e, w); assert.equal(s.arrived, usd("12")); assert.equal(w.orders, 1); assert.equal(s.view.page.fees, "$12.00"); assert.equal(s.view.page.notCredited, null);
});
run("one credit never counts for two trips, and a trip that got lost holds up no later one", async (w) => {
  const e = w.start(); await lives(e, w); w.trip("6"); w.trip("6"); w.trip("7"); w.credit("6"); w.credit("7"); let s = await lives(e, w, 5); assert.equal(s.arrived, usd("13")); assert.equal(s.awaiting.length, 1);
  s = await lives(w.start(), w, 5); assert.equal(s.arrived, usd("13")); w.credit("6"); s = await lives(w.start(), w, 5); assert.equal(s.arrived, usd("19")); assert.equal(new Set(s.credits).size, 3);
});
run("restarts and a crash right after counting: once", async (w) => {
  await lives(w.start(), w); w.trip("12"); w.credit("12"); let armed = true;
  await assert.rejects(lives(w.start({ hook: (n) => { if (armed && n === "arrived") { armed = false; throw new Crash(n); } } }), w), Crash); assert.equal(w.store.load().arrived, 0n);
  for (let i = 0; i < 4; i++) await lives(w.start(), w); const s = w.store.load(); assert.equal(s.arrived, usd("12")); assert.equal(w.orders, 1); assert.ok(unspentOf(s) >= 0n); assert.equal(wire(s.size), w.held());
});
run("a new ledger does not count trips from before it, because it does not know what they were spent on", async (w) => {
  w.trip("50"); w.credit("50"); let s = await lives(w.start(), w, 3); assert.equal(s.arrived, 0n); assert.equal(s.tripsSeen, 1); assert.equal(w.orders, 0); w.trip("12"); w.credit("12"); s = await lives(w.start(), w, 2); assert.equal(s.arrived, usd("12"));
});
run("pretend fees left from before buy nothing real; what was bought stays paid for", async (w) => {
  const old = { ...fresh({ mode: "testnet", user: "t", address: USER, market: "HYPE" }), added: usd("80"), earned: usd("3"), spent: usd("10") }; for (const k of ["arrived", "road", "tripsSeen", "awaiting", "credits"]) delete old[k];
  assert.equal(unspentOf(upgrade(old)), 0n); assert.equal(unspentOf(upgrade({ ...old, mode: "dry" })), usd("73")); w.store.save(old); const s = await lives(w.start(), w, 3); assert.equal(w.orders, 0); assert.equal(unspentOf(s), 0n);
});
run("pretend fees are refused with real orders, and time brings none", async (w) => {
  const e = w.start(); assert.throws(() => Object.getPrototypeOf(e).addFees.call(e, "12"), /dry run only/); const s = await lives(e, w, 50, 60_000); assert.equal(unspentOf(s), 0n); assert.equal(s.earned + s.added, 0n);
  assert.throws(() => w.start({ arrivals: null }), /only money that arrived/);
});
run("HyperEVM is down: nothing new counts, the long is still looked after, and later it all counts", async (w) => {
  const e = w.start(); await e.addFees("12"); await lives(e, w); w.trip("20"); w.credit("20"); w.blind = true; w.store.askClose(); let s = await lives(e, w); assert.match(s.problem, /Cannot see whether new fees arrived/); assert.equal(s.size, 0n); assert.equal(s.arrived, usd("12"));
  w.blind = false; s = await lives(e, w); assert.equal(s.problem, null); assert.equal(s.arrived, usd("32"));
});
run("another account starts from nothing: money on the first one is not there", async (w) => {
  const e = w.start(); await e.addFees("8"); await lives(e, w); const s = w.start({ user: { ...w.cfg.users[0], address: USER.replaceAll("ab", "cd") } }).load(); assert.equal(unspentOf(s), 0n); assert.equal(s.road, null);
});
test("which credit belongs to which trip: the first in time", async () => {
  const c = (time, hash) => ({ time, hash, delta: { type: "send", user: "0x0B80659a4076E9E93C7DbE0f10675A16a3e5C206", destination: USER, destinationDex: "", token: "USDC", amount: "7.0" } }), a = new Arrivals({ hyper: null, account: USER, api: { info: async () => [c(1_999, "before the push"), c(9_000, "b"), c(7_000, "a"), c(7_000 + 3_600_001, "late")] } }), t = { amount: usd("7"), time: 7_000 };
  assert.deepEqual([await a.credit(t, []), await a.credit(t, ["a"]), await a.credit(t, ["a", "b"])], ["a", "b", null]);
});

// ---- the whole way ----
const others = `0xcd${"0".repeat(37)}2`;
way("vault fees: small ones wait, enough go the whole way, the deposit stays", async (w) => {
  const [box] = await w.vaults(WHO), road = w.start(), fees = w.fees(road, box); let r = await carry({ road, fees }); assert.match(fees.note, /no new fees/);
  await w.earn(0.4); r = await carry({ road, fees }); assert.equal(r.onElysium, 0n); assert.equal(await w.shares(box), 10n ** 21n, "crumbs stay in the vault");
  await w.earn(2.6); r = await carry({ road, fees }); assert.match(fees.note, /\$3\.00 of \$5\.00/); assert.equal(r.onElysium, usd("3"), "as dollars on the road, away from the price"); assert.equal(r.waiting.length, 0); assert.equal(await w.shares(box), 997n * 10n ** 18n);
  await w.earn(4); r = await carry({ road, fees }); assert.equal(r.waiting[0].amount, usd("6.988")); await w.confirm(); r = await carry({ road, fees }); assert.equal(await w.credited(), usd("6.988"));
  const f = await fees.look(); assert.equal(f.sent, usd("6.988")); assert.equal(f.amount, 0n);
});
for (const place of ["built", "collected", "left", "claimed", "delivered"]) way(`stops at "${place}" on the way from the vault: a new start brings it over once`, async (w) => {
  const [box] = await w.vaults(WHO); await w.earn(9); let armed = true; const hook = (n) => { if (armed && n === place) { armed = false; throw new Crash(n); } };
  const go = async (more = {}) => { const road = w.start(more); await carry({ road, fees: w.fees(road, box, more) }); await w.confirm(); };
  await assert.rejects(async () => { for (let i = 0; i < 4; i++) await go({ hook }); }, Crash); for (let i = 0; i < 4; i++) await go();
  assert.equal(await w.credited(), usd("9")); assert.equal(await w.shares(box), 991n * 10n ** 18n); assert.equal(await w.elysium.call(at(100), "sent"), 1n);
});
way("no answer at every transaction: the fees are taken once", async (w) => {
  const [box] = await w.vaults(WHO); await w.earn(9);
  for (let i = 0; i < 14; i++) { for (const c of [w.elysium, w.hyper]) c.fault = i % 2 ? null : "no-answer"; const road = w.start(); await carry({ road, fees: w.fees(road, box) }).catch(() => {}); await w.confirm(); }
  assert.equal(await w.credited(), usd("9")); assert.equal(await w.shares(box), 991n * 10n ** 18n);
});
way("two users: each one's fees go to their own account, also when both are carried at the same time", async (w) => {
  const [a, b] = await w.vaults(WHO, others), ra = w.start(), rb = w.start({ account: others }); await w.hyper.exists(true, others); await w.earn(6);
  await assert.rejects(w.fees(ra, b).step(), /belongs to another account/); await carry({ road: ra, fees: w.fees(ra, a) }); assert.equal(await w.shares(b), 10n ** 21n); await w.boxDo(others, b, "leave", [others]);
  await w.earn(8); const x = await carry({ road: rb, fees: w.fees(rb, b) }); assert.equal(x.onElysium, 0n); assert.equal(x.waiting.length, 0); await w.confirm(); await Promise.all([carry({ road: ra, fees: w.fees(ra, a) }), rb.look()]); await w.confirm(); await carry({ road: ra, fees: w.fees(ra, a) });
  assert.equal(await w.credited(), usd("6") + usd("7.952")); assert.notEqual(ra.address, rb.address);
});
way("bad price, stopped road, or a vault that asks for the deposit: nothing is taken, and money on its way goes on", async (w) => {
  const [box] = await w.vaults(WHO), road = w.start(), fees = w.fees(road, box); await w.earn(9); await carry({ road, fees }); await w.confirm();
  await w.earn(9); await w.vaultDo("setGreed", [10n ** 18n]); await carry({ road, fees }); assert.match(fees.note, /your deposit was not touched/); assert.equal(await w.credited(), usd("9")); assert.equal(await w.shares(box), 991n * 10n ** 18n);
  await w.vaultDo("setGreed", [0n]); const { encodeFunctionData, parseAbi } = await import("viem"); await w.elysium.as(WHO, w.road, encodeFunctionData({ abi: parseAbi(["function stop(bool)"]), args: [true] })); await carry({ road, fees }); assert.equal(await w.shares(box), 991n * 10n ** 18n);
});
way("trouble with the vault never holds up money that is on its way, and is still told", async (w) => {
  const [box] = await w.vaults(WHO), road = w.start(); await w.earn(9); await carry({ road, fees: w.fees(road, box) }); await w.confirm();
  await assert.rejects(carry({ road, fees: w.fees(road, at(0x1234)) }), /no fee box at that address/); assert.equal(await w.credited(), usd("9"));
});
way("a box with an older road is refused, and the bot always names a least amount", async (w) => {
  const [box] = await w.vaults(WHO), road = w.start(); await w.earn(9); const old = Object.create(road, { address: { value: "0xa1ebb4E932e28AF4029c93f362106afaD8Fd6b64" } }); await assert.rejects(w.fees(old, box).step(), /another road/);
  const f = w.fees(road, box), real = f.chain, sent = []; await road.build(real); f.chain = { bot: real.bot, there: (...a) => real.there(...a), read: (...a) => real.read(...a), ask: (...a) => real.ask(...a), send: async (to, data) => { sent.push(BigInt(`0x${data.slice(10)}`)); } }; await f.step(); assert.deepEqual(sent, [usd("9") * 998n / 1000n]);
});
way("no account on Hyperliquid: fees stay in the vault", async (w) => { const [box] = await w.vaults(WHO), road = w.start(); await w.earn(9); w.role = "missing"; await assert.rejects(carry({ road, fees: w.fees(road, box) }), /does not exist/); assert.equal(await w.shares(box), 10n ** 21n); assert.equal(w.elysium.sent, 0); });
way("vault fees to the ledger, over the real contracts, with restarts between: the long gets exactly what arrived", async (w) => {
  const x = await exchange({ cfg: config({ users: [{ id: "t", address: USER, depositUsd: "1500", assumedYearlyPct: "60" }] }) }), [box] = await w.vaults(WHO); let seen = 0n; const credits = [];
  const api = { info: async () => { const all = await w.credited(); if (all > seen) credits.push({ time: Date.now(), hash: `h${credits.length}`, delta: { type: "send", user: "0x0b80659a4076e9e93c7dbe0f10675a16a3e5c206", destination: WHO, destinationDex: "", token: "USDC", amount: wire(all - seen, 6) } }); seen = all; return credits; } };
  const start = () => x.start({ arrivals: new Arrivals({ hyper: w.hyper.client(), api, account: WHO }) }); assert.equal(new Arrivals({ hyper: null, api, account: WHO }).address, roadOf(WHO));
  try {
    await start().begin(); for (const n of [7, 9, 6]) { await w.earn(n); for (let i = 0; i < 2; i++) { const road = w.start(); await carry({ road, fees: w.fees(road, box) }); await w.confirm(); } await lives(start(), x, 2); }
    const s = await lives(start(), x, 2); assert.equal(s.arrived, await w.credited()); assert.ok(s.arrived > usd("21.8") && s.arrived <= usd("22")); assert.equal(s.tripsSeen, 3); assert.equal(w.said.filter((t) => /handed/.test(t)).length, 3); assert.ok(x.orders >= 1 && s.spent <= s.arrived);
  } finally { x.end(); }
});
test("command line: fees and fee-box need --elysium, and a wrong box address is an error", async () => {
  for (const c of [["fees"], ["fee-box", USER]]) await assert.rejects(main(c, { out: () => {} }), /add --elysium/); assert.throws(() => config({ users: [{ id: "t", address: USER, feeBox: "0x12", depositUsd: "1", assumedYearlyPct: "1" }] }), /feeBox/);
  assert.match(readFileSync(new URL("../contracts/deploy-fees.sh", import.meta.url), "utf8"), /= 99801 \]/); assert.ok(Client);
});
