// The shared bot's one key and one queue (shared.js). One transaction at a time for all boxes: signed, written to disk, sent, and looked up
// until the chain says what became of it. Before that no other one is signed, so there is never a second one with another content by mistake.
//
// What is sent again after a lost answer is the very same transaction, byte by byte: it can only go in once. If it does not go in within a
// minute its place is taken by an empty one to ourselves, so one stuck transaction cannot hold up the others.

import { keccak256, numberToHex } from "viem";
import { setTimeout as pauseFor } from "node:timers/promises";
import { CHAIN, reason, unsent } from "./elysium.js";
import { later } from "./lines.js";

/** HYPE with 18 decimals. Each box has its own share of the day, and together they are never more than `total`: no box can use up another one's. */
export const GAS = { boxes: 10, box: 4_000_000_000_000_000n, total: 40_000_000_000_000_000n, low: 5_000_000_000_000_000n, warn: 15_000_000_000_000_000n, most: 700_000n };
/** Which part of its share a box may use for what: the average must not eat what a sale needs. */
const PART = { invest: 50n, observe: 75n, buy: 90n, buyDip: 90n, sendLeverage: 90n, sell: 100n, sellTrend: 100n, addMargin: 100n };
/** The way home on HyperEVM (homes.js): a key, a queue and shares of their own. tickets: how much HYPE one account may take along for the bridge in a day. */
export const HOME_GAS = { boxes: 10, box: 500_000_000_000_000n, total: 5_000_000_000_000_000n, tickets: 2_100_000_000_000_000n, low: 2_000_000_000_000_000n, warn: 6_000_000_000_000_000n, most: 700_000n };
export const HOME_PART = { pull: 100n, send: 100n };
const MOST = { invest: 1_200_000n };                            // a deposit into a vault needs more than a trade
const RESEND = 5_000, REPLACE = 60_000;
const day = (t) => Math.floor(t / 86_400_000);
const NEVER = /insufficient funds|nonce too low|underpriced|intrinsic gas|fee cap|less than block base fee|exceeds block gas/i;   // it was not taken, and will not be

