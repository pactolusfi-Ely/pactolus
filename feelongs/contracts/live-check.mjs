// Asks the live Elysium testnet what it would say to this box. Only questions (eth_call): no key, nothing is sent.
// node contracts/live-check.mjs [short], after `forge build` in contracts/
import { readFileSync } from "node:fs";
import { decodeFunctionResult, encodeAbiParameters, encodeDeployData, encodeFunctionData, decodeErrorResult, pad, toHex } from "viem";
import { RPC } from "../elysium.js";

const SHORT = process.argv[2] === "short", NAME = SHORT ? "ShortBox" : "LongBox";
const { abi, bytecode: { object: bytecode } } = JSON.parse(readFileSync(new URL(`./out/${NAME}.sol/${NAME}.json`, import.meta.url), "utf8"));
const rpc = async (method, params) => (await fetch(RPC, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }) })).json();
const info = async (body) => (await fetch("https://api.hyperliquid-testnet.xyz/info", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) })).json();
const OWNER = `0x${"0a".repeat(20)}`, BOT = `0x${"0b".repeat(20)}`;
const EMITTER = "0x33d185c9389587bd23a44d13e1f58270a4fff8f1";   // somebody's contract that is linked already: the lane only takes linked ones
const at = (n) => `0x${n.toString(16).padStart(40, "0")}`;
const say = (name, r) => console.log(`${name.padEnd(44)} ${r.result ? "ok" : `refused: ${why(r.error)}`}`);
const why = (e) => { try { const d = decodeErrorResult({ abi, data: e.data }); return `${d.errorName} ${d.args ?? ""}`; } catch { return e.message; } };

if (Number((await rpc("eth_chainId", [])).result) !== 99801) throw new Error("not Elysium testnet");
// a real testnet account without a BTC position whose BTC setting is isolated, so that the leverage check has something to see
let account, lev; const seen = new Set();
for (const coin of ["BTC", "ETH", "SOL", "HYPE"]) for (const t of await info({ type: "recentTrades", coin })) for (const u of t.users) {
  if (account || seen.has(u)) continue; seen.add(u);
  const p = (await rpc("eth_call", [{ to: at(0x813), data: encodeAbiParameters([{ type: "address" }, { type: "uint32" }], [u, 3]) }, "latest"])).result?.slice(2).match(/.{64}/g);
  if (p && BigInt(`0x${p[0]}`) === 0n && Number(`0x${p[4]}`) === 1 && Number(`0x${p[3]}`) <= 5) { account = u; lev = Number(`0x${p[3]}`); }
}
if (!account) throw new Error("no suitable account traded just now, try again");

const ARGS = [OWNER, account, BOT, 3, 5, 40, 100_000_000n];
const deploy = await rpc("eth_call", [{ from: OWNER, data: encodeDeployData({ abi, bytecode, args: ARGS }) }, "latest"]);
say("deploy, links itself in the real registry", deploy);
const code = deploy.result, slot0 = (paused) => pad(toHex((paused << 192n) | (BigInt(lev) << 160n) | BigInt(BOT)), { size: 32 });
const call = (name, args, from, { paused = 0n, value } = {}) => rpc("eth_call", [{ from, to: EMITTER, value, data: encodeFunctionData({ abi, functionName: name, args }) }, "latest",
  { [EMITTER]: { code, state: { [pad("0x0")]: slot0(paused), [pad("0x1")]: pad(toHex(100_000_000n), { size: 32 }) } }, [OWNER]: { balance: toHex(10n ** 18n) } }]);
const px = async () => BigInt((await rpc("eth_call", [{ to: at(0x806), data: pad("0x3") }, "latest"])).result) * 10_000_000n;
const mark = (await px()) / 10n ** 8n * 10n ** 8n, size = (10_400_000n * 10n ** 10n) / mark / 1000n * 1000n + 1000n, soon = () => BigInt(Date.now()) + 15_000n;

say(`buy at ${lev}x`, await call("buy", [0n, size, mark, soon()], BOT));
say("buy by a stranger", await call("buy", [0n, size, mark, soon()], OWNER));
say(`buy 3% ${SHORT ? "under" : "over"} the price`, await call("buy", [0n, size, (mark * (SHORT ? 97n : 103n)) / 100n / 10n ** 8n * 10n ** 8n, soon()], BOT));
say("buy under $10", await call("buy", [0n, size / 2n, mark, soon()], BOT));
say("buy with an old deadline", await call("buy", [0n, size, mark, soon() - 60_000n], BOT));
say("buy while paused", await call("buy", [0n, size, mark, soon()], BOT, { paused: 1n }));
say("close by the bot", await call("close", [size, mark], BOT));
say("close by the owner", await call("close", [size, mark], OWNER));
for (const brake of [false, true]) say(`sell by the ${brake ? "brake" : "target"}, both off`, await call("sell", [0n, brake, size, mark, soon()], BOT));
say("add margin, brake off", await call("addMargin", [1n], BOT));
say("send the leverage", await call("sendLeverage", [], BOT));
say("set 5x", await call("setLeverage", [5], OWNER));
say("set 6x", await call("setLeverage", [6], OWNER));
const cost = decodeFunctionResult({ abi, functionName: "askCost", data: (await call("askCost", [], OWNER)).result });
say(`ask who signs, for ${Number(cost) / 1e18} test HYPE`, await call("ask", [], OWNER, { value: toHex(cost) }));
const list = await rpc("eth_estimateGas", [{ from: OWNER, data: encodeDeployData({ abi, bytecode, args: ARGS }) }]);
console.log("gas to deploy", Number(list.result), "gas price", Number((await rpc("eth_gasPrice", [])).result) / 1e9, "gwei");
