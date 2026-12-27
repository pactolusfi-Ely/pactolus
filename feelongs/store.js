// The ledger on disk. A file is replaced as a whole or not at all, and one program at a time changes it.

import { closeSync, existsSync, fsyncSync, mkdirSync, openSync, readFileSync, renameSync, rmSync, writeSync } from "node:fs";
import { dirname, join } from "node:path";
import { randomBytes } from "node:crypto";
import { setTimeout as sleep } from "node:timers/promises";

const ME = randomBytes(8).toString("hex");
export const toText = (o) => JSON.stringify(o, (_, v) => (typeof v === "bigint" ? `${v}n` : v), 1);
export const fromText = (t) => JSON.parse(t, (_, v) => (typeof v === "string" && /^-?\d+n$/.test(v) ? BigInt(v.slice(0, -1)) : v));

export function writeSafely(path, text, mode = 0o600) {
  const tmp = `${path}.new`, fd = openSync(tmp, "w", mode);
  try { writeSync(fd, text); fsyncSync(fd); } finally { closeSync(fd); }
  renameSync(tmp, path);
  const d = openSync(dirname(path), "r"); try { fsyncSync(d); } finally { closeSync(d); }
}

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

  stale() {
    let o; try { o = JSON.parse(readFileSync(this.lockFile, "utf8")); } catch { return false; }
    return o.pid === process.pid ? o.me !== ME : !alive(o.pid);
  }
  take(path) {
    let fd; try { fd = openSync(path, "wx", 0o600); } catch (e) { if (e.code === "EEXIST") return false; throw e; }
    try { writeSync(fd, JSON.stringify({ pid: process.pid, me: ME })); } finally { closeSync(fd); } return true;
  }
  async locked(fn, waitMs = 90_000) {
    const end = Date.now() + waitMs;
    while (!this.take(this.lockFile)) {
      if (this.stale() && this.take(`${this.lockFile}.old`)) { try { if (this.stale()) rmSync(this.lockFile); } finally { rmSync(`${this.lockFile}.old`, { force: true }); } continue; }
      if (Date.now() > end) throw new Error(`Another program is using the ledger. If none is running, delete ${this.lockFile}`);
      await sleep(50);
    }
    try { return await fn(); } finally { rmSync(this.lockFile, { force: true }); }
  }
}
