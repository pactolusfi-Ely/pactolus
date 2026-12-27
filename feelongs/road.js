// Carries USDC from Elysium TESTNET to the user's own account on Hyperliquid's TESTNET, over contracts/src/FeeRoad.sol.
//
//   Elysium: road.push()  ->  wait until the rollup is confirmed  ->  HyperEVM: claim, anybody may  ->  HyperEVM: road.push()
//
// Nothing about the money is written down here: every look reads both chains anew. So a crash loses nothing. A repeat cannot send twice
// either: a push moves the whole balance, and the bridge pays each trip once. The bot's key only pays the gas and never holds the USDC.

import { readFileSync } from "node:fs";
import { concat, decodeAbiParameters, decodeErrorResult, decodeEventLog, decodeFunctionData, decodeFunctionResult, encodeAbiParameters, encodeFunctionData, getContractAddress, parseAbi, parseAbiParameters, parseEventLogs, toEventSelector } from "viem";
import { setTimeout as pauseFor } from "node:timers/promises";
import { RPC } from "./elysium.js";
import { dollars, usd } from "./rules.js";

export const HYPER_RPC = "https://rpc.hyperliquid-testnet.xyz/evm", MIN_TRIP = 5_000_000n;
const DEPLOYER = "0x4e59b44847b379578588920cA78FbF26c0B4956C", SALT = `0x${"00".repeat(32)}`;
const ELYSIUM_USDC = "0x7D29d8047B905000459c0E80c34a26CeedcB47b2", USDC = "0x2B3370eE501B4a559b57D449569354196457D8Ab", GATEWAY = "0x792487eF5E423104bec94e8c58E814e5E0450cEA", CIRCLE = "0x0B80659a4076E9E93C7DbE0f10675A16a3e5C206";
const ROLLUP = "0xEbf08e34941fd93a0Fc1cD89dbBF7447267039Df", OUTBOX = "0x87391D602aaffB3Fe8051EcCDb75d6EEe8C31060";
const ARB_SYS = "0x0000000000000000000000000000000000000064", NODE = "0x00000000000000000000000000000000000000C8";
export const ABI = parseAbi([
  "function push() returns (uint256)", "function moved() view returns (uint256)", "function account() view returns (address)", "event Moved(uint256 amount, uint256 trip)",
  "function tripCount() view returns (uint256)", "function trips(uint256) view returns (uint128 amount, uint64 time)", "function stopped() view returns (bool)", "function proven() view returns (bool)",
  "error WrongChain()", "error BadAccount()", "error TooLittle()", "error NoAccountYet()", "error NotMoved()", "error IsStopped()", "error NotProven()", "error Error(string)",
  // FeeBox.sol, and what a V9 vault and its second price key may answer to it
  "function owner() view returns (address)", "function road() view returns (address)", "function vault() view returns (address)", "function bot() view returns (address)", "function sent() view returns (uint256)", "function collect(uint256 minUsdc) returns (uint256)",
  "error NotBot()", "error NoRoad()", "error OldPrice()", "error PriceMoved()", "error DepositTouched()", "error Slippage()", "error NothingYet()", "error NoFreshPrice()", "error CheckDisagrees()", "error OneKeyForBoth()",
  "function balanceOf(address) view returns (uint256)",
  // HomeAccount.sol
  "function profit() view returns (int256)", "function pull() returns (uint256)", "function send(uint256 maxGas, uint256 gasPriceBid) payable returns (uint256)", "function invest(uint256 most, uint256 minShares) returns (uint256)",
  "function pulled() view returns (uint256)", "function invested() view returns (uint256)", "function feeBox() view returns (address)", "function least() view returns (uint256)", "function kept() view returns (uint256)",
  "error OnItsWay()", "error NoProfit()", "error OtherPosition()", "error CannotRead()", "error Ticket()", "error BadFeeBox()", "error NotOwner()", "error Busy()",
  "event L2ToL1Tx(address caller, address indexed destination, uint256 indexed hash, uint256 indexed position, uint256 arbBlockNum, uint256 ethBlockNum, uint256 timestamp, uint256 callvalue, bytes data)",
  "function finalizeInboundTransfer(address token, address from, address to, uint256 amount, bytes data)",
  "function latestConfirmed() view returns (bytes32)", "function isSpent(uint256) view returns (bool)",
  "struct Assertion { uint64 firstChildBlock; uint64 secondChildBlock; uint64 createdAtBlock; bool isFirstChild; uint8 status; bytes32 configHash; }",
  "function getAssertion(bytes32) view returns (Assertion)",
  "function constructOutboxProof(uint64 size, uint64 leaf) view returns (bytes32 send, bytes32 root, bytes32[] proof)",
  "function executeTransaction(bytes32[] proof, uint256 index, address l2Sender, address to, uint256 l2Block, uint256 l1Block, uint256 l2Timestamp, uint256 value, bytes data)",
]);
const CREATED = toEventSelector("AssertionCreated(bytes32,bytes32,((bytes32,bytes32,(bytes32,uint256,address,uint64,uint64)),((bytes32[2],uint64[2]),uint8,bytes32),((bytes32[2],uint64[2]),uint8,bytes32)),bytes32,uint256,bytes32,uint256,address,uint64)");
const STATE = "((bytes32[2] hashes, uint64[2] numbers) globalState, uint8 machine, bytes32 history)";
const ASSERTED = parseAbiParameters(`((bytes32, bytes32, (bytes32, uint256, address, uint64, uint64)), ${STATE}, ${STATE}), bytes32, uint256, bytes32, uint256, address, uint64`);

