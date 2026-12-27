// The whole thing once, on Elysium's TESTNET, with play money: deploys a V9 vault with Hyperliquid's price behind its two
// keys, and tries what must work and what must not. Not audited. BTC, because on the testnet HYPE's mark and oracle price
// are far apart and the contract refuses that. About 15 minutes.
//   forge build && node hyper/run.mjs                               shows the plan and what it would cost, sends nothing
//   RUN_KEY_FILE=<file with a testnet key> node hyper/run.mjs --send      does it
//   node hyper/run.mjs --rehearse http://127.0.0.1:8545             the same on a local copy (anvil), see rehearse.sh
// The second key and the vault's user are made from the first one, for this run only.
import { readFileSync } from "node:fs";
import { setTimeout as sleep } from "node:timers/promises";
import { concat, encodeAbiParameters, encodeDeployData, encodeFunctionData, getContractAddress, keccak256, parseAbi, parseAbiParameters, toHex } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { Rpc, CHAIN, HYPER, MARK, ORACLE, PERP_INFO, accessList, artifact, creation, settings, sqrtPrice, why } from "./lib.mjs";
import { Refresher } from "./refresh.mjs";

const PERP = 3, COIN = "BTC", PM = "0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1", ZERO = "0x0000000000000000000000000000000000000000";
// Uniswap's StateView is missing on the testnet. The one on Elysium has the same PoolManager built in, so its code can be copied.
const VIEW = "0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE", MAINNET = "https://rpc.elysium.kinetiq.xyz", VIEW_HASH = "0x213962cb8e24945a420ab6e609f9fee79a539472c952f12b8bfcbbbead5e8eba";
const argv = process.argv, local = argv.includes("--rehearse"), send = argv.includes("--send") || local;
const rpc = new Rpc(local ? argv[argv.indexOf("--rehearse") + 1] : undefined, local), say = (...t) => console.log(...t);

const A = {
  vault: artifact("PactolusVaultV9.sol", "PactolusVaultV9"), module: artifact("PactolusVaultV9.sol", "PactolusVaultV9Module"), math: artifact("PactolusMathV9.sol", "PactolusMathV9"),
  check: artifact("PactolusCheckV9.sol", "PactolusCheckV9"), factory: artifact("PactolusFactoryV9.sol", "PactolusFactoryV9"), token: artifact("TestToken.sol", "TestToken"),
  trader: artifact("PactolusVaultV3Fork.t.sol", "Att"), hyper: HYPER(),
};
const ABI = [...A.vault.abi, ...A.check.abi, ...A.hyper.abi].filter((x) => x.type === "error"), PMI = parseAbi(["function initialize((address,address,uint24,int24,address),uint160) returns (int24)"]);
const init = (a, args) => encodeDeployData({ abi: a.abi, bytecode: a.bytecode.object, args });

await rpc.chain();
let mocks;
if (local) mocks = await standIns(); // the local copy has no HyperCore
const info = await rpc.perpInfo(PERP);
if (info.name !== COIN) throw new Error(`perp ${PERP} is ${info.name}, not ${COIN}`);
if ((await rpc.ask("eth_getCode", [PM, "latest"])) === "0x") throw new Error("no PoolManager here");
const [mark, oracle] = [await rpc.price(MARK, PERP), await rpc.price(ORACLE, PERP)];
say(`${COIN}: mark ${mark}, oracle ${oracle} (raw, ${6 - info.szDecimals} decimals)`);
{ const d = mark > oracle ? mark - oracle : oracle - mark; if (d * 10_000n > oracle * 100n) throw new Error("mark and oracle price are more than 1% apart: the contract would refuse. Not the moment for this run."); }
const viewCode = await new Reader(MAINNET).code(VIEW);
if (keccak256(viewCode) !== VIEW_HASH) throw new Error("StateView is not the code this run was written for");

const key = local ? "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80" /* anvil's public first key */
  : send ? readFileSync(process.env.RUN_KEY_FILE, "utf8").trim() : generatePrivateKey();
