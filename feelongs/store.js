// The ledger on disk. A file is replaced as a whole or not at all, and one program at a time changes it.

import { closeSync, existsSync, fchmodSync, fsyncSync, linkSync, mkdirSync, openSync, readFileSync, renameSync, rmSync, statSync, writeSync } from "node:fs";
import { dirname, join } from "node:path";
import { randomBytes } from "node:crypto";
import { uptime } from "node:os";
import { setTimeout as sleep } from "node:timers/promises";

const ME = randomBytes(8).toString("hex");
export const toText = (o) => JSON.stringify(o, (_, v) => (typeof v === "bigint" ? `${v}n` : v), 1);
export const fromText = (t) => JSON.parse(t, (_, v) => (typeof v === "string" && /^-?\d+n$/.test(v) ? BigInt(v.slice(0, -1)) : v));

export function writeSafely(path, text, mode = 0o600) {
  const tmp = `${path}.new`, fd = openSync(tmp, "w", mode);
  try { fchmodSync(fd, mode); writeSync(fd, text); fsyncSync(fd); } finally { closeSync(fd); }
  renameSync(tmp, path);
  const d = openSync(dirname(path), "r"); try { fsyncSync(d); } finally { closeSync(d); }
}

const boot = () => Math.round(Date.now() / 1000 - uptime());      // when this computer was started, in seconds
const alive = (pid) => { try { process.kill(pid, 0); return true; } catch (e) { return e.code === "EPERM"; } };

export class Store {
  /** lock: the coins of one basket share it, because one key sends the orders of all of them. */
  constructor(dir, name, lock = name) {
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    const at = (x) => join(dir, `${name}.${x}`);
    this.file = at("json"); this.lockFile = join(dir, `${lock}.lock`); this.pauseFile = at("paused"); this.closeFile = at("close");
  }
  /** null when there is none yet. A damaged one is an error: starting over would forget what was bought. */
  load() {
    let text; try { text = readFileSync(this.file, "utf8"); } catch (e) { if (e.code === "ENOENT") return null; throw e; }
    try { const s = fromText(text); if (s.version !== 1) throw new Error(); return s; } catch { throw new Error(`${this.file} is damaged. Nothing was changed. Do not delete it while a long is open.`); }
  }
  save(s) { writeSafely(this.file, toText(s)); }

  // Switches are files of their own, so they work at once, also while the bot waits for the exchange.
  get paused() { return existsSync(this.pauseFile); }
  pause() { writeSafely(this.pauseFile, "paused\n"); }
  resume() { rmSync(this.pauseFile, { force: true }); }
  get closeAsked() { return existsSync(this.closeFile); }
  askClose() { this.pause(); writeSafely(this.closeFile, "close\n"); }
  closeTaken() { rmSync(this.closeFile, { force: true }); }

  /** Does the program that made this lock still run? One that says nothing (made by a crash, or by a power cut) counts for ten seconds. */
  stale(path = this.lockFile) {
    let o; try { o = JSON.parse(readFileSync(path, "utf8")); } catch { try { return Date.now() - statSync(path).mtimeMs > 10_000; } catch { return false; } }
    if (o.boot !== undefined && Math.abs(o.boot - boot()) > 120) return true;   // from before a restart of the computer: its number may belong to another program now
    return o.pid === process.pid ? o.me !== ME : !alive(o.pid);
  }
  take(path) {
    if (existsSync(path)) return false;
    const mine = `${path}.${process.pid}`;                          // written first and then put in place as a whole: a crash in between leaves no lock without an owner
    writeSafely(mine, JSON.stringify({ pid: process.pid, me: ME, boot: boot() }));
    try { linkSync(mine, path); return true; } catch (e) { if (e.code === "EEXIST") return false; throw e; } finally { rmSync(mine, { force: true }); }
  }
  async locked(fn, waitMs = 90_000) {
    const end = Date.now() + waitMs;
    while (!this.take(this.lockFile)) {
      const guard = `${this.lockFile}.old`;                         // only one program at a time takes an old lock away
      if (this.stale()) { if (this.take(guard)) { try { if (this.stale()) rmSync(this.lockFile); } finally { rmSync(guard, { force: true }); } continue; } if (this.stale(guard)) rmSync(guard, { force: true }); }
      if (Date.now() > end) throw new Error(`Another program is using the ledger. If none is running, delete ${this.lockFile}`);
      await sleep(50);
    }
    try { return await fn(); } finally { rmSync(this.lockFile, { force: true }); }
  }
}
