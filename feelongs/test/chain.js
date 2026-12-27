// A pretend Elysium on this machine: anvil runs the REAL box, the system contracts are mocks (contracts/test/Mocks.sol), and what the
// box sends is handed to the fake exchange of fake.js. In front of anvil sits a small server that can misbehave on order.
import { createServer } from "node:http";
import { spawn, spawnSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { fileURLToPath } from "node:url";
import { decodeAbiParameters, decodeEventLog, encodeAbiParameters, encodeDeployData, encodeFunctionData, numberToHex, padHex, parseAbi, parseAbiParameters, parseTransaction, toHex } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { Client } from "../exchange.js";
import { ElysiumClient } from "../elysium.js";
import { e8, usd, wire } from "../rules.js";
import { USER, world } from "./fake.js";

const env = { ...process.env, PATH: `${process.env.PATH}:${homedir()}/.foundry/bin` }, dir = fileURLToPath(new URL("../contracts/", import.meta.url));
export const ready = existsSync(`${dir}lib/forge-std`) && spawnSync("forge", ["build"], { cwd: dir, env }).status === 0 && spawnSync("anvil", ["--version"], { env }).status === 0;
const made = (file, name) => JSON.parse(readFileSync(`${dir}out/${file}/${name}.json`, "utf8"));
const at = (n) => padHex(numberToHex(n), { size: 20 }), LANE = at(0x3333), GAS = toHex(10n ** 20n), HEIGHT = 1_000_000_000n;
const SENT = parseAbi(["event Sent(address indexed from, bytes payload)"]), ORDER = parseAbiParameters("uint256, uint64, uint32, bool, uint64, uint64, bool, uint8, uint128"), LEV = parseAbiParameters("uint32, bool, uint32");
const DISPATCHER = "0xbe24c17bd7737129602484d028338d8ca3d6dc64";
/** Code that answers everything with the same bytes. */
const constant = (data) => { const n = (data.length - 2) / 2; return `0x60${n.toString(16).padStart(2, "0")}600a5f3960${n.toString(16).padStart(2, "0")}5ff3${data.slice(2)}`; };
/** Code that looks at the first word it is asked with: an address -> its answer, all of the same length. */
function table(rows) {
  const w2 = (n) => n.toString(16).padStart(4, "0"), size = (rows[0][1].length - 2) / 2, start = rows.length * 28 + 4; let head = "", jumps = "", data = "";
  rows.forEach(([a, d], i) => { head += `73${a.slice(2)}5f351461${w2(start + i * 14)}57`; jumps += `5b61${w2(size)}61${w2(start + rows.length * 14 + i * size)}5f3961${w2(size)}5ff3`; data += d.slice(2); });
  return `0x${head}5f5ffd00${jumps}${data}`;
}

/** short: the box is a ShortBox. prune: anvil keeps no old states, which fill the disk when many days are played through */
export async function elysium({ short = false, prune = false, ...o } = {}) {
  const w = await world(o), bot = privateKeyToAccount(generatePrivateKey()), agent = privateKeyToAccount(generatePrivateKey());
  let port; const node = spawn("anvil", ["--port", "0", "--chain-id", "99801", "--timestamp", String(w.t / 1000 - 200), "--accounts", "1", "--no-mining", ...(prune ? ["--prune-history"] : [])], { env });
  port = await new Promise((ok, no) => { let t = ""; node.stdout.on("data", (d) => { t += d; const m = /Listening on 127\.0\.0\.1:(\d+)/.exec(t); if (m) ok(m[1]); }); node.once("error", no); node.once("exit", () => no(new Error("anvil stopped"))); });
  let id = 0;
  const raw = async (method, params = []) => (await fetch(`http://127.0.0.1:${port}`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: ++id, method, params }) })).json();
  const rpc = async (method, params) => { const a = await raw(method, params); if (a.error) throw Object.assign(new Error(a.error.message), a.error); return a.result; };
  const set = new Map(), code = async (n, c) => { if (set.get(n) === c) return; await rpc("anvil_setCode", [at(n), c]); set.set(n, c); };
  await code(0x3333, made("Mocks.sol", "MockLane").deployedBytecode.object); await code(0x3335, made("Mocks.sol", "MockRegistry").deployedBytecode.object);

  /** HyperCore as Elysium sees it now. */
  async function sync() {
    const people = [...w.people], positions = people.map(([a, { paper }]) => { const l = paper.leverage("HYPE"), p = paper.s.pos.HYPE ?? {}; return [a, encodeAbiParameters(parseAbiParameters("int64, uint64, int64, uint32, bool"), [BigInt(paper.size("HYPE")) / 1_000_000n, p.cost ?? 0n, p.raw ?? 0n, l.value, l.type === "isolated"])]; });
    await code(0xe15, constant(encodeAbiParameters(parseAbiParameters("uint64, uint64"), [HEIGHT, BigInt(w.t)])));
    await code(0x806, constant(encodeAbiParameters(parseAbiParameters("uint64"), [e8(w.market.mark) / 10_000n])));
    await code(0x807, constant(encodeAbiParameters(parseAbiParameters("uint64"), [e8(w.market.oracle) / 10_000n])));
    await code(0x813, table(positions)); await code(0x803, table(people.map(([a]) => [a, encodeAbiParameters(parseAbiParameters("uint64"), [usd(w.withdrawable(a))])])));
  }
  w.core = { hide: 0, since: 0n, behind: 0n };                 // how Elysium's record of orders misbehaves
  function orderByCloid(data) {
    const [user, , cloid] = decodeAbiParameters(parseAbiParameters("address, uint32, uint128"), data), key = padHex(numberToHex(cloid), { size: 16 }), o = w.people.get(user.toLowerCase())?.paper.s.orders[key];
    const hidden = w.core.hide > 0 && w.core.hide--, state = !o || hidden ? 0 : o.status === "filled" ? 2 : o.status.endsWith("Rejected") ? 4 : 3;
    return encodeAbiParameters(parseAbiParameters("bool, (uint128, uint64, bool, uint64, uint64, uint8, bytes32, uint64, uint64, uint64), uint64, uint64"), [true, [cloid, 1n, true, 0n, 0n, state, padHex("0x0"), 0n, 0n, 0n], HEIGHT - w.core.behind, w.core.since]);
  }
  w.sent = [];
  /** Mines what waits, and lets the "enclave" carry it to the exchange, unless it is lost there. */
  async function mine() {
    const block = await rpc("eth_getBlockByNumber", ["latest", false]), next = Math.floor(w.t / 1000);
    if (next > Number(block.timestamp)) await rpc("evm_setNextBlockTimestamp", [next]);
    await sync(); await rpc("evm_mine");
    const last = await rpc("eth_blockNumber");
    for (const l of await rpc("eth_getLogs", [{ address: LANE, fromBlock: last, toBlock: last }])) {
      const { payload: p, from } = decodeEventLog({ abi: SENT, ...l }).args; if (w.sent.push(p) > 1_000) w.sent.shift();
      if (w.enclave === "lost") continue; if (w.enclave === "late") { w.kept = p; continue; }
      carry(p, w.accountOf.get(from.toLowerCase()));
    }
  }
  w.accountOf = new Map();                                       // box -> the account it is linked to
  function carry(p, user = USER) {
    const { paper } = w.people.get(user) ?? {}; if (!paper) return;
    const body = `0x${p.slice(10)}`, kind = p.slice(0, 10);
    if (kind === "0x01010001") { const [asset, isCross, leverage] = decodeAbiParameters(LEV, body); w.acts.push(kind); return paper.act({ type: "updateLeverage", asset, isCross, leverage }, w.view()); }
    if (kind === "0x01010002") {
      const [asset, long, add, amount] = decodeAbiParameters(parseAbiParameters("uint32, bool, bool, uint64"), body); w.acts.push(kind);
      if (asset === 1 && long && add && amount <= usd(w.withdrawable(user))) { paper.s.pos.HYPE.raw += amount; w.added = (w.added ?? 0n) + amount; } return;
    }
    if (kind !== "0x01010104") return;
    const [n, deadline, a, b, px, sz, r, tif, c] = decodeAbiParameters(ORDER, body);
    if (n !== 1n || tif !== 3 || deadline < BigInt(w.t)) return;   // expired
    w.orders += 1; w.acts.push(kind);
    w.ordered?.(user, padHex(numberToHex(c), { size: 16 }));
    return paper.act({ type: "order", orders: [{ a, b, p: wire(px), s: wire(sz), r, t: { limit: { tif: "Ioc" } }, c: padHex(numberToHex(c), { size: 16 }) }], grouping: "na" }, w.view());
  }
  w.carry = () => carry(w.kept);

  const server = createServer(async (req, res) => {
    let text = ""; for await (const c of req) text += c;
    const b = JSON.parse(text), answer = (result) => res.end(JSON.stringify({ jsonrpc: "2.0", id: b.id, result }));
    try {
      const odd = await w.odd?.(b, res, answer); if (odd) return;   // a test's own answer
      if (w.wrongChain && b.method === "eth_chainId") return answer("0x1");
      if (b.method === "eth_call" && b.params[0].to === at(0x8fb)) return answer(orderByCloid(b.params[0].data));
      if (["eth_call", "eth_estimateGas"].includes(b.method)) await sync();
      if (b.method !== "eth_sendRawTransaction") { const a = await raw(b.method, b.params); return res.end(JSON.stringify({ ...a, id: b.id })); }
      const f = w.txFault; w.txFault = null; w.txs = [...(w.txs ?? []), parseTransaction(b.params[0])];
      if (f === "lost") return req.socket.destroy();
      if (f === "429") return res.writeHead(429).end();
      if (f === "held") { w.held_ = b.params[0]; return req.socket.destroy(); }
      const a = await raw(b.method, b.params); if (f === "moved") w.price("60"); await mine();
      if (f === "no-answer") return req.socket.destroy(); if (f === "taken-429") return res.writeHead(429).end();
      res.end(JSON.stringify({ ...a, id: b.id }));
    } catch (e) { res.end(JSON.stringify({ jsonrpc: "2.0", id: b.id, error: { code: -1, message: String(e.message) } })); }
  });
  await new Promise((ok) => server.listen(0, "127.0.0.1", ok));

  const [owner] = await rpc("eth_accounts"), name = short ? "ShortBox" : "LongBox", { abi, bytecode } = made(`${name}.sol`, name);
  await rpc("anvil_setBalance", [bot.address, GAS]);
  const tx = async (t) => { const h = await rpc("eth_sendTransaction", [{ from: owner, gas: toHex(5_000_000), ...t }]); await mine(); const r = await rpc("eth_getTransactionReceipt", [h]); if (r.status !== "0x1") throw new Error("the transaction failed"); return r; };
  w.deploy = async (allowance = 1_000_000_000n) => (await tx({ data: encodeDeployData({ abi, bytecode: bytecode.object, args: [owner, USER, bot.address, 1, 2, w.table.max, allowance] }) })).contractAddress;
  w.t -= 100_000;                                                // the box and its questions are older than the test
  w.box = await w.deploy(); w.abi = abi; w.rpc = rpc; w.agentKey = agent;
  /** The owner's own wallet: it knows nothing of the bot. */
  w.owner = (functionName, args = [], value = 0n, to = w.box) => tx({ to, value: toHex(value), data: encodeFunctionData({ abi, functionName, args }) });
  /** Any transaction from any address, and what a contract of the tests is made of. */
  w.from = async (who, t) => { await rpc("anvil_impersonateAccount", [who]); await rpc("anvil_setBalance", [who, GAS]); return tx({ from: who, ...t }); };
  const of = (side) => made(`${side}Box.sol`, `${side}Box`), both = { long: of("Long"), short: of("Short") };
  w.boxData = (args, side = short ? "short" : "long") => encodeDeployData({ abi, bytecode: both[side].bytecode.object, args }); w.elysiumUrl = `http://127.0.0.1:${server.address().port}`;
  w.view = () => w.marketNow();
  w.mine = mine; await rpc("anvil_impersonateAccount", [DISPATCHER]); await rpc("anvil_setBalance", [DISPATCHER, GAS]);
  /** Like the real dispatcher: it passes on whatever it is given. */
  w.deliver = (args) => tx({ from: DISPATCHER, to: w.box, data: encodeFunctionData({ abi, functionName: "onVerdict", args }) });
  w.answer = async (intent, signer = agent) => {
    const { hashOf } = await import("./answer.js"), a = { intent, status: 4, height: 0n, filled: 0n };
    await w.deliver([a.intent, a.status, a.height, a.filled, await signer.sign({ hash: hashOf(w.box, a) })]);
  };
  w.askAgent = async (signer) => { const r = await w.owner("ask", [], 10n ** 16n); const l = r.logs.find((x) => x.address.toLowerCase() === w.box.toLowerCase()); await w.answer(l.data, signer); };
  for (let i = 0; i < 3; i++) await w.askAgent(); w.t += 100_000; await mine(); w.agent = agent.address.toLowerCase(); w.sent = [];
  w.client = (more = {}) => new ElysiumClient({ rpc: `http://127.0.0.1:${server.address().port}`, api: new Client({ url: w.url, local: true, timeoutMs: 1_000 }), box: w.box, user: USER, bot, short, local: true, official: async () => w.agentKey.address.toLowerCase(), timeoutMs: 2_000, sleep: async () => { w.t += 100; }, ...more });
  const start = w.start; w.start = (more = {}) => start({ mode: "elysium", short, client: w.client(), ...more });
  w.deliverTx = async () => { const a = await raw("eth_sendRawTransaction", [w.held_]); await mine(); return a; };
  const end = w.end; w.end = () => { server.closeAllConnections(); server.close(); node.removeAllListeners("exit"); node.kill(); end(); };
  return w;
}
