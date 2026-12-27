// Sends the bot's orders through the user's box, a contract on Elysium TESTNET (contracts/src/LongBox.sol, or ShortBox.sol
// for a short: the same functions, where `buy` opens, a sale on the exchange, and `sell` buys back).
//
// A transaction that went through does not mean that HyperCore took the order. So its result is only a text for people, like the
// answer in exchange.js. What counts is read afterwards, from two places that must agree: Elysium's own view of HyperCore
// (EL1Read) and Hyperliquid's public API. "Unknown" never means "refused".

import { decodeAbiParameters, decodeErrorResult, encodeAbiParameters, encodeFunctionData, decodeFunctionResult, encodePacked, keccak256, numberToHex, padHex, parseAbi, parseAbiParameters, parseEventLogs, recoverAddress, toFunctionSelector } from "viem";
import { setTimeout as pauseFor } from "node:timers/promises";
import { e8 } from "./rules.js";
import { officialAgent } from "./keys.js";

export const RPC = "https://testnet-rpc.elysium.kinetiq.xyz", CHAIN = 99801;
export const BOX = parseAbi([
  "function owner() view returns (address)", "function account() view returns (address)", "function asset() view returns (uint32)", "function toE8() view returns (uint256)",
  "function state() view returns (address bot, uint32 leverage, bool paused, uint256 allowance, uint64 buys, uint64 closes, uint64 lastDeadline)",
  "function buyCloid(uint64) view returns (uint128)", "function closeAt(uint64) view returns (uint128 cloid, uint64 size, uint64 sentAt, uint64 deadline)",
  "function buy(uint64 number, uint64 size, uint64 limitPrice, uint64 deadline) returns (bytes32)", "function sendLeverage() returns (bytes32)",
  "function rules() view returns (uint32 targetBps, uint16 partBps, uint16 brakeBps, uint256 marginAllowance, uint64 sells)", "function sellCloid(uint64) view returns (uint128)",
  "function sellable(bool brake) view returns (uint64 size, uint64 limitPrice)", "function missingMargin() view returns (uint256)",
  "function signals() view returns (uint32 hours_, uint256 average, uint64 at, bool ready, uint16 dip, uint16 hold, uint256 waiting, uint16 trend, uint32 rest, uint64 soldAt)",
  "function buyable(bool dip) view returns (uint256)", "function sellableTrend() view returns (uint64 size, uint64 limitPrice)", "function observe()",
  "function buyDip(uint64 number, uint64 size, uint64 limitPrice, uint64 deadline) returns (bytes32)", "function sellTrend(uint64 number, uint64 size, uint64 limitPrice, uint64 deadline) returns (bytes32)",
  "function sell(uint64 number, bool brake, uint64 size, uint64 limitPrice, uint64 deadline) returns (bytes32)", "function addMargin(uint64 dollars) returns (bytes32)",
  "event Asked(bytes32 intent)", "event Answer(bytes32 indexed intent, uint8 status, uint64 height, uint128 filled, bytes signature)",
  "error WrongChain()", "error NotOwner()", "error NotBot()", "error IsPaused()", "error Refused(string why)", "error NotLive()",
]);
const REGISTRY = "0x0000000000000000000000000000000000003335", CORE = "0x0000000000000000000000000000000000000E15", DECLARE = "0x0000000000000000000000000000000000000e16";
const CORE_ABI = parseAbi(["function requireLive(uint64) view returns (uint64 height, uint64 timeMs)", "function linkOf(address) view returns (uint256)"]);
const POSITION = parseAbiParameters("int64, uint64, int64, uint32, bool"), ORDER = parseAbiParameters("bool, (uint128, uint64, bool, uint64, uint64, uint8, bytes32, uint64, uint64, uint64), uint64, uint64");
const at = (n) => padHex(numberToHex(n), { size: 20 });
const MAX_AGE = 5_000n;

