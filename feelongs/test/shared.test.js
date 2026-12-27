// The shared bot against the real LongBox on a local chain (chain.js), with boxes that lie, break or cost too much, and with crashes.
import test from "node:test"; import assert from "node:assert/strict";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os"; import { join } from "node:path";
import { toFunctionSelector, concatHex, encodeAbiParameters, encodeErrorResult, encodeFunctionData, keccak256, numberToHex, padHex, parseAbi, parseAbiParameters, parseTransaction, toHex } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { spawnSync } from "node:child_process"; import { createServer } from "node:http"; import { fileURLToPath } from "node:url"; import { setFlagsFromString } from "node:v8"; import { runInNewContext } from "node:vm";
import { boxCode } from "../contracts/box-code.mjs";
import { elysium, ready } from "./chain.js";
import { Crash, USER } from "./fake.js";
import { Shared, WHY, health, madeBy, main, quietly, readCode } from "../shared.js";
import { Elysium, Hyper, inTime } from "../lines.js";
import { GAS, Sender } from "../sender.js";
import { Store, fromText } from "../store.js";
import { usd, wire } from "../rules.js";

const TOPIC = keccak256(toHex("BotSet(address)")), SET = parseAbi(["function setBot(address)", "function setAverage(uint32)", "function setAllowance(uint256)", "function pause()", "function setLeverage(uint32)", "function resume()", "function setTakeProfit(uint32,uint16)", "function setTrend(uint16,uint32)", "function setBrake(uint16,uint256)", "function setDip(uint16,uint16)"]);
const push = (h) => { const n = (h.length - 2) / 2; return `0x${(0x5f + n).toString(16)}${h.slice(2)}`; };
/** Creation code for this runtime code; `first` runs in the constructor. */
const creation = (runtime, first = "0x") => { const n = (runtime.length - 2) / 2, k = (first.length - 2) / 2 + 12; return concatHex([first, "0x61", numberToHex(n, { size: 2 }), "0x80", "0x60", numberToHex(k, { size: 1 }), "0x5f395ff3", runtime]); };
/** mstore(0, bot); log1(0, 32, BotSet) */
const emits = (bot) => concatHex([push(padHex(bot, { size: 20 })), "0x5f52", push(TOPIC), "0x60205fa1"]);

const run = (name, fn, o) => test(name, { skip: ready ? false : "needs Foundry and contracts/lib/forge-std" }, async () => {
  const w = await elysium(o), dir = mkdtempSync(join(tmpdir(), "shared-")), key = privateKeyToAccount(generatePrivateKey());
  w.sdir = dir; w.key = key; w.logs = []; w.bot = key.address.toLowerCase();
  await w.rpc("anvil_setBalance", [key.address, toHex(10n ** 18n)]);
  w.shared = (more = {}) => new Shared({ dir, key, local: true, rpc: w.elysiumUrl, url: w.url, behind: 0n, perMinute: 1e9, now: () => w.t, sleep: async (ms) => { w.t += ms; }, timeoutMs: 1_500, official: async () => w.agent, log: (t) => w.logs.push(t), ...more });
  w.create = async (o = {}) => (await w.from(o.from ?? USER, { data: w.boxData([o.owner ?? o.from ?? USER, o.account ?? o.from ?? USER, o.bot ?? key.address, o.asset ?? 1, o.sz ?? 2, o.max ?? w.table.max, o.allowance ?? 1_000_000_000n]) })).contractAddress.toLowerCase();
  w.set = (box, functionName, args = [], from = USER) => w.from(from, { to: box, data: encodeFunctionData({ abi: SET, functionName, args }) });
  w.rounds = async (s, n = 1, ms = 31_000) => { for (let i = 0; i < n; i++) { w.t += ms; await w.mine(); await s.round(); } return s; };
  w.money = (n) => w.credit(n);
  w.ledger = (box) => new Store(join(dir, "boxes"), box).load();
  w.book = () => fromText(readFileSync(join(dir, "book.json"), "utf8")); w.pub = () => JSON.parse(readFileSync(join(dir, "public.json"), "utf8"));
  try { await fn(w); } catch (e) { e.message += `\n--- the bot said ---\n${w.logs.slice(-12).join("\n")}`; throw e; } finally { w.end(); rmSync(dir, { recursive: true, force: true }); }
});
const said = (w, re) => assert.ok(w.logs.some((l) => re.test(l)), `${re} not in:\n${w.logs.join("\n")}`);

