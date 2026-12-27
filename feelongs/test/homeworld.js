// Owners with a home account on two pretend chains, for homes.test.js and timing.mjs: the REAL LongBox, HomeAccount, FeeRoad and FeeBox (chain.js,
// two.js). HyperCore, CoreWriter, the bridge and the vault are mocks.
import { mkdtempSync, readFileSync, rmSync } from "node:fs"; import { tmpdir } from "node:os"; import { join } from "node:path";
import { concat, decodeAbiParameters, encodeAbiParameters, encodeDeployData, encodeFunctionData, padHex, parseAbi, parseAbiParameters, toHex } from "viem"; import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { agentOf } from "./crowd.js"; import { elysium } from "./chain.js"; import { EL, HY, at, chain, made } from "./two.js"; import { homeCreation, homeOf } from "../home.js"; import { creationOf } from "../road.js"; import { Shared } from "../shared.js"; import { fromText } from "../store.js";

const LOOKS = ["profit", "pull"].map((f) => encodeFunctionData({ abi: made("HomeAccount.sol", "HomeAccount").abi, functionName: f }));
export const usd = (n) => BigInt(Math.round(n * 1e6)), WRITER = "0x3333333333333333333333333333333333333333", ROUTER = "0x1aAE2caD8B0249905492087EF230FcCEa3707C45", DEPLOYER = "0x4e59b44847b379578588920cA78FbF26c0B4956C", ZERO = padHex("0x", { size: 32 });
export const own = (n) => `0x${n.toString(16).padStart(2, "0").repeat(20)}`, SET = parseAbi(["function setBot(address)", "function setAllowance(uint256)", "function setLeverage(uint32)", "function setBrake(uint16,uint256)", "function setTakeProfit(uint32,uint16)", "function pause()"]);
export async function setup() {
  const w = await elysium(), key = privateKeyToAccount(generatePrivateKey()), dir = mkdtempSync(join(tmpdir(), "homes-")), E = made("HomeAccount.sol", "HomeAccount").abi; w.key = key; w.dir = dir; w.said = [];
  const hy = w.hy = await chain(998, [[HY, "FeeRoad.t.sol", "Token"], [at(0x810), "FeeRoad.t.sol", "Exists"], ...[0x803, 0x806, 0x80f, 0x813].map((n) => [at(n), "HomeAccount.t.sol", "MockReads"]), [WRITER, "HomeAccount.t.sol", "MockWriter"], [ROUTER, "HomeAccount.t.sol", "MockHyperRouter"]], key, async (m, p, c) => { const x = await w.odd998?.(m, p, c); if (x === undefined && m === "eth_call" && LOOKS.includes(p[0].data.slice(0, 10)) && w.people.has(p[0].to.toLowerCase())) await w.sync(p[0].to.toLowerCase()); return x ?? (m === "eth_gasPrice" ? "0x5f5e100" : undefined); }, ["--base-fee", "50000000"]);
  await w.rpc("anvil_setBalance", [key.address, toHex(10n ** 20n)]); await w.rpc("anvil_setCode", [EL, made("FeeRoad.t.sol", "Token").deployedBytecode.object]);
  const deploy = async (file, name, args) => (await w.from(own(9), { data: encodeDeployData({ abi: made(file, name).abi, bytecode: made(file, name).bytecode.object, args }) })).contractAddress, pool = await deploy("FeeBox.t.sol", "MockPool", []), vault = await deploy("HomeAccount.t.sol", "DepositVault", [pool]), V = made("HomeAccount.t.sol", "DepositVault").abi;
  w.vault = (functionName, args) => w.from(own(9), { to: vault, data: encodeFunctionData({ abi: V, functionName, args }) }); w.fresh = () => w.vault("set", [792281625142643375935439n, 792281625142643375935439n, BigInt(Math.floor(w.t / 1000)) + 100_000n]);
  const read = async (rpc, to, f, args = []) => BigInt(await rpc("eth_call", [{ to, data: encodeFunctionData({ abi: parseAbi([`function ${f}(${args.map(() => "address")}) view returns (uint256)`]), args: args }) }, "latest"]));
  /** An owner with a home account, a fee box and a LongBox on it. */
  w.home = async (n, { bot = key.address, hyper = true, kept = "0", dollars = "0", rules = [], approve = true, version = 1, side = "long" } = {}) => {
    const owner = own(n), account = homeOf(owner, bot, [1], version).toLowerCase(), o = { owner, account }, code = concat([ZERO, homeCreation(owner, bot, [1], version)]), road = concat([ZERO, creationOf(owner, account)]);
    for (const c of [code, road]) await w.from(owner, { to: DEPLOYER, data: c }); if (hyper) for (const c of [code, road]) await hy.as(owner, DEPLOYER, c);
    o.set = (f, args, chain = hy) => (chain === hy ? hy.as(owner, account, encodeFunctionData({ abi: E, functionName: f, args })) : w.from(owner, { to: account, data: encodeFunctionData({ abi: E, functionName: f, args }) })); if (hyper) await o.set("setKept", [usd(+kept)]);
    o.fees = await deploy("FeeBox.sol", "FeeBox", [owner, vault, bot, account]); await o.set("setFeeBox", [o.fees], w); await w.vault("mint", [owner, 10n ** 21n]);
    w.join(account); if (dollars !== "0") w.fund(account, dollars);
    o.box = (await w.from(owner, { data: w.boxData([owner, account, key.address, 1, 2, w.table.max, 10n ** 12n], side) })).contractAddress.toLowerCase(); w.accountOf.set(o.box, account); if (approve) w.agents.set(agentOf(o.box), account);
    o.rule = (f, args) => w.from(owner, { to: o.box, data: encodeFunctionData({ abi: SET, functionName: f, args }) }); for (const r of rules) await o.rule(...r);
    o.shares = () => read(w.rpc, vault, "balanceOf", [o.fees]); o.on998 = () => hy.call(HY, "balanceOf", [account]); o.sync = () => sync(account); return o;
  };
  const gone = new Map(), had = w.withdrawable; w.withdrawable = (who) => (+had(who) - (gone.get(who) ?? 0)).toFixed(6);
  /** HyperEVM sees what is on HyperCore. */
  const sync = async (account) => {
    const p = w.people.get(account).paper.s.pos.HYPE ?? {}, size = (p.sz ?? 0n) / 1_000_000n, free = usd(+w.withdrawable(account)), cash = free + (p.raw ?? 0n), mark = BigInt(Math.round(+w.market.mark * 1e4)), a = (t, v) => encodeAbiParameters(parseAbiParameters(t), v);
    const set = (n, i, x) => hy.as(own(9), at(n), encodeFunctionData({ abi: parseAbi(["function set(bytes,bytes)"]), args: [i, x] }));
    await set(0x80f, a("uint32, address", [0, account]), a("int64, uint64, uint64, int64", [cash + size * mark, 0n, 0n, cash])); await set(0x813, a("address, uint32", [account, 1]), a("int64, uint64, int64, uint32, bool", [size, p.cost ?? 0n, 0n, 2, true])); await set(0x806, a("uint32", [1]), a("uint64", [mark])); await set(0x803, a("address", [account]), a("uint64", [free]));
  };
  /** A box on its owner's own wallet, as everywhere else. */
  w.plain = async (n, { dollars = "0", rules = [], side = "long" } = {}) => {
    const owner = own(n), o = { owner, account: owner }; if (!w.people.has(owner)) w.join(owner); if (dollars !== "0") w.fund(owner, dollars); o.box = (await w.from(owner, { data: w.boxData([owner, owner, key.address, 1, 2, w.table.max, 10n ** 12n], side) })).contractAddress.toLowerCase(); o.rule = (f, args) => w.from(owner, { to: o.box, data: encodeFunctionData({ abi: SET, functionName: f, args }) });
    w.accountOf.set(o.box, owner); w.agents.set(agentOf(o.box), owner); for (const [f, a] of rules) await w.from(owner, { to: o.box, data: encodeFunctionData({ abi: SET, functionName: f, args: a }) }); return o;
  };
  /** USDC for this account on Elysium, before the vault. */
  w.give = (o, n) => w.from(own(9), { to: EL, data: encodeFunctionData({ abi: parseAbi(["function mint(address,uint256)"]), functionName: "mint", args: [o.account, usd(n)] }) });
  w.sync = sync; w.asked = () => read(hy.rpc, WRITER, "count");
  /** HyperCore obeys the last request: the money leaves Hyperliquid and lands on HyperEVM. */
  w.obey = async (o) => { const [raw] = decodeAbiParameters([{ type: "bytes" }], await hy.rpc("eth_call", [{ to: WRITER, data: encodeFunctionData({ abi: parseAbi(["function last() view returns (bytes)"]) }) }, "latest"])), x = decodeAbiParameters(parseAbiParameters("address, address, uint32, uint32, uint64, uint64"), `0x${raw.slice(10)}`)[5] / 100n; gone.set(o.account, (gone.get(o.account) ?? 0) + Number(x) / 1e6); await hy.mint(o.account, x); await o.sync(); return x; };
  w.bridge = async (o) => { const n = await read(hy.rpc, ROUTER, "amount"); await w.from(own(9), { to: EL, data: encodeFunctionData({ abi: parseAbi(["function mint(address,uint256)"]), functionName: "mint", args: [o.account, n] }) }); return n; };
  w.shared = (more = {}) => new Shared({ dir, key, home: true, homeRpc: hy.client().rpc, local: true, rpc: w.elysiumUrl, url: w.url, behind: 0n, perMinute: 1e9, now: () => w.t, sleep: async (ms) => { w.t += ms; }, timeoutMs: 1_500, official: async (box) => agentOf(box), log: (t) => { w.said.push(t); }, ...more });
  w.rounds = async (s, n = 1, ms = 31_000) => { for (let i = 0; i < n; i++) { w.t += ms; await w.mine(); await s.round(); await s.homes?.going; } }; w.pub = () => JSON.parse(readFileSync(join(dir, "public.json"), "utf8")); w.book = () => fromText(readFileSync(join(dir, "book.json"), "utf8"));
  w.close = () => { hy.end(); w.end(); rmSync(dir, { recursive: true, force: true }); }; return w;
}
