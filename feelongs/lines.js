// The shared bot's two lines to the world (shared.js): Elysium's testnet and Hyperliquid's testnet. No answer may be endless or late, and
// "asked too often" makes everybody wait. A question may be asked again. A transaction never is here: see sender.js.

import { AsyncLocalStorage } from "node:async_hooks";
import { setTimeout as pauseFor } from "node:timers/promises";
import { testnetOnly, TESTNET } from "./exchange.js";
import { RPC } from "./elysium.js";
import { HYPER_RPC } from "./road.js";

/** Everything `fn` asks, and all it waits for, has to be over at `until`. Several of these run side by side, each with its own end. */
const ends = new AsyncLocalStorage();
export const inTime = (until, fn) => ends.run(until, fn);

/** later: it is nobody's fault here, try again another time. */
export const later = (text, more = {}) => Object.assign(new Error(text), { later: true, ...more });

/** The body as text, but never more than `most` bytes of it. */
export async function readBody(r, most, signal) {
  const parts = [], from = r.body?.getReader(), end = () => from?.cancel().catch(() => {}); let n = 0;
  signal?.addEventListener("abort", end, { once: true });
  try {
    for (;;) { const { done, value } = await from?.read() ?? { done: true }; if (done) break; n += value.length; if (n > most) throw Object.assign(new Error("The answer is too long."), { tooLong: true }); parts.push(value); }
  } finally { signal?.removeEventListener("abort", end); end(); }   // ends the connection too, if there is more
  return Buffer.concat(parts).toString("utf8");
}