const own = privateKeyToAccount(key.startsWith("0x") ? key : `0x${key}`), from = (word) => privateKeyToAccount(keccak256(concat([key.startsWith("0x") ? key : `0x${key}`, toHex(word)])));
const second = from("pactolus hyper test: second key"), user = from("pactolus hyper test: user");
const gasPrice = BigInt(await rpc.ask("eth_gasPrice"));
let spent = 0n;

if (!send) {
  say("\nDry run. With --send this would happen:");
  let sum = 0;
  const c = creation(config(true)), parts = [["StateView", copyOf(viewCode)], ["test token", init(A.token, ["tBTC", 8])], ["test token", init(A.token, ["tUSD", 6])], ["PactolusHyperPrice", c], ["module", init(A.module, [])], ["math", init(A.math, [])]];
  for (const [name, data] of parts) { const g = Number(await rpc.ask("eth_estimateGas", [{ from: own.address, data }])); sum += g; say(`  deploy ${name}: ${g} gas`); }
  const more = 15_000_000; // the other deploys and all later steps, as measured in the rehearsal
  say(`  deploy vault code, factory, both checks and the trader; make pool and vault; refresh, deposit, attack, withdraw: about ${more / 1e6}m gas\n  in all about ${((sum + more) * Number(gasPrice) / 1e18).toFixed(4)} HYPE at ${Number(gasPrice) / 1e9} gwei`);
  process.exit(0);
}

// ------------------------------------------------------------------ 1. deploy
const have = BigInt(await rpc.ask("eth_getBalance", [own.address, "latest"]));
if (have < 60_000_000n * gasPrice) throw new Error(`too little gas money: ${have} wei`);
say(`\n1. Deploy, from ${own.address}`);
const view = await deploy("StateView (copy of Uniswap's)", copyOf(viewCode));
const [x, y] = [await deploy("tBTC", init(A.token, ["tBTC", 8])), await deploy("tUSD", init(A.token, ["tUSD", 6]))];
const assetIs0 = BigInt(x) < BigInt(y), [c0, c1] = assetIs0 ? [x, y] : [y, x], cfg = config(assetIs0), unit = { ...cfg };
const hyper = await deploy("PactolusHyperPrice", creation(cfg));
const check = await deploy("PactolusCheckV9", init(A.check, [own.address, second.address, hyper, 3600, 900, 100]));
const module = await deploy("module", init(A.module, [])), math = await deploy("math", init(A.math, []));
const impl = await deploy("vault code", init(A.vault, [module]));
const factory = await deploy("factory", init(A.factory, [PM, view, impl, math, own.address, own.address, own.address, 1000, 0, 2n ** 200n, 3600, [], check]));
const pool = { currency0: c0, currency1: c1, fee: 3000, tickSpacing: 60, hooks: ZERO };
const trader = await deploy("trader", init(A.trader, [PM, view, pool]));
const start = sqrtPrice((await rpc.price(MARK, PERP) + await rpc.price(ORACLE, PERP)) / 2n, unit);
await tx("pool at Hyperliquid's price", own, PM, encodeFunctionData({ abi: PMI, functionName: "initialize", args: [[c0, c1, 3000, 60, ZERO], start] }));
await call("vault", own, A.factory, factory, "createVault", [pool, 1200]);
const vault = (await rpc.read(A.factory.abi, factory, "allVaults"))[0];
say(`   vault ${vault}`);
for (const to of [trader, user.address]) for (const [t, n] of [[x, 10n ** 20n], [y, 10n ** 22n]]) await call(`play money for ${to === trader ? "trader" : "user"}`, own, A.token, t, "mint", [to, n]);
for (const a of [second, user]) await tx("gas money", own, a.address, "0x", { value: 6_000_000n * gasPrice });
for (const t of [x, y]) await call("approve", user, A.token, t, "approve", [vault, 2n ** 200n]);
const tick = Number((await rpc.read(A.vault.abi, vault, "sqrtPrice"))[1]), l = Math.floor(tick / 60) * 60;
await call("liquidity of others", own, A.trader, trader, "liq", [l - 6000, l + 6000, 10n ** 13n]);

