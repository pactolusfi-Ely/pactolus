// End-to-end check of dip-keeper on a LOCAL anvil fork (never point this at a real RPC: it uses anvil cheatcodes
// and anvil's public test keys). The keeper must already be running against the same anvil (see README.md).
//
//   RPC_URL=http://127.0.0.1:8545 VAULT=0x... node e2e.js
//
// Flow: deploy a swap helper (the Trader from the fork test), fund a test user, place a trailing dip order, a
// deeper trailing dip order and a take-profit order; let time pass and lift the price a little (keeper trails the
// deeper dip, after poking a fresh observation window and waiting minObsAge); push the price down through the dip band (keeper settles), claim HYPE; push it up through the
// take-profit band (keeper settles), claim USDC. Prints one JSON line per step and a summary.

import { createPublicClient, createWalletClient, http, parseAbi, defineChain, formatEther, formatUnits, keccak256, encodeAbiParameters, pad, toHex } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const RPC_URL = process.env.RPC_URL ?? "http://127.0.0.1:8545";
const VAULT = process.env.VAULT;
if (!VAULT) { console.error("Set VAULT."); process.exit(1); }
if (!/^http:\/\/(127\.0\.0\.1|localhost)/.test(RPC_URL)) { console.error("e2e.js only runs against a local anvil."); process.exit(1); }

const USDC = "0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65";
const PM = "0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1";
const TS = 60, W = 480;
// anvil's well-known default test keys #3 (order owner) and #4 (trader); never real funds
const USER_KEY = "0x7c852118294e51e653712a81e05800f419141751be58f605c371e15141b007a6";
const TRADER_KEY = "0x47e179ec197488593b187f80a00eb0da91f1b9d0b13f8733639f19c30a34926a";

const chain = defineChain({ id: 99901, name: "fork", nativeCurrency: { name: "HYPE", symbol: "HYPE", decimals: 18 },
  rpcUrls: { default: { http: [RPC_URL] } }, contracts: { multicall3: { address: "0xcA11bde05977b3631167028862bE2a173976CA11" } } });
const pub = createPublicClient({ chain, transport: http(RPC_URL), pollingInterval: 250 });
const user = privateKeyToAccount(USER_KEY), traderAcct = privateKeyToAccount(TRADER_KEY);
const uw = createWalletClient({ chain, transport: http(RPC_URL), account: user, pollingInterval: 250 });
const tw = createWalletClient({ chain, transport: http(RPC_URL), account: traderAcct, pollingInterval: 250 });

const vaultAbi = parseAbi([
  "function place(bool, int24, int24, uint256, bool, int24) payable returns (uint256)",
  "function claim(uint256, address) returns (uint256, uint256)",
  "function sqrtPrice() view returns (uint160, int24)",
  "function getOrder(uint256) view returns ((address owner, bool sell0, bool trail, uint8 status, uint16 perfFeeBps, int24 lower, int24 upper, int24 capTick, uint64 movedAt, uint128 liquidity, uint16 drift, uint16 trailBuffer, uint256 amountIn, uint256 owed0, uint256 owed1))",
  "function obs() view returns (int24 low, int24 high, uint64 start)", "function minObsAge() view returns (uint32)",
  "function protocol0() view returns (uint256)", "function protocol1() view returns (uint256)",
  "event OrderPlaced(uint256 indexed id, address indexed owner, bool sell0, int24 lower, int24 upper, uint256 amountIn, uint128 liquidity, bool trail, int24 capTick)",
  "event OrderSettled(uint256 indexed id, address indexed caller, uint256 owed0, uint256 owed1)",
  "event OrderTrailed(uint256 indexed id, int24 lower, int24 upper, uint128 liquidity)",
  "event OrderClosed(uint256 indexed id, address indexed to, uint256 amount0, uint256 amount1)",
  "event ObservationWindow(int24 tick, uint64 start)",
]);
const erc20 = parseAbi(["function approve(address, uint256) returns (bool)", "function balanceOf(address) view returns (uint256)"]);
const art = JSON.parse(readFileSync(fileURLToPath(new URL("../../contracts/out/PactolusRangeOrdersFork.t.sol/Trader.json", import.meta.url)), "utf8"));

const out = (step, data = {}) => console.log(JSON.stringify({ step, ...data }, (_, v) => (typeof v === "bigint" ? v.toString() : v)));
const rpc = (method, params) => pub.request({ method, params });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const floor = (t) => Math.floor(t / TS) * TS;
const tick = async () => Number((await pub.readContract({ address: VAULT, abi: vaultAbi, functionName: "sqrtPrice" }))[1]);
const wait = async (hash) => { const rc = await pub.waitForTransactionReceipt({ hash }); if (rc.status !== "success") throw new Error(`reverted ${hash}`); return rc; };
const V = { address: VAULT, abi: vaultAbi };

