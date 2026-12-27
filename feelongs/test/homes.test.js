// The shared bot and home accounts, on the pretend chains of homeworld.js.
import test from "node:test"; import assert from "node:assert/strict"; import { existsSync, readFileSync, writeFileSync } from "node:fs"; import { join } from "node:path";
import { toHex } from "viem"; import { generatePrivateKey } from "viem/accounts";
import { homeCode } from "../contracts/box-code.mjs"; import { agentOf } from "./crowd.js"; import { ready } from "./chain.js"; import { Crash } from "./fake.js"; import { own, setup, usd } from "./homeworld.js";
import { HOME_WHY } from "../homes.js"; import { health, main, readHome } from "../shared.js"; import { GAS, HOME_GAS } from "../sender.js"; import { HyperEvm } from "../lines.js";

const run = (name, fn) => test(name, { skip: ready ? false : "needs Foundry and contracts/lib/forge-std" }, async () => { const w = await setup(); try { await fn(w); } catch (e) { e.message += `\n--- the bot said ---\n${w.said.slice(-25).join("\n")}`; throw e; } finally { w.close(); } });
const word = (x) => assert.ok(x === null || HOME_WHY[x], x);

test("homeaccount.json is what the source gives", { skip: !ready }, () => assert.deepEqual(JSON.parse(readFileSync(new URL("../homeaccount.json", import.meta.url), "utf8")), homeCode()));
run("off, as it is by default: a box on a home account is refused, and nothing ever asks HyperEVM", async (w) => {
  const o = await w.home(1, { dollars: "25", kept: "25" }); let asked = 0; w.odd998 = async () => { asked += 1; }; const s = w.shared({ home: false }); await w.rounds(s, 5);
  assert.equal(s.homes, null); assert.equal(asked, 0); assert.equal(w.orders, 0); assert.deepEqual(w.pub().refused.filter((x) => x.why !== "code"), [{ box: o.box, why: "account" }]); assert.equal(w.pub().home, undefined);
  await assert.rejects(main(["run", "--home", "yes"]), /Unknown/); const got = []; writeFileSync(join(w.dir, "k"), `${generatePrivateKey()}\n`, { mode: 0o600 }); for (const a of [["run"], ["run", "--home", "on"]]) await main([...a, "--data", w.dir, "--key", join(w.dir, "k")], { out: () => {}, make: (x) => { got.push(x.home); return { data: { bot: "" }, run: async () => null, stop() {} }; } }).catch((e) => got.push(e.message));
  assert.deepEqual(got, [false, true]);
  // switched on later: found without a new setBot
  const t = w.shared(); await w.rounds(t, 8); assert.equal(w.pub().boxes[0]?.box, o.box);
});
run("the whole way: fees buy a long, the profit of its sale goes home as shares, once, and the fees stay", async (w) => {
  const o = await w.home(1, { dollars: "25", kept: "25", rules: [["setTakeProfit", [2_000, 10_000]]] }), s = w.shared(); await o.sync(); await w.fresh(); await w.rounds(s, 9); assert.equal(w.orders, 1); await o.sync(); await w.rounds(s, 6); assert.equal(await w.asked(), 0n, "fees are no profit"); assert.equal(w.orders, 1);
  w.price("62"); await o.sync(); await w.rounds(s, 1); assert.equal(await w.asked(), 0n, "a gain on paper is none either"); assert.equal(w.orders, 2, "sold"); const all = usd(+w.withdrawable(o.account)); assert.ok(all > usd(28));
  await o.sync(); const n = w.orders; for (let i = 0; i < 12 && !(await w.asked()); i++) await w.rounds(s, 1); assert.equal(await w.asked(), 1n); const x = await w.obey(o); assert.ok(x > usd(3) && all - x >= usd(25) - 2n && all - x <= usd(25) + 2n, `${x} of ${all}`);
  for (let i = 0; i < 12 && await o.on998(); i++) await w.rounds(s, 1); assert.equal(await o.on998(), 0n); await w.bridge(o); await w.fresh(); for (let i = 0; i < 12 && !(await o.shares()); i++) await w.rounds(s, 1);
  assert.ok(await o.shares() >= (x * 10n ** 12n * 98n) / 100n); assert.equal(await w.asked(), 1n); await w.rounds(s, 8); assert.equal(await w.asked(), 1n); assert.ok(w.orders > n, "and the fees are used again"); const { cost, sz } = w.people.get(o.account).paper.s.pos.HYPE; assert.ok(sz > 0n && cost > usd(23) && cost <= usd(25), `all of them, and no more: ${cost}`); const p = w.pub().home; assert.equal(p.gas, "ok"); assert.equal(p.accounts[0].account, o.account); word(p.accounts[0].why); assert.ok(p.accounts[0].lastLook > 0);
  const { home, gas } = w.book(); assert.equal(home.out, null); assert.ok(home.gas.boxes[o.account] > 0n); assert.equal(home.gas.tickets[o.account], 700_000_000_000_000n); assert.deepEqual(Object.keys(gas.boxes), [o.box], "the way home on Elysium comes out of the box's own share");
});
run("no profit leaves Hyperliquid within a minute of a trade or while an order is open: the numbers still move", async (w) => {
  const o = await w.home(1, { dollars: "25", kept: "25", rules: [["setTakeProfit", [2_000, 10_000]]] }), s = w.shared(), now = async (ms) => { s.homes.get(o.account).next = 0; await w.rounds(s, 1, ms); }; await w.rounds(s, 9); assert.equal(w.orders, 1); w.price("62");
  while (w.orders < 2) await w.rounds(s, 1); await o.rule("pause", []); const b = s.data.boxes[o.box]; await now(5_000); await now(5_000); assert.ok(b.traded > w.t - 60_000); assert.equal(await w.asked(), 0n, "too soon"); s.homes.get(o.account).next = w.t + 1e9; w.t += 90_000; await w.rounds(s, 1); assert.equal(await w.asked(), 0n);
  b.pending = true; s.homes.get(o.account).next = 0; await s.homes.kick(); assert.equal(await w.asked(), 0n, "an order is open"); b.pending = false; s.homes.get(o.account).next = 0; await s.homes.kick(); assert.equal(await w.asked(), 1n);
});
run("the profit is not used for the next long, and as long as it is not known nothing is bought. The brake does not need it", async (w) => {
  const o = await w.home(1, { dollars: "25", kept: "20", rules: [["setLeverage", [5]], ["setBrake", [5_000, 0n]]] }), s = w.shared(); await o.sync(); await o.set("stop", [true]); await w.rounds(s, 9); assert.equal(w.orders, 1); const p = w.people.get(o.account).paper.s.pos.HYPE;
  assert.ok(p.cost + p.raw <= usd(20) && p.cost + p.raw > usd(18), "5 of the 25 dollars were profit"); await o.sync(); w.fund(o.account, "30"); w.odd998 = async () => { throw new Error("HyperEVM is down"); };
  s.homes.get(o.account).profit = null; await w.rounds(s, 6); assert.equal(w.orders, 1, "nothing is known, nothing is bought"); assert.equal(w.pub().boxes[0].why, null, "and that is no trouble for the box"); const late = w.t - w.pub().boxes[0].lastLook; assert.ok(late < 10_000);
  w.price("44.3"); await w.rounds(s, 3); assert.equal(w.orders, 2); assert.ok(w.said.some((t) => /Safety brake/.test(t)));
});
run("HyperEVM hangs: no box waits for it, neither here nor elsewhere", async (w) => {
  const o = await w.home(1, { dollars: "25", kept: "25" }), s = w.shared(); await o.sync(); await w.rounds(s, 9); assert.equal(w.orders, 1); let free; const block = new Promise((ok) => { free = ok; }); let hung = 0; w.odd998 = async () => { hung += 1; await block; };
  s.homes.get(o.account).next = 0; w.t += 31_000; await w.mine(); await s.round(); for (let i = 0; i < 4; i++) { const t = performance.now(); w.t += 31_000; await w.mine(); await s.round(); assert.ok(performance.now() - t < 900); assert.ok(w.t - w.pub().boxes[0].lastLook < 5_000); }
  assert.ok(hung); assert.ok(s.homes.going); free(); w.odd998 = null; await s.homes.going;
});
run("only exactly our home account, of the same owner, on both chains and with this bot", async (w) => {
  const other = await w.home(1, { bot: own(8), dollars: "25" }), half = await w.home(2, { hyper: false, dollars: "25" }), code = await w.rpc("eth_getCode", [half.account, "latest"]); assert.equal(readHome(code).owner, half.owner); assert.equal(readHome(`${code.slice(0, -2)}00`), null); assert.equal(readHome("0x"), null);
  const box = (account, from) => w.from(from, { data: w.boxData([from, account, w.key.address, 1, 2, w.table.max, 10n ** 12n]) }).then((r) => r.contractAddress.toLowerCase()), thief = await box(half.account, own(3)), plain = await box(own(4), own(3));
  const s = w.shared(); await w.rounds(s, 6); const p = w.pub(); assert.deepEqual(p.boxes, []); assert.equal(w.orders, 0); assert.deepEqual(new Set(p.waiting.map((x) => `${x.box} ${x.why}`)), new Set([other, half].map((x) => `${x.box} home`))); assert.deepEqual(new Set(p.refused.filter((x) => x.why !== "code").map((x) => `${x.box} ${x.why}`)), new Set([thief, plain].map((x) => `${x} account`))); assert.equal(w.hy.sent, 0);
  await other.set("setBot", [w.key.address]); w.t += 3_600_000; await w.rounds(s, 8); assert.equal(w.pub().waiting.length, 2, "only on one chain"); await other.set("setBot", [w.key.address], w); w.t += 3_600_000; await w.rounds(s, 10); assert.equal(w.pub().boxes[0]?.box, other.box);
  // and the owner takes the bot away again: nothing goes home and nothing is bought, but the box is looked after
  await other.set("setBot", [own(8)]); w.t += 3_700_000; const n = w.hy.sent; await w.rounds(s, 3); assert.equal(s.homes.ready(other.account), false); assert.equal(s.homes.usable(other.account, usd(100)), 0n); assert.equal(w.hy.sent, n); assert.ok(w.t - w.pub().boxes[0].lastLook < 60_000); assert.equal(w.pub().home.accounts[0].why, "setup");
});
run("gifts again and again: the tickets of a day are limited for each account, and nobody else pays for it", async (w) => {
  const a = await w.home(1, {}), b = await w.home(2, {}), s = w.shared(); await a.sync(); await b.sync(); await w.rounds(s, 5); assert.equal(w.pub().boxes.length, 2);
  for (let i = 0; i < 6; i++) { await w.hy.mint(a.account, usd(1)); await w.rounds(s, 5); } const g = w.book().home.gas; assert.equal(g.tickets[a.account], HOME_GAS.tickets); assert.equal(await a.on998(), usd(3)); assert.equal(w.pub().home.accounts.find((x) => x.account === a.account).why, "gas"); assert.ok(g.boxes[a.account] <= HOME_GAS.box);
  await w.hy.mint(b.account, usd(1)); await w.rounds(s, 5); assert.equal(await b.on998(), 0n); w.t += 86_400_000; await w.rounds(s, 5); assert.equal(await a.on998(), 0n, "the next day");
  assert.ok(HOME_GAS.box * BigInt(HOME_GAS.boxes) <= HOME_GAS.total);
});
run("a fee box that burns gas or refuses costs its own box a part of its share, never the brake's, and holds up nobody", async (w) => {
  const a = await w.home(1, { dollars: "25", kept: "25" }), b = await w.home(2, { dollars: "25", kept: "25" }), s = w.shared(); await a.sync(); await b.sync(); await w.rounds(s, 5); await w.fresh(); const mint = w.give;
  await w.rpc("anvil_setCode", [a.fees, "0x5b5f56"]); await mint(a, 4); await mint(b, 4); await w.rounds(s, 6); assert.ok(await b.shares() > 0n); const p = w.pub(); assert.equal(p.boxes.length, 2); for (const x of p.boxes) assert.ok(w.t - x.lastLook < 60_000 && x.why === null); assert.equal(p.home.accounts.find((x) => x.account === a.account).why === null, false);
  // the share of invest ends at half: what a sale needs is left
  s.data.gas.boxes[b.box] = GAS.box / 2n; s.data.gas.total = Object.values(s.data.gas.boxes).reduce((n, x) => n + x, 0n); await mint(b, 4); const n = await b.shares(); await w.rounds(s, 6); assert.equal(await b.shares(), n); assert.equal(s.sender.isDry(b.box), false);
});
run("HyperEVM's gas runs low, then out: it is said, no profit moves, and the boxes go on", async (w) => {
  const o = await w.home(1, { dollars: "25", kept: "25" }), s = w.shared(), well = () => health(readFileSync(join(w.dir, "public.json"), "utf8"), w.t); await o.sync(); await w.rounds(s, 4); assert.equal(well().ok, true);
  await w.hy.rpc("anvil_setBalance", [w.key.address, toHex(HOME_GAS.warn - 1n)]); await w.rounds(s, 6); assert.equal(w.pub().home.gas, "low"); assert.match(well().text, /HyperEVM runs low/); await w.hy.rpc("anvil_setBalance", [w.key.address, toHex(HOME_GAS.low - 1n)]); await w.hy.mint(o.account, usd(3)); const n = w.hy.sent; await w.rounds(s, 6);
  assert.equal(w.pub().home.gas, "out"); assert.equal(w.pub().home.accounts[0].why, "gas"); assert.equal(w.pub().running, true); assert.equal(w.hy.sent, n); assert.equal(well().ok, false); assert.ok(w.t - w.pub().boxes[0].lastLook < 60_000); w.fund(o.account, "20"); await o.set("setKept", [usd(45)]); await o.sync(); const k = w.orders; await w.rounds(s, 6); assert.equal(w.orders, k + 1, "and fees still buy");
});
for (const place of ["filed", "sent-raw"]) for (const what of ["pull", "send"]) run(`crash at "${place}" of a ${what} on HyperEVM: a new start brings it home once`, async (w) => {
  const o = await w.home(1, { dollars: "28", kept: "20" }); let armed = true, s; await o.set("setLeast", [usd(1)]); await o.sync(); const hook = (n) => { if (armed && n === place && s.homes.sender.book.data.out?.what === what) { armed = false; throw new Crash(n); } }; s = w.shared({ hook }); w.agents.clear(); w.agents.set(agentOf(o.box), o.account); await o.rule("pause", []);
  if (what === "send") await w.hy.mint(o.account, usd(5)); let died = 0, obeyed = false; for (let i = 0; i < 20; i++) { try { await w.rounds(s, 1); } catch (e) { assert.ok(e.crash, e.message); died += 1; s = w.shared({ hook }); } if (!obeyed && await w.asked()) { obeyed = true; await w.obey(o); } }
  assert.equal(died, 1); assert.equal(await w.asked(), 1n, "asked HyperCore once"); assert.equal(await o.on998(), 0n); assert.equal(w.book().home.out, null); const g = w.book().home.gas; assert.ok(g.tickets[o.account] >= 700_000_000_000_000n && g.tickets[o.account] <= 1_400_000_000_000_000n);
});
run("switched off again: the box is not served, that is said aloud, and its ledger is there when it is switched on", async (w) => {
  const o = await w.home(1, { dollars: "25", kept: "25" }); let s = w.shared(); await o.sync(); await w.rounds(s, 9); assert.equal(w.orders, 1); s = w.shared({ home: false }); assert.ok(w.said.some((t) => /not even the safety brake/.test(t))); await w.rounds(s, 4); assert.deepEqual(w.pub().boxes, []); assert.equal(w.pub().waiting[0].why, "account");
  s = w.shared(); w.t += 3_700_000; await o.sync(); await w.rounds(s, 6); assert.equal(w.pub().boxes[0]?.why, null); assert.equal(w.orders, 1); assert.ok(existsSync(join(w.dir, "boxes", `${o.box}.json`)));
});
test("HyperEVM's line: only the testnet, not too many questions a minute, and a transaction is never sent twice by it", async () => {
  assert.throws(() => new HyperEvm({ rpc: "https://rpc.hyperliquid.xyz/evm", local: true }), /only works with HyperEVM's testnet/); let t = 0, n = 0; const slept = [], keep = globalThis.fetch, h = new HyperEvm({ now: () => t, sleep: async (ms) => { slept.push(ms); t += ms; }, perMinute: 10 });
  globalThis.fetch = async (_, { body }) => { n += 1; return new Response(JSON.stringify({ jsonrpc: "2.0", id: JSON.parse(body).id, result: "0x1" })); };
  try { for (let i = 0; i < 25; i++) await h.ask("eth_chainId", []); assert.ok(t >= 120_000 && t < 130_000, String(t)); n = 0; globalThis.fetch = async () => { n += 1; throw new Error("x"); }; await assert.rejects(h.ask("eth_sendRawTransaction", ["0x"])); assert.equal(n, 1); await assert.rejects(h.ask("eth_call", [])); assert.equal(n, 3); } finally { globalThis.fetch = keep; }
});
