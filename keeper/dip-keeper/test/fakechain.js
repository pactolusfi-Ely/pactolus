// A small stand-in for the chain, for the tests: one contract with orders, one pool price, a node that can misbehave.
// Every answer comes from memory; nothing leaves this machine.
import { createServer } from "node:http";
import { spawn } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { decodeFunctionData, encodeAbiParameters, encodeEventTopics, encodeFunctionResult, keccak256, parseAbi, parseTransaction, recoverTransactionAddress, toHex } from "viem";

export const VAULT = "0x1111111111111111111111111111111111111111", KEEPER_KEY = `0x${"11".repeat(32)}`;      // test key, worth nothing
const KEEPER = "0x19E7E376E7C213B7E7e7e46cc70A5dD086DAff2A", VIEW = "0x2222222222222222222222222222222222222222", ZERO32 = `0x${"00".repeat(32)}`;
const abi = parseAbi([
  "struct Order { address owner; bool sell0; bool trail; uint8 status; uint16 perfFeeBps; int24 lower; int24 upper; int24 capTick; uint64 movedAt; uint128 liquidity; uint16 drift; uint16 trailBuffer; uint256 amountIn; uint256 owed0; uint256 owed1; }",
  "function nextId() view returns (uint256)", "function getOrder(uint256) view returns (Order)", "function poolId() view returns (bytes32)", "function stateView() view returns (address)",
  "function tickSpacing() view returns (int24)", "function keeper() view returns (address)", "function paused() view returns (bool)", "function obs() view returns (int24, int24, uint64)",
  "function minObsAge() view returns (uint32)", "function maxObsAge() view returns (uint32)", "function sqrtPrice() view returns (uint160, int24)",
  "function getSlot0(bytes32) view returns (uint160, int24, uint24, uint24)", "function settleMany(uint256[]) returns (uint256)", "function poke()", "function trail(uint256, int24)",
  "struct Call { address target; bool allowFailure; bytes callData; }", "struct Result { bool success; bytes returnData; }", "function aggregate3(Call[]) payable returns (Result[])",
  "event OrderSettled(uint256 indexed id, address indexed caller, uint256 owed0, uint256 owed1)",
]);
export const priceAt = (t) => 1.0001 ** t * 1e12;

