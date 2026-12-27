// The shared bot and home accounts (shared.js, off unless it is started with --home on). TESTNETS only.
//
// A HomeAccount (contracts/src/HomeAccount.sol, and HomeAccount2.sol for shorts too) is a Hyperliquid account that is a contract. The boxes on it are served like all others.
// What is different is here: which home accounts count, what part of their money is profit, and the way home (home.js), step by step.
//
// All of this goes on BESIDE the rounds that look after the boxes, never inside them: HyperEVM may be slow, silent or lying, and no box, not
// even one on a home account, waits for it. A box only reads what was found out here last. If that is missing or old it buys nothing; the
// brake, the trend and take profit do not need it. HyperEVM has a key queue, gas and tickets of its own.

import { decodeFunctionResult, encodeFunctionData } from "viem";
import { Home } from "./home.js";
import { HyperEvm, later } from "./lines.js";
import { ABI, reason, roadOf } from "./road.js";
import { HOME_GAS, HOME_PART, Sender } from "./sender.js";
import { dollars } from "./rules.js";

const MIN = 60_000, same = (a, b) => String(a).toLowerCase() === String(b).toLowerCase(), max = (a, b) => (a > b ? a : b);
/** every: between two steps on one account's way. soon: after something moved. old: what is known about the profit counts for so long.
 *  settle: after a trade HyperEVM needs a moment to see it. recheck: code and bot. most: after failures. */
export const HOME_TIMES = { every: 2 * MIN, soon: 20_000, old: 10 * MIN, settle: 15_000, recheck: 60 * MIN, most: 30 * MIN };
export const HOME_WHY = { setup: "it is not there on both chains with this bot, or its road or coin does not fit", waits: "profit waits on HyperEVM or before the vault, its next step is refused now", gas: "its gas or tickets for today are used up, or the bot has too little on HyperEVM", trouble: "the last look failed" };

/** One chain as home.js knows it, over the shared bot's own lines and queues. */
class Lane {
  constructor({ id, line, sender, box }) { Object.assign(this, { id, line, sender, box }); }
  get bot() { return this.sender.address; }
  ask(method, params) { return this.line.ask(method, params); }
  async read(to, functionName, args = []) { return decodeFunctionResult({ abi: ABI, functionName, data: await this.ask("eth_call", [{ to, data: encodeFunctionData({ abi: ABI, functionName, args }) }, "latest"]) }); }
  async send(to, data, value = 0n) {
    const what = ["invest", "send", "pull"].find((f) => data.startsWith(SELECT[f])), box = this.box(to); if (!box) throw later("no box on this account is served now");
    const r = await this.sender.send({ box, to, what, data, value });
    if (r.status !== "ok") throw new Error(r.response);
  }
}
const SELECT = { invest: encodeFunctionData({ abi: ABI, functionName: "invest", args: [0n, 0n] }).slice(0, 10), send: encodeFunctionData({ abi: ABI, functionName: "send", args: [0n, 0n] }).slice(0, 10), pull: encodeFunctionData({ abi: ABI, functionName: "pull" }) };

export class Homes {
  /** bot: Shared. read: readHome of shared.js. */
  constructor({ bot, key, rpc, read, gas = HOME_GAS, times = {} }) {
    const { local, now, sleep, timeoutMs, hook } = bot, d = bot.data.home ??= { gas: { day: 0, total: 0n, boxes: {} }, out: null };
    Object.assign(this, { bot, read, now, gas, times: { ...HOME_TIMES, ...times }, known: new Map(), level: null, going: null, broken: null });
    this.line = new HyperEvm({ rpc, local, now, sleep, timeoutMs: Math.min(timeoutMs, 5_000) });
    this.sender = new Sender({ line: this.line, key, book: { data: d, save: () => bot.save() }, id: 998, name: "HyperEVM", part: HOME_PART, gas, now, sleep, hook, log: (t) => bot.log(`HyperEVM: ${t}`) });
    this.sender.stopped = bot.sender.stopped;
  }
  /** The boxes on an account that are served, and all that are known. */
  boxes(account, state) { return Object.entries(this.bot.data.boxes).filter(([, b]) => b.home && b.account === account && (!state || b.state === state)); }
  get(account) { if (!this.known.has(account)) this.known.set(account, { ready: false, checked: 0, next: 0, fails: 0, profit: null, at: 0, why: null }); return this.known.get(account); }
  ready(account) { return this.get(account).ready; }

  /** What a box may use of `free`: not the profit, which goes home. Asks nobody. Not known, or older than the last trade there: nothing. */
  usable(account, free) {
    const h = this.get(account), traded = Math.max(0, ...this.boxes(account).map(([, b]) => b.traded ?? 0));
    if (!h.ready || h.profit === null || this.now() - h.at > this.times.old || h.at < traded + this.times.settle) return 0n;
    return max(free - max(h.profit, 0n), 0n);
  }