export class Sender {
  #key; #busy = false; #row = [];
  /** Boxes whose order came too late because others were first: they are looked at again at once. */
  missed = new Set();
  /** box -> the day on which its share was used up */
  dry = new Map();
  /** book: { data, save() } of shared.js. `hook` is only for the tests. */
  constructor({ line, key, book, gas = GAS, id = CHAIN, name = "Elysium", part = PART, now = Date.now, sleep = pauseFor, hook = () => {}, log = () => {} }) {
    if (BigInt(gas.boxes) * gas.box > gas.total) throw new Error("The day's gas is less than all boxes' shares together.");
    Object.assign(this, { line, book, gas, id, name, part, now, sleep, hook, log, stopped: () => false }); this.#key = key;
  }
  get address() { return this.#key.address.toLowerCase(); }
  get #g() { const b = this.book.data, d = day(this.now()); if (b.gas.day !== d) b.gas = { day: d, total: 0n, boxes: {} }; return b.gas; }
  usedToday(box) { return this.#g.boxes[box] ?? 0n; }
  isDry(box) { return this.dry.get(box) === day(this.now()); }
  ticketsToday(box) { return this.#g.tickets?.[box] ?? 0n; }
  #ticket(o, wei) { if (wei) { const g = this.#g; (g.tickets ??= {})[o.box] = (g.tickets[o.box] ?? 0n) + wei; } }
  get boxesToday() { return Object.keys(this.#g.boxes); }
  #count(box, wei) { const g = this.#g; g.total += wei; g.boxes[box] = (g.boxes[box] ?? 0n) + wei; }

  async #sign(t) { return this.#key.signTransaction({ type: "eip1559", chainId: this.id, value: 0n, ...t }); }
  async chain() { if (Number(await this.line.ask("eth_chainId", [])) !== this.id) throw unsent(`This is not ${this.name}'s testnet. Nothing is sent.`); }
  async #nonce(tag) { const n = Number(await this.line.ask("eth_getTransactionCount", [this.address, tag])); if (!Number.isSafeInteger(n)) throw later(`${this.name}'s answer makes no sense.`); return n; }
  async balance() { return BigInt(await this.line.ask("eth_getBalance", [this.address, "latest"])); }

  /** One at a time. What gets somebody out of danger goes first. */
  async #alone(first, fn) {
    if (this.#busy) await new Promise((ok) => { const at = first ? this.#row.findIndex((x) => !x.first) : -1; this.#row.splice(at < 0 ? this.#row.length : at, 0, { first, ok }); }); else this.#busy = true;
    try { return await fn(); } finally { const next = this.#row.shift(); if (next) next.ok(); else this.#busy = false; }
  }
  send(t) { return this.#alone(this.part[t.what] === 100n, () => this.#send(t)); }
  clear() { return this.#alone(true, () => this.#clear()); }

  /** Like ElysiumClient's own way of sending: { status } once it is in a block, an error with `unsent` if nothing went out, any other error if nobody knows. */
  async #send({ box, what, data, accessList, to = box, value = 0n }) {
    let o;
    try {
      if (!this.part[what]) throw new Error("The shared bot does not send this.");
      if (this.stopped()) throw later("The bot is paused.");
      if (!(await this.#clear())) throw later("An earlier transaction is still on its way.");
      const most = MOST[what] ?? this.gas.most, from = this.address, call = { from, to, data, ...(accessList ? { accessList } : {}), ...(value ? { value: numberToHex(value) } : {}), gas: numberToHex(most) };
      await Promise.all([this.chain(), this.line.ask("eth_call", [call, "latest"])]);   // says why not, before it costs anything
      const [need, price, nonce, waiting, balance] = await Promise.all([this.line.ask("eth_estimateGas", [call]).then(BigInt), this.line.ask("eth_gasPrice", []).then(BigInt), this.#nonce("latest"), this.#nonce("pending"), this.balance()]);
      const gas = (need * 3n) / 2n; if (gas > most) throw new Error("it would take too much gas");
      const tip = price / 10n, fee = price * 2n + tip, cost = gas * fee, share = (this.gas.box * this.part[what]) / 100n;
      if (this.usedToday(box) + cost > share || this.#g.total + cost > this.gas.total) { if (this.dry.size > 200) this.dry.clear(); if (what !== "invest") this.dry.set(box, day(this.now())); throw later("this box's gas for today is used up"); }
      if (value && this.ticketsToday(box) + value > (this.gas.tickets ?? 0n)) throw later("this account's tickets for today are used up");
      if (waiting !== nonce) throw later("another program uses the bot's key");
      if (balance < this.gas.low + value) throw later("the bot has too little test HYPE");
      if (this.line.until - this.now() < 8_000) throw later("this look took too long");
      const raw = await this.#sign({ to, data, ...(accessList ? { accessList } : {}), value, nonce, gas, maxFeePerGas: fee, maxPriorityFeePerGas: tip });
      o = { box, what, nonce, hash: keccak256(raw), raw, at: this.now(), sentAt: this.now(), day: day(this.now()), cost, fee, swap: null, ...(value ? { value } : {}) };
    } catch (e) {
      if (e.crash) throw e; const late = reason(e) === "deadline"; if (late) this.missed.add(box);
      throw Object.assign(unsent(`Not sent: ${reason(e).replace(/\.$/, "")}.`), { later: !!(e.later || e.tooLong || late) });
    }
    this.#count(box, o.cost); this.#ticket(o, value); this.book.data.out = o; this.book.save(); this.hook("filed");
    for (let i = 0; i < 3; i++) {
      try { await this.line.ask("eth_sendRawTransaction", [o.raw]); this.hook("sent-raw"); break; }
      catch (e) {
        if (e.crash) throw e;
        if (await this.line.ask("eth_getTransactionByHash", [o.hash])) break;    // it was taken all the same
        if (e.answered && NEVER.test(e.message)) { this.#over(o, 0n, false); throw unsent(`Not sent: ${e.message.slice(0, 160)}.`); }
        if (i === 2) throw new Error("no clear answer to the transaction");      // clear() goes on with it
        await this.sleep(1_000);                                                 // the same bytes again: they can only go in once
      }
    }
    for (let i = 0; i < 8; i++) {
      const r = await this.#receipt(o.hash);
      if (r) { this.#over(o, r.paid, r.ok); return r.ok ? { status: "ok" } : { status: "err", response: "The contract refused it when it went in." }; }
      await this.sleep(500);
    }
    throw new Error("the transaction is not in a block yet");
  }
  async #receipt(hash) {
    const r = await this.line.ask("eth_getTransactionReceipt", [hash]); if (!r) return null;
    return { ok: r.status === "0x1", paid: BigInt(r.gasUsed) * BigInt(r.effectiveGasPrice) };
  }
  /** It is known what became of it: what it really cost counts instead of the most it could. */
  #over(o, paid, ok = true) { if (o.day === this.#g.day) { this.#count(o.box, paid - o.cost); if (!ok) this.#ticket(o, -(o.value ?? 0n)); } this.book.data.out = null; this.book.save(); }

  /** Is the queue empty? Looks up what is still on file and helps it along, also after a restart. */
  async #clear() {
    const o = this.book.data.out; if (!o) return true;
    const find = async () => { const r = await this.#receipt(o.hash); if (r || !o.swap) return r; const x = await this.#receipt(o.swap.hash); return x && { ...x, ok: false }; };   // ok: the ticket went along
    let r = await find(); if (r) { this.#over(o, r.paid, r.ok); return true; }
    if ((await this.#nonce("latest")) > o.nonce) {             // its place in the row is taken: by itself, or by something that is not ours
      r = await find(); this.#over(o, r ? r.paid : o.cost, r?.ok ?? true); return true;
    }
    if (this.stopped() || this.now() - o.sentAt < RESEND) return false;
    await this.chain();
    if (this.now() - (o.swap?.at ?? o.at) >= REPLACE) {
      const price = BigInt(await this.line.ask("eth_gasPrice", [])), was = o.swap?.fee ?? o.fee, fee = price * 3n > was * 2n ? price * 3n : was * 2n;
      const call = { from: this.address, to: this.address }, need = BigInt(await this.line.ask("eth_estimateGas", [call])), gas = (need * 3n) / 2n;
      if (gas > this.gas.most || gas * fee > this.gas.box) { this.log("A stuck transaction cannot be replaced at this gas price. Waiting."); o.sentAt = this.now(); this.book.save(); return false; }
      const raw = await this.#sign({ to: this.address, nonce: o.nonce, gas, maxFeePerGas: fee, maxPriorityFeePerGas: fee / 2n });
      o.swap = { raw, hash: keccak256(raw), at: this.now(), fee }; this.log("A transaction did not go in. Its place is taken by an empty one.");
    }
    o.sentAt = this.now(); this.book.save(); this.hook("again");
    try { await this.line.ask("eth_sendRawTransaction", [o.swap?.raw ?? o.raw]); } catch (e) { if (e.crash) throw e; }   // what counts is looked up
    r = await find(); if (r) { this.#over(o, r.paid, r.ok); return true; }
    return false;
  }
}