// ------------------------------------------------------------------ 2. what must work
say("\n2. A deposit from an ordinary wallet, with no access list");
const keeper = new Refresher({ rpc, to: hyper, key, log: say });
await keeper.start();
const d0 = assetIs0 ? 10n ** 7n : 5_000n * 10n ** 6n, d1 = assetIs0 ? 5_000n * 10n ** 6n : 10n ** 7n; // 0.1 BTC and 5,000 dollars
const deposit = [A.vault, vault, "deposit", [d0, d1, 0n, user.address]];
await post(await price());
await refused("before the first refresh", user, deposit, "NoHyperPrice");
if (!(await refresh())) throw new Error("the first refresh was refused: see above, and try again later");
await refused("after one refresh", user, deposit, "TooFewMoments");
await hold(170);
await post(await price());
await call("deposit", user, ...deposit);
say(`   the user has ${await rpc.read(A.vault.abi, vault, "balanceOf", [user.address])} shares`);

// ------------------------------------------------------------------ 3. refresh without its access list
say("\n3. A refresh without an access list");
const before = await stored();
if (mocks) await mocks.undeclared(true);
await refused("asked first", own, [A.hyper, hyper, "refresh", []], "NoRead", true);
await fails("sent all the same", own, hyper, encodeFunctionData({ abi: A.hyper.abi, functionName: "refresh" }), 300_000n);
if (mocks) await mocks.undeclared(false);
if (await stored() !== before) throw new Error("something was stored");
say("   nothing was stored");

// ------------------------------------------------------------------ 4. both keys lie
say("\n4. Both keys walk 3% away from the market together, and the pool with them (about six minutes)");
const far = sqrtPrice((await rpc.price(ORACLE, PERP)) * (assetIs0 ? 97n : 103n) / 100n, unit); // down in the pool's own direction
for (;;) {
  await hold(61);
  const r = await rpc.read(A.vault.abi, vault, "refSqrtPriceX96"), step = r * 9_978n / 10_000n, to = step < far ? far : step;
  await call("push the pool", own, A.trader, trader, "swapTo", [to]);
  await post(to);
  await call("reference", own, A.vault, vault, "postReferencePrice", [to]);
  if (to === far) break;
}
await refresh();
const [ok, reason] = await rpc.read(A.check.abi, check, "passes", [vault, far]);
say(`   would the vault act there: ${ok} (${why({ data: reason }, ABI)})`);
await refused("deposit", user, deposit, "HyperDisagrees");
await refused("compound", user, [A.vault, vault, "compound", []], "HyperDisagrees");

// ------------------------------------------------------------------ 5. nobody refreshes, and out
say("\n5. Nobody refreshes for three minutes; then the user leaves");
await wait(185);
await refused("deposit", user, deposit, "NoHyperPrice");
const shares = await rpc.read(A.vault.abi, vault, "balanceOf", [user.address]);
await call("withdraw everything", user, A.vault, vault, "withdraw", [shares, 0n, 0n, user.address]);
if (await rpc.read(A.vault.abi, vault, "balanceOf", [user.address]) !== 0n) throw new Error("shares are left");
say(`\nDone. All as expected. ${spent} gas, ${(Number(spent * gasPrice) / 1e18).toFixed(5)} HYPE.\nhyper ${hyper}\ncheck ${check}\nvault ${vault}`);

