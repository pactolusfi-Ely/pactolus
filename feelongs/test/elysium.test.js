import test from "node:test"; import assert from "node:assert/strict";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { elysium, ready } from "./chain.js";
import { hashOf } from "./answer.js";
import { Crash } from "./fake.js";
import { ElysiumClient, RPC, buyReads, signerOf } from "../elysium.js";
import { KEYS, officialAgent, shardOf } from "../keys.js";
import { main } from "../cli.js";
import { unspentOf } from "../engine.js";
import { e8, wire } from "../rules.js";

const run = (name, fn, o) => test(name, { skip: ready ? false : "needs Foundry and contracts/lib/forge-std" }, async () => { const w = await elysium(o); try { await fn(w); } finally { w.end(); } });
const lives = async (e, w, n = 1, ms = 5_000) => { let s; for (let i = 0; i < n; i++) { w.t += ms; s = await e.tick(); } return s; };
const sound = (w, s) => { assert.equal(s.problem, null); assert.equal(wire(s.size), w.held()); assert.ok(unspentOf(s) >= 0n); };

test("only Elysium's testnet", () => {
  for (const rpc of ["https://rpc.elysium.kinetiq.xyz", `${RPC}/`, "http://127.0.0.1:1"]) assert.throws(() => new ElysiumClient({ rpc }), /only works with/);
});
test("an answer's hash: the published vector", async () => {
  const a = { intent: `0x${"ab".repeat(32)}`, status: 1, height: 826_750_029n, filled: 50_000n };
  assert.equal(hashOf("0x33d185c9389587bd23a44d13e1f58270a4fff8f1", a), "0x9b231b49d3715556cee614ee2680ecada8f86f6326e378d21b7f458a8441912c");
});
test("a real answer from the testnet: its signer is the agent Hyperliquid lists for that account", async () => {
  const input = "0233d185c9389587bd23a44d13e1f58270a4fff8f100030d40624975785067218da2917b0df28ba1aa65ce7cac014d3b891a6113a4cb9d6b83010000000031415cd0000000000000000000000000000000001c66dc970178cd96991672c731db572b0c3dbf8fcbcad4596ad1fd250a8eceee40bc31d8e83e8c88c679ca6fd8f77fbe2fff9e869fa25ec6d13a0bc6e29ca06d1b";
  const cut = (from, n) => `0x${input.slice(from * 2, (from + n) * 2)}`;
  const who = await signerOf(cut(1, 20), { intent: cut(25, 32), status: Number(cut(57, 1)), height: BigInt(cut(58, 8)), filled: BigInt(cut(66, 16)), signature: cut(82, 65) });
  assert.equal(who.toLowerCase(), "0xf6856b2841dd14398c9618c625ab34dd3d1051e6");
});
test("declared reads: the same as eth_createAccessList of the testnet gave", () => {
  const [mark, oracle, pos] = buyReads("0xab2f0e0000000000000000000000000000000001", 3);
  assert.deepEqual([mark.address.slice(-3), oracle.address.slice(-3), mark.storageKeys, oracle.storageKeys.length], ["806", "807", [`0x${"3".padStart(64, "0")}`], 1]);
  assert.deepEqual(pos, { address: "0x0000000000000000000000000000000000000e16", storageKeys: ["0x0000130040000000000000000000000000ab2f0e000000000000000000000000", "0x0001000000000100000000000000000000000000000000000000000000000000", "0x0002000000000000030000000000000000000000000000000000000000000000"] });
});

