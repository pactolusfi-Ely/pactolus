// The shared bot's two lines to the world (shared.js): Elysium's testnet and Hyperliquid's testnet. No answer may be endless or late, and
// "asked too often" makes everybody wait. A question may be asked again. A transaction never is here: see sender.js.

import { setTimeout as pauseFor } from "node:timers/promises";
import { testnetOnly, TESTNET } from "./exchange.js";
import { RPC } from "./elysium.js";

/** later: it is nobody's fault here, try again another time. */
export const later = (text, more = {}) => Object.assign(new Error(text), { later: true, ...more });

/** The body as text, but never more than `most` bytes of it. */
export async function readBody(r, most) {
  const parts = []; let n = 0;
  for await (const c of r.body ?? []) { n += c.length; if (n > most) throw Object.assign(new Error("The answer is too long."), { tooLong: true }); parts.push(c); }   // leaving the loop ends the connection
  return Buffer.concat(parts).toString("utf8");
}

class Line {
  rest = 0; until = Infinity;
  constructor({ url, name, most = 2_000_000, timeoutMs = 10_000, now = Date.now, sleep = pauseFor }) { Object.assign(this, { url, name, most, timeoutMs, now, sleep }); }
  /** Waits until it may ask, but not longer than this look may take. */
  async #turn() {
    if (this.now() >= this.until) throw later("This look took too long.");
    if (this.rest > this.now()) {
      if (this.rest >= this.until) throw later(`${this.name} was asked too often. Waiting.`);
      await this.sleep(this.rest - this.now());
    }
  }
  async #once(body) {
    let r; const signal = AbortSignal.timeout(this.timeoutMs);
    try {
      r = await fetch(this.url, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body), redirect: "error", signal });
      if (r.ok) return JSON.parse(await readBody(r, this.most));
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
  constructor({ rpc = RPC, local = false, ...more } = {}) {
    if (rpc !== RPC && !(local && /^http:\/\/127\.0\.0\.1:\d+$/.test(rpc))) throw new Error("Refused: this only works with Elysium's testnet.");
    super({ url: rpc, name: "Elysium", ...more });
  }
  ask(method, params, o = {}) {
    const id = ++this.#id;
    return this.post({ jsonrpc: "2.0", id, method, params }, { ...(method === "eth_sendRawTransaction" ? { again: 0 } : {}), ...o, look: (a) => {
      if (a?.error?.code === -32005 || a?.error?.code === 429) throw later("Elysium was asked too often.", { busy: true });
      if (a?.error) throw Object.assign(new Error(String(a.error.message ?? "Elysium refused").slice(0, 300)), { data: a.error.data, answered: true });
      if (a?.id !== id || a.result === undefined) throw later("Elysium's answer makes no sense.");
      return a.result;
    } });
  }
}

/** Only to read: it holds no key and knows no other path than /info. Counts what Hyperliquid counts (1200 a minute for one address), and stays under it. */
const WEIGHT = { l2Book: 2, clearinghouseState: 2, orderStatus: 2, userRole: 60 };
export class Hyper extends Line {
  #used = []; #meta = null;
  constructor({ url = TESTNET, local = false, perMinute = 900, ...more } = {}) { super({ url: `${testnetOnly(url, { local })}/info`, name: "Hyperliquid", most: 8_000_000, ...more }); this.perMinute = perMinute; }
  async info(q) {
    const meta = q.type === "metaAndAssetCtxs"; if (meta && this.#meta && this.now() - this.#meta.at < 3_000) return this.#meta.a;   // the same for every box
    const w = WEIGHT[q.type] ?? 20, t = this.now(); this.#used = this.#used.filter((u) => t - u.t < 60_000);
    let sum = this.#used.reduce((n, u) => n + u.w, w); for (const u of this.#used) { if (sum <= this.perMinute) break; sum -= u.w; this.rest = Math.max(this.rest, u.t + 60_000); }
    this.#used.push({ t: Math.max(t, this.rest), w }); const a = await this.post(q); if (meta) this.#meta = { at: this.now(), a }; return a;
  }
}