// ------------------------------------------------------------------ helpers
function config(is0) { return settings({ perp: PERP, szDecimals: info.szDecimals, assetDecimals: 8, assetIs0: is0 }); }
function copyOf(code) { const n = (code.length - 2) / 2; return `0x61${n.toString(16).padStart(4, "0")}80600a3d393df3${code.slice(2)}`; } // a deploy that returns these bytes
function Reader(url) { this.code = async (a) => (await (await fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_getCode", params: [a, "latest"] }) })).json()).result; }
async function signSend(who, t) {
  const nonce = Number(await rpc.ask("eth_getTransactionCount", [who.address, "latest"]));
  const raw = await who.signTransaction({ type: "eip1559", chainId: CHAIN, nonce, maxFeePerGas: gasPrice * 3n, maxPriorityFeePerGas: 0n, ...t });
  const hash = await rpc.ask("eth_sendRawTransaction", [raw]);
  for (let i = 0; i < 60; i++) { const r = await rpc.ask("eth_getTransactionReceipt", [hash]); if (r) { spent += BigInt(r.gasUsed); return { ...r, nonce, hash }; } await sleep(local ? 20 : 500); }
  throw new Error(`no receipt for ${hash}: look it up before you go on`);
}
async function tx(name, who, to, data, { value = 0n } = {}) {
  let gas;
  try { gas = BigInt(await rpc.ask("eth_estimateGas", [{ from: who.address, ...(to && { to }), data, value: `0x${value.toString(16)}` }])); } catch (e) { throw new Error(`${name}: ${why(e, ABI)}`); }
  const r = await signSend(who, { to, data, value, gas: gas * 13n / 10n });
  if (r.status !== "0x1") throw new Error(`${name} failed: ${r.hash}`);
  say(`   ${name}: ${Number(r.gasUsed)} gas, ${r.hash}`);
  return r;
}
async function deploy(name, data) { const r = await tx(name, own, null, data), a = getContractAddress({ from: own.address, nonce: BigInt(r.nonce) }); say(`      at ${a}`); return a; }
function call(name, who, a, to, functionName, args) { return tx(name, who, to, encodeFunctionData({ abi: a.abi, functionName, args })); }
async function refused(name, who, [a, to, functionName, args], error, estimate = false) {
  let no;
  try { await rpc.ask(estimate ? "eth_estimateGas" : "eth_call", [{ from: who.address, to, data: encodeFunctionData({ abi: a.abi, functionName, args }) }, "latest"]); } catch (e) { if (!e.answered) throw e; no = why(e, ABI); }
  if (!no?.startsWith(error)) throw new Error(`${name}: ${no ?? "went through"}, expected ${error}`);
  say(`   ${name}: refused, ${no}`);
}
async function fails(name, who, to, data, gas) { const r = await signSend(who, { to, data, gas }); if (r.status !== "0x0") throw new Error(`${name}: went through`); say(`   ${name}: failed as it must, ${r.hash}`); }
async function price() { return (await rpc.read(A.vault.abi, vault, "sqrtPrice"))[0]; }
async function post(p) { const at = BigInt(await rpc.now()); return call("second key", second, A.check, check, "post", [[vault], [p], at]); }
async function refresh() { const t = await keeper.round(); say(`   ${t}`); return !/FAILED|NOT/.test(t); } // a price Hyperliquid itself disagrees about is not stored: the next round tries again
/** Waits, and keeps the price fresh meanwhile. */
async function hold(s) { for (const end = await rpc.now() + s; ; ) { const left = end - await rpc.now(); if (left <= 0) break; await wait(Math.min(left, 20)); await refresh(); } }
async function wait(s) { if (local) { await rpc.ask("evm_increaseTime", [s]); await rpc.ask("evm_mine"); } else { const end = await rpc.now() + s; while (await rpc.now() < end) await sleep(3000); } }
async function stored() { return String(await Promise.all(["0x0", "0x1"].map((s) => rpc.ask("eth_getStorageAt", [hyper, s, "latest"])))); }
/** Local copy only: stand-ins for the reads, with the testnet's prices of this moment. */
async function standIns() {
  const real = new Rpc(), m = artifact("CoreMocks.sol", "MockRead"), c = artifact("CoreMocks.sol", "MockClock"), me = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266";
  const data = (await real.ask("eth_call", [{ to: PERP_INFO, data: encodeAbiParameters(parseAbiParameters("uint32"), [PERP]) }, "latest"])).slice(2), n = (data.length / 2).toString(16).padStart(4, "0");
  await rpc.ask("anvil_setCode", [PERP_INFO, `0x61${n}80600a3d393df3${data}`]); // returns these bytes, whatever it is asked
  await rpc.ask("anvil_setCode", ["0x0000000000000000000000000000000000000E15", c.deployedBytecode.object]);
  const set = async (to, functionName, args) => { await rpc.ask("eth_sendTransaction", [{ from: me, to, data: encodeFunctionData({ abi: m.abi, functionName, args }) }]); };
  for (const a of [MARK, ORACLE]) { await rpc.ask("anvil_setCode", [a, m.deployedBytecode.object]); await set(a, "setPrice", [BigInt(PERP), await real.price(a, PERP)]); }
  return { undeclared: (on) => set(MARK, "setMode", [on ? 1 : 0]) };
}