test("longbox.json is what the source gives", { skip: !ready }, () => assert.deepEqual(JSON.parse(readFileSync(new URL("../longbox.json", import.meta.url), "utf8")), boxCode()));
test("no other chain's address and no other host", () => {
  const dir = mkdtempSync(join(tmpdir(), "shared-"));
  try {
    for (const rpc of ["https://rpc.elysium.kinetiq.xyz", "http://127.0.0.1:1", "https://testnet-rpc.elysium.kinetiq.xyz/"]) assert.throws(() => new Shared({ dir, rpc }), /only works with/);
    for (const url of ["https://api.hyperliquid.xyz", "http://127.0.0.1:1", "https://api.hyperliquid-testnet.xyz.evil.com"]) assert.throws(() => new Shared({ dir, url }), /Refused/);
    assert.throws(() => new Elysium({ rpc: "http://localhost:1", local: true }), /only works with/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
test("the shares of all boxes fit into the day", () => assert.throws(() => new Sender({ gas: { ...GAS, boxes: 11 } }), /less than all/));
test("the owner's address and count give the box's address", () => {
  assert.equal(madeBy("0x6ac7ea33f8831ea9dcc53393aaa88b25a785dbf0", "0xcd234a471b72ba2f1ccf0a70fcaba648a5eecd8d", 5n), true);
  assert.equal(madeBy("0x6ac7ea33f8831ea9dcc53393aaa88b25a785dbf1", "0xcd234a471b72ba2f1ccf0a70fcaba648a5eecd8d", 5n), false);
});

run("finds a box by itself, serves it, buys once, and the public file says only what it may", async (w) => {
  await w.money("12"); const box = await w.create(), s = w.shared(); await w.rounds(s, 4);
  assert.equal(w.orders, 1); assert.equal(w.held(), wire(w.ledger(box).size)); assert.equal(w.ledger(box).halted, null);
  const p = w.pub(); assert.deepEqual(Object.keys(p).sort(), ["bot", "boxes", "free", "gas", "looked", "maxFeesInLongUsd", "network", "paused", "places", "refused", "running", "staleAfter", "time", "waiting"]); assert.deepEqual(Object.keys(p.boxes[0]).sort(), ["box", "coin", "lastLook", "paused", "side", "why"]); assert.equal(p.boxes[0].side, "long");
  assert.equal(p.maxFeesInLongUsd, 100); assert.equal(BigInt(p.maxFeesInLongUsd * 1e6), s.engines.get(box).cfg.maxLong, "the limit the engine really uses"); assert.equal(p.boxes[0].box, box); assert.equal(p.boxes[0].paused, false); assert.equal(p.paused, false); assert.ok(p.time - p.boxes[0].lastLook < 60_000);
  assert.equal(statSync(join(w.sdir, "book.json")).mode & 0o077, 0); assert.ok(!readFileSync(join(w.sdir, "public.json"), "utf8").includes("127.0.0.1"));
  await w.rounds(w.shared(), 4); assert.equal(w.orders, 1, "a restart buys nothing again");
  await w.money("15"); await w.rounds(s, 0); await w.rounds(w.shared(), 3); assert.equal(w.orders, 2); assert.equal(w.held(), wire(w.ledger(box).size));
  for (const t of w.txs) assert.equal(t.chainId, 99801);
});
run("an owner who comes later, and one who goes", async (w) => {
  const box = await w.create({ bot: "0x0000000000000000000000000000000000000000" }), s = w.shared(); await w.money("12"); await w.rounds(s, 2); assert.equal(w.pub().boxes.length, 0);
  await w.set(box, "setBot", [w.key.address]); await w.rounds(s, 3); assert.equal(w.orders, 1);
  await w.set(box, "setBot", [USER]); await w.money("30"); await w.rounds(s, 3); assert.equal(w.pub().boxes.length, 0); assert.equal(w.orders, 1); said(w, /chose another bot/);
});
run("paused in the contract: nothing is bought, and the file says so", async (w) => {
  const box = await w.create(); await w.set(box, "pause"); await w.money("12"); const s = w.shared(); await w.rounds(s, 3); assert.equal(w.orders, 0); assert.equal(w.pub().boxes[0].paused, true);
  await w.set(box, "resume"); await w.rounds(s, 2); assert.equal(w.orders, 1); assert.equal(w.pub().boxes[0].paused, false);
});
run("take profit, by the box's own rule: the sold part may buy again, the profit stays", async (w) => {
  await w.money("60"); const box = await w.create(); await w.set(box, "setTakeProfit", [1000, 5000]); const s = w.shared(); await w.rounds(s, 3); assert.equal(w.orders, 1);
  w.price("56"); await w.rounds(s, 6); const l = w.ledger(box), kinds = l.trades.map((t) => t.kind); assert.deepEqual(kinds, ["buy", "take", "buy"]); assert.ok(l.realised > 2_000_000n); assert.ok(usd(w.withdrawable(), { up: false }) >= l.realised);
  assert.equal(w.held(), wire(l.size)); assert.equal(l.halted, null); await w.rounds(s, 3); assert.equal(w.ledger(box).trades.length, 3);
});
run("dip and trend: the same engine, through the queue", async (w) => {
  const box = await w.create(); await w.set(box, "setAverage", [1]); await w.set(box, "setTrend", [200, 1]); await w.money("40"); const s = w.shared();
  await w.rounds(s, 30, 180_000); assert.equal(w.orders, 0, "not over the average"); w.price("52"); await w.rounds(s, 2); assert.equal(w.orders, 1); w.price("45"); await w.rounds(s, 3); assert.equal(w.held(), "0"); assert.equal(w.ledger(box).trades.at(-1).kind, "trend");
  await w.set(box, "setTrend", [0, 0]); await w.set(box, "setDip", [500, 10000]); const n = w.orders; await w.rounds(s, 60, 180_000); w.price("41"); await w.rounds(s, 3); assert.equal(w.orders, n + 1); assert.equal(w.ledger(box).trades.at(-1).kind, "dip");
});
run("money that is free but was the box's own sale is not counted twice, and extra margin stops nothing", async (w) => {
  await w.money("12"); const box = await w.create(), s = w.shared(); await w.rounds(s, 3); w.paper.s.pos.HYPE.raw += 500_000n; await w.rounds(s, 2); assert.equal(w.ledger(box).halted, null); assert.equal(w.orders, 1);
});

run("safety brake: it sells before a liquidation, or adds the margin the owner allowed", async (w) => {
  for (const margin of [0n, 20_000_000n]) {
    const box = await w.create(), s = w.shared(); w.price("50"); await w.set(box, "setLeverage", [5]); await w.set(box, "setBrake", [5000, margin]); await w.set(box, "setAllowance", [60_000_000n]); await w.money("20"); await w.rounds(s, 4); assert.ok(w.ledger(box).size > 0n);
    w.price("44.3"); await w.rounds(s, 6); const l = w.ledger(box); assert.equal(l.halted, null, l.halted); assert.equal(l.liquidated, null); assert.equal(w.held(), wire(l.size));
    if (!margin) assert.ok(l.trades.some((t) => t.kind === "brake")); else assert.ok(w.added > 0n || l.trades.some((t) => t.kind === "brake"));
    await w.set(box, "setBot", [USER]); delete w.paper.s.pos.HYPE; await w.rounds(s, 2);
  }
});

// ---- boxes that are not what they say
run("only our LongBox, made by its owner for the owner's own account", async (w) => {
  const bot = w.key.address, other = `0x${"cd".repeat(20)}`, good = await w.create(), code = await w.rpc("eth_getCode", [good, "latest"]);
  assert.ok(readCode(code)); assert.equal(readCode(`${code.slice(0, 3000)}${code[3000] === "0" ? "1" : "0"}${code.slice(3001)}`), null); assert.equal(readCode(`${code}00`), null); assert.equal(readCode("0x"), null); assert.equal(readCode(`0xef0100${good.slice(2)}`), null);
  const bad = {
    account: await w.create({ account: other }), owner: await w.create({ from: other, owner: USER, account: USER }), coin: await w.create({ asset: 0, sz: 0 }), decimals: await w.create({ sz: 3 }),
    reverts: (await w.from(USER, { data: creation("0x5f5ffd", emits(bot)) })).contractAddress, trap: (await w.from(USER, { data: creation("0x5b5f56", emits(bot)) })).contractAddress,
    huge: (await w.from(USER, { data: creation("0x62ffffff5ff3", emits(bot)) })).contractAddress,
  };
  // one immutable place changed: every read still says what it should
  const at = JSON.parse(readFileSync(new URL("../longbox.json", import.meta.url), "utf8")).immutables.owner[3], twisted = `0x${code.slice(2, 2 + at * 2)}${padHex(other, { size: 32 }).slice(2)}${code.slice(2 + at * 2 + 64)}`; assert.equal(readCode(twisted), null);
  // made inside another contract's constructor, in the owner's own transaction
  const inner = w.boxData([USER, USER, bot, 1, 2, w.table.max, 1n]), n = (inner.length - 2) / 2, wrap = concatHex(["0x61", numberToHex(n, { size: 2 }), "0x80", "0x600d", "0x5f39", "0x5f5ff0", "0x00", "0x00", inner]);
  const r = await w.from(USER, { data: wrap }), made = r.logs.find((l) => l.topics[0] === TOPIC); if (made) bad.factory = made.address;
  assert.ok(made, "the box inside was made");
  const s = w.shared(); await w.rounds(s, 3); const book = w.book();
  for (const [k, a] of Object.entries(bad)) assert.equal(book.boxes[a.toLowerCase()], undefined, k);
  assert.deepEqual(Object.keys(book.boxes), [good]); assert.equal(book.boxes[good].state, "served"); assert.equal(book.queue.length, 0);
  for (const re of [/not our LongBox/, /another account/, /did not create it/, /does not trade/, /not the exchange's/]) said(w, re);
});
run("one box for each coin and wallet, and only with an approved signer", async (w) => {
  const a = await w.create(), b = await w.create(), poor = await w.create({ from: `0x${"cd".repeat(20)}` }), s = w.shared(); await w.rounds(s, 4);
  assert.deepEqual(w.pub().boxes.map((x) => x.box), [a]); assert.equal(w.book().boxes[b].state, "waiting"); assert.equal(w.book().boxes[poor].state, "waiting"); said(w, /has another box/); said(w, /not approved/);
  await w.set(a, "setBot", [USER]); await w.set(b, "setBot", [w.key.address]); await w.rounds(s, 3); assert.deepEqual(w.pub().boxes.map((x) => x.box), [b]);
});
run("all places taken: the next one waits, and a place counts until the day is over", async (w) => {
  const gas = { ...GAS, boxes: 1 }, a = await w.create(); await w.money("12"); const s = w.shared({ gas }); await w.rounds(s, 3); assert.equal(w.orders, 1);
  const o = `0x${"cd".repeat(20)}`, b = await w.create({ from: o }); w.other = (q) => (q.type === "userRole" ? { role: "agent", data: { user: q.user === w.agent ? w.whose ?? USER : "" } } : undefined); w.whose = o; w.t += 120_000;   // who may sign is remembered for two minutes
  await w.rounds(s, 2); assert.equal(w.book().boxes[b].state, "waiting"); said(w, /all places are taken/);
  await w.set(a, "setBot", [USER]); await w.rounds(s, 3); assert.equal(w.book().boxes[a], undefined); assert.equal(w.book().boxes[b].state, "waiting", "the first one used gas today");
  w.t += 86_400_000; await w.rounds(s, 3); assert.equal(w.book().boxes[b].state, "served");
});
run("a flood of events: too long an answer is cut up, one impossible block is left out, and the good box is found", async (w) => {
  const good = await w.create(), from = Number(await w.rpc("eth_blockNumber")); let asked = 0;
  w.odd = async (b, res) => { if (b.method !== "eth_getLogs" || b.params[0].topics?.[0] !== TOPIC) return; asked += 1; const [x, y] = [b.params[0].fromBlock, b.params[0].toBlock].map(Number); if (x > 3 || y < 3) return; res.end("9".repeat(3_000_000)); return true; };
  const s = w.shared(); await w.rounds(s, 3); assert.ok(asked > 3); assert.equal(w.book().boxes[good]?.state, "served"); said(w, /Block 3 has too many/); assert.ok(from > 3);
});

// ---- one bad box and the others
run("a box whose reads fail, or never end, or are endless does not hold up the good one", async (w) => {
  const o = `0x${"cd".repeat(20)}`, bad = await w.create({ from: o }), good = await w.create(); let how = null, hits = 0;
  w.official = async (box) => (box === bad ? o.replace(/^0xcd/, "0xce") : w.agent);
  w.other = (q) => (q.type === "userRole" && q.user !== w.agent ? { role: "agent", data: { user: o } } : undefined);
  w.odd = async (b, res) => { if (!how || b.params?.[0]?.to !== bad) return; hits += 1; if (how === "huge") { res.write("1".repeat(2_500_000)); res.end(); } else if (how === "revert") res.end(JSON.stringify({ jsonrpc: "2.0", id: b.id, error: { code: 3, message: "execution reverted", data: `0x${"ff".repeat(5000)}` } })); else if (how === "lie") res.end(JSON.stringify({ jsonrpc: "2.0", id: b.id, result: "0x01" })); else if (how === "silent") return true; return true; };
  const s = w.shared({ official: w.official, timeoutMs: 200 }); await w.rounds(s, 3); assert.equal(w.pub().boxes.length, 2);
  for (how of ["huge", "revert", "lie", "silent"]) { const before = w.orders; hits = 0; w.t += 600_000; await w.money("12"); await w.rounds(s, 5, 61_000); assert.ok(hits, how); assert.equal(w.orders, before + 1, how); }
  assert.equal(w.held(), wire(w.ledger(good).size)); assert.equal(w.book().gas.boxes[bad], undefined);
});
run("a damaged ledger of one box stops only that box", async (w) => {
  const o = `0x${"cd".repeat(20)}`, bad = await w.create({ from: o }), good = await w.create(), official = async (box) => (box === bad ? `0xce${"cd".repeat(19)}` : w.agent);
  w.other = (q) => (q.type === "userRole" && q.user !== w.agent ? { role: "agent", data: { user: o } } : undefined);
  const s = w.shared({ official }); await w.rounds(s, 3); writeFileSync(join(w.sdir, "boxes", `${bad}.json`), "{"); await w.money("12"); await w.rounds(s, 3); assert.equal(w.orders, 1); assert.ok(w.ledger(good).size > 0n); said(w, /damaged/);
});
run("a box cannot use more than its share of the day's gas, and the average leaves something for sales", async (w) => {
  const box = await w.create(); await w.set(box, "setAverage", [1]); await w.rpc("anvil_setNextBlockBaseFeePerGas", ["0x1"]); w.odd = async (b, res, answer) => (b.method === "eth_gasPrice" ? (answer("0x5f5e100"), true) : undefined);
  const s = w.shared(); await w.rounds(s, 4, 200_000); const n = w.txs.length; assert.ok(n >= 2); assert.ok(w.book().gas.boxes[box] > 0n); assert.equal(w.book().gas.total, w.book().gas.boxes[box]);
  s.data.gas.boxes[box] = (GAS.box * 75n) / 100n; await w.rounds(s, 3, 200_000); assert.equal(w.txs.length, n); said(w, /gas for today is used up/); assert.equal(w.ledger(box).halted, null);
  await w.money("12"); await w.rounds(s, 3); assert.equal(w.orders, 1, "a buy still fits"); s.data.gas.boxes[box] = GAS.box; const m = w.txs.length; await w.money("30"); await w.rounds(s, 7, 200_000); assert.equal(w.txs.length, m); assert.equal(w.ledger(box).halted, null);
  w.t += 86_400_000; await w.rounds(s, 3, 200_000); assert.ok(w.txs.length > m); assert.equal(w.orders, 2);
});
run("no gas left for the day: nothing is counted as a failed order, and tomorrow it buys", async (w) => {
  const box = await w.create(); await w.money("12"); w.odd = async (b, res, answer) => (b.method === "eth_gasPrice" && w.dear ? (answer(toHex(10n ** 13n)), true) : undefined); w.dear = true;
  const s = w.shared(); await w.rounds(s, 12); assert.equal(w.orders, 0); assert.equal(w.txs?.length ?? 0, 0); assert.equal(w.ledger(box).halted, null); assert.equal(w.ledger(box).fails, 0); w.dear = false; await w.rounds(s, 3); assert.equal(w.orders, 1);
});
run("a transaction that would take too much gas is not sent", async (w) => {
  await w.create(); await w.money("12"); w.odd = async (b, res, answer) => (b.method === "eth_estimateGas" ? (answer("0x989680"), true) : b.method === "eth_gasPrice" ? (answer("0xf4240"), true) : undefined);
  await w.rounds(w.shared(), 4); said(w, /too much gas/); assert.equal(w.txs?.length ?? 0, 0); assert.equal(w.orders, 0);
});
run("too little test HYPE: it stops itself", async (w) => {
  await w.create(); await w.money("12"); await w.rpc("anvil_setBalance", [w.key.address, toHex(GAS.low - 1n)]); const s = w.shared(); assert.match(await s.run(), /too little test HYPE/);
  assert.equal(w.orders, 0); assert.equal(w.pub().paused, true); assert.ok(!existsSync(join(w.sdir, "shared.lock")));
});
run("another chain behind the address: nothing is signed", async (w) => {
  await w.create(); const s = w.shared(); await w.rounds(s, 2); w.wrongChain = true; await w.money("12"); await w.rounds(s, 3); assert.equal(w.txs?.length ?? 0, 0); await assert.rejects(w.shared().run(), /not Elysium's testnet/);
});
run("paused by us: nothing is sent for anybody", async (w) => {
  await w.create(); const s = w.shared(); await w.rounds(s, 2); s.switch.pause(); await w.money("12"); await w.rounds(s, 3); assert.equal(w.orders, 0); assert.equal(w.pub().paused, true); s.switch.resume(); await w.rounds(s, 2); assert.equal(w.orders, 1);
});
run("false answers in a box's log change nothing", async (w) => {
  const box = await w.create(), r = await w.from(USER, { to: box, data: encodeFunctionData({ abi: w.abi, functionName: "ask" }), value: toHex(10n ** 16n) }), old = w.box; w.box = box;
  await w.answer(r.logs.find((l) => l.address.toLowerCase() === box).data, privateKeyToAccount(generatePrivateKey())); w.box = old; await w.money("12"); await w.rounds(w.shared(), 3); assert.equal(w.orders, 1);
});

// ---- the queue
for (const place of ["filed", "sent-raw", "written", "sent", "leverage-set", "entered", "saved"]) run(`crash at "${place}": one order, right books, no second transaction in its place`, async (w) => {
  const box = await w.create(); let armed = false; const hook = (n) => { if (armed && n === place) { armed = false; throw new Crash(n); } };
  const s = w.shared({ hook }); if (place !== "leverage-set") { await w.rounds(s, 2); } await w.money("12"); armed = true;
  await assert.rejects(w.rounds(s, 4), Crash); await w.rounds(w.shared(), 8);
  assert.equal(w.orders, 1); assert.equal(w.ledger(box).pending, null); assert.equal(w.held(), wire(w.ledger(box).size)); assert.equal(w.ledger(box).halted, null); assert.equal(w.book().out, null);
  const seen = new Map(); for (const t of w.txs) { const k = `${t.nonce}`, d = `${t.to}${t.data}`; if (seen.has(k) && t.to !== w.bot) assert.equal(seen.get(k), d); seen.set(k, seen.get(k) ?? d); }
});
for (const fault of ["429", "taken-429", "lost", "no-answer"]) run(`the answer to a transaction is "${fault}": the order goes in once`, async (w) => {
  const box = await w.create(), s = w.shared(); await w.rounds(s, 2); await w.money("12"); let armed = true; w.shared0 = s;
  s.sender.hook = (n) => { if (n === "filed" && armed && w.book().out.what === "buy") { armed = false; w.txFault = fault; } };
  await w.rounds(s, 5); assert.equal(armed, false); assert.equal(w.orders, 1); assert.equal(w.held(), wire(w.ledger(box).size)); assert.equal(w.ledger(box).trades.length, 1);
});
run("a stuck transaction gives up its place after a minute, and the next one goes in", async (w) => {
  const box = await w.create(), s = w.shared(); await w.rounds(s, 2); await w.money("12"); let stuck = true;
  w.odd = async (b, res) => { if (b.method !== "eth_sendRawTransaction" || !stuck) return; const t = parseTransaction(b.params[0]); if (t.to.toLowerCase() === w.bot) { stuck = false; return; } res.writeHead(503).end(); return true; };
  await w.rounds(s, 8); assert.equal(stuck, false); said(w, /place is taken by an empty one/); await w.rounds(s, 6); assert.equal(w.orders, 1); assert.equal(w.held(), wire(w.ledger(box).size)); assert.equal(w.book().out, null);
});
run("an old transaction is refused by the box when it goes in late: no order from yesterday's price", async (w) => {
  const box = await w.create(), s = w.shared(); await w.rounds(s, 2); await w.money("12"); s.sender.hook = (n) => { if (n === "filed" && w.book().out.what === "buy" && !w.did) { w.did = true; throw new Crash("x"); } };
  await assert.rejects(w.rounds(s, 3), Crash); const n = w.orders; w.t += 40_000; const s2 = w.shared(); await s2.within(45_000, () => s2.sender.clear(), "x"); assert.equal(w.orders, n); assert.equal(w.book().out, null); await w.rounds(s2, 5); assert.equal(w.orders, 1); assert.equal(w.ledger(box).trades.length, 1);
});
run("nothing is signed while an earlier transaction is open", async (w) => {
  const box = await w.create(), s = w.shared(); await w.rounds(s, 2); await w.money("12"); s.sender.hook = () => { throw new Crash("x"); }; await assert.rejects(w.rounds(s, 2), Crash);
  const s2 = w.shared(), out = w.book().out, n = w.txs?.length ?? 0; assert.ok(out.raw); await assert.rejects(s2.sender.send({ box, what: "sendLeverage", data: encodeFunctionData({ abi: w.abi, functionName: "sendLeverage" }), accessList: [] }), (e) => e.unsent && e.later && /earlier transaction/.test(e.message));
  assert.deepEqual(w.book().out, out); assert.equal(w.txs?.length ?? 0, n);
});
run("questions answered with 429 are asked again, later", async (w) => {
  await w.create(); await w.money("12"); let n = 0; w.odd = async (b, res) => { if (b.method === "eth_sendRawTransaction" || (n += 1) % 4) return; res.writeHead(429, { "retry-after": "1" }).end(); return true; };
  const s = w.shared(); await w.rounds(s, 8); assert.equal(w.orders, 1);
});
run("another program with the same key: it waits instead of mixing", async (w) => {
  const box = await w.create(), s = w.shared(); await w.rounds(s, 2); await w.money("12"); w.odd = async (b, res, answer) => (b.method === "eth_getTransactionCount" && b.params[1] === "pending" ? (answer("0x99"), true) : undefined);
  await w.rounds(s, 7); assert.equal(w.txs?.length ?? 0, 0); assert.equal(w.ledger(box).halted, null);
});
run("after a stop the owner calls setBot once more", async (w) => {
  const box = await w.create(), s = w.shared(); await w.money("12"); await w.rounds(s, 3); assert.equal(w.orders, 1); w.paper.s.pos.HYPE.sz += 10_000_000n; await w.rounds(s, 3); assert.ok(w.ledger(box).halted); assert.equal(w.pub().boxes[0].paused, true);
  await w.set(box, "setBot", [w.key.address]); await w.rounds(s, 3); assert.ok(w.ledger(box).halted, "still another long"); delete w.paper.s.pos.HYPE; await w.rounds(s, 1);
  await w.set(box, "setBot", [w.key.address]); await w.rounds(s, 4); assert.equal(w.ledger(box).halted, null); assert.equal(w.pub().boxes[0].paused, false); assert.ok(readdirSync(join(w.sdir, "boxes")).some((f) => f.endsWith(".old")));
});

test("the lines: no endless answer, Hyperliquid's limit is kept, and nothing goes on after its time", async () => {
  let t = 0; const slept = [], o = { local: true, url: "http://127.0.0.1:9", now: () => t, sleep: async (ms) => { slept.push(ms); t += ms; }, timeoutMs: 200 }, h = new Hyper({ ...o, perMinute: 100 });
  const old = globalThis.fetch; let n = 0; globalThis.fetch = async () => { n += 1; return new Response("{}"); };
  try {
    for (let i = 0; i < 6; i++) await h.info({ type: "userFunding" }); assert.equal(n, 6); assert.ok(t >= 60_000); await assert.rejects(inTime(t, () => h.info({ type: "l2Book" })), /too long/);
    globalThis.fetch = async () => new Response("1".repeat(9_000_000)); await assert.rejects(h.info({ type: "l2Book" }), /too long/);
    const e = new Elysium({ ...o, rpc: "http://127.0.0.1:9" }); let asked = 0, bad = 1; globalThis.fetch = async (_, { body }) => { asked += 1; return bad-- > 0 ? new Response("", { status: 429, headers: { "retry-after": "7" } }) : new Response(JSON.stringify({ id: JSON.parse(body).id, result: "0x1" })); };
    const before = t; assert.equal(await e.ask("eth_blockNumber", []), "0x1"); assert.equal(asked, 2); assert.equal(t - before, 7_000);
    asked = 0; bad = 9; await assert.rejects(e.ask("eth_sendRawTransaction", ["0x"]), /429/); assert.equal(asked, 1, "a transaction is never repeated here");
  } finally { globalThis.fetch = old; }
});
test("commands: its own key, kept, never printed; pause; nothing unknown", async () => {
  const dir = mkdtempSync(join(tmpdir(), "shared-")), out = []; const go = (...a) => main(a, { dir, out: (t) => out.push(t) });
  try {
    await assert.rejects(go("run"), /No key yet/); await go("new-key"); const key = readFileSync(join(dir, "bot.key"), "utf8").trim(); assert.ok(!out.join().includes(key)); assert.equal(statSync(join(dir, "bot.key")).mode & 0o777, 0o600);
    await assert.rejects(go("new-key"), /kept/); await go("pause"); assert.ok(existsSync(join(dir, "shared.paused"))); await go("resume"); assert.ok(!existsSync(join(dir, "shared.paused"))); await assert.rejects(go("run", "--rpc", "x"), /Unknown/); await assert.rejects(go("sell"), /Unknown/); await go("status"); assert.match(out.at(-1), /not run yet/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

// ---- around the clock
test("an old Node ends the bot at once, with one clear sentence", async () => {
  const { tooOld, sentence } = await import("../version.js"); for (const v of ["18.20.8", "20.17.0", "v16.0.0", "x"]) assert.ok(tooOld(v), v); for (const v of ["20.18.0", "20.20.0", "22.1.0", "v25.9.0"]) assert.ok(!tooOld(v), v);
  assert.equal(sentence("18.20.8"), "This bot needs Node 20.18 or newer. This is Node 18.20.8. Nothing was started.");
  const url = new URL("../shared.js", import.meta.url), old = `data:text/javascript,${encodeURIComponent('Object.defineProperty(process.versions, "node", { value: "18.20.8" });')}`, r = spawnSync(process.execPath, ["--import", old, fileURLToPath(url), "help"], { encoding: "utf8" });
  assert.equal(r.status, 3); assert.equal(r.stdout, ""); assert.equal(r.stderr.trim(), sentence("18.20.8")); assert.match(readFileSync(url, "utf8").match(/^import .*/m)[0], /version/, "before everything else");
});
test("answers that stop halfway end in time, also when the memory is tidied all the time", async () => {
  const srv = createServer((_, r) => { r.writeHead(200); r.write("{"); }); await new Promise((ok) => srv.listen(0, "127.0.0.1", ok)); setFlagsFromString("--expose-gc"); const gc = runInNewContext("gc"), t = setInterval(gc, 10);
  try { const e = new Elysium({ rpc: `http://127.0.0.1:${srv.address().port}`, local: true, timeoutMs: 300 }), end = Date.now() + 5_000; await Promise.all(Array.from({ length: 40 }, () => assert.rejects(e.ask("x", [], { again: 0 }), /no answer/))); assert.ok(Date.now() < end); }
  finally { clearInterval(t); srv.closeAllConnections(); srv.close(); }
});
const SELL = toFunctionSelector("sell(uint64,bool,uint64,uint64,uint64)");
run("the public file says why a box is refused, waits or stands still, only in fixed words", async (w) => {
  const a = await w.create(), twin = await w.create(), poor = await w.create({ from: `0x${"cd".repeat(20)}` }), odd = await w.create({ account: `0x${"cd".repeat(20)}` }), no = (await w.from(USER, { data: creation("0x5f5ffd", emits(w.key.address)) })).contractAddress.toLowerCase();
  const s = w.shared(); await w.rounds(s, 4); let p = w.pub(); const why = (l) => Object.fromEntries(l.map((x) => [x.box, x.why]));
  assert.deepEqual(why(p.boxes), { [a]: null }); assert.deepEqual(why(p.waiting), { [twin]: "double", [poor]: "signer" }); assert.deepEqual(why(p.refused), { [odd]: "account", [no]: "code" });
  assert.equal(p.places, 10); assert.equal(p.free, 9); assert.equal(p.gas, "ok"); assert.equal(p.running, true); assert.equal(p.looked, w.book().looked); assert.ok(p.time - p.looked < 5_000);
  await w.set(a, "pause"); await w.rounds(s, 2); assert.equal(w.pub().boxes[0].why, "paused"); await w.set(a, "resume"); await w.money("12"); await w.rounds(s, 3);
  w.paper.s.pos.HYPE.sz += 10_000_000n; await w.rounds(s, 4); assert.equal(w.pub().boxes[0].why, "stopped");
  w.odd = async (b, res) => { if (b.params?.[0]?.to !== a) return; res.end(JSON.stringify({ jsonrpc: "2.0", id: b.id, error: { code: 3, message: "SECRET http://node.example text" } })); return true; };
  const { looked } = w.pub(); await w.rounds(s, 3, 700_000); assert.equal(w.pub().looked, looked, "a look that failed is not a look"); assert.ok(!readFileSync(join(w.sdir, "public.json"), "utf8").includes("SECRET")); for (const x of [...p.boxes, ...p.waiting, ...p.refused]) assert.ok(x.why === null || WHY[x.why]);
});
run("gas runs low: the file and the health check say so before the bot stops, and after", async (w) => {
  await w.create(); const s = w.shared(); await w.rounds(s, 2); const at = () => health(readFileSync(join(w.sdir, "public.json"), "utf8"), w.t); assert.equal(at().ok, true);
  await w.rpc("anvil_setBalance", [w.key.address, toHex(GAS.warn - 1n)]); await w.rounds(s, 1); assert.equal(w.pub().gas, "low"); assert.equal(w.pub().running, true); assert.match(at().text, /runs low/); await w.money("12"); await w.rounds(s, 3); assert.equal(w.orders, 1, "it goes on");
  await w.rpc("anvil_setBalance", [w.key.address, toHex(GAS.low - 1n)]); await w.rounds(s, 1); assert.equal(w.pub().gas, "out"); assert.equal(w.pub().running, false); assert.match(at().text, /no gas left/);
});
run("Elysium does not answer: the file is new, but the last good look gets older, and the health check sees it", async (w) => {
  await w.create(); const s = w.shared(); await w.rounds(s, 2); const looked = w.pub().looked; w.odd = async (_, res) => { res.writeHead(503).end(); return true; }; await w.rounds(s, 3, 150_000);
  const h = health(readFileSync(join(w.sdir, "public.json"), "utf8"), w.t); assert.equal(w.pub().looked, looked); assert.equal(h.ok, false); assert.match(h.text, /last good look/); w.odd = null; await w.rounds(s, 1); assert.equal(health(readFileSync(join(w.sdir, "public.json"), "utf8"), w.t).ok, true);
});
test("health: missing, damaged, old, stopped, paused", () => {
  const now = 1e12, p = { time: now, looked: now, running: true, paused: false, gas: "ok", places: 10, boxes: [] }, h = (more, t = now) => health(JSON.stringify({ ...p, ...more }), t);
  assert.equal(h({}).ok, true); for (const t of ["", "{", "{}", "null"]) assert.equal(health(t).ok, false); assert.equal(h({}, now + 6 * 60_000).ok, false); assert.equal(h({ running: false }).ok, false); assert.equal(h({ looked: 0 }).ok, false); assert.equal(h({}, now - 6 * 60_000).ok, false); assert.equal(h({ paused: true, looked: 0 }).ok, true); assert.match(h({ paused: true }).text, /brake/);
});
test("the log: no key in it, one line each, and an end to it", () => {
  const out = []; let t = 0; const say = quietly((x) => out.push(x), { now: () => t, most: 3 }), key = generatePrivateKey(); say(`a ${key} b\nc ${key.slice(2)}`); assert.ok(!out[0].includes(key.slice(2, 20))); assert.ok(!out[0].includes("\n"));
  for (let i = 0; i < 50; i++) say("x"); assert.equal(out.length, 3); t = 3_600_000; say("y"); assert.equal(out.length, 5); assert.match(out[3], /48 more/); assert.ok(quietly((x) => out.push(x)) && out.every((x) => x.length < 500));
});
test("folders: the ledgers here, the status there, the key from the service manager", async () => {
  const dir = mkdtempSync(join(tmpdir(), "shared-")), data = join(dir, "data"), pub = join(dir, "public", "public.json"), safe = join(dir, "cred"), out = [], made = []; mkdirSync(safe); const old = process.umask(0o077);
  const go = (env, ...a) => main(a, { out: (t) => out.push(t), env, make: (o) => { made.push(o); const s = new Shared({ ...o, key: o.key }); s.run = async () => { s.publish(); return null; }; return s; } });
  try {
    const key = generatePrivateKey(), file = join(safe, "bot.key"), env = { CREDENTIALS_DIRECTORY: safe }; writeFileSync(file, `${key}\n`); chmodSync(file, 0o440);
    // the very command of the unit file, with the two folders of this test
    const unit = readFileSync(new URL("../systemd/pactolus-longbot.service", import.meta.url), "utf8"), args = /^ExecStart=\S+ \S+ shared\.js (.*)$/m.exec(unit)[1].split(" ").map((x) => ({ "/var/lib/pactolus-longbot": data, "/run/pactolus-longbot-public/public.json": pub })[x] ?? x);
    await go(env, ...args); assert.equal(made[0].key.address, privateKeyToAccount(key).address); assert.equal(statSync(pub).mode & 0o777, 0o644, "whatever the umask is"); assert.deepEqual(readdirSync(join(dir, "public")), ["public.json"]); assert.ok(!existsSync(join(data, "public.json"))); assert.ok(!out.join().includes(key));
    chmodSync(file, 0o444); await assert.rejects(go(env, ...args), /can read the key/); chmodSync(file, 0o440); await assert.rejects(go({}, "run", "--key", file, "--data", data), /can read the key/, "only the service manager's own file may look like that");
    await go({}, "status", "--public", pub); assert.match(out.at(-1), /"running": true/); await go({}, "health", "--public", pub).then(() => assert.fail(), (e) => assert.match(e.message, /not managed one look/)); await assert.rejects(go({}, "health", "--public", join(dir, "none")), /missing/);
    for (const bad of [["run", "--data"], ["pause", "--key", "x"], ["run", "--data", "a", "--data", "b"], ["run", "x"], ["--data", "x", "run"]]) await assert.rejects(go({}, ...bad), /Unknown/);
    assert.ok(!/([0-9]{1,3}\.){3}[0-9]{1,3}/.test(unit)); for (const x of ["User=pactolus-longbot", "LoadCredential=bot.key:", "ProtectSystem=strict", "NoNewPrivileges=yes", "MemoryMax=", "StartLimitBurst=", "RestartPreventExitStatus=3"]) assert.ok(unit.includes(x), x);
  } finally { process.umask(old); rmSync(dir, { recursive: true, force: true }); }
});
test("a lock from before the computer was started again is not kept, even if its number is in use", async () => {
  const dir = mkdtempSync(join(tmpdir(), "shared-")), s = new Store(dir, "x"); try {
    writeFileSync(s.lockFile, JSON.stringify({ pid: process.ppid, me: "other", boot: 1_000 })); assert.equal(await s.locked(() => 7, 500), 7);
    // killed while it made the lock, or while it took an old one away: neither may stand in the way for ever
    writeFileSync(s.lockFile, ""); await assert.rejects(s.locked(() => 7, 100), /Another program/, "it may be about to say whose it is"); utimesSync(s.lockFile, 1, 1); assert.equal(await s.locked(() => 7, 500), 7);
    const dead = JSON.stringify({ pid: 2 ** 22 + 1, me: "other" }); writeFileSync(s.lockFile, dead); writeFileSync(`${s.lockFile}.old`, dead); assert.equal(await s.locked(() => 7, 500), 7); assert.deepEqual(readdirSync(dir), []);
    writeFileSync(s.lockFile, dead); writeFileSync(`${s.lockFile}.old`, ""); utimesSync(`${s.lockFile}.old`, 1, 1); assert.equal(await s.locked(() => 7, 500), 7);
    await s.locked(async () => { const mine = JSON.parse(readFileSync(s.lockFile, "utf8")); assert.ok(mine.boot > 1e9); writeFileSync(join(dir, "y.lock"), JSON.stringify({ ...mine, pid: process.ppid, me: "other" })); }); await assert.rejects(new Store(dir, "y").locked(() => 7, 200), /Another program/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
run("old ledgers go, but never one with a long, and never one of a box that is known", async (w) => {
  const box = await w.create(), s = w.shared(); await w.money("12"); await w.rounds(s, 3); const d = join(w.sdir, "boxes"), text = readFileSync(join(d, `${box}.json`), "utf8"), name = (n) => `0x${n.toString(16).padStart(40, "0")}`;
  for (let n = 1; n <= 210; n++) { writeFileSync(join(d, `${name(n)}.json`), n === 1 ? text : text.replace(/"size": "\d+n"/, '"size": "0n"')); writeFileSync(join(d, `${name(n)}.json.old`), "x"); utimesSync(join(d, `${name(n)}.json`), n, n); } utimesSync(join(d, `${box}.json`), 1, 1);
  s.tidied = 0; s.tidy(); const left = readdirSync(d); assert.ok(left.includes(`${box}.json`)); assert.ok(left.includes(`${name(1)}.json`), "it has a long"); assert.ok(!left.includes(`${name(2)}.json`) && !left.includes(`${name(2)}.json.old`)); assert.ok(left.includes(`${name(210)}.json`)); assert.equal(left.filter((f) => f.endsWith(".json")).length, 202);
});
run("a box that hangs holds up nobody: the others are looked at beside it", async (w) => {
  const o = `0x${"cd".repeat(20)}`, bad = await w.create({ from: o }), good = await w.create(); w.join(o); w.other = (q) => (q.type === "userRole" && q.user !== w.agent ? { role: "agent", data: { user: o } } : undefined);
  const s = w.shared({ official: async (box) => (box === bad ? `0xce${"cd".repeat(19)}` : w.agent), timeoutMs: 700 }); await w.rounds(s, 3); let hung = 0; w.odd = async (b) => { if (b.params?.[0]?.to !== bad) return; hung = performance.now(); return true; };
  s.data.boxes[bad].next = s.data.boxes[good].next = 0; w.t += 60_000; await w.mine(); const real = s.serve.bind(s), done = {}; s.serve = async (box, b) => { const r = await real(box, b); done[box] = performance.now(); return r; }; await s.round(); assert.ok(hung); assert.ok(done[good] < done[bad]); assert.equal(w.book().boxes[bad].fails, 1); assert.equal(w.pub().boxes.find((x) => x.box === bad).why, "trouble");
});
test("the queue: one at a time, and what gets somebody out of danger goes first", async () => {
  const order = []; let inside = 0; const line = { until: Infinity, ask: async () => { assert.equal(inside, 0); inside += 1; await new Promise((ok) => setTimeout(ok, 5)); inside -= 1; throw new Error("no"); } };
  const s = new Sender({ line, key: privateKeyToAccount(generatePrivateKey()), book: { data: { out: null, gas: { day: 0, total: 0n, boxes: {} } }, save() {} } }); s.chain = async () => {};
  await Promise.all(["observe", "buy", "sell", "observe", "sellTrend", "addMargin", "buyDip"].map((what) => s.send({ box: "0x1", what, data: "0x", accessList: [] }).catch((e) => { assert.ok(e.unsent); order.push(what); }))); assert.deepEqual(order, ["observe", "sell", "sellTrend", "addMargin", "buy", "observe", "buyDip"]);
});
run("no network at the start is no reason to end: it goes on when there is one. Another chain is", async (w) => {
  const box = await w.create(), s = w.shared({ timeoutMs: 100, times: { round: 1 } }); let left = 12; w.odd = async (_, res) => { if (left-- > 0) { res.writeHead(503).end(); return true; } };
  const going = s.run(); for (let i = 0; i < 300 && !s.data.boxes[box]; i++) { await new Promise((ok) => setTimeout(ok, 10)); } s.stop(); assert.equal(await going, null); assert.ok(left < 0); assert.ok(w.book().boxes[box]); assert.equal(w.pub().running, false);
  w.odd = null; w.wrongChain = true; await assert.rejects(w.shared().run(), /not Elysium's testnet/);
});
run("a sale that came too late because others were first is tried again at once", async (w) => {
  const box = await w.create(), s = w.shared(); await w.set(box, "setLeverage", [5]); await w.set(box, "setBrake", [5_000, 0n]); await w.money("25"); await w.rounds(s, 4); assert.equal(w.orders, 1); w.price("44.3"); let late = 0;
  w.odd = async (b, res) => { if (b.method !== "eth_call" || late || !b.params[0].accessList || !b.params[0].data.startsWith(SELL)) return; late = 1; res.end(JSON.stringify({ jsonrpc: "2.0", id: b.id, error: { code: 3, message: "execution reverted", data: encodeErrorResult({ abi: parseAbi(["error Refused(string)"]), errorName: "Refused", args: ["deadline"] }) } })); return true; };
  await w.rounds(s, 1, 60_000); assert.equal(late, 1); assert.equal(w.orders, 1); said(w, /Not sent: deadline/); assert.ok(s.data.boxes[box].next <= w.t); assert.equal(s.sender.missed.size, 0); assert.equal(w.book().out, null);
  await w.rounds(s, 1, 2_000); assert.equal(w.orders, 2); assert.ok(s.data.boxes[box].next > w.t);
});