  /** Goes on beside the rounds. One at a time, and never an error out of here, but a crash and a full disk: the next round ends the program. */
  kick() { if (!this.going && !this.broken) this.going = this.turn().catch((e) => { if (e?.crash) this.broken = e; else this.bot.say(`HyperEVM: ${String(e?.message ?? e).slice(0, 160)}`); }).finally(() => { this.going = null; }); return this.going; }
  async turn() {
    const { bot } = this, all = new Set(Object.values(bot.data.boxes).filter((b) => b.home).map((b) => b.account));
    for (const a of this.known.keys()) if (!all.has(a)) this.known.delete(a);
    const due = [...all].map((a) => [a, this.get(a), this.boxes(a, "served").length > 0]).filter(([, h]) => h.next <= this.now());
    // accounts with a box that is served first; of the others only the one that waits longest, so many bad ones do not hold them up
    const list = [...due.filter((x) => x[2]), ...due.filter((x) => !x[2]).sort((x, y) => x[1].next - y[1].next).slice(0, 1)]; if (!list.length) return;
    const there = await bot.within(bot.times.look, async () => { await this.sender.chain(); const has = await this.sender.balance(); this.level = has < this.gas.low ? "out" : has < this.gas.warn ? "low" : "ok"; await this.sender.clear(); return true; }, "HyperEVM");
    if (!there) { for (const [, h] of list) h.next = this.now() + this.times.every / 2; return; }
    for (const [account, h, served] of list) {
      if (bot.stopping || bot.switch.paused) return;
      const ok = await bot.within(bot.times.look, async () => { await this.one(account, h, served); return true; }, `Home account ${account}`);
      if (ok) h.fails = 0; else { h.fails += 1; h.next = this.now() + Math.min(this.times.every * 2 ** Math.min(h.fails, 5), this.times.most); h.why = h.ready ? "trouble" : "setup"; }
    }
  }
  async one(account, h, served) {
    const [[, b]] = this.boxes(account), now = this.now(), mine = (box) => this.boxes(box.toLowerCase(), "served")[0]?.[0];
    if (!h.ready || now - h.checked > this.times.recheck) {
      const was = h.ready; h.ready = false; h.profit = null; h.ready = await this.check(account, b.home); h.checked = now;
      if (!h.ready) { h.why = "setup"; h.fails += 1; h.next = now + Math.min(this.times.every * 2 ** Math.min(h.fails - 1, 5), this.times.most); return; }
      if (!was) for (const [, x] of this.boxes(account, "waiting")) if (x.why === "home") Object.assign(x, { next: 0, tries: 0 });
    }
    h.next = now + this.times.every; h.why = null; if (!served) return;
    const elysium = new Lane({ id: 99801, line: this.bot.line, sender: this.bot.sender, box: mine }), hyper = new Lane({ id: 998, line: this.line, sender: this.sender, box: () => account });
    const calm = () => this.boxes(account).every(([, x]) => !x.pending && this.now() - (x.traded ?? 0) > MIN);      // the numbers move while an order is on its way
    const room = this.sender.boxesToday.includes(account) || this.sender.boxesToday.length < this.gas.boxes;      // so that all shares of a day stay within the day's limit
    let trouble = null, moved = false;
    if (this.level !== "out" && room && !this.sender.isDry(account)) {
      const home = new Home({ road: { elysium, hyper, account }, may: calm, log: (t) => { moved = true; this.bot.log(`${account}: ${t}`); } });
      try { await home.step(); if (/ waits /.test(home.note)) h.why = "waits"; } catch (e) { if (e?.crash) throw e; trouble = e; }
    } else h.why = "gas";
    if (/for today (is|are) used up/.test(trouble?.message ?? "")) { h.why = "gas"; trouble = null; }
    // last, because a step changes it. After a pull HyperCore needs a moment: then it is asked for again soon, and until then nothing is bought
    if (moved) { h.profit = null; h.next = this.now() + this.times.soon; } else await this.profit(account, h);
    if (trouble) throw trouble;
  }
  async profit(account, h) {
    const at = this.now(); let p;
    try { p = decodeFunctionResult({ abi: ABI, functionName: "profit", data: await this.line.ask("eth_call", [{ to: account, data: encodeFunctionData({ abi: ABI, functionName: "profit" }) }, "latest"]) }); }
    catch (e) { h.profit = null; if (!e.data || e.data === "0x") throw e; h.why = "setup"; this.bot.say(`${account}: ${reason(e)}. Nothing is bought there.`); return; }
    h.profit = p; h.at = at;
  }

  /** Exactly our HomeAccount on both chains, in the same version, for this owner, with this bot. The code cannot change, the bot can. */
  async check(account, owner) {
    const { bot } = this; let version = null;
    for (const line of [bot.line, this.line]) {
      const v = this.read(await line.ask("eth_getCode", [account, "latest"])); if (!v || !same(v.owner, owner) || !same(v.road, roadOf(owner, account)) || (version ??= v.version ?? 1) !== (v.version ?? 1)) return false;
      if (!same(await new Lane({ line }).read(account, "bot"), bot.data.bot)) return false;
    }
    return true;
  }
  /** For everybody: like the boxes, only what is on the chains anyway and words from HOME_WHY. */
  public() { return { gas: this.level, accounts: [...this.known].filter(([a]) => this.boxes(a, "served").length).map(([account, h]) => ({ account, lastLook: h.at, why: h.why })) }; }
}
