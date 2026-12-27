// A basket: the owner's parts of the fees for each coin, one ledger and one box for each.
import test from "node:test"; import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs"; import { tmpdir } from "node:os"; import { join } from "node:path";
import { main } from "../cli.js"; import { feesOf } from "../engine.js"; import { readConfig, usd } from "../rules.js"; import { Store } from "../store.js"; import { USER, world } from "./fake.js";

const box = (n) => `0x${String(n).repeat(40)}`;
const raw = (basket, more = {}) => ({ exchange: "https://api.hyperliquid-testnet.xyz", market: "BTC", slippageBps: 50, closeSlippageBps: 100, maxOracleGapBps: 200, maxFeesInLongUsd: "100", tickSeconds: 2, users: [{ id: "t", address: USER, depositUsd: "1500", assumedYearlyPct: "60", basket, ...more }] });
const two = [{ market: "BTC", box: box(1), percent: 70 }, { market: "ETH", box: box(2), percent: 30 }];

test("config: every coin once, its own box, 100 percent together, and no recommended parts", () => {
  assert.deepEqual(readConfig(raw(two)).users[0].basket.map((b) => b.percent), [70, 30]); assert.equal(readConfig(raw(undefined)).users[0].basket, null);
  const no = (list, why, more) => assert.throws(() => readConfig(raw(list, more)), why);
  no([], /two coins/); no([{ market: "BTC", percent: 100 }], /two coins/); no([two[0], { ...two[1], percent: 31 }], /100 together/); no([two[0], { ...two[1], percent: 29.5 }], /whole number/); no([{ ...two[0], percent: 100 }, { ...two[1], percent: 0 }], /whole number/);
  no([two[0], { ...two[1], market: "BTC" }], /every coin/); no([two[0], { ...two[1], box: box(1) }], /own box/); no([two[0], { ...two[1], market: "DOGE" }], /market/); no([two[0], { ...two[1], size: 1 }], /unknown basket/); no(two, /not both/, { box: box(3) }); no([two[0], { market: "ETH", percent: 30 + 0, box: "0x12" }], /40 characters/);
});
test("every credit is shared out once, and never more than came", async () => {
  const w = await world(); try {
    const parts = [33, 33, 34].map((percent, i) => w.start({ percent, store: new Store(w.dir, `x-${i}`, "x") }));
    for (const e of parts) await e.begin(); for (const a of ["7.000001", "5.33", "20.999999"]) { w.trip(a); w.credit(a); w.t += 1_000; }
    for (let i = 0; i < 2; i++) for (const e of parts) await e.begin();
    const got = parts.map((e) => feesOf(e.load())), all = usd("33.33"), sum = got.reduce((a, b) => a + b); assert.ok(sum <= all && all - sum <= 9n, `${sum}`); assert.ok(got[2] > got[0] && got[0] === got[1]);
  } finally { w.end(); }
});
test("in a basket nothing is bought by a box with a dip rule, and the reason is shown", async () => {
  const w = await world(); try {
    const e = w.start({ percent: 50 }); await e.addFees("60"); e.act = async (s) => { e.signals = { dip: 1_000, hold: 5_000 }; e.m = await e.market("HYPE"); await e.buy(s, e.m); };
    w.t += 5_000; const s = await e.tick(); assert.equal(s.size, 0n); assert.match(s.note, /does not work in a basket/); assert.equal(w.orders, 0);
  } finally { w.end(); }
});
test("dry run from the command line: both coins, their parts, one at a time or all, and no long is forgotten", async () => {
  const dir = mkdtempSync(join(tmpdir(), "feelongs-basket-")), real = globalThis.fetch, said = []; let config = raw(two), px = { BTC: 50_000, ETH: 2_000 };
  globalThis.fetch = async (_, o) => {
    const q = JSON.parse(o.body), c = (n) => ({ markPx: String(px[n]), oraclePx: String(px[n]), midPx: String(px[n]), funding: "0" });
    return new Response(JSON.stringify(q.type === "l2Book" ? { coin: q.coin, time: Date.now(), levels: [[{ px: String(px[q.coin] - 1), sz: "50" }], [{ px: String(px[q.coin] + 1), sz: "50" }]] }
      : [{ universe: [{ name: "BTC", szDecimals: 5, maxLeverage: 40, marginTableId: 40 }, { name: "ETH", szDecimals: 4, maxLeverage: 25, marginTableId: 25 }], marginTables: [] }, [c("BTC"), c("ETH")]]));
  };
  const go = async (...a) => { said.length = 0; await main(a, { dir, config, out: (t) => said.push(t) }); return said.join("\n"); }, once = ["--no-page", "--seconds", "1"], book = (c) => new Store(dir, `dry-t-${c}`, "dry-t").load();
  try {
    assert.match(await go("add-fees", "100"), /BTC: \$70\.00 of[\s\S]*ETH: \$30\.00 of/);
    let r = await go("run", ...once); assert.match(r, /BTC: Bought[\s\S]*ETH: Bought[\s\S]*--- BTC, 70% of the fees ---[\s\S]*--- ETH, 30% of the fees ---/);
    assert.ok(book("BTC").spent <= usd("70") && book("BTC").spent > usd("65")); assert.ok(book("ETH").spent <= usd("30") && book("ETH").spent > usd("28"));
    await assert.rejects(go("leverage", "2"), /Add --market/); await assert.rejects(go("run", "--market", "BTC", ...once), /whole basket/); await assert.rejects(go("run", "--testnet", ...once), /contract for each coin/); await assert.rejects(go("status", "--market", "HYPE"), /not in your basket/);
    config = raw(undefined); await assert.rejects(go("run", ...once), /dry-t-BTC still has an open BTC long/); config = raw([{ market: "HYPE", percent: 50 }, { market: "BTC", percent: 50 }]); await assert.rejects(go("run", ...once), /dry-t-ETH still has/); config = raw(two);
    r = await go("close", "--market", "ETH"); assert.match(r, /ETH, 30%[\s\S]*Closed\./); assert.equal(book("ETH").size, 0n); assert.ok(book("BTC").size > 0n);
    assert.match(await go("leverage", "2", "--market", "ETH", "--yes"), /2x now/); assert.equal(book("BTC").leverage, 1);
    r = await go("close"); assert.equal(book("BTC").size, 0n); assert.doesNotMatch(await go("run", ...once), /Bought/); await go("resume"); config = raw(undefined); await go("run", ...once);
  } finally { globalThis.fetch = real; rmSync(dir, { recursive: true, force: true }); }
});