run("sets 1x isolated, buys through the box, adds, and a restart changes nothing", async (w) => {
  const e = w.start(); await e.addFees("11"); let s = await lives(e, w); sound(w, s); assert.equal(w.orders, 1); assert.equal(w.held(), "0.21");
  assert.deepEqual(w.acts, ["0x01010001", "0x01010104"]); assert.equal(w.txs.at(-1).accessList.length, 3); assert.equal(w.txs.at(-1).chainId, 99801);
  await e.addFees("20"); s = await lives(w.start(), w, 5, 10_000); sound(w, s); assert.equal(w.orders, 2); assert.equal(s.trades.length, 2);
});
run("setting the leverage takes long: the order gets a fresh price and a fresh deadline", async (w) => {
  const e = w.start(); await e.addFees("12"); e.hook = (n) => { if (n === "leverage-set") { w.t += 20_000; w.price("51"); w.market.asks = [["51.01", "9"]]; } };
  const s = await lives(e, w); sound(w, s); assert.equal(w.orders, 1); assert.equal(s.fails, 0); assert.equal(s.trades.length, 1);
});
for (const place of ["leverage-set", "written", "sent", "entered", "saved"]) run(`crash at "${place}": one order, right books`, async (w) => {
  await w.start().addFees("12"); let armed = true;
  await assert.rejects(lives(w.start({ hook: (n) => { if (armed && n === place) { armed = false; throw new Crash(n); } } }), w), Crash);
  const s = await lives(w.start(), w, 25); sound(w, s); assert.equal(w.orders, 1); assert.equal(s.pending, null); assert.equal(s.trades.length, 1);
});
run("unknown: the transaction went in without an answer, and Elysium does not show the order at first", async (w) => {
  const e = w.start(); await lives(e, w); await e.addFees("25"); let armed = true; w.core.hide = 12;
  e.hook = (n) => { if (n === "written" && armed) { armed = false; w.txFault = "no-answer"; } };
  let s = await lives(e, w); assert.ok(s.pending); assert.equal(s.size, 0n); assert.match(s.note, /Waiting to hear/);
  s = await lives(w.start(), w, 5); sound(w, s); assert.equal(w.orders, 1); assert.equal(s.trades.length, 1);
});
run("mined, but the order never reaches the exchange: a transaction that worked does not count as bought", async (w) => {
  const e = w.start(); await e.addFees("12"); e.hook = (n) => { if (n === "written") w.enclave = "lost"; };
  let s = await lives(e, w); assert.ok(s.pending); assert.equal(s.size, 0n); assert.equal(s.spent, 0n);
  s = await lives(e, w, 5); assert.ok(s.pending, "still possible"); e.hook = () => {}; w.enclave = null;
  w.core.behind = 100n; s = await lives(e, w, 30); sound(w, s); assert.equal(w.orders, 1); assert.equal(s.trades.length, 1); assert.equal(w.sent.length, 3);
});
run("late: the order still comes in time and is booked once; after its deadline it is dead", async (w) => {
  const e = w.start(); await e.addFees("12"); e.hook = (n) => { if (n === "written") w.enclave = "late"; };
  let s = await lives(e, w, 1, 500); assert.ok(s.pending); w.enclave = null; e.hook = () => {}; w.carry(); s = await lives(e, w, 2); sound(w, s); assert.equal(w.orders, 1); assert.equal(s.trades.length, 1);
  await e.addFees("12"); e.hook = (n) => { if (n === "written") w.enclave = "late"; }; w.t += 30_000; await lives(e, w); w.enclave = null; e.hook = () => {}; w.t += 60_000; w.carry(); assert.equal(w.orders, 1);
});
run("a transaction that goes in long after it was given up buys nothing", async (w) => {
  const e = w.start(); await lives(e, w); await e.addFees("12"); let armed = true; e.hook = (n) => { if (n === "written" && armed) { armed = false; w.txFault = "held"; } };
  let s = await lives(e, w); assert.ok(s.pending); for (let i = 0; i < 40 && s.pending; i++) s = await lives(e, w, 1, 2_000); assert.equal(s.pending, null); assert.equal(w.orders, 0);
  await w.deliverTx(); assert.equal(w.orders, 0); s = await lives(e, w, 20); sound(w, s); assert.equal(w.orders, 1);
});
run("Elysium's records start after the order: it waits, and only much later goes by the exchange's own record", async (w) => {
  const e = w.start(); await e.addFees("12"); e.hook = (n) => { if (n === "written") w.enclave = "lost"; }; w.core.since = BigInt(w.t) + 10_000_000n;
  let s = await lives(e, w, 24); assert.ok(s.pending); assert.match(s.note, /do not go back far enough/); e.hook = () => {}; w.enclave = null; s = await lives(e, w, 110); sound(w, s); assert.equal(w.orders, 1);
});
run("refused by the box: nothing is sent and it says why", async (w) => {
  const e = w.start(); await e.addFees("12"); e.hook = (n) => { if (n === "written") w.price("60"); }; w.market.asks = [["50.01", "9"]];
  await lives(e, w); assert.equal(w.orders, w.sent.filter((p) => p.startsWith("0x01010104")).length);
  w.price("50"); e.hook = (n) => { if (n === "written") w.price("40"); }; await e.addFees("12"); w.t += 40_000; const before = w.txs.length, s = await lives(e, w); assert.match(s.note, /price too high/); assert.equal(s.pending, null); assert.equal(w.txs.length, before);
});
run("refused by the exchange: not filled, nothing spent", async (w) => {
  const e = w.start({ hook: (n) => { if (n === "written") w.market.asks = [["51", "9"]]; } }); await e.addFees("12");
  const s = await lives(e, w); assert.equal(w.orders, 1); assert.equal(s.spent, 0n); assert.match(s.note, /not filled/);
});
run("the owner's allowance and pause in the contract", async (w) => {
  await w.owner("setAllowance", [15_000_000n]); const e = w.start(); await e.addFees("50"); let s = await lives(e, w); assert.equal(w.held(), "0.29"); assert.equal(w.orders, 1);
  s = await lives(e, w, 6, 10_000); assert.match(s.note, /allows only \$0/); assert.equal(w.orders, 1);
  await w.owner("setAllowance", [15_000_000n]); await w.owner("pause"); s = await lives(e, w, 3); assert.match(s.note, /Paused in the contract/); await w.owner("resume"); s = await lives(e, w, 3); assert.equal(w.orders, 2); sound(w, s);
});
run("leverage comes from the contract, and the ledger follows a close it was never told about", async (w) => {
  const e = w.start(); await lives(e, w); await assert.rejects(e.setLeverage(5), /Only you can set it, in your contract: setLeverage\(5\)/);
  await w.owner("setLeverage", [5]); await e.addFees("12"); let s = await lives(e, w); assert.equal(s.leverage, 5); assert.ok(s.margin < 12_000_000n && s.size > e8("1")); sound(w, s);
  await assert.rejects(w.owner("setLeverage", [2]));
  w.store.askClose(); s = await lives(e, w, 2); assert.match(s.note, /Only you can close/); assert.equal(w.orders, 1); assert.equal(s.closing, false); w.store.resume();
  w.t += 20_000; await w.owner("close", [e8("999"), e8("49.5")]); assert.equal(w.held(), "0");
  s = await lives(w.start(), w); sound(w, s); assert.equal(s.size, 0n); assert.equal(s.trades.at(-1).kind, "close"); assert.ok(s.realised < 0n && s.realised > -1_000_000n); assert.match(s.note, /Closed by you/); assert.equal(s.fundingFrom, null);
  s = await lives(e, w, 3); assert.equal(w.orders, 2); await w.owner("resume"); await e.addFees("12"); s = await lives(e, w, 3); assert.equal(w.orders, 3); sound(w, s);
});
run("closed in two parts while the bot was off, with a crash in between", async (w) => {
  const e = w.start(); await e.addFees("30"); await lives(e, w); w.t += 20_000; await w.owner("close", [e8("0.1"), e8("49.5")]); await w.owner("close", [e8("5"), e8("49.5")]); let armed = true;
  await assert.rejects(lives(w.start({ hook: (n) => { if (armed && n === "followed") { armed = false; throw new Crash(n); } } }), w), Crash);
  const s = await lives(w.start(), w, 3); sound(w, s); assert.equal(s.size, 0n); assert.equal(s.trades.length, 3); assert.equal(s.closesSeen, 2);
});
run("a liquidation is booked and pauses the bot", async (w) => {
  await w.owner("setLeverage", [5]); const e = w.start(); await e.addFees("12"); await lives(e, w); w.price("40"); const s = await lives(e, w, 3); assert.match(s.liquidated, /Liquidated/); assert.equal(s.size, 0n); assert.ok(w.store.paused);
});
run("the wrong chain, a stranger's key, another account or no approval: nothing is sent", async (w) => {
  const e = w.start(), before = () => (w.txs ?? []).length; await e.addFees("12"); w.wrongChain = true; let s = await lives(e, w); assert.match(s.problem, /not Elysium's testnet/); w.wrongChain = false;
  s = await lives(w.start({ client: w.client({ bot: privateKeyToAccount(generatePrivateKey()) }) }), w); assert.match(s.problem, /not the one the box allows/);
  const a = w.agent; w.agent = "0x0"; s = await lives(w.start(), w); assert.match(s.problem, /not approved/); w.agent = a; assert.equal(before(), 0);
  await assert.rejects(w.client().act({ type: "order", orders: [{ a: 1, b: false, r: true }] }), (x) => x.unsent && /only buy/.test(x.message));
});
run("who signs: three answers, a minute, one signer. A false answer is an alarm", async (w) => {
  const thief = privateKeyToAccount(generatePrivateKey()), later = async () => { w.t += 61_000; await w.mine(); };
  assert.equal(await w.client().agent(), w.agent);
  await assert.rejects(w.answer(`0x${"12".repeat(32)}`, thief), /failed|revert/i); assert.equal(await w.client().agent(), w.agent);      // nobody asked that
  await w.askAgent(); await assert.rejects(w.client().agent(), /Wait 60 seconds/); await later();
  const asked = async (signer) => { const r = await w.owner("ask", [], 10n ** 16n), l = r.logs.find((x) => x.address.toLowerCase() === w.box.toLowerCase()); await w.answer(l.data, signer); return l.data; };
  const id = await asked(thief); await assert.rejects(w.client().agent(), /One of them is false/); await w.answer(id); await later(); await assert.rejects(w.client().agent(), /One of them is false/);
});
test("who signs, by the published keys: the same as the answers seen on the testnet", async () => {
  const me = "0x22310fA58B512Acaa8Bf18caF4ca84F57aFaD77f"; assert.equal(KEYS.length, 32); assert.equal(new Set(KEYS).size, 32); assert.equal(shardOf(me), 8);
  assert.equal(await officialAgent("0x9bbf687b2C47f4026Ae9F6b6FF627F48Ca4418ec", me), "0xfb2cf6798ab65eeac5fafb11688a6f9483301c93");
  assert.equal(await officialAgent("0x4C7b3ED923336f4BbBe9527c0086Ba1775728fA0", me), "0x78bf057b4da1e24c8415fc7f045a71bef4debf0e");
  assert.throws(() => new ElysiumClient({ official: async () => me }), /only the published keys/);
});
run("who signs: a stranger who signs every answer is still refused", async (w) => {
  const other = generatePrivateKey(), c = w.client({ official: async () => privateKeyToAccount(other).address.toLowerCase() });
  await assert.rejects(c.agent(), /the published keys give/);
});
run("who signs: one or two answers are not enough, whoever signed them", async (w) => {
  w.box = await w.deploy(); assert.equal(await w.client().agent(), null);
  for (const n of [1, 2]) { await w.askAgent(); w.t += 61_000; await w.mine(); await assert.rejects(w.client().agent(), new RegExp(`Only ${n} of 3 answers`)); }
  await w.askAgent(); w.t += 61_000; await w.mine(); assert.equal(await w.client().agent(), w.agent);
});
test("command line: only one mode at a time", async () => {
  await assert.rejects(main(["run", "--elysium", "--testnet"]), /Choose one/);
});
