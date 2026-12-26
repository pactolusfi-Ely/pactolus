// The road between two pretend chains (anvil) with the REAL FeeRoad on both. The bridge, Circle and HyperCore are mocks (contracts/test).
import test from "node:test"; import assert from "node:assert/strict";
import { createServer } from "node:http"; import { spawn } from "node:child_process"; import { readFileSync } from "node:fs"; import { homedir } from "node:os";
import { encodeAbiParameters, encodeFunctionData, keccak256, padHex, parseAbi, parseAbiParameters, toFunctionSelector, toHex } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { ready } from "./chain.js"; import { Crash } from "./fake.js";
import { Chain, HYPER_RPC, Road, roadOf } from "../road.js"; import { RPC } from "../elysium.js"; import { main } from "../cli.js";

const USER = "0xab2f0e0000000000000000000000000000000001", dir = new URL("../contracts/out/", import.meta.url), env = { ...process.env, PATH: `${process.env.PATH}:${homedir()}/.foundry/bin` };
const made = (file, name) => JSON.parse(readFileSync(new URL(`${file}/${name}.json`, dir), "utf8"));
const at = (n) => padHex(toHex(n), { size: 20 }), EL = "0x7D29d8047B905000459c0E80c34a26CeedcB47b2", HY = "0x2B3370eE501B4a559b57D449569354196457D8Ab", CIRCLE = "0x0B80659a4076E9E93C7DbE0f10675A16a3e5C206", ROLLUP = "0xebf08e34941fd93a0fc1cd89dbbf7447267039df", OUTBOX = "0x87391D602aaffB3Fe8051EcCDb75d6EEe8C31060";
const ERC = parseAbi(["function mint(address,uint256)", "function balanceOf(address) view returns (uint256)", "function credited(address) view returns (uint256)", "function sent() view returns (uint256)"]);
const B32 = `0x${"11".repeat(32)}`, root = (n) => keccak256(encodeAbiParameters(parseAbiParameters("uint256"), [n]));