async function waitEvent(eventName, id, fromBlock, timeoutMs = 120_000) {
  const ev = vaultAbi.find((x) => x.name === eventName);
  const end = Date.now() + timeoutMs;
  while (Date.now() < end) {
    const logs = await pub.getLogs({ address: VAULT, event: ev, ...(id === null ? {} : { args: { id } }), fromBlock, toBlock: "latest" });
    if (logs.length) return logs[0];
    await sleep(300);
  }
  throw new Error(`no ${eventName} for order ${id} within ${timeoutMs / 1000}s`);
}

// ------------------------------------------------------------------ setup
const key = { currency0: "0x0000000000000000000000000000000000000000", currency1: USDC, fee: 3000, tickSpacing: TS, hooks: "0x0000000000000000000000000000000000000000" };
const traderAbi = art.abi;
const dh = await tw.deployContract({ abi: traderAbi, bytecode: art.bytecode.object, args: [PM, key] });
const TRADER = (await wait(dh)).contractAddress;
await rpc("anvil_setBalance", [TRADER, "0x" + (10n ** 25n).toString(16)]);
// USDC keeps balances in a mapping at slot 51 (anvil_dealERC20 can't find it behind the proxy)
const dealUsdc = (who, amt) => rpc("anvil_setStorageAt", [USDC,
  keccak256(encodeAbiParameters([{ type: "address" }, { type: "uint256" }], [who, 51n])), pad(toHex(amt), { size: 32 })]);
await dealUsdc(TRADER, 10n ** 15n);
await rpc("anvil_setBalance", [user.address, "0x" + (10n ** 22n).toString(16)]);
await dealUsdc(user.address, 100_000n * 10n ** 6n);
await wait(await uw.writeContract({ address: USDC, abi: erc20, functionName: "approve", args: [VAULT, 2n ** 256n - 1n] }));
out("setup", { trader: TRADER, user: user.address, tick: await tick() });

const swap = async (zeroForOne, amount) => wait(await tw.writeContract({ address: TRADER, abi: traderAbi, functionName: "swap", args: [zeroForOne, amount] }));
async function pushDown(target) {   // sell HYPE until tick < target
  let amt = 50n * 10n ** 18n, rc;
  for (let i = 0; i < 200 && (await tick()) >= target; i++) { rc = await swap(true, amt); if (amt < 2000n * 10n ** 18n) amt *= 2n; }
  if ((await tick()) >= target) throw new Error("pushDown failed");
  return rc;
}
async function pushUp(target) {     // buy HYPE until tick >= target
  let amt = 2_000n * 10n ** 6n, rc;
  for (let i = 0; i < 200 && (await tick()) < target; i++) { rc = await swap(false, amt); if (amt < 100_000n * 10n ** 6n) amt *= 2n; }
  if ((await tick()) < target) throw new Error("pushUp failed");
  return rc;
}
async function place(sell0, lower, upper, amount, trailing, cap) {
  const rc = await wait(await uw.writeContract({ ...V, functionName: "place", args: [sell0, lower, upper, amount, trailing, cap], value: sell0 ? amount : 0n }));
  const id = (await pub.getContractEvents({ ...V, eventName: "OrderPlaced", fromBlock: rc.blockNumber, toBlock: rc.blockNumber }))
    .find((l) => l.transactionHash === rc.transactionHash).args.id;
  return id;
}

const summary = {};
const t0 = await tick();
// A: dip 1% below, 5% wide, trailing (cap 3% above the price); B: dip 3% below, trailing; C: take-profit 5% above
// (trailing caps may sit up to maxCapOffsetTicks above the price; 0 is rejected)
const upA = floor(t0) - 120, upB = floor(t0) - 300, loC = floor(t0) + TS + 420;
const A = await place(false, upA - W, upA, 1_000n * 10n ** 6n, true, floor(t0) + 300);
const B = await place(false, upB - W, upB, 500n * 10n ** 6n, true, floor(t0) + 300);
const C = await place(true, loC, loC + W, 20n * 10n ** 18n, false, 0);
const placedBlock = await pub.getBlockNumber();
out("placed", { tick: t0, dip: { id: A, lower: upA - W, upper: upA }, dipDeep: { id: B, lower: upB - W, upper: upB }, takeProfit: { id: C, lower: loC, upper: loC + W } });