/** The reads the box makes in `buy` and `sell`, declared the way EL1Read wants it: a 32-byte input is its own key, a longer one is cut up. */
export function buyReads(account, asset) {
  const input = encodeAbiParameters(parseAbiParameters("address, uint32"), [account, asset]).slice(2), word = padHex(numberToHex(asset), { size: 32 });
  const key = (head, data) => `0x${(head + data).padEnd(64, "0")}`;
  return [
    { address: at(0x806), storageKeys: [word] }, { address: at(0x807), storageKeys: [word] },
    { address: DECLARE, storageKeys: [key("0000130040", input.slice(0, 54)), key("0001", input.slice(54, 114)), key("0002", input.slice(114))] },
  ];
}
/** `addMargin`, and a buy with a dip rule, also look at what is free on the account. */
const marginReads = (account, asset) => [...buyReads(account, asset), { address: at(0x803), storageKeys: [encodeAbiParameters(parseAbiParameters("address"), [account])] }];

const ANSWER_TAG = "0x2a1368862e617d382322c79e0f7c94968164f35d2de33208a35cc4480aa17a4e";
/** Who signed an answer. The layout was seen on the testnet, it is not published: see the README. */
export const signerOf = (box, a) => recoverAddress({ signature: a.signature, hash: keccak256(encodePacked(["bytes32", "uint256", "address", "bytes32", "uint8", "uint64", "uint128"], [ANSWER_TAG, BigInt(CHAIN), box, a.intent, a.status, a.height, a.filled])) });

/** Anybody can deliver a false answer. The true one comes too, so: ask this often, wait this many seconds, and see one signer only. */
const ASKS = 3, ASK_WAIT = 60;

export const unsent = (text) => Object.assign(new Error(text), { unsent: true });
export function reason(e) {
  try { const d = decodeErrorResult({ abi: BOX, data: e.data }); return d.errorName === "Refused" ? d.args[0] : { IsPaused: "it is paused", NotLive: "HyperCore's data is old" }[d.errorName] ?? d.errorName; } catch { return String(e.message).slice(0, 160); }
}