async function chain(id, code, bot, special = async () => undefined) {
  const node = spawn("anvil", ["--port", "0", "--chain-id", String(id), "--accounts", "1"], { env }); let n = 0;
  const port = await new Promise((ok, no) => { let t = ""; node.stdout.on("data", (d) => { t += d; const m = /Listening on 127\.0\.0\.1:(\d+)/.exec(t); if (m) ok(m[1]); }); node.once("error", no); node.once("exit", () => no(new Error("anvil stopped"))); });
  const raw = async (method, params) => (await fetch(`http://127.0.0.1:${port}`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: ++n, method, params }) })).json();
  const c = { fault: null, sent: 0, raw, rpc: async (m, p = []) => { const a = await raw(m, p); if (a.error) throw new Error(a.error.message); return a.result; } };
  const server = createServer(async (q, r) => {
    let t = ""; for await (const x of q) t += x; const { id: i, method, params } = JSON.parse(t);
    const own = await special(method, params, c); let a = own === undefined ? null : { result: own };
    if (method === "eth_sendRawTransaction") {
      const f = c.fault; c.fault = null; c.sent += 1;
      if (f === "lost") return q.socket.destroy();                                        // never reached the network
      a = await raw(method, params); if (f === "no-answer") return q.socket.destroy();     // reached it, but we do not hear
    }
    if (c.busy > 0) { c.busy -= 1; a = { error: { code: -32005, message: "rate limited" } }; }
    r.end(JSON.stringify({ jsonrpc: "2.0", id: i, ...(a ?? await raw(method, params)), ...(a ? {} : { id: i }) }));
  });
  await new Promise((ok) => server.listen(0, "127.0.0.1", ok));
  for (const [where, file, name] of code) await c.rpc("anvil_setCode", [where, made(file, name).deployedBytecode.object]);
  await c.rpc("anvil_setBalance", [bot.address, toHex(10n ** 18n)]); const [rich] = await c.rpc("eth_accounts");
  c.call = async (to, functionName, args = []) => BigInt(await c.rpc("eth_call", [{ to, data: encodeFunctionData({ abi: ERC, functionName, args }) }, "latest"]));
  c.mint = (to, amount) => c.rpc("eth_sendTransaction", [{ from: rich, to: id === 998 ? HY : EL, data: encodeFunctionData({ abi: ERC, functionName: "mint", args: [to, amount] }) }]);
  c.exists = (yes) => c.rpc("anvil_setStorageAt", [at(0x810), keccak256(encodeAbiParameters(parseAbiParameters("address, uint256"), [USER, 0n])), padHex(yes ? "0x1" : "0x0", { size: 32 })]);
  c.client = (key = bot) => new Chain({ rpc: `http://127.0.0.1:${server.address().port}`, id, bot: key, local: true, sleep: async () => {}, timeoutMs: 3_000 });
  c.end = () => { server.closeAllConnections(); server.close(); node.removeAllListeners("exit"); node.kill(); };
  return c;
}
async function world() {
  const bot = privateKeyToAccount(generatePrivateKey()), w = { confirmed: 0n, role: "user", road: roadOf(USER) };
  const T = "FeeRoad.t.sol", M = "RoadMocks.sol";
  [w.elysium, w.hyper] = await Promise.all([
    chain(99801, [[EL, T, "Token"], ["0x89659883a9d980925733B0A698F117AAb65ac718", M, "BridgeRouter"], [at(100), M, "ArbSys"], [at(200), M, "Node"]], bot,
      async (method, [hash] = []) => (method === "eth_getBlockByHash" && hash === B32 ? { sendCount: toHex(w.confirmed), sendRoot: w.lie ? B32 : root(w.confirmed) } : undefined)),
    chain(998, [[HY, T, "Token"], [CIRCLE, T, "Circle"], [at(0x810), T, "Exists"], [OUTBOX, M, "Outbox"]], bot, async (method, [q] = []) => {
      if (method === "eth_call" && q.to.toLowerCase() === ROLLUP) return q.data.startsWith(toFunctionSelector("latestConfirmed()")) ? B32 : encodeAbiParameters(parseAbiParameters("uint64, uint64, uint64, bool, uint8, bytes32"), [0n, 0n, 5n, true, 2, B32]);
      if (method !== "eth_getLogs" || q.address.toLowerCase() !== ROLLUP) return undefined;
      const state = (b, r) => ({ globalState: { hashes: [b, r], numbers: [1n, 0n] }, machine: 1, history: B32 }), S = "((bytes32[2] hashes, uint64[2] numbers) globalState, uint8 machine, bytes32 history)";
      return [{ topics: q.topics, data: encodeAbiParameters(parseAbiParameters(`((bytes32, bytes32, (bytes32, uint256, address, uint64, uint64)), ${S}, ${S}), bytes32, uint256, bytes32, uint256, address, uint64`), [[[B32, B32, [B32, 1n, USER, 10n, 1n]], state(B32, B32), state(B32, root(w.confirmed))], B32, 1n, B32, 1n, USER, 10n]) }];
    }),
  ]);
  await w.hyper.exists(true);
  w.said = []; w.start = (more = {}) => new Road({ elysium: w.elysium.client(), hyper: w.hyper.client(), api: { info: async () => ({ role: w.role }) }, account: USER, log: (t) => w.said.push(t), ...more });
  w.confirm = async () => { w.confirmed = await w.elysium.call(at(100), "sent"); };
  /** Every cent is in exactly one place. */
  w.sum = async () => { const r = await w.start().look(); return r.onElysium + r.waiting.reduce((n, t) => n + t.amount, 0n) + r.onHyperEvm + (await w.credited()); };
  w.credited = () => w.hyper.call(CIRCLE, "credited", [USER]); w.end = () => { w.elysium.end(); w.hyper.end(); };
  return w;
}
const run = (name, fn) => test(name, { skip: ready ? false : "needs Foundry and contracts/lib/forge-std" }, async () => { const w = await world(); try { await fn(w); } finally { w.end(); } });
const usd = (n) => BigInt(Math.round(n * 1e6));

test("road.json is what FeeRoad.sol compiles to", { skip: !ready }, () => {
  assert.equal(JSON.parse(readFileSync(new URL("../road.json", import.meta.url), "utf8")).creation, made("FeeRoad.sol", "FeeRoad").bytecode.object);
});
test("only the two testnets", () => {
  for (const [id, rpc] of [[99801, "https://rpc.elysium.kinetiq.xyz"], [998, "https://rpc.hyperliquid.xyz/evm"], [99801, HYPER_RPC], [998, RPC], [999, "https://rpc.hyperliquid.xyz/evm"], [998, "http://127.0.0.1:1"]]) assert.throws(() => new Chain({ id, rpc }), /only works with the two testnets/);
  assert.notEqual(roadOf(USER), roadOf("0x0000000000000000000000000000000000000001"));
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
run("a gift on HyperEVM hides no trip, a busy network is asked again, chains that disagree stop it", async (w) => {
  await w.elysium.mint(w.road, usd(9)); await w.start().step(); await w.hyper.mint(w.road, usd(20)); w.hyper.busy = 2; const r = await w.start().step(); assert.equal(r.waiting.length, 1); assert.equal(await w.credited(), usd(20));
  await w.confirm(); w.lie = true; await assert.rejects(w.start().step(), /do not agree/); assert.equal((await w.credited()), usd(20)); w.lie = false; await w.start().step(); assert.equal(await w.credited(), usd(29));
  await assert.rejects(w.start({ elysium: w.elysium.client(null) }).elysium.send(w.road, "0x"), /No bot key/);
});
test("command line: the road needs --elysium", async () => { await assert.rejects(main(["move"], { out: () => {} }), /add --elysium/); });
