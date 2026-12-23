// Shared by dip-keeper.js and poker.js: the list of open orders, alarms, the status file and the health answer.
import { writeFileSync, renameSync, mkdirSync } from "node:fs";
import { dirname } from "node:path";
import { createServer } from "node:http";
import { parseAbi } from "viem";

export const orderAbi = parseAbi([
  "function nextId() view returns (uint256)",
  "function getOrder(uint256) view returns ((address owner, bool sell0, bool trail, uint8 status, uint16 perfFeeBps, int24 lower, int24 upper, int24 capTick, uint64 movedAt, uint128 liquidity, uint16 drift, uint16 trailBuffer, uint256 amountIn, uint256 owed0, uint256 owed1))",
]);
export const NONE = 0, OPEN = 1;
export const jsonText = (obj) => JSON.stringify(obj, (_, v) => (typeof v === "bigint" ? v.toString() : v));
export const shortError = (e) => String(e?.shortMessage ?? e?.message ?? e).replace(/\s+/g, " ").slice(0, 200);
export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/** Every order that is still open. An id counts as known only once its order has really been read: what a node could not
 *  answer (or does not have yet) stays on the list and is asked again at the next block. */
export class Book {
  constructor(pub, address, { chunk = 100, keepMs = 60_000, unreadMs = 60_000, now = Date.now } = {}) {
    Object.assign(this, { pub, address, chunk, keepMs, unreadMs, now });
    this.orders = new Map();    // id -> order, open ones
    this.waiting = new Map();   // id -> since when it waits to be read
    this.gone = new Map();      // id -> since when it is no longer open (dropped after keepMs, in case a block is undone)
    this.highest = 0n;
  }

  /** Reads new and open orders. Returns null, or the error of a part that could not be read (the rest is up to date). */
  async refresh(blockNumber) {
    const next = await this.pub.readContract({ address: this.address, abi: orderAbi, functionName: "nextId", blockNumber });
    for (let i = this.highest + 1n; i <= next; i++) this.waiting.set(i, this.now());
    if (next > this.highest) this.highest = next;
    const ids = [...this.orders.keys(), ...this.gone.keys(), ...this.waiting.keys()];
    let error = null;
    for (let i = 0; i < ids.length; i += this.chunk) {     // one request at a time, whatever the number of orders
      const part = ids.slice(i, i + this.chunk);
      try {
        const got = await this.pub.multicall({ contracts: part.map((id) => ({ address: this.address, abi: orderAbi, functionName: "getOrder", args: [id] })),
          allowFailure: false, blockNumber, batchSize: 0 });
        part.forEach((id, j) => this.put(id, got[j]));
      } catch (e) { error = e; }
    }
    return error;
  }

  /** orders that could not be read for longer than unreadMs */
  overdue() { return [...this.waiting].filter(([, since]) => this.now() - since > this.unreadMs).map(([id]) => id); }

  put(id, o) {
    if (o.status === NONE) return;                          // this node does not have it yet: ask again
    this.waiting.delete(id);
    if (o.status === OPEN) {
      this.gone.delete(id);
      this.orders.set(id, { id, ...o, lower: Number(o.lower), upper: Number(o.upper), capTick: Number(o.capTick),
        movedAt: Number(o.movedAt), drift: Number(o.drift), trailBuffer: Number(o.trailBuffer) });
      return;
    }
    this.orders.delete(id);
    if (!this.gone.has(id)) this.gone.set(id, this.now());
    else if (this.now() - this.gone.get(id) > this.keepMs) this.gone.delete(id);
  }
}

/** an order with "Follow the price" whose band can still move towards its limit */
export const canFollow = (o) => o.trail && (o.sell0 ? o.lower > o.capTick : o.upper < o.capTick);

/** the first few of a list of ids, in words */
export const some = (ids) => `${ids.length === 1 ? "order" : `${ids.length} orders:`} ${ids.slice(0, 5).join(", ")}${ids.length > 5 ? ", …" : ""}`;

/** Problems by name. Each is reported once it has happened `after` times in a row or has lasted `lastMs`, again every
 *  `repeatMs` while it lasts, and once more when it is over. */
export class Alarms {
  constructor(tell, { after = 5, lastMs = 60_000, repeatMs = 6 * 3600_000, now = Date.now } = {}) {
    Object.assign(this, { tell, after, lastMs, repeatMs, now });
    this.open = new Map();
  }
  bad(name, text, { atOnce = false } = {}) {
    const p = this.open.get(name) ?? { times: 0, since: this.now(), told: null };
    p.times++; p.text = text;
    this.open.set(name, p);
    const due = atOnce || p.times >= this.after || this.now() - p.since >= this.lastMs;
    if (p.told === null ? due : this.now() - p.told >= this.repeatMs) { p.told = this.now(); this.tell(text); }
    return p.times;
  }
  good(name) {
    const p = this.open.get(name);
    if (!p) return;
    this.open.delete(name);
    if (p.told !== null) this.tell(`Over: ${p.text}`);
  }
  /** what is wrong right now, only what has been reported */
  list() { return [...this.open.values()].filter((p) => p.told !== null).map((p) => p.text); }
}

/** whole file or none: a reader never sees half of it */
export function writeWhole(file, obj) {
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(`${file}.tmp`, jsonText(obj));
  renameSync(`${file}.tmp`, file);
}

/** 200 while status().ok, 503 otherwise */
export function serveHealth(port, status) {
  if (!port) return;
  createServer((_, res) => {
    const s = status();
    res.writeHead(s.ok ? 200 : 503, { "content-type": "application/json" });
    res.end(jsonText(s));
  }).listen(port, "127.0.0.1");
}

/** Telegram if it is set up; the log always has it */
export const teller = (log, env) => async (text) => {
  log("alert", { text });
  if (!(env.TELEGRAM_BOT_TOKEN && env.TELEGRAM_CHAT_ID)) return;
  try {
    const r = await fetch(`https://api.telegram.org/bot${env.TELEGRAM_BOT_TOKEN}/sendMessage`, {
      method: "POST", headers: { "content-type": "application/json" }, signal: AbortSignal.timeout(10_000),
      body: JSON.stringify({ chat_id: env.TELEGRAM_CHAT_ID, text, disable_web_page_preview: true }),
    });
    if (!r.ok) log("telegram_error", { status: r.status });
  } catch { log("telegram_error", {}); }        // the error text could hold the address with the token
};

/** the first reads: a node that is away at the start is waited for */
export async function patiently(what, fn, alarms) {
  for (let i = 0; ; i++) {
    try { const r = await fn(); alarms.good("start"); return r; }
    catch (e) { alarms.bad("start", `${what}: the node does not answer (${shortError(e)})`); await sleep(Math.min(15_000, 1000 * 2 ** i)); }
  }
}
