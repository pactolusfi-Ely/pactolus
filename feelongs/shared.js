// One bot for many boxes, Elysium TESTNET only: node shared.js help
//
// An owner calls setBot(this bot's address) in their own LongBox. The bot finds that on the chain, looks closely at the box, and then follows
// its rules with the same engine as before (engine.js), one box after the other. It has one key and one queue (sender.js).
// It knows no vault, no fees and no home account: a box may use what is free on its owner's own Hyperliquid testnet account, and the
// box's allowance is the limit for that.

import { existsSync, readFileSync, readdirSync, renameSync, rmSync, statSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { setTimeout as pauseFor } from "node:timers/promises";
import { getContractAddress, keccak256, numberToHex, toHex } from "viem";
import { generatePrivateKey } from "viem/accounts";
import { CHAIN, ElysiumClient } from "./elysium.js";
import { Engine } from "./engine.js";
import { officialAgent } from "./keys.js";
import { Elysium, Hyper } from "./lines.js";
import { MARKETS, readConfig, usd } from "./rules.js";
import { GAS, Sender } from "./sender.js";
import { accountOf } from "./sign.js";
import { Store, fromText, toText, writeSafely } from "./store.js";

const HERE = fileURLToPath(new URL(".", import.meta.url)), ART = JSON.parse(readFileSync(join(HERE, "longbox.json"), "utf8"));
const TOPIC = keccak256(toHex("BotSet(address)")), MIN = 60_000, NONCES = 20_000n;
/** every: between two looks at a box. look: the longest one look may take, so that one box cannot hold up the others for longer. */
export const TIMES = { every: 30_000, look: 45_000, round: 15_000, search: 10_000, most: 10 * MIN, open: 2 * MIN, recheck: 60 * MIN, idle: 24 * 60 * MIN };
const QUEUE = 200, WAITING = 500, ADMIT = 3;
const isAddr = (a) => typeof a === "string" && /^0x[0-9a-fA-F]{40}$/.test(a), bare = (h) => String(h).replace(/^0x/, "").toLowerCase();
const short = (e) => String(e?.message ?? e).replace(/0x[0-9a-fA-F]{64,}/g, "[hidden]").replace(/\s+/g, " ").slice(0, 200);
export const settings = (market) => readConfig({ exchange: "https://api.hyperliquid-testnet.xyz", market, slippageBps: 50, closeSlippageBps: 100, maxOracleGapBps: 200, maxFeesInLongUsd: "100", tickSeconds: 30, users: [{ id: "shared", depositUsd: "0", assumedYearlyPct: "0" }] });

/** Is this exactly our LongBox? The same comparison as LONGKEYS.inspect on the page. The five values that are built into a box are read from
 *  the code itself, all their places must agree, and everything else must be the same byte by byte. -> the values, or null */
export function readCode(code, art = ART) {
  const run = bare(art.runtime), v = {}; let c = bare(code);
  if (c.length !== run.length || !/^[0-9a-f]+$/.test(c)) return null;
  for (const [name, places] of Object.entries(art.immutables)) for (const at of places) {
    const x = BigInt(`0x${c.slice(at * 2, at * 2 + 64)}`); if ((v[name] ??= x) !== x) return null;
    c = c.slice(0, at * 2) + "0".repeat(64) + c.slice(at * 2 + 64);
  }
  if (c !== run || v.owner >> 160n || v.account >> 160n || v.asset >> 32n || !v.owner) return null;
  const addr = (x) => `0x${x.toString(16).padStart(40, "0")}`;
  return { owner: addr(v.owner), account: addr(v.account), asset: Number(v.asset), toE8: v.toE8, maxLeverage: Number(v.maxLeverage) };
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
}

export class Shared {
  constructor({ dir, key, local = false, rpc, url, perMinute, gas = GAS, times = {}, behind = 10n, now = Date.now, sleep = pauseFor, timeoutMs = 10_000, official = officialAgent, hook = () => {}, log = () => {} }) {
    const o = { local, now, sleep, timeoutMs };
    Object.assign(this, { dir, local, gas, behind, now, sleep, official, hook, log, times: { ...TIMES, ...times }, over: null, engines: new Map(), span: null });
    this.line = new Elysium({ ...o, ...(rpc ? { rpc } : {}) }); this.hyper = new Hyper({ ...o, ...(url ? { url } : {}), ...(perMinute ? { perMinute } : {}) });
    this.switch = new Store(dir, "shared"); this.file = join(dir, "book.json"); this.public = join(dir, "public.json");
    if (!key) return;                                          // only to look at a box
    const me = key.address.toLowerCase(); this.data = this.load(me);
    this.sender = new Sender({ line: this.line, key, book: this, gas, now, sleep, hook, log }); this.sender.stopped = () => this.switch.paused;
  }
  load(bot) {
    if (!existsSync(this.file)) return { version: 1, bot, from: 0n, queue: [], boxes: {}, gas: { day: 0, total: 0n, boxes: {} }, out: null };
    let d; try { d = fromText(readFileSync(this.file, "utf8")); if (d.version !== 1 || !isAddr(d.bot)) throw new Error(); } catch { throw new Error(`${this.file} is damaged. Nothing was changed.`); }
    if (d.bot !== bot) throw new Error("This folder belongs to another bot key.");
    return d;
  }
  /** What cannot be written down must not be done: that ends the program. */
  save() { try { writeSafely(this.file, toText(this.data)); } catch (e) { throw Object.assign(e, { crash: true }); } }

  client(box, account) { return new BoxClient({ line: this.line, sender: this.sender ?? { address: `0x${"0".repeat(40)}` }, api: this.hyper, rpc: this.line.url, local: this.local, box, user: account, sleep: this.sleep, official: this.official }); }
  /** One piece of work with a time limit. Whatever goes wrong in it stays in it, but a crash and a full disk. */
  async within(ms, fn, name) {
    this.line.until = this.hyper.until = this.now() + ms;
    try { return await fn(); } catch (e) { if (e?.crash) throw e; this.say(`${name}: ${short(e)}`); return undefined; }
    finally { this.line.until = this.hyper.until = Infinity; }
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
    const v = readCode(await this.line.ask("eth_getCode", [box, "latest"])); if (!v) return { no: "it is not our LongBox" };
    if (v.owner !== v.account) return { no: "it trades for another account than its owner's" };
    const u = (await this.hyper.info({ type: "metaAndAssetCtxs" }))?.[0]?.universe?.[v.asset];
    if (!u || !MARKETS.includes(u.name)) return { no: "it is for a coin the bot does not trade" };
    if (v.toE8 !== 10n ** BigInt(2 + u.szDecimals) || v.maxLeverage !== u.maxLeverage) return { no: "its numbers are not the exchange's" };
    if (!madeBy(v.owner, box, BigInt(await this.line.ask("eth_getTransactionCount", [v.owner, "latest"])))) return { no: "its owner did not create it" };
    return { box, account: v.account, asset: v.asset, coin: u.name };
  }
  async judge() {
    const d = this.data; let told = 0, more = 0;
    try {
      for (const end = this.now() + this.times.search; d.queue.length && this.now() < end;) {
        const [{ box }] = d.queue; let r;
        try { r = await this.inspect(box); } catch (e) {
          if (!e.answered && !e.tooLong) throw e;
          const [q] = d.queue.splice(0, 1); q.tries = (q.tries ?? 0) + 1; if (q.tries < 5) d.queue.push(q); else this.log(`${box} is left out, it cannot be looked at: ${short(e)}`);
          if (d.queue.every((x) => x.tries)) break; continue;  // the others first
        }
        if (r.no) { if (told++ < 10) this.log(`${box} is ignored: ${r.no}.`); else more++; }
        else {
          d.boxes[box] = { state: "waiting", account: r.account, asset: r.asset, coin: r.coin, since: this.now(), next: 0, tries: 0, fails: 0, lastLook: 0, checked: 0, busy: 0, again: true, paused: false, note: "" };
          const all = this.of("waiting"); if (all.length > WAITING) delete d.boxes[all.sort((a, b) => b[1].tries - a[1].tries || a[1].since - b[1].since)[0][0]];
        }
        d.queue.shift();
      }
    } finally { if (more) this.log(`${more} more are ignored.`); this.save(); }
  }
  of(state) { return Object.entries(this.data.boxes).filter(([, b]) => b.state === state); }
  /** A place is taken until the day is over once its box has used gas. So all boxes of a day together can never use more than the day's gas. */
  full() { return new Set([...this.of("served").map(([a]) => a), ...this.sender.boxesToday]).size >= this.gas.boxes; }

  async approved(box, b) {
    const agent = await this.official(box, b.account), role = await this.hyper.info({ type: "userRole", user: agent });
    return role?.role === "agent" && String(role.data?.user).toLowerCase() === b.account;
  }
  /** Boxes that wait for a place or for their owner's last step. Who fails is asked less and less often, so many bad ones do not hold up a good one. */
  async admit() {
    const now = this.now(), list = this.of("waiting").filter(([, b]) => b.next <= now).sort((x, y) => x[1].tries - y[1].tries || x[1].since - y[1].since).slice(0, ADMIT);
    for (const [box, b] of list) {
      const wait = (note) => { b.next = this.now() + Math.min(MIN * 2 ** b.tries, 60 * MIN); b.tries = Math.min(b.tries + 1, 6); if (b.note !== note) this.log(`${box} waits: ${note}.`); b.note = note; };
      b.next = this.now() + MIN;                               // first: whatever happens now, it is not asked again at once
      try { await this.one(box, b, now, wait); } catch (e) { if (e.crash || (!e.answered && !e.tooLong)) throw e; wait(short(e)); }
    }
    this.save();
  }
  async one(box, b, now, wait) {
    if ((await this.client(box, b.account).state()).bot.toLowerCase() !== this.data.bot) { delete this.data.boxes[box]; return; }
    if (this.of("served").some(([, x]) => x.account === b.account && x.asset === b.asset)) { wait("its owner has another box for this coin with this bot"); return; }
    if (!(await this.approved(box, b))) { wait("its signer is not approved on Hyperliquid's testnet yet"); return; }
    if (this.full() && !this.sender.boxesToday.includes(box)) {
      const idle = this.of("served").filter(([a, x]) => now - x.busy > this.times.idle && !this.sender.boxesToday.includes(a)).sort((x, y) => x[1].busy - y[1].busy)[0];
      if (!idle) { wait("all places are taken"); return; }
      this.leave(...idle, "nothing happened in it for a day and others wait");
    }
    Object.assign(b, { state: "served", tries: 0, fails: 0, next: 0, busy: now, note: "" }); this.log(`${box} (${b.coin}) is served now.`);
  }
  leave(box, b, why) { Object.assign(b, { state: "waiting", since: this.now(), next: this.now() + MIN, tries: 1, note: why }); this.engines.delete(box); this.log(`${box} is not served now: ${why}.`); }

  // ---- serving them ----

  engine(box, b) {
    if (!this.engines.has(box)) {
      const client = this.client(box, b.account), cfg = settings(b.coin);
      const free = async () => { const a = await this.hyper.info({ type: "clearinghouseState", user: b.account }); return usd(a?.withdrawable ?? "0", { up: false }); };
      this.engines.set(box, new Engine({ store: new Store(join(this.dir, "boxes"), box), client, arrivals: { free }, cfg, user: { ...cfg.users[0], id: box, address: b.account }, mode: "elysium", looks: 20, now: this.now, sleep: this.sleep, hook: this.hook, log: (t) => this.log(`${box} (${b.coin}): ${t}`) }));
    }
    return this.engines.get(box);
  }
  async look(box, b) {
    const e = this.engine(box, b), st = await e.client.state();
    if (st.bot.toLowerCase() !== this.data.bot) { delete this.data.boxes[box]; this.engines.delete(box); this.log(`${box}: its owner chose another bot. Not served any more.`); return; }   // its ledger stays
    b.paused = st.paused; if (this.now() - b.checked > this.times.recheck) e.approved = false;
    if (b.again) { b.again = false; await this.startAgain(box, b, e); }
    const s = await e.tick(), open = !!(s.size || s.pending);
    if (e.approved) { if (this.now() - b.checked > this.times.recheck) b.checked = this.now(); }
    else if (!open && b.fails >= 5) return this.leave(box, b, "its signer or its link is not right any more");
    if (open || s.trades.at(-1)?.time > b.busy) b.busy = this.now();
    b.stopped = !!s.halted || e.store.paused; if (s.problem) throw new Error(s.problem);
    b.lastLook = this.now(); b.fails = 0; b.next = this.now() + this.times.every;
  }
  /** The bot stopped at a box (a liquidation, an odd size, five orders that failed) and its owner called setBot once more: that means go on. */
  async startAgain(box, b, e) {
    const s = e.store.load(); if (s?.pending) { b.again = true; return; } if (!s || (!s.halted && !e.store.paused)) return;
    const { held } = await e.position(s);
    if (held !== s.size) {
      if (held !== 0n) return this.log(`${box}: its owner wants to go on, but the account holds another long than the ledger. It has to be closed first.`);
      renameSync(e.store.file, `${e.store.file}.${this.now()}.old`);   // all of it is gone: a new ledger, the old one is kept
      e.store.resume();
    } else await e.resume();
    this.log(`${box}: its owner called setBot again. Going on.`);
  }

  /** One round: the boxes first, then the search for new ones. */
  async round() {
    if (this.switch.paused) return this.publish();
    let low = false;
    const there = await this.within(this.times.look, async () => {
      await this.sender.chain(); low = (await this.sender.balance()) < this.gas.low && (await this.sender.balance()) < this.gas.low; await this.sender.clear(); return true;
    }, "Elysium");
    if (!there) return this.publish();                         // no chain, no boxes: that is not the boxes' fault
    if (low && !this.data.out) { this.over = "The bot has too little test HYPE for gas. It stops here."; this.log(this.over); return this.publish(); }
    for (const [box, b] of this.of("served").sort((x, y) => x[1].lastLook - y[1].lastLook)) {
      if (this.stopping || this.switch.paused) break;
      if (b.next > this.now()) continue;
      const long = () => { try { return this.engines.get(box)?.store.load()?.size > 0n; } catch { return false; } };
      if ((await this.within(this.times.look, async () => { await this.look(box, b); return true; }, `${box} (${b.coin})`)) === undefined) { b.fails += 1; b.next = this.now() + Math.min(this.times.every * 2 ** Math.min(b.fails, 6), long() ? this.times.open : this.times.most); }
      this.save();
    }
    for (const step of ["search", "judge", "admit"]) if (!this.stopping) await this.within(this.times.look, () => this[step](), step);
    this.publish();
  }
  /** For everybody: nothing in it that is not on the chain or about this program's last look. */
  publish() {
    const out = !!this.over || this.switch.paused || !!this.stopping;
    writeSafely(this.public, `${JSON.stringify({ network: "Elysium testnet, play money", bot: this.data.bot, time: this.now(), paused: out, places: this.gas.boxes, boxes: this.of("served").map(([box, b]) => ({ box, coin: b.coin, lastLook: b.lastLook, paused: out || b.paused || !!b.stopped })) }, null, 1)}\n`, 0o644);
  }
  run({ until = Infinity } = {}) {
    return this.switch.locked(async () => {
      if (Number(await this.line.ask("eth_chainId", [])) !== CHAIN) throw new Error("This is not Elysium's testnet.");
      const boxes = join(this.dir, "boxes"); if (existsSync(boxes)) for (const f of readdirSync(boxes)) if (f.endsWith(".lock")) rmSync(join(boxes, f));   // from a crash: nobody else is here while we hold the folder's lock
      while (!this.over && !this.stopping && this.now() < until) {
        await this.round(); if (this.over || this.stopping) break;
        await new Promise((ok) => { const t = setTimeout(ok, Math.max(0, Math.min(this.times.round, until - this.now()))); this.wake = () => { clearTimeout(t); ok(); }; });
      }
      this.stopping = true; this.publish(); return this.over;
    }, 1_000);
  }
  stop() { this.stopping = true; this.wake?.(); }
}

const HELP = `One bot for many boxes. PLAY MONEY, Elysium's testnet only.

  node shared.js new-key       makes this bot's own key and prints its address
  node shared.js run           serves every box whose owner called setBot with that address
                               --seconds 600 (stop after)
  node shared.js status        what the public file says
  node shared.js pause         sends nothing more, for any box
  node shared.js resume        go on
  node shared.js check 0x...   would it serve this box? Only reads, needs no key
`;
export async function main(argv, { dir = join(HERE, "data", "shared"), out = console.log, make = (o) => new Shared(o) } = {}) {
  const [cmd = "help", arg, value] = argv, keyFile = join(dir, "bot.key"), sw = () => new Store(dir, "shared");
  if (argv.length > (cmd === "run" ? 3 : cmd === "check" ? 2 : 1) || (cmd === "run" && argv.length > 1 && (arg !== "--seconds" || !/^[1-9]\d{0,6}$/.test(value ?? "")))) throw new Error("Unknown option. See: node shared.js help");
  switch (cmd) {
    case "help": return out(HELP);
    case "new-key": {
      sw(); if (existsSync(keyFile)) throw new Error("There is a key already. It is kept.");
      const key = generatePrivateKey(); writeSafely(keyFile, `${key}\n`);
      return out(`Made a new key, for Elysium's testnet only. It stays in this folder. Its address needs a little test HYPE:\n${accountOf(key).address}`);
    }
    case "status": { const f = join(dir, "public.json"); return out(existsSync(f) ? readFileSync(f, "utf8").trim() : "It has not run yet."); }
    case "pause": sw().pause(); return out("Paused. Nothing more is sent. A transaction already sent can still go in. Take profit, trend and safety brake stand still too.");
    case "resume": sw().resume(); return out("Going on, if the bot runs.");
    case "check": {
      if (!isAddr(arg)) throw new Error("Which box? For example: node shared.js check 0x...");
      const box = arg.toLowerCase(), s = make({ dir }), r = await s.inspect(box); if (r.no) return out(`No: ${r.no}.`);
      return out(`Yes, a LongBox for ${r.coin}, made by its owner. ${(await s.approved(box, r)) ? "Its signer is approved." : "Its signer is not approved on Hyperliquid's testnet yet, so it has to wait."} Its bot now: ${(await s.client(box, r.account).state()).bot}`);
    }
    case "run": {
      if (!existsSync(keyFile)) throw new Error("No key yet. Run: node shared.js new-key");
      if (statSync(keyFile).mode & 0o077) throw new Error("Other people on this computer can read the key. Run: chmod 600 on it.");
      const s = make({ dir, key: accountOf(readFileSync(keyFile, "utf8").trim()), log: (t) => out(`${new Date().toISOString().slice(0, 19)}  ${t}`) }), stop = () => s.stop();
      process.once("SIGINT", stop); process.once("SIGTERM", stop); out(`PLAY MONEY, Elysium's testnet. Bot ${s.data.bot}. Stop: Ctrl+C`);
      try { if (await s.run({ until: value ? Date.now() + Number(value) * 1000 : Infinity })) process.exitCode = 3; } finally { process.off("SIGINT", stop); process.off("SIGTERM", stop); }
      return;
    }
    default: throw new Error("Unknown command. See: node shared.js help");
  }
}
if (process.argv[1] === fileURLToPath(import.meta.url)) main(process.argv.slice(2)).catch((e) => { console.error(short(e)); process.exitCode = 1; });
