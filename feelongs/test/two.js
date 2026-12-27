// Two pretend chains (anvil) with the REAL FeeRoad, and the REAL FeeBox where a test asks for it. The vault, its pool, the bridge, Circle
// and HyperCore are mocks (contracts/test).
import { createServer } from "node:http"; import { spawn } from "node:child_process"; import { readFileSync } from "node:fs"; import { homedir } from "node:os";
import { encodeAbiParameters, encodeDeployData, encodeFunctionData, keccak256, padHex, parseAbi, parseAbiParameters, toFunctionSelector, toHex } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { Chain, Road, roadOf } from "../road.js"; import { Fees } from "../fees.js"; import { wire } from "../rules.js";

export const USER = "0xab2f0e0000000000000000000000000000000001", dir = new URL("../contracts/out/", import.meta.url), env = { ...process.env, PATH: `${process.env.PATH}:${homedir()}/.foundry/bin` };
export const made = (file, name) => JSON.parse(readFileSync(new URL(`${file}/${name}.json`, dir), "utf8"));
export const at = (n) => padHex(toHex(n), { size: 20 }), EL = "0x7D29d8047B905000459c0E80c34a26CeedcB47b2", HY = "0x2B3370eE501B4a559b57D449569354196457D8Ab", CIRCLE = "0x0B80659a4076E9E93C7DbE0f10675A16a3e5C206", ROLLUP = "0xebf08e34941fd93a0fc1cd89dbbf7447267039df", OUTBOX = "0x87391D602aaffB3Fe8051EcCDb75d6EEe8C31060";
const ERC = parseAbi(["function mint(address,uint256)", "function balanceOf(address) view returns (uint256)", "function credited(address) view returns (uint256)", "function sent() view returns (uint256)", "function tripCount() view returns (uint256)"]);
const B32 = `0x${"11".repeat(32)}`, root = (n) => keccak256(encodeAbiParameters(parseAbiParameters("uint256"), [n]));

