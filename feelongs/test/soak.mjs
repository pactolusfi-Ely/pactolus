// Days in minutes: the shared bot as a program of its own (soak-bot.mjs) against ten good boxes, half of them short, and as many bad ones, killed again and again.
//   node test/soak.mjs 3 1        days, and a number that decides about everything that happens by chance
import { spawn } from "node:child_process"; import { mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs"; import { tmpdir } from "node:os"; import { join } from "node:path"; import { fileURLToPath } from "node:url";
import { concatHex, keccak256, numberToHex, padHex, toHex } from "viem"; import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { hashOf } from "./answer.js"; import { crowd } from "./crowd.js"; import { health } from "../shared.js"; import { GAS } from "../sender.js"; import { fromText } from "../store.js"; import { wire } from "../rules.js";

const [days = 3, seed = 1] = process.argv.slice(2).map(Number); let r = (seed * 2654435761) % 2 ** 32; const some = () => { r = (Math.imul(r, 1664525) + 1013904223) >>> 0; return r / 2 ** 32; }, chance = (p) => some() < p;
const w = await crowd(), dir = mkdtempSync(join(tmpdir(), "soak-")), wrong = [], STEP = 300_000, MIN = 60_000; writeFileSync(join(dir, "bot.key"), generatePrivateKey(), { mode: 0o600 });
const me = privateKeyToAccount(readFileSync(join(dir, "bot.key"), "utf8")); await w.rpc("anvil_setBalance", [me.address, "0x56bc75e2d63100000"]); w.key = me;
const t0 = w.t, MAX = 12, check = (ok, text) => { if (!ok) { wrong.push(`${((w.t - t0) / 3_600_000).toFixed(1)} h: ${text}`); if (wrong.length < 20) console.log("WRONG", wrong.at(-1)); } };
const RULES = [[["setTakeProfit", [800, 5000]]], [["setAverage", [6]], ["setTrend", [150, 1]]], [["setAverage", [6]], ["setDip", [200, 5000]]], [["setLeverage", [3]], ["setBrake", [6000, 10_000_000n]]], [["setLeverage", [2]], ["setTakeProfit", [1000, 10000]], ["setBrake", [5000, 0n]]]];
const sideOf = (n) => ((n % 5) % 2 === (n > 5 ? 1 : 0) ? "short" : "long"), good = [], bad = [];   // each rule once in each direction
for (let n = 1; n <= 10; n++) good.push(await w.person(n, { dollars: "60", rules: RULES[n % 5], side: sideOf(n) }));

// the bad ones: no signer, a second box for the same coin, false code that names our bot, and later two that have a place and make trouble
for (let n = 21; n <= 25; n++) bad.push(await w.person(n, { approve: false })); bad.push(await w.person(1));
const TOPIC = keccak256(toHex("BotSet(address)")), push = (h) => `0x${(0x5f + (h.length - 2) / 2).toString(16)}${h.slice(2)}`, emits = concatHex([push(padHex(me.address, { size: 20 })), "0x5f52", push(TOPIC), "0x60205fa1"]);
const fake = (code) => { const n = (code.length - 2) / 2; return w.from(w.owner(30), { data: concatHex([emits, "0x61", numberToHex(n, { size: 2 }), "0x80", "0x60", numberToHex((emits.length - 2) / 2 + 12, { size: 1 }), "0x5f395ff3", code]) }); };
for (const c of ["0x5f5ffd", "0x5b5f56", "0x62ffffff5ff3"]) await fake(c);
const GOODS = new Set(good.map((g) => g.box));

// what goes wrong at the network, by chance
let calm = false, limited = 0; w.odd = async (b, res) => {
  if (b.method === "eth_sendRawTransaction") { const x = some(); if (!calm && x < 0.06) w.txFault = ["429", "taken-429", "lost", "no-answer"][Math.floor(x / 0.015)]; return; }
  if (!calm && chance(0.01)) { limited += 1; res.writeHead(429, { "retry-after": "1" }).end(); return true; }
};
w.lag = async (b, res) => { if (!calm && chance(0.01)) { limited += 1; res.writeHead(429).end(); return true; } };
const cloids = new Set(), orders = new Map(); let doubles = 0; w.ordered = (who, id) => { if (cloids.has(who + id)) doubles += 1; cloids.add(who + id); orders.set(who, (orders.get(who) ?? 0) + 1); };

let bot = null, lines = 0, kills = 0; const said = new Map(), memory = [];
const start = () => new Promise((ok, no) => {
  bot = spawn(process.execPath, ["--expose-gc", "--max-old-space-size=192", fileURLToPath(new URL("./soak-bot.mjs", import.meta.url)), dir, w.elysiumUrl, w.url, String(w.t), String(MAX)], { stdio: ["ignore", "inherit", "inherit", "ipc"] });
  const b = bot; b.on("message", (m) => { if (m.slept) w.t += m.slept; if (m.said) { lines += 1; const k = m.said.replace(/0x[0-9a-f]+/g, "").replace(/[\d.]+/g, "#").slice(0, 110); said.set(k, (said.get(k) ?? 0) + 1); } if (m.up) ok(); if (m.done) b.finish?.(m); });
  b.once("exit", (c, sig) => { b.finish?.({ dead: c ?? sig }); no(new Error(`the bot ended: ${c}`)); });
});
const round = (killAfter = 0) => new Promise((ok) => { const b = bot, kill = killAfter && setTimeout(() => b.kill("SIGKILL"), killAfter), slow = setTimeout(() => { check(false, "a round does not end"); b.kill("SIGKILL"); }, 60_000); b.finish = (m) => { b.finish = null; clearTimeout(kill); clearTimeout(slow); ok(m); }; b.send({ t: w.t }); });
const read = (f) => { try { return (f === "public.json" ? JSON.parse : fromText)(readFileSync(join(dir, f), "utf8")); } catch { return null; } }, ledger = (b) => read(`boxes/${b}.json`);
const size = (d) => readdirSync(d, { withFileTypes: true }).reduce((n, f) => { const p = join(d, f.name), x = f.isDirectory() ? size(p) : { files: 1, bytes: statSync(p).size }; return { files: n.files + x.files, bytes: n.bytes + x.bytes }; }, { files: 0, bytes: 0 });

const began = Date.now(), seen = new Map(), troublemakers = []; let price = 50, rounds = 0, oldest = 0, top = 0n, midnights = 0, day = Math.floor(w.t / 86_400_000), biggest = { files: 0, bytes: 0 };
await start();
try {
  while (w.t - t0 < days * 86_400_000) {
    w.t += STEP; rounds += 1; const h = (w.t - t0) / 3_600_000;
    price = Math.min(80, Math.max(30, price * (1 + (some() - 0.5) * 0.024))); w.price(price.toFixed(3)); if (chance(0.02)) for (const g of good) if (chance(0.3)) w.fund(g.owner, "15");
    if (rounds === 60) for (const n of [2, 6]) bad.push(await w.person(n, { side: sideOf(n) === "short" ? "long" : "short" }));   // for the same coin and account, the other way round
    if (rounds === 60) for (const n of [26, 27]) troublemakers.push(await w.person(n, { dollars: "40", rules: [["setAverage", [1]]], side: n === 26 ? "long" : "short" }));
    if (troublemakers.length && chance(0.3)) {
      const x = troublemakers[Math.floor(some() * 2)], f = [["pause"], ["resume"], ["setAverage", [1]], ["setBot", [me.address]], ["setTakeProfit", [1, 10000]], ["setAllowance", [0n]], ["setAllowance", [10n ** 12n]]][Math.floor(some() * 7)];
      await w.set(x, ...f); if (chance(0.2)) { const p = w.people.get(x.owner).paper.s.pos.HYPE; if (p) p.sz += 10_000_000n; }
    }
    if (chance(0.05)) await w.set(bad[Math.floor(some() * bad.length)], "setBot", [me.address]);
    if (chance(0.03)) {                                        // a false answer in a good box's log
      const g = good[0], q = await w.set(g, "ask", [], toHex(10n ** 16n)), a = { intent: q.logs.find((l) => l.address.toLowerCase() === g.box && l.data.length === 66).data, status: 4, height: 0n, filled: 0n }, old = w.box;
      w.box = g.box; try { await w.deliver([a.intent, a.status, a.height, a.filled, await privateKeyToAccount(generatePrivateKey()).sign({ hash: hashOf(g.box, a) })]); } finally { w.box = old; }
    }
    if (chance(0.02)) await fake("0x5f5ffd");
    await w.mine(); const kill = chance(0.04), m = await round(kill ? 1 + Math.floor(some() * 400) : 0);
    if (m.dead !== undefined) { check(kill || m.dead === "SIGKILL", `the bot died by itself: ${m.dead}`); kills += 1; await start(); }
    if (m.heap) memory.push(m.heap);
    const book = read("book.json"), pub = read("public.json"), d = Math.floor(w.t / 86_400_000); if (d !== day) { midnights += 1; day = d; } if (!book || !pub) continue;
    const used = Object.values(book.gas.boxes); if (book.gas.total > top) top = book.gas.total; check(used.every((x) => x <= GAS.box), "a box used more than its share"); check(used.reduce((n, x) => n + x, 0n) === book.gas.total, "the gas does not add up");
    for (const p of pub.boxes) if (GOODS.has(p.box) && p.lastLook > (seen.get(p.box) ?? 0)) seen.set(p.box, p.lastLook);
    if (h > 3) for (const g of good) { const age = w.t - (seen.get(g.box) ?? 0); if (age > oldest) oldest = age; check(age < 45 * MIN, `${g.n} was not looked at for ${Math.round(age / MIN)} minutes`); }
    check(pub.boxes.length <= MAX, "too many boxes"); check(!pub.boxes.some((p) => bad.some((b) => b.box === p.box)), "a bad box has a place"); for (const g of good) { const size = w.people.get(g.owner).paper.size("HYPE"); check(sideOf(g.n) === "short" ? size <= 0n : size >= 0n, `${g.n} has a position in the wrong direction`); }
    for (const p of pub.boxes) if (GOODS.has(p.box)) check(p.side === sideOf(good.find((g) => g.box === p.box).n), "the status says the wrong direction"); check(!JSON.stringify(pub).includes("127.0.0.1"), "the public file names a server");
    const z = size(dir); if (z.bytes > biggest.bytes) biggest = z;
    if (rounds % 100 === 0) console.log(`${h.toFixed(0)} h, ${rounds} rounds, ${w.orders} orders, ${kills} kills, heap ${(memory.at(-1) / 1e6).toFixed(1)} MB, ${z.files} files, ${(z.bytes / 1024).toFixed(0)} KB, price ${price.toFixed(1)}, ${((Date.now() - began) / 1000).toFixed(0)} s`);
  }
  calm = true; for (let i = 0; i < 12; i++) { w.t += STEP; await w.mine(); await round(); }
  // the books at the end: ledger = exchange
  const kinds = { long: {}, short: {} };
  for (const g of good) {
    const l = ledger(g.box), side = sideOf(g.n), size = w.people.get(g.owner).paper.size("HYPE"), held = wire(side === "short" ? -size : size); check(l && !l.pending, `${g.n} has an open order`); if (!l) continue;
    check(wire(l.size) === held, `${g.n}: ledger ${wire(l.size)}, exchange ${held}`); check(!l.halted, `${g.n} stopped: ${l.halted}`); check((orders.get(g.owner) ?? 0) > 0, `${g.n} never traded`); check((l.side === "short") === (side === "short"), `${g.n}: the ledger has the wrong direction`); for (const t of l.trades) kinds[side][t.kind] = (kinds[side][t.kind] ?? 0) + 1;
  }
  const pub = read("public.json"), mean = (l) => l.reduce((n, x) => n + x, 0) / l.length / 1e6, first = mean(memory.slice(5, 25)), last = mean(memory.slice(-20)), well = health(JSON.stringify(pub), w.t);
  check(doubles === 0, `${doubles} orders came twice`); check(well.ok, well.text); check(pub.boxes.filter((p) => GOODS.has(p.box)).length === 10, "a good box lost its place"); check(last < first + 15, "memory grows");
  console.log(`\n${days} days, ${rounds} rounds, ${midnights} midnights, ${kills} kills, ${limited} times "asked too often"\n${w.orders} orders (${JSON.stringify(kinds)}), ${doubles} twice\nlongest without a look at a good box: ${Math.round(oldest / MIN)} minutes, at one round every ${STEP / MIN}\nmost gas of a day ${Number(top) / 1e18} HYPE; heap ${first.toFixed(1)} -> ${last.toFixed(1)} MB; at most ${biggest.files} files, ${(biggest.bytes / 1024).toFixed(0)} KB; ${lines} log lines, ${(lines / days / 24).toFixed(0)} an hour\n${wrong.length ? `${wrong.length} THINGS WRONG` : "nothing wrong"}`);
  if (process.env.TALK) for (const [k, n] of [...said].sort((a, b) => b[1] - a[1]).slice(0, 40)) console.log(n, k);
} finally { bot.removeAllListeners("exit"); bot.kill(); w.end(); rmSync(dir, { recursive: true, force: true }); process.exitCode ||= wrong.length ? 1 : 0; }
