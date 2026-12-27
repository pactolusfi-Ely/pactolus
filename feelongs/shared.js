// One bot for many boxes, Elysium TESTNET only: node shared.js help
//
// An owner calls setBot(this bot's address) in their own LongBox or ShortBox. The bot finds that on the chain, looks closely at the box, and then follows
// its rules with the same engine as before (engine.js), some boxes side by side. It has one key and one queue (sender.js).
// It knows no vault and no fees: a box may use what is free on its owner's own Hyperliquid testnet account, and the box's allowance is the
// limit for that. Which of the two contracts a box is says its direction, and nothing can change that. Home accounts (homes.js) only if it is started with --home on.

import "./version.js";                                          // first of all
import { existsSync, mkdirSync, readFileSync, readdirSync, renameSync, rmSync, statSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { setTimeout as pauseFor } from "node:timers/promises";
import { getContractAddress, keccak256, numberToHex, toHex } from "viem";
import { generatePrivateKey } from "viem/accounts";
import { CHAIN, ElysiumClient } from "./elysium.js";
import { Engine } from "./engine.js";
import { officialAgent } from "./keys.js";
import { Elysium, Hyper, inTime } from "./lines.js";
import { MARKETS, readConfig, usd } from "./rules.js";
import { Homes } from "./homes.js";
import { roadOf } from "./road.js";
import { GAS, Sender } from "./sender.js";
import { accountOf } from "./sign.js";
import { Store, fromText, toText, writeSafely } from "./store.js";

const HERE = fileURLToPath(new URL(".", import.meta.url)), read = (file) => JSON.parse(readFileSync(join(HERE, file), "utf8")), ART = read("longbox.json"), SHORT_ART = read("shortbox.json"); let homeArt;
const TOPIC = keccak256(toHex("BotSet(address)")), MIN = 60_000, NONCES = 20_000n;
/** open: between two looks at a box with a long. every: at one without. look: the longest one look may take. bad, most: after failed looks, with and
 *  without a long. side: so many boxes are looked at side by side. gone: after this long without a look nobody should say that the bot runs. */
export const TIMES = { open: 15_000, every: 40_000, look: 45_000, round: 5_000, gone: 5 * MIN, side: 4, search: 10_000, bad: 2 * MIN, most: 10 * MIN, recheck: 60 * MIN, idle: 24 * 60 * MIN };
const QUEUE = 200, WAITING = 500, ADMIT = 3, REFUSED = 100, LEDGERS = 200;
/** Why a box is refused, waits or stands still. Only these words are public, never the text of an error. */
export const WHY = {
  code: "it is not our LongBox or ShortBox", oldhome: "its home account cannot close a short, that takes the second version of it", account: "it trades for another account than its owner's", coin: "it is for a coin the bot does not trade", numbers: "its numbers are not the exchange's",
  creator: "its owner did not create it", unreadable: "it cannot be looked at",
  new: "it was not looked at yet", double: "its owner has another box for this coin with this bot, and a coin has only one position, long or short", home: "its home account is not there on both chains with this bot yet", signer: "its signer is not approved on Hyperliquid's testnet yet", full: "all places are taken",
  idle: "nothing happened in it for a day and others wait",
  paused: "its owner paused it", liquidated: "it was liquidated, the owner has to call setBot again", stopped: "the bot stopped there, the owner has to call setBot again", gas: "its gas for today is used up", trouble: "the last look failed",
};
const isAddr = (a) => typeof a === "string" && /^0x[0-9a-fA-F]{40}$/.test(a), bare = (h) => String(h).replace(/^0x/, "").toLowerCase();
const short = (e) => String(e?.message ?? e).replace(/0x[0-9a-fA-F]{64,}/g, "[hidden]").replace(/\s+/g, " ").slice(0, 200);
export const settings = (market) => readConfig({ exchange: "https://api.hyperliquid-testnet.xyz", market, slippageBps: 50, closeSlippageBps: 100, maxOracleGapBps: 200, maxFeesInLongUsd: "100", tickSeconds: 30, users: [{ id: "shared", depositUsd: "0", assumedYearlyPct: "0" }] });

/** Is this exactly our LongBox or our ShortBox? The same comparison as LONGKEYS.inspect on the page. The five values that are built into a box are read from
 *  the code itself, all their places must agree, and everything else must be the same byte by byte. -> the values, with side "short" for a ShortBox, or null */
export function readCode(code, art = ART) {
  let v = values(code, art), side = {}; if (!v && art === ART && (v = values(code, SHORT_ART))) side = { side: "short" };
  if (!v || v.owner >> 160n || v.account >> 160n || v.asset >> 32n || !v.owner) return null;
  return { owner: addr(v.owner), account: addr(v.account), asset: Number(v.asset), toE8: v.toE8, maxLeverage: Number(v.maxLeverage), ...side };
}
/** The same for a HomeAccount, with version 2 for a HomeAccount2. */
export function readHome(code) {
  homeArt ??= [read("homeaccount.json"), read("homeaccount2.json")]; let v = values(code, homeArt[0]), version = {}; if (!v && (v = values(code, homeArt[1]))) version = { version: 2 };
  if (!v || v.owner >> 160n || v.road >> 160n || !v.owner) return null;
  return { owner: addr(v.owner), road: addr(v.road), ...version };
}
const addr = (x) => `0x${x.toString(16).padStart(40, "0")}`;
function values(code, art) {
  const run = bare(art.runtime), v = {}; let c = bare(code);
  if (c.length !== run.length || !/^[0-9a-f]+$/.test(c)) return null;
  for (const [name, places] of Object.entries(art.immutables)) for (const at of places) {
    const x = BigInt(`0x${c.slice(at * 2, at * 2 + 64)}`); if ((v[name] ??= x) !== x) return null;
    c = c.slice(0, at * 2) + "0".repeat(64) + c.slice(at * 2 + 64);
  }
  return c === run ? v : null;
}
/** An address says who made it: only the owner itself can have made a contract at an address that follows from its own address and a count. */
export function madeBy(owner, box, nonce) {
  for (let n = nonce, end = nonce > NONCES ? nonce - NONCES : 0n; n >= end; n--) if (getContractAddress({ from: owner, nonce: n }).toLowerCase() === box) return true;
  return false;
}

/** ElysiumClient without a key and with the shared lines. Answers in the box's log are not read here: anybody can put false ones there, and
 *  they would only stop the bot. The published keys say who the agent must be, and Hyperliquid says whether the owner approved it. */
class BoxClient extends ElysiumClient {
  constructor({ line, sender, ...more }) { super({ ...more, bot: { address: sender.address } }); this.line = line; this.sender = sender; }
  ask(method, params) { return this.line.ask(method, params); }
  async agent() { return this.official(this.box, this.user); }
  /** Asked again and again while a new leverage is on its way, and dear at Hyperliquid: Elysium shows it too. */
  async info(q) { return q.type === "activeAssetData" ? { leverage: await this.leverageSet() } : super.info(q); }
}

export class Shared {
  constructor({ dir, key, publicFile = join(dir, "public.json"), local = false, rpc, url, perMinute, gas = GAS, times = {}, behind = 10n, home = false, homeRpc, homeGas, homeTimes, now = Date.now, sleep = pauseFor, timeoutMs = 10_000, official = officialAgent, hook = () => {}, log = () => {} }) {
    const o = { local, now, sleep, timeoutMs };
    Object.assign(this, { timeoutMs, homes: null, dir, local, gas, behind, now, sleep, official, hook, log, times: { ...TIMES, ...times }, over: null, engines: new Map(), span: null, level: null, tidied: 0 });
    this.line = new Elysium({ ...o, ...(rpc ? { rpc } : {}) }); this.hyper = new Hyper({ ...o, ...(url ? { url } : {}), ...(perMinute ? { perMinute } : {}) });
    this.switch = new Store(dir, "shared"); this.file = join(dir, "book.json"); this.public = publicFile;
    if (!key) return;                                          // only to look at a box
    const me = key.address.toLowerCase(); this.data = this.load(me);
    this.sender = new Sender({ line: this.line, key, book: this, gas, now, sleep, hook, log }); this.sender.stopped = () => this.switch.paused;
    for (const { box, why } of this.data.refused) if (why === "code" && !this.data.queue.some((q) => q.box === box)) this.data.queue.push({ box });   // an older version of this program knew no ShortBox: look again
    if (home) {
      this.homes = new Homes({ bot: this, key, rpc: homeRpc, read: readHome, gas: homeGas, times: homeTimes });
      for (const { box, why } of this.data.refused) if (why === "account" && !this.data.queue.some((q) => q.box === box)) this.data.queue.push({ box });   // they may be on a home account: look again
    } else for (const [box, b] of this.of("served")) if (b.home) { this.log(`${box} is on a home account, and that is switched off. Nothing looks after it now, not even the safety brake.`); Object.assign(b, { state: "waiting", why: "account", next: 0 }); }
  }
  load(bot) {
    if (!existsSync(this.file)) return { version: 1, bot, from: 0n, queue: [], boxes: {}, refused: [], looked: 0, gas: { day: 0, total: 0n, boxes: {} }, out: null };
    let d; try { d = fromText(readFileSync(this.file, "utf8")); if (d.version !== 1 || !isAddr(d.bot)) throw new Error(); } catch { throw new Error(`${this.file} is damaged. Nothing was changed.`); }
    if (d.bot !== bot) throw new Error("This folder belongs to another bot key.");
    d.boxes = { ...d.boxes, ...d.shorts }; delete d.shorts;
    d.refused ??= []; d.looked ??= 0; for (const b of Object.values(d.boxes)) { b.asked ??= 0; b.why = WHY[b.why] ? b.why : b.state === "waiting" ? "new" : null; delete b.note; }
    return d;
  }
  /** What cannot be written down must not be done: that ends the program. The shorts have a place of their own in the file: an older version of
   *  this program does not know them, leaves that place as it is, and never takes one for a long. */
  save() {
    const all = Object.entries(this.data.boxes), some = (short) => Object.fromEntries(all.filter(([, b]) => (b.side === "short") === short)), shorts = some(true);
    try { writeSafely(this.file, toText({ ...this.data, ...(Object.keys(shorts).length ? { boxes: some(false), shorts } : {}) })); } catch (e) { throw Object.assign(e, { crash: true }); }
  }

  client(box, account, side) { return new BoxClient({ line: this.line, sender: this.sender ?? { address: `0x${"0".repeat(40)}` }, api: this.hyper, rpc: this.line.url, local: this.local, box, user: account, short: side === "short", sleep: this.sleep, official: this.official }); }
  /** One piece of work with a time limit. Whatever goes wrong in it stays in it, but a crash and a full disk. */
  async within(ms, fn, name) {
    try { return await inTime(this.now() + ms, fn); } catch (e) { if (e?.crash) throw e; this.say(`${name}: ${short(e)}`); return undefined; }
  }
  say(t) { if (t !== this.said) this.log(this.said = t); }

  // ---- finding boxes ----

  /** Every BotSet on the chain since the last time. The event does not index the address, so all of them come and most are not for us. */
  async search() {
    const d = this.data, head = BigInt(await this.line.ask("eth_blockNumber", [])) - this.behind, end = this.now() + this.times.search;
    while (d.from <= head && d.queue.length < QUEUE && this.now() < end) {
      const left = head - d.from + 1n; if (this.span === null || this.span > left) this.span = left;
      let logs;
      try { logs = await this.line.ask("eth_getLogs", [{ fromBlock: numberToHex(d.from), toBlock: numberToHex(d.from + this.span - 1n), topics: [TOPIC] }]); if (!Array.isArray(logs)) throw new Error("not a list"); }
      catch (e) {
        if (!e.answered && !e.tooLong) throw e;                // no answer is not an answer: the same again next time
        if (this.span > 1n) { this.span /= 2n; continue; }
        if (!e.tooLong) throw e;
        this.log(`Block ${d.from} has too many events and is left out. An owner in it can call setBot again.`); logs = [];
      }
      const mine = new Map(d.queue.map((q) => [q.box, q]));
      for (const l of logs) {
        const box = String(l?.address).toLowerCase(); if (!isAddr(box) || l.topics?.length !== 1 || bare(l.data).length !== 64 || `0x${bare(l.data).slice(24)}` !== d.bot) continue;
        if (d.boxes[box]) Object.assign(d.boxes[box], { again: true, ...(d.boxes[box].state === "waiting" ? { next: 0, tries: 0 } : {}) }); else mine.set(box, { box });
      }
      d.queue = [...mine.values()]; d.from += this.span; this.span *= 2n; this.save();
    }
  }

  /** May this contract be served at all? -> { box, account, asset, coin } or { no }. Nothing here changes with time but the exchange's list of coins. */
  async inspect(box) {
    const v = readCode(await this.line.ask("eth_getCode", [box, "latest"])); if (!v) return { no: "code" };
    if (v.owner !== v.account) {
      const h = this.homes && readHome(await this.line.ask("eth_getCode", [v.account, "latest"]));
      if (!h || h.owner !== v.owner || h.road !== roadOf(v.owner, v.account).toLowerCase()) return { no: "account" };
      if (v.side === "short" && h.version !== 2) return { no: "oldhome" };
    }
    const u = (await this.hyper.info({ type: "metaAndAssetCtxs" }))?.[0]?.universe?.[v.asset];
    if (!u || !MARKETS.includes(u.name)) return { no: "coin" };
    if (v.toE8 !== 10n ** BigInt(2 + u.szDecimals) || v.maxLeverage !== u.maxLeverage) return { no: "numbers" };
    if (!madeBy(v.owner, box, BigInt(await this.line.ask("eth_getTransactionCount", [v.owner, "latest"])))) return { no: "creator" };
    return { box, account: v.account, asset: v.asset, coin: u.name, ...(v.side ? { side: v.side } : {}), ...(v.owner !== v.account ? { home: v.owner } : {}) };
  }
  async judge() {
    const d = this.data; let told = 0, more = 0;
    const refuse = (box, why) => { d.refused = [...d.refused.filter((x) => x.box !== box), { box, why }].slice(-REFUSED); };
    try {
      for (const end = this.now() + this.times.search; d.queue.length && this.now() < end;) {
        const [{ box }] = d.queue; let r;
        try { r = await this.inspect(box); } catch (e) {
          if (!e.answered && !e.tooLong) throw e;
          const [q] = d.queue.splice(0, 1); q.tries = (q.tries ?? 0) + 1; if (q.tries < 5) d.queue.push(q); else { refuse(box, "unreadable"); this.log(`${box} is left out, it cannot be looked at: ${short(e)}`); }
          if (d.queue.every((x) => x.tries)) break; continue;  // the others first
        }
        if (r.no) { refuse(box, r.no); if (told++ < 10) this.log(`${box} is ignored: ${WHY[r.no]}.`); else more++; }
        else {
          d.refused = d.refused.filter((x) => x.box !== box);
          d.boxes[box] = { state: "waiting", account: r.account, asset: r.asset, coin: r.coin, ...(r.side ? { side: r.side } : {}), ...(r.home ? { home: r.home } : {}), since: this.now(), asked: 0, next: 0, tries: 0, fails: 0, lastLook: 0, checked: 0, busy: 0, again: true, paused: false, why: "new" };
          const all = this.of("waiting"); if (all.length > WAITING) delete d.boxes[all.sort((a, b) => b[1].tries - a[1].tries || a[1].since - b[1].since)[0][0]];
        }
        d.queue.shift();
      }
    } finally { if (more) this.log(`${more} more are ignored.`); this.save(); }
  }
  of(state) { return Object.entries(this.data.boxes).filter(([, b]) => b.state === state); }
  /** A place is taken until the day is over once its box has used gas. So all boxes of a day together can never use more than the day's gas. */
  free() { return Math.max(0, this.gas.boxes - new Set([...this.of("served").map(([a]) => a), ...this.sender.boxesToday]).size); }

  async approved(box, b) {
    const agent = await this.official(box, b.account), role = await this.hyper.info({ type: "userRole", user: agent });
    return role?.role === "agent" && String(role.data?.user).toLowerCase() === b.account;
  }
  /** Boxes that wait for a place or for their owner's last step. Who fails is asked less and less often, and first comes who was not asked
   *  for the longest time, so many bad ones do not hold up a good one. */
  async admit() {
    const now = this.now(), list = this.of("waiting").filter(([, b]) => b.next <= now).sort((x, y) => x[1].asked - y[1].asked || x[1].since - y[1].since).slice(0, ADMIT);
    for (const [box, b] of list) {
      if (this.hyper.used > this.hyper.perMinute / 2) break;   // later: the boxes with a place need it more
      const wait = (why) => { b.next = this.now() + Math.min(MIN * 2 ** b.tries, 60 * MIN); b.tries = Math.min(b.tries + 1, 6); if (b.why !== why) this.log(`${box} waits: ${WHY[why]}.`); b.why = why; };
      b.asked = this.now(); b.next = this.now() + MIN;                               // first: whatever happens now, it is not asked again at once
      try { await this.one(box, b, now, wait); } catch (e) { if (e.crash || (!e.answered && !e.tooLong)) throw e; this.say(`${box}: ${short(e)}`); wait("unreadable"); }
    }
    this.save();
  }
  async one(box, b, now, wait) {
    if ((await this.client(box, b.account, b.side).state()).bot.toLowerCase() !== this.data.bot) { delete this.data.boxes[box]; return; }
    if (this.of("served").some(([, x]) => x.account === b.account && x.asset === b.asset)) { wait("double"); return; }
    if (b.home && !this.homes) { wait("account"); return; }
    if (b.home && !this.homes.ready(b.account)) { wait("home"); return; }
    if (!(await this.approved(box, b))) { wait("signer"); return; }
    if (!this.free() && !this.sender.boxesToday.includes(box)) {
      const idle = this.of("served").filter(([a, x]) => now - x.busy > this.times.idle && !this.sender.boxesToday.includes(a)).sort((x, y) => x[1].busy - y[1].busy)[0];
      if (!idle) { wait("full"); return; }
      this.leave(...idle, "idle");
    }
    Object.assign(b, { state: "served", tries: 0, fails: 0, next: 0, busy: now, why: null }); if (b.home) this.homes.get(b.account).next = 0; this.log(`${box} (${b.coin}${b.side === "short" ? ", short" : ""}) is served now.`);
  }
  leave(box, b, why) { Object.assign(b, { state: "waiting", since: this.now(), next: this.now() + MIN, tries: 1, why }); this.engines.delete(box); this.log(`${box} is not served now: ${WHY[why]}.`); }

  // ---- serving them ----

  engine(box, b) {
    if (!this.engines.has(box)) {
      const client = this.client(box, b.account, b.side), cfg = settings(b.coin);
      const free = async () => { const a = await this.hyper.info({ type: "clearinghouseState", user: b.account }); const all = usd(a?.withdrawable ?? "0", { up: false }); return b.home ? this.homes.usable(b.account, all) : all; };
      this.engines.set(box, new Engine({ store: new Store(join(this.dir, "boxes"), box), client, arrivals: { free, clean: !!b.home }, cfg, user: { ...cfg.users[0], id: box, address: b.account }, mode: "elysium", short: b.side === "short", looks: 20, now: this.now, sleep: this.sleep, hook: this.hook, log: (t) => this.log(`${box} (${b.coin}): ${t}`) }));
      this.engines.get(box).approved = true;                   // look() takes that back when the last check is an hour old: a restart need not ask it all again at once
    }
    return this.engines.get(box);
  }
  async look(box, b) {
    const e = this.engine(box, b), st = await e.client.state();
    if (st.bot.toLowerCase() !== this.data.bot) { delete this.data.boxes[box]; this.engines.delete(box); this.log(`${box}: its owner chose another bot. Not served any more.`); return; }   // its ledger stays
    b.paused = st.paused; if (this.now() - b.checked > this.times.recheck) e.approved = false;
    if (b.again) { b.again = false; await this.startAgain(box, b, e); }
    const s = await e.tick(), open = !!(s.size || s.pending);
    if (b.home) { b.traded = s.trades.at(-1)?.time ?? 0; b.pending = !!s.pending; }
    if (e.approved) { if (this.now() - b.checked > this.times.recheck) b.checked = this.now(); }
    else if (!open && b.fails >= 5) return this.leave(box, b, "signer");
    if (open || s.trades.at(-1)?.time > b.busy) b.busy = this.now();
    b.stopped = !!s.halted || e.store.paused; b.open = s.size > 0n;
    b.why = e.store.paused ? "liquidated" : s.halted ? "stopped" : st.paused ? "paused" : s.problem ? "trouble" : this.sender.isDry(box) ? "gas" : null;
    if (s.problem) throw new Error(s.problem);
    b.lastLook = this.now(); b.fails = 0; b.next = this.now() + (this.sender.missed.delete(box) ? 0 : b.open && !b.stopped ? this.times.open : this.times.every);
  }
  /** The bot stopped at a box (a liquidation, an odd size, five orders that failed) and its owner called setBot once more: that means go on. */
  async startAgain(box, b, e) {
    const s = e.store.load(); if (s?.pending) { b.again = true; return; } if (!s || (!s.halted && !e.store.paused)) return;
    const { held } = await e.position(s);
    if (held !== s.size) {
      if (held !== 0n) return this.log(`${box}: its owner wants to go on, but the account holds another position than the ledger. It has to be closed first.`);
      renameSync(e.store.file, `${e.store.file}.old`);   // all of it is gone: a new ledger, the last old one is kept
      e.store.resume();
    } else await e.resume();
    this.log(`${box}: its owner called setBot again. Going on.`);
  }

  /** Ledgers of boxes that left, with nothing open in them: only the newest are kept. A box that comes back starts a new one. */
  tidy() {
    if (this.now() - this.tidied < 24 * 60 * MIN) return; this.tidied = this.now();
    const dir = join(this.dir, "boxes"); if (!existsSync(dir)) return;
    const gone = readdirSync(dir).filter((f) => f.endsWith(".json") && !this.data.boxes[f.slice(0, 42)]).map((f) => ({ f, t: statSync(join(dir, f)).mtimeMs })).sort((a, b) => b.t - a.t).slice(LEDGERS);
    for (const { f } of gone) {
      let s = null; try { s = fromText(readFileSync(join(dir, f), "utf8")); } catch { continue; }
      if (!s.size && !s.pending) for (const x of [f, `${f}.old`, `${f.slice(0, 42)}.paused`]) rmSync(join(dir, x), { force: true });
    }
  }
  async serve(box, b) {
    if ((await this.within(this.times.look, async () => { await this.look(box, b); return true; }, `${box} (${b.coin})`)) === undefined) {
      b.fails += 1; if (!b.why || b.why === "gas") b.why = "trouble"; b.next = this.now() + Math.min(this.times.every * 2 ** Math.min(b.fails, 6), b.open ? this.times.bad : this.times.most); this.save(); return false;
    }
    this.save(); return true;
  }

  /** One round: the boxes first, some side by side, then the search for new ones. Only their questions overlap: transactions go one by one. */
  async round() {
    if (this.homes?.broken) throw this.homes.broken;
    if (this.switch.paused) return this.publish();
    let low = false;
    const there = await this.within(this.times.look, async () => {
      await this.sender.chain(); const has = await this.sender.balance(); low = has < this.gas.low && (await this.sender.balance()) < this.gas.low; this.level = low ? "out" : has < this.gas.warn ? "low" : "ok"; await this.sender.clear(); return true;
    }, "Elysium");
    if (!there) return this.publish();                         // no chain, no boxes: that is not the boxes' fault
    if (low && !this.data.out) { this.over = "The bot has too little test HYPE for gas. It stops here."; this.log(this.over); return this.publish(); }
    const due = this.of("served").filter(([, b]) => b.next <= this.now()).sort((x, y) => (y[1].open ? 1 : 0) - (x[1].open ? 1 : 0) || x[1].lastLook - y[1].lastLook); let good = !due.length;
    const side = async () => { while (due.length && !this.stopping && !this.switch.paused) { const [box, b] = due.shift(); if (await this.serve(box, b)) { good = true; this.data.looked = this.now(); } this.publish(true); } };
    const all = await Promise.allSettled(Array.from({ length: this.times.side }, side)), bad = all.find((x) => x.status === "rejected"); if (bad) throw bad.reason;
    if (good) this.data.looked = this.now(); this.tidy();
    for (const step of ["search", "judge", "admit"]) if (!this.stopping) await this.within(this.times.look, () => this[step](), step);
    this.homes?.kick();                                        // beside the next rounds: nobody waits for it
    this.publish();
  }
  /** For everybody. Only what is on the chain anyway, when this program looked last, and words from the list WHY. `soon`: not more often than needed. */
  publish(soon = false) {
    if (soon && this.now() - (this.told ?? 0) < 5_000) return; this.told = this.now();
    const running = !this.over && !this.stopping, out = !running || this.switch.paused, word = (w) => (WHY[w] ? w : null);
    const waiting = this.of("waiting").map(([box, b]) => ({ box, coin: b.coin, side: b.side ?? "long", why: word(b.why) ?? "new" })), served = this.of("served").map(([box, b]) => ({ box, coin: b.coin, side: b.side ?? "long", lastLook: b.lastLook, paused: out || b.paused || !!b.stopped, why: word(b.why) }));
    mkdirSync(dirname(this.public), { recursive: true });
    writeSafely(this.public, `${JSON.stringify({ network: "Elysium testnet, play money", bot: this.data.bot, time: this.now(), looked: this.data.looked, staleAfter: this.times.gone, running, paused: out, gas: this.level, maxFeesInLongUsd: Number(settings(MARKETS[0]).maxLong) / 1e6, places: this.gas.boxes, free: this.free(), boxes: served, waiting, refused: this.data.refused.map(({ box, why }) => ({ box, why: word(why) })), ...(this.homes ? { home: this.homes.public() } : {}) })}\n`, 0o644);
  }
  run({ until = Infinity } = {}) {
    return this.switch.locked(async () => {
      const chain = await this.line.ask("eth_chainId", []).catch((e) => { if (e.later) return CHAIN; throw e; });   // no answer: go on, each round asks again before anything else
      if (Number(chain) !== CHAIN) throw new Error("This is not Elysium's testnet.");
      const boxes = join(this.dir, "boxes"); if (existsSync(boxes)) for (const f of readdirSync(boxes)) if (/\.lock(\.|$)/.test(f)) rmSync(join(boxes, f));   // from a crash: nobody else is here while we hold the folder's lock
      while (!this.over && !this.stopping && this.now() < until) {
        await this.round(); this.quiet = 0; if (this.over || this.stopping) break;
        await new Promise((ok) => { const t = setTimeout(ok, Math.max(0, Math.min(this.times.round, until - this.now()))); this.wake = () => { clearTimeout(t); ok(); }; });
      }
      this.stopping = true; await this.homes?.going; if (this.homes?.broken) throw this.homes.broken; this.publish(); return this.over;
    }, 1_000);
  }
  stop() { this.stopping = true; this.wake?.(); }
}

/** Is it well? Only from the public file, so anybody can ask, also from another computer. -> { ok, text } */
export function health(text, now = Date.now()) {
  let p; try { p = JSON.parse(text); if (!Number.isFinite(p.time) || !Number.isFinite(p.looked) || !Array.isArray(p.boxes)) throw new Error(); } catch { return { ok: false, text: "The status file is missing or damaged." }; }
  const min = (t) => `${Math.round((now - t) / MIN)} minutes ago`, bad = [];
  if (p.gas === "out") bad.push("It has no gas left."); else if (p.gas === "low") bad.push("Gas runs low: send the bot test HYPE.");
  if (p.home?.gas === "out") bad.push("No gas left on HyperEVM: no profit goes home."); else if (p.home?.gas === "low") bad.push("Gas on HyperEVM runs low: send the bot test HYPE there.");
  if (!p.running) bad.push("The bot was stopped."); else if (now - p.time > TIMES.gone) bad.push(`No sign of life since ${min(p.time)}.`); else if (!p.paused && now - p.looked > TIMES.gone) bad.push(p.looked ? `The last good look was ${min(p.looked)}.` : "It has not managed one look yet.");
  if (now - p.time < -TIMES.gone) bad.push("The time in the file is in the future.");
  return { ok: !bad.length, text: bad.join(" ") || (p.paused ? "It runs, but somebody paused it: nothing is sent, the safety brake stands still too." : `It runs. ${p.boxes.length} of ${p.places} places taken.`) };
}
/** What goes to the log: no secret by accident (nothing as long as a key), one line each, and not more than so many in an hour. */
export function quietly(out, { now = Date.now, most = 1_000 } = {}) {
  let hour = 0, n = 0;
  return (t) => {
    const h = Math.floor(now() / 3_600_000); if (h !== hour) { if (n > most) out(`${n - most} more lines were left out.`); hour = h; n = 0; }
    n += 1; if (n <= most) out(`${new Date(now()).toISOString().slice(0, 19)}  ${String(t).replace(/(0x)?[0-9a-fA-F]{64,}/g, "[hidden]").replace(/\s+/g, " ").slice(0, 400)}`);
  };
}

const HELP = `One bot for many boxes. PLAY MONEY, Elysium's testnet only.

  node shared.js new-key       makes this bot's own key and prints its address
  node shared.js run           serves every box, long or short, whose owner called setBot with that address
                               --seconds 600 (stop after), --home on (boxes on home accounts too, and their way home)
  node shared.js status        what the public file says
  node shared.js health        ends with an error if the bot stands still or gas runs low
  node shared.js pause         sends nothing more, for any box
  node shared.js resume        go on
  node shared.js check 0x...   would it serve this box? Only reads, needs no key

  --data FOLDER    the ledgers, for nobody else (data/shared)
  --public FILE    the status for everybody (public.json in that folder). Give it a folder of its own for a web server
  --key FILE       the key (bot.key in the data folder). As a systemd service: its credential bot.key
`;
export async function main(argv, { dir: given = join(HERE, "data", "shared"), out = console.log, make = (o) => new Shared(o), env = process.env } = {}) {
  const o = {}, words = [], takes = { run: ["data", "public", "key", "seconds", "home"], status: ["data", "public"], health: ["data", "public"], "new-key": ["data", "key"], pause: ["data"], resume: ["data"], check: [] };
  for (let i = 0; i < argv.length; i++) { if (!argv[i].startsWith("--")) { words.push(argv[i]); continue; } const k = argv[i].slice(2), v = argv[++i]; if (!takes[words[0]]?.includes(k) || !v || v.startsWith("--") || k in o) throw new Error("Unknown or incomplete option. See: node shared.js help"); o[k] = v; }
  const [cmd = "help", arg] = words; if (words.length > (cmd === "check" ? 2 : 1) || (o.home && o.home !== "on") || (o.seconds && !/^[1-9]\d{0,6}$/.test(o.seconds))) throw new Error("Unknown option. See: node shared.js help");
  const dir = o.data ?? given, publicFile = o.public ?? join(dir, "public.json"), safe = env.CREDENTIALS_DIRECTORY ? join(env.CREDENTIALS_DIRECTORY, "bot.key") : null;
  const keyFile = o.key ?? (safe && existsSync(safe) ? safe : join(dir, "bot.key")), sw = () => new Store(dir, "shared");
  switch (cmd) {
    case "help": return out(HELP);
    case "new-key": {
      sw(); if (existsSync(keyFile)) throw new Error("There is a key already. It is kept.");
      const key = generatePrivateKey(); writeSafely(keyFile, `${key}\n`);
      return out(`Made a new key, for Elysium's testnet only. It stays in this folder. Its address needs a little test HYPE:\n${accountOf(key).address}`);
    }
    case "status": return out(existsSync(publicFile) ? JSON.stringify(JSON.parse(readFileSync(publicFile, "utf8")), null, 1) : "It has not run yet.");
    case "health": { const h = health(existsSync(publicFile) ? readFileSync(publicFile, "utf8") : ""); if (!h.ok) throw new Error(h.text); return out(h.text); }
    case "pause": sw().pause(); return out("Paused. Nothing more is sent. A transaction already sent can still go in. Take profit, trend and safety brake stand still too.");
    case "resume": sw().resume(); return out("Going on, if the bot runs.");
    case "check": {
      if (!isAddr(arg)) throw new Error("Which box? For example: node shared.js check 0x...");
      const box = arg.toLowerCase(), s = make({ dir }), r = await s.inspect(box); if (r.no) return out(`No: ${WHY[r.no]}.`);
      return out(`Yes, a ${r.side === "short" ? "ShortBox" : "LongBox"} for ${r.coin}, made by its owner. ${(await s.approved(box, r)) ? "Its signer is approved." : "Its signer is not approved on Hyperliquid's testnet yet, so it has to wait."} Its bot now: ${(await s.client(box, r.account, r.side).state()).bot}`);
    }
    case "run": {
      if (!existsSync(keyFile)) throw new Error("No key yet. Run: node shared.js new-key");
      // systemd lets its service read a credential by an access list, which shows here as the group's right to read
      if (statSync(keyFile).mode & (keyFile === safe ? 0o037 : 0o077)) throw new Error("Other people on this computer can read the key. Run: chmod 600 on it.");
      const s = make({ dir, key: accountOf(readFileSync(keyFile, "utf8").trim()), publicFile, home: o.home === "on", log: quietly(out) }), stop = () => s.stop();
      process.once("SIGINT", stop); process.once("SIGTERM", stop);
      // Every wait has an end. Should one still hang, ending is better than standing still: the ledger survives it and the service starts again
      const watch = setInterval(() => { if ((s.quiet = (s.quiet ?? 0) + 1) > 15) { out("No round came to an end for a quarter of an hour. Ending."); process.exit(1); } }, MIN);
      out(`PLAY MONEY, Elysium's testnet. Bot ${s.data.bot}. Stop: Ctrl+C`);
      try { if (await s.run({ until: o.seconds ? Date.now() + Number(o.seconds) * 1000 : Infinity })) process.exitCode = 3; } finally { clearInterval(watch); process.off("SIGINT", stop); process.off("SIGTERM", stop); }
      return;
    }
    default: throw new Error("Unknown command. See: node shared.js help");
  }
}
if (process.argv[1] === fileURLToPath(import.meta.url)) main(process.argv.slice(2)).catch((e) => { console.error(short(e)); process.exitCode = 1; });