export async function chain(id, code, bot, special = async () => undefined, more = []) {
  const node = spawn("anvil", ["--port", "0", "--chain-id", String(id), "--accounts", "1", ...more], { env }); let n = 0;
  const port = await new Promise((ok, no) => { let t = ""; node.stdout.on("data", (d) => { t += d; const m = /Listening on 127\.0\.0\.1:(\d+)/.exec(t); if (m) ok(m[1]); }); node.once("error", no); node.once("exit", () => no(new Error("anvil stopped"))); });
  const raw = async (method, params) => (await fetch(`http://127.0.0.1:${port}`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: ++n, method, params }) })).json();
  const c = { fault: null, sent: 0, raw, rpc: async (m, p = []) => { const a = await raw(m, p); if (a.error) throw new Error(a.error.message); return a.result; } };
  const handle = async (q, r) => {
    let t = ""; for await (const x of q) t += x; const { id: i, method, params } = JSON.parse(t);
    let own; try { own = await special(method, params, c); } catch { return q.socket.destroy(); } let a = own === undefined ? null : { result: own };
    if (method === "eth_sendRawTransaction") {
      const f = c.fault; c.fault = null; c.sent += 1;
      if (f === "lost") return q.socket.destroy();                                        // never reached the network
      a = await raw(method, params); if (f === "no-answer") return q.socket.destroy();     // reached it, but we do not hear
    }
    if (c.busy > 0) { c.busy -= 1; a = { error: { code: -32005, message: "rate limited" } }; }
    r.end(JSON.stringify({ jsonrpc: "2.0", ...(a ?? await raw(method, params)), id: i }));
  };
  // a question that was held back until after the end finds no chain any more: that is no error of the test
  const server = createServer((q, r) => handle(q, r).catch((e) => { if (!c.ended) throw e; q.socket.destroy(); }));
  await new Promise((ok) => server.listen(0, "127.0.0.1", ok));
  for (const [where, file, name] of code) await c.rpc("anvil_setCode", [where, made(file, name).deployedBytecode.object]);
  await c.rpc("anvil_setBalance", [bot.address, toHex(10n ** 18n)]); const [rich] = await c.rpc("eth_accounts");
  c.call = async (to, functionName, args = []) => BigInt(await c.rpc("eth_call", [{ to, data: encodeFunctionData({ abi: ERC, functionName, args }) }, "latest"]));
  c.mint = (to, amount) => c.rpc("eth_sendTransaction", [{ from: rich, to: id === 998 ? HY : EL, data: encodeFunctionData({ abi: ERC, functionName: "mint", args: [to, amount] }) }]);
  c.exists = (yes, who = USER) => c.rpc("anvil_setStorageAt", [at(0x810), keccak256(encodeAbiParameters(parseAbiParameters("address, uint256"), [who, 0n])), padHex(yes ? "0x1" : "0x0", { size: 32 })]);
  /** A transaction of anybody: their own wallet. */
  c.as = async (from, to, data, value = 0n) => {
    await c.rpc("anvil_impersonateAccount", [from]); await c.rpc("anvil_setBalance", [from, toHex(10n ** 24n)]);
    const h = await c.rpc("eth_sendTransaction", [{ from, to, data, value: toHex(value), gas: toHex(12_000_000) }]); let r = null;
    for (let i = 0; !r && i < 200; i++) { r = await c.rpc("eth_getTransactionReceipt", [h]); if (!r) await new Promise((ok) => setTimeout(ok, 10)); }
    if (r.status !== "0x1") throw new Error("the transaction failed"); return r;
  };
  c.deploy = async (file, name, args = [], value = 0n) => { const { abi, bytecode } = made(file, name); return (await c.as(rich, undefined, encodeDeployData({ abi, bytecode: bytecode.object, args }), value)).contractAddress; };
  c.client = (key = bot) => new Chain({ rpc: `http://127.0.0.1:${server.address().port}`, id, bot: key, local: true, sleep: async () => {}, timeoutMs: 3_000 });
  c.end = () => { c.ended = true; server.closeAllConnections(); server.close(); node.removeAllListeners("exit"); node.kill(); };
  return c;
}
export async function world() {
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
  w.said = []; w.bot = bot; /** Hyperliquid's record shows every push of this road, unless w.lost. */
  const record = async (road) => { const n = w.lost || !(await w.hyper.client().there(road.address)) ? 0 : Number(await road.hyper.read(road.address, "tripCount")), out = []; for (let i = 0; i < n; i++) { const [amount, time] = await road.hyper.read(road.address, "trips", [BigInt(i)]); out.push({ time: Number(time) * 1000, hash: `t${i}`, delta: { type: "send", user: CIRCLE, destination: road.account, destinationDex: "", token: "USDC", amount: wire(amount, 6) } }); } return out; };
  w.start = (more = {}) => { const road = new Road({ elysium: w.elysium.client(), hyper: w.hyper.client(), api: { info: async (q) => (q.type === "userRole" ? { role: w.role } : record(road)) }, account: USER, log: (t) => w.said.push(t), ...more }); return road; };
  w.confirm = async () => { w.confirmed = await w.elysium.call(at(100), "sent"); };
  /** Every cent is in exactly one place. */
  w.sum = async () => { const r = await w.start().look(); return r.onElysium + r.waiting.reduce((n, t) => n + t.amount, 0n) + r.onHyperEvm + (await w.credited()); };
  /** A mock vault, and a real fee box for `who` with a thousand shares in it. 1 HYPE = $100, a share = $1. */
  w.vaults = async (...users) => {
    const V = made("FeeBox.t.sol", "MockVault").abi, B = made("FeeBox.sol", "FeeBox").abi, vault = await w.elysium.deploy("FeeBox.t.sol", "MockVault", [await w.elysium.deploy("FeeBox.t.sol", "MockPool")], 10n ** 21n), boxes = [];
    for (const u of users) {
      const box = await w.elysium.deploy("FeeBox.sol", "FeeBox", [u, vault, bot.address, u]); boxes.push(box);
      await w.elysium.as(bot.address, vault, encodeFunctionData({ abi: V, functionName: "mint", args: [u, 10n ** 21n] })); await w.elysium.as(u, box, encodeFunctionData({ abi: B, functionName: "park", args: [10n ** 21n] }));
    }
    /** Every share earns: dollars of USDC per thousand shares. */
    w.earn = (dollars) => w.elysium.as(bot.address, vault, encodeFunctionData({ abi: V, functionName: "earn", args: [0n, (BigInt(Math.round(dollars * 1e6)) * 10n ** 36n) / 10n ** 21n] }));
    w.shares = (box) => w.elysium.call(vault, "balanceOf", [box]); w.vault = vault; w.vaultDo = (functionName, args) => w.elysium.as(bot.address, vault, encodeFunctionData({ abi: V, functionName, args }));
    w.boxDo = (u, box, functionName, args) => w.elysium.as(u, box, encodeFunctionData({ abi: B, functionName, args })); w.boxes = boxes; return boxes;
  };
  w.fees = (road, box, more = {}) => new Fees({ road, box, log: (t) => w.said.push(t), ...more });
  w.credited = () => w.hyper.call(CIRCLE, "credited", [USER]); w.end = () => { w.elysium.end(); w.hyper.end(); };
  return w;
}
