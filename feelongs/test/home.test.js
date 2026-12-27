// The way home: the REAL HomeAccount, FeeRoad and FeeBox on two pretend chains (anvil). HyperCore, CoreWriter, the bridge and the vault are mocks.
import test from "node:test"; import assert from "node:assert/strict"; import { readFileSync } from "node:fs";
import { concat, decodeAbiParameters, encodeAbiParameters, encodeFunctionData, padHex, parseAbi, parseAbiParameters, toHex } from "viem";
import { ready } from "./chain.js"; import { Crash } from "./fake.js"; import { EL, HY, USER, at, made, world } from "./two.js";
import { roadOf } from "../road.js"; import { Home, homeCreation, homeOf, homeText } from "../home.js"; import { carry } from "../fees.js";

const usd = (n) => BigInt(Math.round(n * 1e6)), WRITER = "0x3333333333333333333333333333333333333333", DEPLOYER = "0x4e59b44847b379578588920cA78FbF26c0B4956C";
async function setup() { const w = await world(); try { return await fill(w); } catch (e) { w.end(); throw e; } }
async function fill(w) {
  const assets = [1], me = homeOf(USER, w.bot.address, assets), H = made("HomeAccount.sol", "HomeAccount").abi, put = (c, where, file, name) => c.rpc("anvil_setCode", [where, made(file, name).deployedBytecode.object]);
  w.me = me; w.cash = 0; w.free = null;
  for (const n of [0x803, 0x806, 0x80f, 0x813]) await put(w.hyper, at(n), "HomeAccount.t.sol", "MockReads");
  await put(w.hyper, WRITER, "HomeAccount.t.sol", "MockWriter"); await put(w.hyper, "0x1aAE2caD8B0249905492087EF230FcCEa3707C45", "HomeAccount.t.sol", "MockHyperRouter"); await w.hyper.exists(true, me);
  for (const c of [w.elysium, w.hyper]) await c.as(w.bot.address, DEPLOYER, concat([padHex("0x", { size: 32 }), homeCreation(USER, w.bot.address, assets)]));
  /** The account in dollars: cash (below zero is borrowed), and a long of `size` coins that cost `cost`, at the mark price `mark`. */
  w.core = async (cash, { size = 0, cost = 0, mark = 50 } = {}) => {
    w.cash = cash; const set = (n, input, out) => w.hyper.as(w.bot.address, at(n), encodeFunctionData({ abi: parseAbi(["function set(bytes,bytes)"]), args: [input, out] }));
    const value = cash + size * mark, a = (t, v) => encodeAbiParameters(parseAbiParameters(t), v);
    await set(0x80f, a("uint32, address", [0, me]), a("int64, uint64, uint64, int64", [usd(value), 0n, 0n, usd(cash)])); await set(0x813, a("address, uint32", [me, 1]), a("int64, uint64, int64, uint32, bool", [BigInt(size * 100), usd(cost), 0n, 2, true]));
    await set(0x806, a("uint32", [1]), a("uint64", [BigInt(mark * 1e4)])); await set(0x803, a("address", [me]), a("uint64", [usd(w.free ?? Math.max(cash, 0))]));
  };
  /** HyperCore obeys: what was asked for lands on HyperEVM. */
  w.obey = async () => {
    const [raw] = decodeAbiParameters([{ type: "bytes" }], await w.hyper.rpc("eth_call", [{ to: WRITER, data: encodeFunctionData({ abi: parseAbi(["function last() view returns (bytes)"]) }) }, "latest"]));
    const [to, , from, into, token, amount] = decodeAbiParameters(parseAbiParameters("address, address, uint32, uint32, uint64, uint64"), `0x${raw.slice(10)}`);
    assert.equal(raw.slice(0, 10), "0x0100000d"); assert.deepEqual([to, from, into, token], [`0x20${"0".repeat(38)}`, 0, 0xffffffff, 0n]); await w.hyper.mint(me, amount / 100n); await w.core(w.cash - Number(amount) / 1e8); return amount / 100n;
  };
  /** The bridge delivers what the router took. */
  w.bridge = async () => { const get = async (f) => BigInt(await w.hyper.rpc("eth_call", [{ to: "0x1aAE2caD8B0249905492087EF230FcCEa3707C45", data: encodeFunctionData({ abi: parseAbi([`function ${f}() view returns (uint256)`]) }) }, "latest"])); assert.equal(padHex(toHex(await get("to")), { size: 20 }), me.toLowerCase()); await w.elysium.mint(me, await get("amount")); };
  w.asked = async () => BigInt(await w.hyper.rpc("eth_call", [{ to: WRITER, data: encodeFunctionData({ abi: parseAbi(["function count() view returns (uint256)"]) }) }, "latest"]));
  w.own = (c, functionName, args, who = USER) => c.as(who, me, encodeFunctionData({ abi: H, functionName, args }));
  const pm = await w.elysium.deploy("FeeBox.t.sol", "MockPool"), vault = w.vault = await w.elysium.deploy("HomeAccount.t.sol", "DepositVault", [pm], 10n ** 21n), V = made("HomeAccount.t.sol", "DepositVault").abi;
  w.vaultDo = (functionName, args) => w.elysium.as(w.bot.address, vault, encodeFunctionData({ abi: V, functionName, args })); w.box = await w.elysium.deploy("FeeBox.sol", "FeeBox", [USER, vault, w.bot.address, me]); await w.vaultDo("mint", [USER, 10n ** 21n]);
  w.shares = () => w.elysium.call(vault, "balanceOf", [w.box]); w.fresh = async () => { const b = await w.elysium.rpc("eth_getBlockByNumber", ["latest", false]), p = 792281625142643375935439n; await w.vaultDo("set", [p, p, BigInt(b.timestamp) + 60n]); };
  w.go = (more = {}) => { const road = w.start({ account: me, owner: USER }); return { road, fees: null, home: new Home({ road, log: (t) => w.said.push(t), ...more }) }; };
  w.prove = (yes) => w.hyper.as(USER, roadOf(USER, me), encodeFunctionData({ abi: parseAbi(["function setProven(bool)"]), args: [yes] }));
  await w.go().road.build(w.hyper.client()); await w.prove(true); w.hyper.sent = 0; w.said = [];
  await w.core(0); await w.own(w.elysium, "setFeeBox", [w.box]); return w;
}
const run = (name, fn) => test(name, { skip: ready ? false : "needs Foundry and contracts/lib/forge-std" }, async () => { const w = await setup(); try { await fn(w); } finally { w.end(); } });