class Line {
  rest = 0;
  get until() { return ends.getStore() ?? Infinity; }
  constructor({ url, name, most = 2_000_000, timeoutMs = 10_000, now = Date.now, sleep = pauseFor }) { Object.assign(this, { url, name, most, timeoutMs, now, sleep }); }
  /** Waits until it may ask, but not longer than this look may take. */
  async #turn() {
    while (this.rest > this.now()) {
      if (this.rest >= this.until) throw later(`${this.name} was asked too often. Waiting.`);
      await this.sleep(this.rest - this.now());
    }
    if (this.now() >= this.until) throw later("This look took too long.");
  }
  /** With a clock of our own: Node 20 can lose AbortSignal.timeout when it tidies its memory, and then an answer that stops halfway is waited for without end. */
  async #once(body) {
    const stop = new AbortController(); let clock; const late = new Promise((_, no) => { clock = setTimeout(() => { no(later(`${this.name} gave no answer.`)); stop.abort(); }, this.timeoutMs); });
    try { return await Promise.race([this.#ask(body, stop.signal), late]); } finally { clearTimeout(clock); }
  }
  async #ask(body, signal) {
    let r;
    try {
      r = await fetch(this.url, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body), redirect: "error", signal });
      if (r.ok) return JSON.parse(await readBody(r, this.most, signal));
    } catch (e) { if (e.tooLong) throw e; throw later(`${this.name} gave no answer.`); }
    await r.body?.cancel().catch(() => {});
    throw later(`${this.name} answered ${r.status}.`, { status: r.status, busy: r.status === 429 || r.status >= 500, wait: Math.min(Number(r.headers.get("retry-after")) || 0, 30) * 1000 });
  }
  /** Everybody waits a little, longer each time. */
  busy(i, wait = 0) { this.rest = Math.max(this.rest, this.now() + Math.max(wait, 2_000 * 2 ** i)); }
  /** again: how often a question without an answer is repeated. 0 for a transaction. */
  async post(body, { again = 3, look = (a) => a } = {}) {
    for (let i = 0; ; i++) {
      await this.#turn();
      try { return look(await this.#once(body)); }
      catch (e) {
        if (e.busy) this.busy(i, e.wait); if (!e.later || i >= again) throw e;
        if (!e.busy) { if (this.now() + 1_000 >= this.until) throw e; await this.sleep(1_000); }
      }
    }
  }
}

export class Elysium extends Line {
  #id = 0;
  constructor({ rpc, local = false, only = RPC, name = "Elysium", ...more } = {}) {
    rpc ??= only; if (rpc !== only && !(local && /^http:\/\/127\.0\.0\.1:\d+$/.test(rpc))) throw new Error(`Refused: this only works with ${name}'s testnet.`);
    super({ url: rpc, name, ...more });
  }
  ask(method, params, o = {}) {
    const id = ++this.#id;
    return this.post({ jsonrpc: "2.0", id, method, params }, { ...(method === "eth_sendRawTransaction" ? { again: 0 } : {}), ...o, look: (a) => {
      if (a?.error?.code === -32005 || a?.error?.code === 429) throw later(`${this.name} was asked too often.`, { busy: true });
      if (a?.error) throw Object.assign(new Error(String(a.error.message ?? `${this.name} refused`).slice(0, 300)), { data: a.error.data, answered: true });
      if (a?.id !== id || a.result === undefined) throw later(`${this.name}'s answer makes no sense.`);
      return a.result;
    } });
  }
}

/** HyperEVM's testnet, only for the way home (homes.js). It allows 100 questions a minute for one address; this stays well under it. */
export class HyperEvm extends Elysium {
  #asked = [];
  constructor({ perMinute = 60, ...more } = {}) { super({ ...more, only: HYPER_RPC, name: "HyperEVM" }); this.perMinute = perMinute; }
  ask(method, params, o = {}) {
    const t = this.now(); this.#asked = this.#asked.filter((x) => t - x < 60_000);
    if (this.#asked.length >= this.perMinute) this.rest = Math.max(this.rest, this.#asked[this.#asked.length - this.perMinute] + 60_000);
    this.#asked.push(Math.max(t, this.rest)); return super.ask(method, params, { ...(method === "eth_sendRawTransaction" ? {} : { again: 1 }), ...o });
  }
}

/** Only to read: it holds no key and knows no other path than /info. Counts what Hyperliquid counts (1200 a minute for one address), and stays under it. */
const WEIGHT = { l2Book: 2, clearinghouseState: 2, orderStatus: 2, userRole: 60 };
export class Hyper extends Line {
  #used = []; #kept = new Map();
  constructor({ url = TESTNET, local = false, perMinute = 1_000, ...more } = {}) { super({ url: `${testnetOnly(url, { local })}/info`, name: "Hyperliquid", most: 8_000_000, ...more }); this.perMinute = perMinute; }
  /** The weight of the last minute. Whoever can wait asks nothing while it is high, so that the boxes with a long always have some left. */
  get used() { return this.#used.reduce((n, u) => n + (this.now() - u.t < 60_000 ? u.w : 0), 0); }
  async info(q) {
    // the prices are the same for every box, and an approval does not change by the minute. The contract looks for itself before anything is sent
    const keep = { metaAndAssetCtxs: 5_000, userRole: 120_000 }[q.type], name = `${q.type} ${q.user ?? ""}`, had = this.#kept.get(name); if (had && this.now() - had.at < keep) return had.a;
    const w = WEIGHT[q.type] ?? 20, t = this.now(); this.#used = this.#used.filter((u) => t - u.t < 60_000);
    let sum = this.#used.reduce((n, u) => n + u.w, w); for (const u of this.#used) { if (sum <= this.perMinute) break; sum -= u.w; this.rest = Math.max(this.rest, u.t + 60_000); }
    this.#used.push({ t: Math.max(t, this.rest), w }); const a = this.post(q); if (!keep) return a;
    if (this.#kept.size >= 100) this.#kept.delete(this.#kept.keys().next().value);
    const mine = { at: this.now(), a }; this.#kept.set(name, mine); a.catch(() => { if (this.#kept.get(name) === mine) this.#kept.delete(name); }); return a;
  }
}
