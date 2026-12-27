// How long does a round over ten boxes take when every answer needs as long as it really does? And how long until the last box is out of danger?
//   node test/timing.mjs 380 260     milliseconds for one answer of Elysium and of Hyperliquid. A third number: boxes side by side. A fourth: how many of the ten are on home
// accounts, each with profit that wants to go on in the very moment of the fall. Real time, some minutes
import { mkdtempSync, rmSync } from "node:fs"; import { tmpdir } from "node:os"; import { join } from "node:path"; import { setTimeout as sleep } from "node:timers/promises";
import { setup, usd } from "./homeworld.js"; import { agentOf, crowd } from "./crowd.js"; import { Shared } from "../shared.js"; import { fromText } from "../store.js"; import { readFileSync } from "node:fs";

const [ely = 380, hyp = 260, side = 4, homes = 0] = process.argv.slice(2).map(Number), w = homes ? await setup() : await crowd(), dir = mkdtempSync(join(tmpdir(), "timing-")), people = [];
const all10 = [["setLeverage", [5]], ["setBrake", [5000, 0n]], ["setAllowance", [100_000_000n]]];
for (let n = 1; n <= 10; n++) people.push(n <= homes ? await w.home(n, { dollars: "25", kept: "25", rules: all10 }) : homes ? await w.plain(n, { dollars: "25", rules: all10 }) : await w.person(n, { dollars: "25", rules: all10 }));
let off = w.t - Date.now(), asked = 0, weight = 0; Object.defineProperty(w, "t", { get: () => Date.now() + off, set: (v) => { off = v - Date.now(); } });
const W = { l2Book: 2, clearinghouseState: 2, orderStatus: 2, userRole: 60 };
w.odd = async () => { asked += 1; await sleep(ely); }; w.odd998 = async () => { await sleep(hyp); }; w.lag = async (b) => { weight += W[b.type] ?? 20; await sleep(b.type === "metaAndAssetCtxs" ? hyp * 3 : hyp); };
const s = new Shared({ dir, key: w.key, local: true, rpc: w.elysiumUrl, url: w.url, behind: 0n, times: { side }, ...(homes ? { home: true, homeRpc: w.hy.client().rpc } : {}), now: () => w.t, official: async (box) => agentOf(box), log: process.env.TALK ? (t) => console.log(((w.t - 1.8e12) / 1000).toFixed(1), t) : () => {} });
const all = (f) => people.every((p) => { try { return f(fromText(readFileSync(join(dir, "boxes", `${p.box}.json`), "utf8"))); } catch { return false; } });
const round = s.round.bind(s), took = []; s.round = async () => { const t = Date.now(); await round(); took.push(Date.now() - t); };
const going = s.run(), until = async (f, max) => { const t = Date.now(); while (!f()) { if (Date.now() - t > max) throw new Error("too slow"); await sleep(100); } return (Date.now() - t) / 1000; };
try {
  console.log(`all ten bought after ${await until(() => all((l) => l.size > 0n && !l.pending), 400_000)} s`);
  const ages = []; took.length = asked = weight = 0; const from = Date.now();
  while (Date.now() - from < 90_000) { ages.push(Math.max(...Object.values(s.data.boxes).map((b) => w.t - (b.lastLook || w.t)))); await sleep(200); }
  console.log(`quiet, ten longs open: rounds of ${took.map((x) => (x / 1000).toFixed(1)).join(", ")} s; the oldest look was ${(Math.max(...ages) / 1000).toFixed(1)} s old; a minute: ${Math.round((asked * 60_000) / (Date.now() - from))} questions to Elysium, weight ${Math.round((weight * 60_000) / (Date.now() - from))} of 1200 at Hyperliquid`);
  const n = w.orders; if (homes) { await w.fresh(); for (const p of people.slice(0, homes)) { await w.give(p, 4); await w.hy.mint(p.account, usd(2)); for (const h of s.homes.known.values()) h.next = 0; } } w.price("44.3"); const t = Date.now(), done = []; w.ordered = (who) => done.push([who, (Date.now() - t) / 1000]);
  await until(() => new Set(done.map((d) => d[0])).size === 10, 300_000); console.log(`the price falls into the brake of all ten at once: sold after ${done.map((d) => d[1].toFixed(1)).join(", ")} s (${w.orders - n} orders)`);
} finally { s.stop(); await going; await s.homes?.going; (w.close ?? w.end)(); rmSync(dir, { recursive: true, force: true }); }
