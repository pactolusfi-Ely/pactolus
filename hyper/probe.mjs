// Tries PactolusHyperPrice against Elysium's real testnet reads WITHOUT any key, deploy or transaction: the code is only
// placed at an address for the length of one eth_call / eth_estimateGas. eth_estimateGas enforces the access list.
//   forge build && node hyper/probe.mjs
import { encodeFunctionData } from "viem";
import { Rpc, HYPER, MARK, ORACLE, accessList, creation, settings, sqrtPrice, packSlot, why } from "./lib.mjs";

const rpc = new Rpc(), { abi } = HYPER(), HERE = "0x00000000000000000000000000000000000c0de1", FROM = "0x00000000000000000000000000000000000ca11e";
const data = encodeFunctionData({ abi, functionName: "refresh" });
let bad = 0;
const say = (ok, text) => { if (!ok) bad++; console.log(ok ? "ok  " : "BAD ", text); };
const tries = async (f) => { try { return { got: await f() }; } catch (e) { if (!e.answered) throw e; return { no: why(e, abi) }; } };

await rpc.chain();
async function market(name, perp) {
  const info = await rpc.perpInfo(perp);
  if (info.name !== name) throw new Error(`perp ${perp} is ${info.name}, not ${name}`);
  const [mark, oracle] = [await rpc.price(MARK, perp), await rpc.price(ORACLE, perp)], d = 10 ** (6 - info.szDecimals);
  const gap = Number((mark > oracle ? mark - oracle : oracle - mark) * 10_000n) / Number(oracle);
  console.log(`\n${name}: perp ${perp}, ${info.szDecimals} size decimals, mark $${Number(mark) / d}, oracle $${Number(oracle) / d}, apart ${(gap / 100).toFixed(2)}%`);
  const config = settings({ perp, szDecimals: info.szDecimals, assetDecimals: name === "BTC" ? 8 : 18 });
  const code = await rpc.ask("eth_call", [{ from: FROM, data: creation(config) }, "latest"]); // runs the constructor there
  return { config, code, mark, oracle, gap };
}
const estimate = (code, list, stateDiff, gas) => tries(async () => Number(await rpc.ask("eth_estimateGas", [{ from: FROM, to: HERE, data, ...(gas && { gas }), ...(list && { accessList: list }) }, "latest", { [HERE]: { code, ...(stateDiff && { stateDiff }) } }])));
const slotKey = (id) => `0x${(id & 1).toString(16).padStart(64, "0")}`;

const b = await market("BTC", 3), list = accessList(3);
const window = b.config.minSpan + 2 * b.config.maxAge, now = await rpc.now(), id = Math.floor(now / window);
const first = await estimate(b.code, list);
say(first.got, `refresh with the access list: ${first.got ?? first.no} gas, the first time in a slot of storage never used before`);
const low = b.mark < b.oracle ? b.mark : b.oracle, high = b.mark < b.oracle ? b.oracle : b.mark;
const used = { low, high, first: now - 200, last: now - 60, id: id - 1 };
const normal = await estimate(b.code, list, { [slotKey(id - 1)]: packSlot(used), [slotKey(id)]: packSlot({ ...used, id }) });
say(normal.got, `refresh with the access list: ${normal.got ?? normal.no} gas, every later time`);
for (const [text, l] of [["no access list", null], ["only the mark price declared", list.slice(0, 1)], ["only the oracle price declared", list.slice(1)], ["another market declared", accessList(0)]]) {
  const r = await estimate(b.code, l);
  say(r.no, `refresh with ${text}: ${r.no ?? "WENT THROUGH"}`);
}
for (const gas of [30_000, 45_000, 60_000]) { const r = await estimate(b.code, list, null, `0x${gas.toString(16)}`); say(r.no, `refresh with ${gas} gas: ${r.no ?? "WENT THROUGH"}`); }

// check(), with the real prices put into its storage; one call, no access list
const ask = async (sp, slot) => tries(() => rpc.read(abi, HERE, "check", [sp], { [HERE]: { code: b.code, stateDiff: { [slotKey(slot.id)]: packSlot(slot) } } }));
const mid = (low + high) / 2n, sp = sqrtPrice(mid, b.config), t = await rpc.now(), fresh = { low, high, first: t - 150, last: t, id: Math.floor(t / window) - 1 };
let r = await ask(sp, fresh); say(r.got === 0n, `check at Hyperliquid's price: ${r.no ?? "yes"}`);
r = await ask(sqrtPrice(mid * 103n / 100n, b.config), fresh); say(r.no?.startsWith("HyperDisagrees"), `check 3% above: ${r.no ?? "YES"}`);
r = await ask(sqrtPrice(mid * 97n / 100n, b.config), fresh); say(r.no?.startsWith("HyperDisagrees"), `check 3% below: ${r.no ?? "YES"}`);
r = await ask(sp, { ...fresh, last: t - 200, first: t - 400 }); say(r.no?.startsWith("NoHyperPrice"), `check with prices of more than 3 minutes ago: ${r.no ?? "YES"}`);
r = await ask(sp, { ...fresh, first: t - 60 }); say(r.no?.startsWith("TooFewMoments"), `check with one minute of prices: ${r.no ?? "YES"}`);

const h = await market("HYPE", 135), hr = await estimate(h.code, accessList(135));
if (h.gap > h.config.maxGapBps) say(hr.no?.startsWith("MarkOffOracle"), `refresh: ${hr.no ?? "WENT THROUGH"}. On the testnet these two are not one market price, so the contract is right to refuse.`);
else say(hr.got, `refresh: ${hr.got ?? hr.no} gas`);

const price = Number(BigInt(await rpc.ask("eth_gasPrice"))) / 1e18;
if (normal.got) for (const s of [60, 120, 170]) console.log(`${s === 60 ? "\n" : ""}every ${s} s: ${Math.round(86400 / s)} a day, ${(86400 / s * normal.got * price).toFixed(5)} HYPE at the testnet's gas price of ${(price * 1e9).toFixed(2)} gwei`);
if (bad) { console.log(`\n${bad} not as expected`); process.exit(1); }