const same = (a, b) => a.toLowerCase() === b.toLowerCase();
export const creationOf = (owner, account = owner) => concat([JSON.parse(readFileSync(new URL("./road.json", import.meta.url), "utf8")).creation, encodeAbiParameters(parseAbiParameters("address, address"), [owner.toLowerCase(), account.toLowerCase()])]);
/** The road to an account, on both chains, before it is there too. The address contains the code, the wallet that may use the safety exit
 *  and the account, so it cannot be another's. */
export const roadOf = (owner, account = owner) => getContractAddress({ opcode: "CREATE2", from: DEPLOYER, salt: SALT, bytecode: creationOf(owner, account) });
export const wallet = (code) => code === "0x" || /^0xef0100[0-9a-f]{40}$/i.test(code);

/** One chain: reads, and sends with the bot's key. */
export class Chain {
  #bot; #id = 0;
  constructor({ rpc, id, bot = null, local = false, sleep = pauseFor, timeoutMs = 10_000 }) {
    if (rpc !== { 99801: RPC, 998: HYPER_RPC }[id] && !(local && /^http:\/\/127\.0\.0\.1:\d+$/.test(rpc))) throw new Error("Refused: this only works with the two testnets.");
    Object.assign(this, { rpc, id, sleep, timeoutMs }); this.#bot = bot;
  }
  async ask(method, params) {
    for (let i = 0; ; i++) {
      const r = await fetch(this.rpc, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: ++this.#id, method, params }), redirect: "error", signal: AbortSignal.timeout(this.timeoutMs) });
      const a = r.ok ? await r.json() : { error: { code: r.status, message: `The network answered ${r.status}` } };
      if (!a.error) return a.result;
      if ((a.error.code === -32005 || a.error.code === 429) && i < 3) { await this.sleep(2_000 * (i + 1)); continue; }   // asked too often: that call was not taken
      throw Object.assign(new Error(a.error.message ?? "refused"), { data: a.error.data });
    }
  }
  async read(to, functionName, args = []) { return decodeFunctionResult({ abi: ABI, functionName, data: await this.ask("eth_call", [{ to, data: encodeFunctionData({ abi: ABI, functionName, args }) }, "latest"]) }); }
  get bot() { return this.#bot?.address ?? null; }
  async there(address) { return (await this.ask("eth_getCode", [address, "latest"])) !== "0x"; }
  async check() { if (Number(await this.ask("eth_chainId", [])) !== this.id) throw new Error(`This is not chain ${this.id}. Nothing is sent.`); }

  /** Sends and waits for the block. Without an answer it throws, and the next look sees on the chain what became of it. */
  async send(to, data, value = 0n) {
    if (!this.#bot) throw new Error("No bot key: this can only look.");
    await this.check();
    const from = this.#bot.address, call = { from, to, data, value: `0x${value.toString(16)}` }; let gas;
    try { await this.ask("eth_call", [call, "latest"]); gas = await this.ask("eth_estimateGas", [call]); } catch (e) { throw new Error(`Not sent: ${reason(e)}`); }
    const price = BigInt(await this.ask("eth_gasPrice", [])), nonce = Number(await this.ask("eth_getTransactionCount", [from, "latest"])), tip = price / 10n;
    const signed = await this.#bot.signTransaction({ type: "eip1559", chainId: this.id, to, data, value, nonce, gas: (BigInt(gas) * 5n) / 4n, maxFeePerGas: price * 2n + tip, maxPriorityFeePerGas: tip });
    const hash = await this.ask("eth_sendRawTransaction", [signed]);
    for (let i = 0; i < 30; i++) {
      const r = await this.ask("eth_getTransactionReceipt", [hash]);
      if (r) { if (r.status !== "0x1") throw new Error("The transaction failed in its block. Nothing moved."); return hash; }
      await this.sleep(1_000);
    }
    throw new Error("The transaction is not in a block yet. Look again later.");
  }
}
const WHY = {
  NoAccountYet: "the Hyperliquid account does not exist yet", TooLittle: "there is nothing to move", IsStopped: "you stopped the road", NotProven: "you have not confirmed yet that Circle's deposits reach your home account", NothingYet: "no new fees", NotBot: "this is not the bot your fee box allows",
  OldPrice: "the vault's price is old", NoFreshPrice: "the second key's price is old", PriceMoved: "the pool is away from the vault's price", CheckDisagrees: "the pool is away from the second key's price",
  Slippage: "the sale would bring too little", DepositTouched: "the vault asked for more than the fees: your deposit was not touched", NoRoad: "the road is not built yet",
  OnItsWay: "the last one is still on its way", NoProfit: "there is no realised profit", OtherPosition: "the account has a position the home account does not know", CannotRead: "Hyperliquid's numbers cannot be read", BadFeeBox: "no fee box is set",
};
export function reason(e) {
  try { const d = decodeErrorResult({ abi: ABI, data: e.data }); return d.errorName === "Error" ? d.args[0] : WHY[d.errorName] ?? d.errorName; } catch { return String(e.message).slice(0, 160); }
}

export class Road {
  #paid = new Set(); #trips = new Map(); #seen = 0n;
  /** elysium, hyper: Chain. api: Client of exchange.js, only to read. */
  constructor({ elysium, hyper, api, account, owner = account, log = () => {}, hook = () => {} }) {
    if (elysium.id !== 99801 || hyper.id !== 998) throw new Error("The road goes from Elysium's testnet to HyperEVM's testnet.");
    if (!/^0x[0-9a-fA-F]{40}$/.test(account ?? "")) throw new Error("Put your HyperCore account (address) into config.json first.");
    Object.assign(this, { elysium, hyper, api, account, owner, log, hook, address: roadOf(owner, account) });
  }

  /** Every withdrawal of this road, by the bridge's number. */
  async trips() {
    const top = BigInt(await this.elysium.ask("eth_blockNumber", []));
    const logs = parseEventLogs({ abi: ABI, eventName: "Moved", logs: await this.elysium.ask("eth_getLogs", [{ address: this.address, fromBlock: `0x${this.#seen.toString(16)}`, toBlock: `0x${top.toString(16)}` }]) });
    for (const hash of new Set(logs.map((l) => l.transactionHash))) {
      const r = await this.elysium.ask("eth_getTransactionReceipt", [hash]); let found = 0;
      for (const l of r.logs.filter((x) => same(x.address, ARB_SYS))) {
        let t; try { t = decodeEventLog({ abi: ABI, eventName: "L2ToL1Tx", topics: l.topics, data: l.data }).args; } catch { continue; }
        if (!same(t.destination, GATEWAY)) continue;
        const { functionName, args } = decodeFunctionData({ abi: ABI, data: t.data });
        if (functionName !== "finalizeInboundTransfer" || !same(args[0], USDC) || !same(args[1], this.address) || !same(args[2], this.address)) continue;
        this.#trips.set(t.position, { ...t, amount: args[3] }); found += 1;
      }
      if (found !== logs.filter((l) => l.transactionHash === hash).length) throw new Error(`The withdrawal in ${hash} cannot be read. Look at it before going on.`);
    }
    this.#seen = top > 1_000n ? top - 1_000n : 0n;             // a little overlap, for a block that was replaced
    return [...this.#trips.values()].sort((a, b) => (a.position < b.position ? -1 : 1));
  }
  async open() {
    const out = [];
    for (const t of await this.trips()) if (!this.#paid.has(t.position)) { if (await this.hyper.read(OUTBOX, "isSpent", [t.position])) this.#paid.add(t.position); else out.push(t); }
    return out;
  }
  /** Up to which withdrawal HyperEVM has confirmed Elysium. */
  async confirmed() {
    const hash = await this.hyper.read(ROLLUP, "latestConfirmed"), { createdAtBlock } = await this.hyper.read(ROLLUP, "getAssertion", [hash]), at = `0x${createdAtBlock.toString(16)}`;
    const [log] = await this.hyper.ask("eth_getLogs", [{ address: ROLLUP, fromBlock: at, toBlock: at, topics: [CREATED, hash] }]);
    if (!log) throw new Error("The confirmed state of Elysium is not to be found on HyperEVM.");
    const [[, , after]] = decodeAbiParameters(ASSERTED, log.data), [block, root] = after.globalState.hashes, b = await this.elysium.ask("eth_getBlockByHash", [block, false]);
    if (!b || !same(b.sendRoot, root)) throw new Error("Elysium and HyperEVM do not agree about the withdrawals.");
    return { count: BigInt(b.sendCount), root };
  }
  async claim(t, { count, root }) {
    const [, r, proof] = await this.elysium.read(NODE, "constructOutboxProof", [count, t.position]);
    if (!same(r, root)) throw new Error("The proof does not fit what HyperEVM has confirmed.");
    return this.hyper.send(OUTBOX, encodeFunctionData({ abi: ABI, functionName: "executeTransaction", args: [proof, t.position, t.caller, t.destination, t.arbBlockNum, t.ethBlockNum, t.timestamp, t.callvalue, t.data] }));
  }

  /** Where the money is now. */
  async look() {
    const { address } = this, [here, there] = [await this.elysium.there(address), await this.hyper.there(address)];
    const open = here ? await this.open() : [], { count } = open.length ? await this.confirmed() : { count: 0n };
    return {
      address, here, there, onElysium: await this.elysium.read(ELYSIUM_USDC, "balanceOf", [address]), onHyperEvm: await this.hyper.read(USDC, "balanceOf", [address]),
      waiting: open.map((t) => ({ amount: t.amount, position: t.position, ready: t.position < count })), delivered: there ? await this.hyper.read(address, "moved") : 0n,
      stopped: [here && await this.elysium.read(address, "stopped") && "Elysium", there && await this.hyper.read(address, "stopped") && "HyperEVM"].filter(Boolean),
    };
  }

  /** Right chains, an account that exists, an owner who can use the road's safety exit on both chains: a wallet with a key. And if the
   *  account is a contract, it must be that owner's HomeAccount, there on both chains, or nobody could get the money out again. */
  async ready() {
    await this.elysium.check(); await this.hyper.check();
    const role = await this.api.info({ type: "userRole", user: this.account });
    if (!role?.role || role.role === "missing") throw new Error("Your account does not exist on Hyperliquid's testnet yet. Nothing is sent before it does.");
    if (this.sure) return;
    for (const c of [this.elysium, this.hyper]) {
      if (!wallet(await c.ask("eth_getCode", [this.owner, "latest"]))) throw new Error("Your wallet is a contract. It may not exist on both chains, and then nobody could use the safety exit. Use an ordinary wallet.");
      if (same(this.owner, this.account)) continue;
      if (!(await c.there(this.account))) throw new Error(`Your home account is not there on ${c === this.hyper ? "HyperEVM" : "Elysium"} yet. See: node cli.js home --elysium`);
      if (!same(await c.read(this.account, "owner"), this.owner) || !same(await c.read(this.account, "road"), this.address)) throw new Error("The home account belongs to somebody else, or its road is another one.");
    }
    this.sure = true;
  }
  async build(chain) {
    if (await chain.there(this.address)) return;
    await chain.send(DEPLOYER, concat([SALT, creationOf(this.owner, this.account)])); this.log(`The road is built on ${chain === this.hyper ? "HyperEVM" : "Elysium"}.`); this.hook("built");
  }
  /** A wallet's deposits arrive. For a home account the owner has to have seen one: on the testnet Circle loses them silently. */
  async proven() {
    if (same(this.owner, this.account)) return true;
    await this.build(this.hyper); if (await this.hyper.read(this.address, "proven")) return true;
    if (!this.told) this.log(`Nothing is handed over: ${WHY.NotProven}. See setProven in the README. The money waits on the road, and exit gives it back to you.`); this.told = true; return false;
  }
  async halted(chain, name) { const on = await chain.read(this.address, "stopped"); if (on) this.log(`You stopped the road on ${name}. The money waits there for you.`); return on; }

  /** The last trip handed to Circle, if Hyperliquid's record does not show its credit. It can refuse one silently, also for a wallet whose
   *  earlier deposits came (seen on the testnet on 2026-12-27). Then what comes later must not follow it. */
  async uncredited() {
    const a = new Arrivals({ hyper: this.hyper, api: this.api, account: this.account, owner: this.owner }), n = await a.count(); if (!n) return null;
    const t = await a.trip(n - 1); return (await a.credit(t, [])) ? null : t;
  }
  async lastCame() {
    const t = await this.uncredited(); if (!t) return true;
    if (!this.warned && Date.now() - t.time > 120_000) { this.warned = true; this.log(`${dollars(t.amount)} was handed over at ${new Date(t.time).toISOString()} and is not on your Hyperliquid account. Until it is, nothing more is handed over. The money waits on the road, and exit gives it back to you.`); }
    return false;
  }

  /** Carries everything one step on where that is possible, the money nearest to its goal first. */
  async step() {
    await this.ready();
    const push = (chain) => chain.send(this.address, encodeFunctionData({ abi: ABI, functionName: "push" }));

    const open = (await this.elysium.there(this.address)) ? await this.open() : [];
    if (open.length) {
      const upTo = await this.confirmed();
      for (const t of open.filter((x) => x.position < upTo.count)) { await this.claim(t, upTo); this.log(`${dollars(t.amount)} claimed on HyperEVM.`); this.hook("claimed"); }
    }
    const landed = await this.hyper.read(USDC, "balanceOf", [this.address]);
    if (landed > 0n) { await this.build(this.hyper); if (!(await this.halted(this.hyper, "HyperEVM")) && await this.proven() && await this.lastCame()) { await push(this.hyper); this.log(`${dollars(landed)} handed to your Hyperliquid account.`); this.hook("delivered"); } }
    const fees = await this.elysium.read(ELYSIUM_USDC, "balanceOf", [this.address]);
    if (fees >= MIN_TRIP) { await this.build(this.elysium); if (!(await this.halted(this.elysium, "Elysium")) && await this.proven()) { await push(this.elysium); this.log(`${dollars(fees)} left Elysium.`); this.hook("left"); } }
    return this.look();
  }
}

/** What the ledger may count as fees: each push the road wrote down on HyperEVM, once Hyperliquid's own record shows its credit.
 *  Circle's credits carry no number of ours, so a push and a credit belong together by receiver, amount and time, and every credit is
 *  used once. A deposit of the user's own is no push of the road, so it is never counted. */
export class Arrivals {
  constructor({ hyper, api, account, owner = account, cacheMs = 0, now = Date.now }) { Object.assign(this, { hyper, api, account: account.toLowerCase(), address: roadOf(owner, account), cacheMs, now, asked: null }); }
  async count() {
    if (this.asked && this.now() - this.asked.at < this.cacheMs) return this.asked.n;
    const n = this.asked?.n || await this.hyper.there(this.address) ? Number(await this.hyper.read(this.address, "tripCount")) : 0;
    this.asked = { at: this.now(), n }; return n;
  }
  async trip(i) { const [amount, time] = await this.hyper.read(this.address, "trips", [BigInt(i)]); return { n: i, amount, time: Number(time) * 1000 }; }
  /** The hash of the credit that belongs to this push, or null. used: hashes that are taken. */
  async credit(trip, used) {
    const list = await this.api.info({ type: "userNonFundingLedgerUpdates", user: this.account, startTime: trip.time - 5_000 });
    const fits = (e) => { const d = e.delta; return d?.type === "send" && same(d.user, CIRCLE) && same(d.destination, this.account) && d.destinationDex === "" && d.token === "USDC" && usd(d.amount) === trip.amount && e.time >= trip.time - 5_000 && e.time <= trip.time + 3_600_000 && !used.includes(e.hash); };
    return (Array.isArray(list) ? list : []).filter(fits).sort((a, b) => a.time - b.time)[0]?.hash ?? null;
  }
}
export const roadText = (r) => [
  `Road             ${r.address}`,
  `On Elysium       ${dollars(r.onElysium)}${r.onElysium > 0n && r.onElysium < MIN_TRIP ? `, leaves from ${dollars(MIN_TRIP)}` : ""}`,
  `On the way       ${dollars(r.waiting.reduce((n, t) => n + t.amount, 0n))} in ${r.waiting.length} trip${r.waiting.length === 1 ? "" : "s"}, ${r.waiting.filter((t) => t.ready).length} ready to claim`,
  `On HyperEVM      ${dollars(r.onHyperEvm)}`,
  `Handed over      ${dollars(r.delivered)} to your Hyperliquid account so far`,
  ...(r.stopped?.length ? [`Stopped by you   on ${r.stopped.join(" and ")}`] : []),
].join("\n");