export async function fakeChain() {
  const now = () => Math.floor(Date.now() / 1000);
  const c = { height: 100, tick: -234000, orders: new Map(), obs: { low: -234000, high: -234000, start: now() }, balance: 10n ** 18n, gasPrice: 10 ** 9, spend: false, minAge: 600, maxAge: 21600,
    fail: null, blockNumber: null, most: 1e9, refuse: new Set(), outside: "same", sent: [], receipts: new Map(), most_seen: 0, onSend: null };
  c.place = (o = {}) => { const id = BigInt(c.orders.size + 1); c.orders.set(id, { owner: KEEPER, sell0: false, trail: false, status: 1, perfFeeBps: 1000, lower: -234180, upper: -234120, capTick: 0,
    movedAt: BigInt(now()), liquidity: 5n, drift: 488, trailBuffer: 100, amountIn: 1n, owed0: 0n, owed1: 0n, ...o }); return id; };
  const filled = (o) => o.status === 1 && (o.sell0 ? c.tick >= o.upper : c.tick < o.lower);
  const revert = () => { throw Object.assign(new Error("execution reverted: Panic"), { data: `0x4e487b71${(17).toString(16).padStart(64, "0")}` }); };
  const observe = () => { if (now() > c.obs.start + c.maxAge) c.obs = { low: c.tick, high: c.tick, start: now() }; else { c.obs.low = Math.min(c.obs.low, c.tick); c.obs.high = Math.max(c.obs.high, c.tick); } };
  function call(data, write) {
    const { functionName: f, args } = decodeFunctionData({ abi, data }), done = [];
    const sp = BigInt(Math.floor(Math.sqrt(1.0001 ** c.tick) * 2 ** 96));
    const out = {
      nextId: () => BigInt(c.orders.size), getOrder: () => c.orders.get(args[0]) ?? { ...[...c.orders.values()][0], owner: VIEW, status: 0 }, poolId: () => ZERO32, stateView: () => VIEW, tickSpacing: () => 60,
      keeper: () => KEEPER, paused: () => false, obs: () => [c.obs.low, c.obs.high, BigInt(c.obs.start)], minObsAge: () => c.minAge, maxObsAge: () => c.maxAge, sqrtPrice: () => [sp, c.tick],
      getSlot0: () => [sp, c.tick, 0, 3000],
      settleMany: () => { const ids = args[0].filter((id) => filled(c.orders.get(id))); if (ids.some((id) => c.refuse.has(id))) revert(); if (write) for (const id of ids) { c.orders.get(id).status = 2; done.push(id); } return BigInt(ids.length); },
      poke: () => { if (write) observe(); }, trail: () => {},
      aggregate3: () => [args[0].map((x) => ({ success: true, returnData: call(x.callData).result }))],      // a list as the only answer goes in a list
    }[f]();
    return { f, args, done, result: encodeFunctionResult({ abi, functionName: f, result: out }) };
  }
  const blockOf = (n) => ({ number: toHex(n), hash: keccak256(toHex(n)), parentHash: ZERO32, timestamp: toHex(now()), transactions: [], gasLimit: toHex(30_000_000), gasUsed: "0x0", baseFeePerGas: toHex(10 ** 9), logsBloom: `0x${"00".repeat(256)}`, extraData: "0x", nonce: "0x0000000000000000", difficulty: "0x0", size: "0x1", miner: VIEW });
  const answer = {
    eth_chainId: () => toHex(99901), eth_blockNumber: () => toHex(c.blockNumber ?? c.height), eth_gasPrice: () => toHex(c.gasPrice), eth_maxPriorityFeePerGas: () => toHex(10 ** 9), eth_estimateGas: () => toHex(300_000),
    eth_getBalance: () => toHex(c.balance), eth_getTransactionCount: () => toHex(c.sent.length), eth_getLogs: () => [],
    eth_getBlockByNumber: ([n]) => { const k = n === "latest" ? c.height : Number(n); if (k > c.height) return null; return blockOf(k); },
    eth_call: ([tx, n]) => { if (n !== "latest" && Number(n) > c.height) throw new Error("header not found"); return call(tx.data).result; },
    eth_sendRawTransaction: async ([raw]) => {
      const tx = parseTransaction(raw), hash = keccak256(raw), from = await recoverTransactionAddress({ serializedTransaction: raw });
      if (c.balance === 0n) throw new Error("insufficient funds for gas * price + value");
      c.onSend?.();
      const { f, args, done } = call(tx.data, true);
      const gas = f === "settleMany" ? 57_000 + 96_000 * args[0].length : 200_000;
      if (c.spend) { if (c.balance < BigInt(gas * c.gasPrice)) throw new Error("insufficient funds for gas * price + value"); c.balance -= BigInt(gas * c.gasPrice); }
      c.sent.push({ f, args, done });
      c.receipts.set(hash, { transactionHash: hash, transactionIndex: "0x0", blockHash: keccak256(toHex(c.height)), blockNumber: toHex(c.height), from, to: VAULT, status: "0x1", gasUsed: toHex(200_000), cumulativeGasUsed: toHex(200_000), effectiveGasPrice: toHex(10 ** 9), contractAddress: null, type: "0x2", logsBloom: `0x${"00".repeat(256)}`,
        logs: done.map((id, i) => ({ address: VAULT, topics: encodeEventTopics({ abi, eventName: "OrderSettled", args: { id, caller: from } }), data: encodeAbiParameters([{ type: "uint256" }, { type: "uint256" }], [1n, 0n]), blockNumber: toHex(c.height), blockHash: keccak256(toHex(c.height)), transactionHash: hash, transactionIndex: "0x0", logIndex: toHex(i), removed: false })) });
      return hash;
    },
    eth_getTransactionReceipt: ([h]) => c.receipts.get(h) ?? null,
    eth_getTransactionByHash: ([h]) => { const r = c.receipts.get(h); return r ? { hash: h, blockHash: r.blockHash, blockNumber: r.blockNumber, transactionIndex: "0x0", from: r.from, to: VAULT, nonce: "0x0", value: "0x0", gas: "0x1", gasPrice: "0x1", input: "0x", type: "0x0", v: "0x1b", r: ZERO32, s: ZERO32 } : null; },
  };
  let open = 0;
  const server = createServer(async (req, res) => {
    let body = ""; for await (const x of req) body += x;
    if (req.url === "/hl") { if (c.outside === "down") { res.writeHead(500); return res.end("{}"); } return res.end(JSON.stringify({ HYPE: String(c.outside === "same" ? priceAt(c.tick) : c.outside) })); }
    const q = JSON.parse(body); let text;
    if (c.fail === "down") return req.socket.destroy();
    open++; c.most_seen = Math.max(c.most_seen, open);
    try {
      await new Promise((r) => setTimeout(r, 5));
      if (open > c.most) { res.writeHead(429); return res.end("{}"); }
      if (c.fail === "orders" && q.method === "eth_call" && body.includes("d09ef241")) throw new Error("header not found");
      text = JSON.stringify({ jsonrpc: "2.0", id: q.id, result: await answer[q.method](q.params) });
    } catch (e) { text = JSON.stringify({ jsonrpc: "2.0", id: q.id, error: { code: e.data ? 3 : -32000, message: e.message, data: e.data } }); }
    finally { open--; }
    res.setHeader("content-type", "application/json"); res.end(text);
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  c.url = `http://127.0.0.1:${server.address().port}`;
  const beat = setInterval(() => c.height++, 100);
  c.close = () => { clearInterval(beat); server.closeAllConnections(); server.close(); };
  return c;
}

export const until = async (f, ms = 8000) => { const end = Date.now() + ms; for (;;) { const v = await f(); if (v) return v; if (Date.now() > end) return false; await new Promise((r) => setTimeout(r, 50)); } };
export const pause = (ms) => new Promise((r) => setTimeout(r, ms));

/** the bot as it runs on the server, in its own process. BOT_DIR: another version of it, to compare. */
export function bot(c, file, env = {}) {
  const dir = mkdtempSync(join(tmpdir(), "orders-bot-")), port = 20_000 + Math.floor(Math.random() * 30_000), lines = [], status = join(dir, "status.json");
  const p = spawn(process.execPath, [join(process.env.BOT_DIR ?? fileURLToPath(new URL("..", import.meta.url)), file)], { env: { PATH: process.env.PATH, RPC_URL: c.url, VAULT, KEEPER_PRIVATE_KEY: KEEPER_KEY, POKER_PRIVATE_KEY: KEEPER_KEY,
    DRY_RUN: "0", POLL_MS: "100", HL_URL: `${c.url}/hl`, STATUS_FILE: status, STATE_FILE: join(dir, "state.json"), HEALTH_PORT: String(port), STALL_S: "1", REF_SAMPLES: "5", CHECK_S: "0.2", INTERVAL_S: "0.2", ...env } });
  let exit = null, rest = "";
  p.stdout.on("data", (d) => { const l = (rest + d).split("\n"); rest = l.pop(); for (const x of l) try { lines.push(JSON.parse(x)); } catch {} });
  p.on("exit", (x) => { exit = x ?? "killed"; });
  return { lines, exit: () => exit, alerts: () => lines.filter((x) => (x.event ?? x.ev) === "alert").map((x) => x.text), statusFile: status, status: () => { try { return JSON.parse(readFileSync(status, "utf8")); } catch { return null; } },
    health: async () => { try { const r = await fetch(`http://127.0.0.1:${port}`); return { code: r.status, ...(await r.json()) }; } catch { return { code: 0 }; } },
    ready: () => until(async () => lines.some((x) => (x.event ?? x.ev) === "start")), stop: async () => { if (exit === null) { p.kill(); await new Promise((r) => p.once("exit", r)); } rmSync(dir, { recursive: true, force: true }); } };
}