// ------------------------------------------------------------------ trailing
await rpc("evm_increaseTime", [6 * 3600]);   // 6h -> ~122 ticks of allowed drift (488/day)
const rcUp = await pushUp(t0 + 100);         // price ~1% higher
out("price_up", { tick: await tick(), block: rcUp.blockNumber });
// the 6h jump made the observation window stale: no trail until the keeper pokes a new one and it ages minObsAge
const pk = await waitEvent("ObservationWindow", null, placedBlock + 1n, 90_000);
const [obsLow, , obsStart] = await pub.readContract({ ...V, functionName: "obs" });
summary.poke = { block: pk.blockNumber, windowTick: pk.args.tick, obsLow, obsStart };
out("poked", summary.poke);
const early = await pub.getLogs({ address: VAULT, event: vaultAbi.find((x) => x.name === "OrderTrailed"), fromBlock: placedBlock + 1n, toBlock: "latest" });
summary.noTrailBeforeWindowAged = early.length === 0;
const minAge = Number(await pub.readContract({ ...V, functionName: "minObsAge" }));
await rpc("evm_increaseTime", [minAge]);
out("window_aging", { seconds: minAge, trailsBefore: early.length });
const tr = await waitEvent("OrderTrailed", B, pk.blockNumber, 90_000);
const ob = await pub.readContract({ ...V, functionName: "getOrder", args: [B] });
summary.trail = { id: B, from: [upB - W, upB], to: [tr.args.lower, tr.args.upper], movedTicks: Number(tr.args.upper) - upB, block: tr.blockNumber, onchain: [ob.lower, ob.upper], drift: ob.drift, trailBuffer: ob.trailBuffer,
  belowObsLowMinusBuffer: Number(tr.args.upper) + ob.trailBuffer <= Number(obsLow) };
out("trailed", summary.trail);

// ------------------------------------------------------------------ dip fill -> keeper settles -> claim
const oA = await pub.readContract({ ...V, functionName: "getOrder", args: [A] });
const rcDown = await pushDown(Number(oA.lower));
const sA = await waitEvent("OrderSettled", A, rcDown.blockNumber);
summary.dipSettle = { id: A, crossedInBlock: rcDown.blockNumber, settledInBlock: sA.blockNumber, blocksLater: Number(sA.blockNumber - rcDown.blockNumber), by: sA.args.caller };
out("dip_settled", summary.dipSettle);
// the bounce: price comes back above the band; the settled order must not un-convert
await pushUp(Number(oA.upper) + 60);
const claimed = async (id) => {
  const rc = await wait(await uw.writeContract({ ...V, functionName: "claim", args: [id, user.address] }));
  const ev = (await pub.getContractEvents({ ...V, eventName: "OrderClosed", args: { id }, fromBlock: rc.blockNumber, toBlock: rc.blockNumber }))[0];
  return [ev.args.amount0, ev.args.amount1];
};
const [gotHype, dustA] = await claimed(A);
const pxAvg = 1000 / Number(formatEther(gotHype));
summary.dipClaim = { id: A, hype: formatEther(gotHype), usdcFeeDust: formatUnits(dustA, 6), avgPriceUsdc: pxAvg.toFixed(4), startPriceUsdc: (Math.pow(1.0001, t0) * 1e12).toFixed(4) };
out("dip_claimed", summary.dipClaim);

// ------------------------------------------------------------------ take-profit fill -> keeper settles -> claim
const rcTp = await pushUp(loC + W);
const sC = await waitEvent("OrderSettled", C, rcTp.blockNumber);
summary.tpSettle = { id: C, crossedInBlock: rcTp.blockNumber, settledInBlock: sC.blockNumber, blocksLater: Number(sC.blockNumber - rcTp.blockNumber), by: sC.args.caller };
out("tp_settled", summary.tpSettle);
const [dustC, gotUsdc] = await claimed(C);
summary.tpClaim = { id: C, usdc: formatUnits(gotUsdc, 6), hypeFeeDust: formatEther(dustC), avgPriceUsdc: (Number(formatUnits(gotUsdc, 6)) / 20).toFixed(4) };
out("tp_claimed", summary.tpClaim);

const [p0, p1] = await Promise.all(["protocol0", "protocol1"].map((functionName) => pub.readContract({ ...V, functionName })));
summary.protocolFees = { hype: formatEther(p0), usdc: formatUnits(p1, 6) };
const ok = summary.dipSettle.blocksLater <= 2 && summary.tpSettle.blocksLater <= 2 && summary.trail.movedTicks > 0 && gotHype > 0n && gotUsdc > 0n
  && summary.noTrailBeforeWindowAged && summary.trail.belowObsLowMinusBuffer;
out("summary", { ok, ...summary });
process.exit(ok ? 0 : 1);
