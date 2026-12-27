// The road between two pretend chains (anvil) with the REAL FeeRoad on both. The bridge, Circle and HyperCore are mocks (contracts/test).
import test from "node:test"; import assert from "node:assert/strict";
import { readFileSync } from "node:fs"; import { encodeFunctionData, parseAbi, toFunctionSelector, toHex } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { ready } from "./chain.js"; import { Crash } from "./fake.js";
import { Chain, HYPER_RPC, creationOf, roadOf } from "../road.js"; import { USER, at, made, world } from "./two.js"; import { RPC } from "../elysium.js"; import { main } from "../cli.js";

const run = (name, fn) => test(name, { skip: ready ? false : "needs Foundry and contracts/lib/forge-std" }, async () => { const w = await world(); try { await fn(w); } finally { w.end(); } });
const usd = (n) => BigInt(Math.round(n * 1e6));

test("road.json is what FeeRoad.sol compiles to", { skip: !ready }, () => {
  assert.equal(JSON.parse(readFileSync(new URL("../road.json", import.meta.url), "utf8")).creation, made("FeeRoad.sol", "FeeRoad").bytecode.object);
});
test("the first road, without a safety exit, is not used any more", () => {
  const me = "0x22310fA58B512Acaa8Bf18caF4ca84F57aFaD77f"; assert.notEqual(roadOf(me).toLowerCase(), "0xa1ebb4e932e28af4029c93f362106afad8fd6b64");
  for (const f of ["exit(address,address)", "stop(bool)", "trips(uint256)"]) assert.ok(creationOf(me).includes(toFunctionSelector(f).slice(2)), f);
});
test("only the two testnets", () => {
  for (const [id, rpc] of [[99801, "https://rpc.elysium.kinetiq.xyz"], [998, "https://rpc.hyperliquid.xyz/evm"], [99801, HYPER_RPC], [998, RPC], [999, "https://rpc.hyperliquid.xyz/evm"], [998, "http://127.0.0.1:1"]]) assert.throws(() => new Chain({ id, rpc }), /only works with the two testnets/);
  assert.notEqual(roadOf(USER), roadOf("0x0000000000000000000000000000000000000001")); assert.notEqual(roadOf(USER), roadOf(USER, "0x0000000000000000000000000000000000000001"));
});
run("the whole way: leaves, waits, is claimed and credited, and later trips too", async (w) => {
  const road = w.start(); let r = await road.look(); assert.equal(r.here, false);
  await w.elysium.mint(w.road, usd(4.99)); await road.step(); assert.equal(w.elysium.sent, 0);
  await w.elysium.mint(w.road, usd(7.01)); r = await road.step(); assert.equal(r.onElysium, 0n); assert.deepEqual(r.waiting.map((t) => [t.amount, t.ready]), [[usd(12), false]]);
  r = await road.step(); assert.equal(w.hyper.sent, 0, "not confirmed yet"); await w.elysium.mint(w.road, usd(6)); await road.step(); await w.confirm();
  r = await road.step(); assert.equal(await w.credited(), usd(18)); assert.equal(r.delivered, usd(18)); assert.equal(r.waiting.length, 0);
  const sent = w.elysium.sent + w.hyper.sent; await road.step(); await w.start().step(); assert.equal(w.elysium.sent + w.hyper.sent, sent, "nothing more to do");
});
for (const place of ["built", "left", "claimed", "delivered"]) run(`crash at "${place}": a new start brings the same money over once`, async (w) => {
  await w.elysium.mint(w.road, usd(9)); let armed = true; const hook = (n) => { if (armed && n === place) { armed = false; throw new Crash(n); } }, one = w.start({ hook });
  await assert.rejects(async () => { for (let i = 0; i < 4; i++) { await one.step(); await w.confirm(); } }, Crash);
  assert.equal(await w.sum(), usd(9)); await w.confirm(); for (let i = 0; i < 4; i++) { await w.start().step(); await w.confirm(); }
  assert.equal(await w.credited(), usd(9)); assert.equal(await w.sum(), usd(9)); assert.equal(await w.elysium.call(at(100), "sent"), 1n);
});
for (const fault of ["no-answer", "lost"]) run(`${fault} at every single transaction: once, and all of it`, async (w) => {
  await w.elysium.mint(w.road, usd(9)); let failed = 0;
  for (let i = 0; i < 14; i++) { for (const c of [w.elysium, w.hyper]) c.fault = i % 2 ? null : fault; await w.start().step().catch(() => { failed += 1; }); await w.confirm(); assert.equal(await w.sum(), usd(9)); }
  assert.ok(failed >= 2); assert.equal(await w.credited(), usd(9)); assert.equal(await w.elysium.call(at(100), "sent"), 1n);
});
run("two bots at once, and a stranger who pushes and claims first: still once", async (w) => {
  await w.elysium.mint(w.road, usd(9)); await Promise.allSettled([w.start().step(), w.start().step()]); await w.start().step(); assert.equal(await w.elysium.call(at(100), "sent"), 1n); await w.confirm();
  const thief = privateKeyToAccount(generatePrivateKey()); await w.hyper.rpc("anvil_setBalance", [thief.address, toHex(10n ** 18n)]);
  const other = w.start({ hyper: w.hyper.client(thief) }), [t] = await other.open(); await other.claim(t, await other.confirmed());
  await assert.rejects(other.claim(t, await other.confirmed()), /ALREADY_SPENT/); await w.start().step(); assert.equal(await w.credited(), usd(9));
});
run("no account on Hyperliquid yet: nothing leaves, and what is already there waits", async (w) => {
  w.role = "missing"; await w.elysium.mint(w.road, usd(9)); await assert.rejects(w.start().step(), /does not exist/); assert.equal(w.elysium.sent, 0);
  w.role = "user"; await w.hyper.exists(false); await w.start().step(); await w.confirm(); await assert.rejects(w.start().step(), /account does not exist yet/); assert.equal(await w.sum(), usd(9)); assert.equal(await w.credited(), 0n);
  await w.hyper.exists(true); await w.start().step(); assert.equal(await w.credited(), usd(9));
});
run("a deposit that never shows up on Hyperliquid: nothing follows it, the owner is told once, and it goes on when the credit is there", async (w) => {
  await w.hyper.mint(w.road, usd(6)); await w.start().step(); assert.equal(await w.credited(), usd(6)); w.lost = true; await w.hyper.mint(w.road, usd(7));
  const road = w.start(), now = Date.now; let r = await road.step(); assert.equal(r.onHyperEvm, usd(7)); assert.equal(w.said.filter((t) => /nothing more is handed over/.test(t)).length, 0);
  try { Date.now = () => now() + 86_400_000; await road.step(); await road.step(); } finally { Date.now = now; } assert.equal(w.said.filter((t) => /\$6\.00 was handed over .* not on your Hyperliquid account/.test(t)).length, 1); assert.equal(await w.credited(), usd(6));
  w.lost = false; r = await w.start().step(); assert.equal(r.onHyperEvm, 0n); assert.equal(await w.credited(), usd(13));
});
run("a gift on HyperEVM hides no trip, a busy network is asked again, chains that disagree stop it", async (w) => {
  await w.elysium.mint(w.road, usd(9)); await w.start().step(); await w.hyper.mint(w.road, usd(20)); w.hyper.busy = 2; const r = await w.start().step(); assert.equal(r.waiting.length, 1); assert.equal(await w.credited(), usd(20));
  await w.confirm(); w.lie = true; await assert.rejects(w.start().step(), /do not agree/); assert.equal((await w.credited()), usd(20)); w.lie = false; await w.start().step(); assert.equal(await w.credited(), usd(29));
  await assert.rejects(w.start({ elysium: w.elysium.client(null) }).elysium.send(w.road, "0x"), /No bot key/);
});
const own = parseAbi(["function exit(address token, address to) returns (uint256)", "function stop(bool yes)"]), call = (functionName, args) => encodeFunctionData({ abi: own, functionName, args });
const EL = "0x7D29d8047B905000459c0E80c34a26CeedcB47b2", HY = "0x2B3370eE501B4a559b57D449569354196457D8Ab";
run("the safety exit on both chains: the owner's wallet, not the bot. A trip on its way comes to the road and can leave there", async (w) => {
  await w.elysium.mint(w.road, usd(9)); await w.start().step(); await w.elysium.mint(w.road, usd(2)); await w.confirm();
  await assert.rejects(w.elysium.as(w.bot.address, w.road, call("exit", [EL, w.bot.address])), /failed|revert/); await w.elysium.as(USER, w.road, call("exit", [EL, USER])); assert.equal(await w.elysium.call(EL, "balanceOf", [USER]), usd(2));
  await w.hyper.exists(false); await assert.rejects(w.start().step(), /does not exist yet/); await assert.rejects(w.hyper.as(w.bot.address, w.road, call("exit", [HY, USER])), /failed|revert/);
  const other = at(0x1234); await w.hyper.as(USER, w.road, call("exit", [HY, other])); assert.equal(await w.hyper.call(HY, "balanceOf", [other]), usd(9)); assert.equal(await w.hyper.call(w.road, "tripCount"), 0n); await w.start().step(); assert.equal(await w.credited(), 0n);
});
run("stopped by the owner: the bot leaves the money there, says so, and goes on when it is let go", async (w) => {
  await w.elysium.mint(w.road, usd(9)); await w.start().step(); await w.elysium.as(USER, w.road, call("stop", [true])); await w.elysium.mint(w.road, usd(8)); await w.confirm();
  let r = await w.start().step(); assert.deepEqual(r.stopped, ["Elysium"]); assert.equal(await w.credited(), usd(9)); assert.equal(r.onElysium, usd(8)); assert.ok(w.said.some((t) => /You stopped the road on Elysium/.test(t)));
  await w.elysium.as(USER, w.road, call("stop", [false])); r = await w.start().step(); assert.equal(r.onElysium, 0n);
});
run("an owner that is a contract gets no road; a wallet with borrowed code does", async (w) => {
  await w.elysium.mint(w.road, usd(9)); await w.hyper.rpc("anvil_setCode", [USER, "0x6000"]); await assert.rejects(w.start().step(), /Your wallet is a contract/); assert.equal(w.elysium.sent, 0);
  await w.hyper.rpc("anvil_setCode", [USER, `0xef0100${"12".repeat(20)}`]); await w.start().step(); assert.equal(w.elysium.sent, 2);
});
test("command line: the road needs --elysium", async () => { await assert.rejects(main(["move"], { out: () => {} }), /add --elysium/); });