export class ElysiumClient {
  #bot; #id = 0;
  /** api: Client of exchange.js, only to read. bot: the account that may call `buy`. `local` is for the tests, like there. */
  constructor({ rpc = RPC, api, box, user, bot = null, short = false, local = false, timeoutMs = 10_000, sleep = pauseFor, official = officialAgent }) {
    if (official !== officialAgent && !local) throw new Error("Refused: only the published keys count.");
    if (rpc !== RPC && !(local && /^http:\/\/127\.0\.0\.1:\d+$/.test(rpc))) throw new Error("Refused: this only works with Elysium's testnet.");
    Object.assign(this, { rpc, api, box: box?.toLowerCase(), user, short, timeoutMs, sleep, official }); this.#bot = bot;
  }
  async ask(method, params) {
    const r = await fetch(this.rpc, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: ++this.#id, method, params }), redirect: "error", signal: AbortSignal.timeout(this.timeoutMs) });
    if (!r.ok) throw new Error(`Elysium answered ${r.status}`);
    const a = await r.json();
    if (a.error) throw Object.assign(new Error(a.error.message ?? "Elysium refused"), { data: a.error.data, answered: true });
    return a.result;
  }
  async chain() { if (Number(await this.ask("eth_chainId", [])) !== CHAIN) throw unsent("This is not Elysium's testnet. Nothing is sent."); }
  async raw(to, data) { return this.ask("eth_call", [{ to, data }, "latest"]); }
  async read(functionName, args = [], to = this.box, abi = BOX) { return decodeFunctionResult({ abi, functionName, data: await this.raw(to, encodeFunctionData({ abi, functionName, args })) }); }
  async state() {
    const [[bot, leverage, paused, allowance, buys, closes, lastDeadline], [targetBps, partBps, brakeBps, marginAllowance, sells]] = await Promise.all([this.read("state"), this.read("rules")]);
    return { bot, leverage, paused, allowance, buys, closes, lastDeadline: Number(lastDeadline), targetBps, partBps, brakeBps, marginAllowance, sells };
  }
  /** What one of the owner's rules allows now, by the contract's own look at HyperCore, or why nothing. */
  async #asked(functionName, args = []) {
    try { return { got: await this.read(functionName, args) }; }
    catch (e) { let d; try { d = decodeErrorResult({ abi: BOX, data: e.data }); } catch { throw e; } return { no: d.errorName === "Refused" ? d.args[0] : d.errorName }; }
  }
  /** The box's own average and the two rules that need it. */
  async signals() {
    const [hours, average, at, ready, dip, hold, waiting, trend, rest, soldAt] = await this.read("signals");
    return { hours, average, at: Number(at), ready, dip, hold, waiting, trend, rest, soldAt: Number(soldAt) * 1000 };
  }
  async buyable(dip) { const { got, no } = await this.#asked("buyable", [dip]); return no ? { no } : { dollars: got }; }
  async sellable(kind) { const { got, no } = kind === "trend" ? await this.#asked("sellableTrend") : await this.#asked("sellable", [kind === "brake"]); return no ? { no } : { size: got[0], limit: got[1] }; }
  async missingMargin() { const { got, no } = await this.#asked("missingMargin"); return no ? { no } : { dollars: got }; }
  async closeAt(n) { const [cloid, size, sentAt, deadline] = await this.read("closeAt", [BigInt(n)]); return { cloid: padHex(numberToHex(cloid), { size: 16 }), size, sentAt: Number(sentAt) - 5_000, deadline: Number(deadline) }; }
  live() { return this.read("requireLive", [MAX_AGE], CORE, CORE_ABI); }

  /** Is this the right box, on the right chain, for this account and market, with this bot, and is its agent approved? */
  async check(m) {
    const same = (a, b) => a.toLowerCase() === b.toLowerCase();
    await this.chain();
    const code = await this.ask("eth_getCode", [this.box, "latest"]); if (code === "0x") throw new Error("There is no contract at the box address in config.json.");
    if (!code.includes(toFunctionSelector("signals()").slice(2))) throw new Error("This box is an older one. Close its long there and make a new box, see the README.");
    if (code.includes(toFunctionSelector("isShort()").slice(2)) !== this.short) throw new Error(this.short ? "This box is for a long and not for a short." : "This box is for a short. This bot works for longs only, the shared bot works for both: see the README.");
    if (!same(await this.read("account"), this.user)) throw new Error("This box trades for another account than the one in config.json.");
    if ((await this.read("asset")) !== m.asset || (await this.read("toE8")) !== 10n ** BigInt(2 + m.szDecimals)) throw new Error(`This box is not made for ${m.coin}.`);
    if (!this.#bot || !same((await this.state()).bot, this.#bot.address)) throw new Error("This bot's key is not the one the box allows. Use setBot, see the README.");
    if ((await this.read("linkOf", [this.box], REGISTRY, CORE_ABI)) !== BigInt(this.user)) throw new Error("The box is not linked to the account.");
    const agent = await this.agent();
    if (!agent) throw new Error("It is not known yet who signs for the box. See the README: ask.");
    const role = await this.api.info({ type: "userRole", user: agent });
    if (role?.role !== "agent" || !same(role.data?.user ?? "", this.user)) throw new Error(`The box's agent ${agent} is not approved on Hyperliquid's testnet yet. See the README.`);
  }
  /** The address the published keys give, once every answer to the box's own questions was signed by it too. Anything else is an alarm. */
  async agent() {
    const logs = parseEventLogs({ abi: BOX, logs: await this.ask("eth_getLogs", [{ address: this.box, fromBlock: "0x0", toBlock: "latest" }]) });
    const asked = logs.filter((l) => l.eventName === "Asked"), ids = new Set(asked.map((l) => l.args.intent)), answered = new Set(), who = new Set();
    for (const l of logs) if (l.eventName === "Answer" && ids.has(l.args.intent)) { answered.add(l.args.intent); who.add(await signerOf(this.box, l.args).catch(() => "nobody")); }
    if (who.size > 1) throw new Error("Different addresses signed answers for this box. One of them is false. Approve none, and make a new box.");
    if (!who.size) return null;
    if (answered.size < ASKS) throw new Error(`Only ${answered.size} of ${ASKS} answers so far. Call ask() again, so that a false answer shows. Approve nothing yet.`);
    const time = async (n) => Number((await this.ask("eth_getBlockByNumber", [n, false])).timestamp), waited = await time("latest") - await time(asked.at(-1).blockNumber);
    if (!(waited >= ASK_WAIT)) throw new Error(`Wait ${ASK_WAIT} seconds after the last ask(), so that a true answer has time to show up beside a false one. Approve nothing yet.`);
    const signer = [...who][0].toLowerCase(), want = await this.official(this.box, this.user);
    if (signer !== want) throw new Error(`The answers were signed by ${signer}, but the published keys give ${want}. Approve neither.`);
    return want;
  }

  /** Hyperliquid's answers, but the size of the position must be the same in Elysium's view. */
  async info(body) {
    if (body.type !== "clearinghouseState") return this.api.info(body);
    for (let i = 0; ; i++) {
      const a = await this.api.info(body), coin = await this.#coin(); await this.live();
      const [szi] = decodeAbiParameters(POSITION, await this.raw(at(0x813), encodeAbiParameters(parseAbiParameters("address, uint32"), [this.user, coin.asset])));
      const szi8 = e8(a?.assetPositions?.find((x) => x.position.coin === coin.name)?.position.szi ?? "0", { signed: true });
      if (szi * coin.step === szi8) return a;
      if (i === 3) throw new Error("Elysium and Hyperliquid do not show the same position yet.");
      await this.sleep(500);
    }
  }
  async #coin() {
    if (!this.coin) {
      const asset = await this.read("asset"), toE8 = await this.read("toE8"), [{ universe }] = await this.api.info({ type: "metaAndAssetCtxs" });
      this.coin = { asset, name: universe[asset].name, step: 10n ** 10n / toE8 };
    }
    return this.coin;
  }

  /** Leverage and kind of margin as Elysium sees them: what the box itself looks at before a buy. */
  async leverageSet() {
    const { asset } = await this.#coin(); await this.live(); const p = decodeAbiParameters(POSITION, await this.raw(at(0x813), encodeAbiParameters(parseAbiParameters("address, uint32"), [this.user, asset])));
    return { type: p[4] ? "isolated" : "cross", value: Number(p[3]) };
  }

  /** What became of an order. p: { cloid, created, expires, number }. "wait" while the two places do not agree or cannot know yet. */
  async status(p) {
    const wait = (text) => ({ status: "wait", text });
    const a = await this.api.info({ type: "orderStatus", user: this.user, oid: p.cloid }), { asset } = await this.#coin(), [top, now] = await this.live();
    const [, o, height, since] = decodeAbiParameters(ORDER, await this.raw(at(0x8fb), encodeAbiParameters(parseAbiParameters("address, uint32, uint128"), [this.user, asset, BigInt(p.cloid)])));
    const known = o[5] !== 0, covered = since <= BigInt(p.created);
    if (a?.status !== "unknownOid") {
      if (known) return a?.order?.status === "open" || o[5] === 1 ? wait("The order is still open.") : a;
      return covered ? wait("Elysium does not show the order yet.") : a;   // its records start after the order: then the exchange's own record counts
    }
    if (known) return wait("Hyperliquid does not show the order yet.");
    if (now <= BigInt(p.expires)) return a;                    // the engine waits anyway
    if (p.number !== undefined && (await this.state())[p.kind === "buy" ? "buys" : "sells"] <= BigInt(p.number)) return a;   // the transaction never went in, and now it is too late for it
    if (!covered) return now > BigInt(p.expires + 600_000) ? a : wait("Elysium's records do not go back far enough. Waiting longer.");
    // Its view of orders can lag behind the time `now` belongs to. A block takes about 0.1 s; three times that is counted, to be safe.
    const behind = top > height ? (top - height) * 300n : 0n;
    return now - behind > BigInt(p.expires) ? a : wait("Elysium has not looked far enough yet.");
  }

  /** Number and id of the next buy, or of the next sale. The box takes each number once, so a repeated transaction cannot trade again. */
  async next(kind = "buy") { const b = await this.state(), n = kind === "buy" ? b.buys : b.sells; return { number: Number(n), cloid: padHex(numberToHex(await this.read(kind === "buy" ? "buyCloid" : "sellCloid", [n])), { size: 16 }) }; }

  async act(action, _nonce, expiresAfter) {
    if (action.type === "updateLeverage") return this.#send("sendLeverage", [], []);
    if (action.type === "addMargin") return this.#send("addMargin", [action.dollars], marginReads(this.user, action.asset));
    if (action.type === "observe") return this.#send("observe", [], buyReads(this.user, action.asset).slice(1, 2));
    const o = action.orders?.[0], rule = ["take", "brake", "trend"].includes(action.rule);
    if (action.type !== "order" || action.orders.length !== 1 || o.b !== (rule === this.short) || o.r !== rule) throw unsent(this.short ? "The bot can only sell short, and buy back by the owner's rules." : "The bot can only buy, and sell by the owner's rules.");
    const { number, cloid } = await this.next(rule ? action.rule : "buy").catch((e) => { throw unsent(e.message); });
    if (cloid !== o.c) throw unsent("The box is at another order already.");
    const args = [BigInt(number), e8(o.s), e8(o.p), BigInt(expiresAfter)];
    if (!rule) return this.#send(action.dip ? "buyDip" : "buy", args, marginReads(this.user, o.a));
    if (action.rule === "trend") return this.#send("sellTrend", args, buyReads(this.user, o.a));
    return this.#send("sell", [args[0], action.rule === "brake", ...args.slice(1)], buyReads(this.user, o.a));
  }
  async #send(functionName, args, accessList) {
    if (this.sender) return this.sender.send({ box: this.box, what: functionName, data: encodeFunctionData({ abi: BOX, functionName, args }), accessList });   // the shared bot: one queue for all boxes
    let signed;
    try {
      if (!this.#bot) throw new Error("No bot key: this can only read.");
      await this.chain();
      const from = this.#bot.address, data = encodeFunctionData({ abi: BOX, functionName, args }), call = { from, to: this.box, data, accessList };
      await this.ask("eth_call", [call, "latest"]);            // says why not, before it costs anything
      const [gas, price, nonce] = [await this.ask("eth_estimateGas", [call]), await this.ask("eth_gasPrice", []), await this.ask("eth_getTransactionCount", [from, "pending"])];
      const tip = BigInt(price) / 10n;
      signed = await this.#bot.signTransaction({ type: "eip1559", chainId: CHAIN, to: this.box, data, accessList, nonce: Number(nonce), gas: (BigInt(gas) * 3n) / 2n, maxFeePerGas: BigInt(price) * 2n + tip, maxPriorityFeePerGas: tip });
    } catch (e) { throw unsent(`Not sent: ${reason(e)}.`); }
    const hash = await this.ask("eth_sendRawTransaction", [signed]);   // from here on nobody knows until it is looked up
    for (let i = 0; i < 8; i++) {
      const r = await this.ask("eth_getTransactionReceipt", [hash]);
      if (r) return r.status === "0x1" ? { status: "ok" } : { status: "err", response: "The contract refused it when it went in." };
      await this.sleep(500);
    }
    throw new Error("the transaction is not in a block yet");
  }
}