test("home.json is what HomeAccount.sol compiles to", { skip: !ready }, () => { assert.equal(JSON.parse(readFileSync(new URL("../home.json", import.meta.url), "utf8")).creation, made("HomeAccount.sol", "HomeAccount").bytecode.object); });
run("the whole way: fees go in, profit comes home as shares, and the fees stay", async (w) => {
  const road = roadOf(USER, w.me), all = w.go(); await w.elysium.mint(road, usd(20)); await carry(all); await w.confirm(); await carry(all);
  assert.equal(await w.hyper.call("0x0B80659a4076E9E93C7DbE0f10675A16a3e5C206", "credited", [w.me]), usd(20)); await w.core(20); const n = w.hyper.sent; await carry(all); assert.equal(w.hyper.sent, n, "fees are no profit");
  await w.core(-21, { size: 1, cost: 41, mark: 55 }); await carry(all); assert.equal(w.hyper.sent, n, "a gain on paper is no profit");
  await w.core(24.5); await carry(all); assert.equal(w.hyper.sent, n + 1); await carry(all); assert.equal(w.hyper.sent, n + 1, "not asked for twice"); assert.equal(await w.obey(), usd(4.5));
  await carry(all); assert.equal(await w.hyper.call(HY, "balanceOf", [w.me]), 0n); await w.bridge(); await w.fresh(); const before = await w.shares(); await carry(all);
  assert.equal(await w.shares() - before, 45n * 10n ** 17n); assert.equal(await w.elysium.call(EL, "balanceOf", [w.me]), 0n); assert.equal(w.cash, 20);
  const s = [w.hyper.sent, w.elysium.sent]; await carry(all); await carry(w.go()); assert.deepEqual([w.hyper.sent, w.elysium.sent], s, "nothing more to do");
  const text = homeText(await all.home.look()); assert.match(text, /\$4\.50 so far, \$4\.50 of it became vault shares/); assert.match(text, /none \(\$0\.00/);
});
for (const place of ["pulled", "sent-home", "invested"]) run(`crash at "${place}": a new start brings the same money home once`, async (w) => {
  await w.elysium.mint(roadOf(USER, w.me), usd(9)); await carry(w.go()); await w.confirm(); await carry(w.go()); await w.core(12); await w.fresh(); let landed = false, over = false;
  for (let i = 0, armed = true; i < 8; i++) {
    try { await carry(w.go({ hook: (n) => { if (armed && n === place) { armed = false; throw new Crash(n); } } })); } catch (e) { assert.ok(e.crash, e.message); }
    if (!landed) { await w.obey(); landed = true; } else if (!over && w.said.concat(await w.hyper.call(HY, "balanceOf", [w.me]) === 0n ? "gone" : "").includes("gone")) { await w.bridge(); await w.fresh(); over = true; }
  }
  assert.equal(await w.shares(), 3n * 10n ** 18n); assert.equal(await w.asked(), 1n, "asked HyperCore for it once"); assert.equal(await w.elysium.call(EL, "balanceOf", [w.me]), 0n);
});
run("the vault is closed, its price is old, or it takes only a part: the profit waits and says why", async (w) => {
  const { road, home } = w.go(); await road.elysium.check(); await w.elysium.mint(w.me, usd(4)); await w.vaultDo("set", [792281625142643375935439n, 792281625142643375935439n, 1n]); await home.step(); assert.match(home.note, /\$4\.00 of profit waits before the vault: the vault's price is old/); assert.equal(w.elysium.sent, 0);
  await w.fresh(); await w.vaultDo("setMost", [usd(1.5)]); await home.step(); assert.equal(await w.shares(), 10n ** 18n); for (let i = 0; i < 6; i++) await home.step(); assert.ok(await w.elysium.call(EL, "balanceOf", [w.me]) < usd(0.5));
});
run("stopped by the owner, on either chain; and trouble on the way home does not hold up fees", async (w) => {
  const all = w.go(); await w.own(w.hyper, "stop", [true]); await w.elysium.mint(roadOf(USER, w.me), usd(9)); await carry(all); await w.confirm(); await carry(all); await w.core(15); const n = w.hyper.sent; await carry(all); assert.equal(w.hyper.sent, n);
  await w.own(w.hyper, "stop", [false]); await w.own(w.elysium, "stop", [true]); await w.elysium.mint(w.me, usd(4)); await carry(all); assert.match(all.home.note, /stopped the way home on Elysium/); assert.equal(w.hyper.sent, n + 1); assert.match(homeText(await all.home.look()), /Stopped by you   on Elysium/);
  all.home.step = async () => { throw new Error("no gas"); }; await w.elysium.mint(roadOf(USER, w.me), usd(8)); const e = w.elysium.sent; await assert.rejects(carry(all), /no gas/); assert.equal(w.elysium.sent, e + 1);
});
run("Circle's deposits are not proven to reach the home account: fees stay on the road, and the owner gets them out", async (w) => {
  const road = roadOf(USER, w.me), all = w.go(), exit = (c, token) => c.as(USER, road, encodeFunctionData({ abi: parseAbi(["function exit(address,address)"]), args: [token, USER] })); await w.prove(false); await w.elysium.mint(road, usd(9)); await w.hyper.mint(road, usd(7)); await carry(all); await carry(all);
  assert.deepEqual([w.elysium.sent, w.hyper.sent], [1, 0]); /* one: the road itself */ assert.equal(w.said.filter((t) => /have not confirmed yet/.test(t)).length, 1); await exit(w.elysium, EL); await exit(w.hyper, HY); assert.equal(await w.elysium.call(EL, "balanceOf", [USER]), usd(9)); assert.equal(await w.hyper.call(HY, "balanceOf", [USER]), usd(7));
});
run("somebody else's home account, or one that is on one chain only: no fees are sent to it", async (w) => {
  const other = `0xcd${"0".repeat(37)}2`; await assert.rejects(w.start({ account: w.me, owner: other }).ready(), /belongs to somebody else/); await w.start({ account: w.me, owner: USER }).ready();
  await w.hyper.rpc("anvil_setCode", [w.me, "0x"]); await assert.rejects(w.start({ account: w.me, owner: USER }).ready(), /not there on HyperEVM yet/);
});
