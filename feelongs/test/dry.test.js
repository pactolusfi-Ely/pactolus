// The dry run: no key, no signature, nothing sent except questions about prices. Commands as the owner types them.
import test from "node:test"; import assert from "node:assert/strict";
import { existsSync, mkdtempSync, rmSync, statSync } from "node:fs"; import { tmpdir } from "node:os"; import { join } from "node:path";
import { main, readArgs } from "../cli.js";

test("add-fees, run, status, pause, resume, close without a key", async () => {
  const dir = mkdtempSync(join(tmpdir(), "feelongs-cli-")), real = globalThis.fetch, asked = [], said = []; let px = 50_000;
  globalThis.fetch = async (url, o) => {
    const q = JSON.parse(o.body); asked.push(`${url} ${q.type}`);
    const a = q.type === "l2Book" ? { coin: q.coin, time: Date.now(), levels: [[{ px: String(px - 1), sz: "5" }], [{ px: String(px + 1), sz: "5" }]] }
      : [{ universe: [{ name: "BTC", szDecimals: 5, maxLeverage: 40, marginTableId: 54 }, { name: "HYPE", szDecimals: 2, maxLeverage: 10, marginTableId: 10 }], marginTables: [[54, { marginTiers: [{ lowerBound: "0.0", maxLeverage: 40 }, { lowerBound: "10000.0", maxLeverage: 25 }, { lowerBound: "50000.0", maxLeverage: 10 }] }]] }, [{ markPx: String(px), oraclePx: String(px), funding: "0.0000125" }, { markPx: "58", oraclePx: "114", funding: "0" }]];
    return new Response(JSON.stringify(a));
  };
  const go = async (...a) => { said.length = 0; await main(a, { dir, out: (t) => said.push(t) }); return said.join("\n"); }, once = ["--no-page", "--seconds", "1"];
  try {
    assert.match(await go("status"), /Nothing yet/); assert.match(await go("add-fees", "12"), /\$12\.00 of pretend/);
    assert.match(await go("run", ...once), /away from the real-world price/);                                  // HYPE, as on the testnet now
    const r = await go("run", "--market", "BTC", ...once); assert.match(r, /Bought 0\.00023 BTC/); assert.match(r, /PLAY MONEY/);
    assert.match(await go("status"), /Long +0\.00023 BTC, 1x/); await go("pause"); await go("add-fees", "30"); assert.doesNotMatch(await go("run", ...once), /Bought/);
    await go("resume"); assert.match(await go("run", ...once), /Bought/); await assert.rejects(go("run", "--market", "HYPE", ...once), /open BTC long/);
    px = 45_000; assert.match(await go("close"), /Long +0 BTC[\s\S]*Closed\./); assert.match(await go("status"), /-\$4\.\d\d from closed/);
    assert.ok(asked.length && asked.every((x) => /^https:\/\/api\.hyperliquid-testnet\.xyz\/info (metaAndAssetCtxs|l2Book)$/.test(x)));
    assert.ok(!existsSync(join(dir, "demo.agent.key")));
    assert.match(await go("leverage"), /Leverage is 1x/); await assert.rejects(go("leverage", "11", "--yes"), /11x is too much: at most 10x is possible for BTC/); await assert.rejects(go("leverage", "2.5"), /whole number/);   // the exchange allows 40x
    assert.match(await go("leverage", "5"), /All fees in the long can be lost[\s\S]*Nothing is changed yet/); assert.match(await go("leverage"), /is 1x/); assert.match(await go("leverage", "5", "--yes"), /Leverage is 5x now/);
    await go("resume"); await go("add-fees", "5"); assert.match(await go("run", ...once), /BTC, 5x[\s\S]*Liquidation +at about/); await assert.rejects(go("leverage", "2", "--yes"), /Close it first/); px = 30_000; assert.match(await go("run", ...once), /Liquidated\./); assert.doesNotMatch(await go("run", ...once), /Bought/);
    await assert.rejects(go("run", "--testnet", ...once), /No agent key/);
    const made = await go("new-agent"); assert.match(made, /0x[0-9a-fA-F]{40}$/); assert.doesNotMatch(made, /0x[0-9a-fA-F]{64}/); assert.equal(statSync(join(dir, "demo.agent.key")).mode & 0o777, 0o600);
    await assert.rejects(go("new-agent"), /already/); await assert.rejects(go("run", "--testnet", ...once), /address of your testnet account/);
  } finally { globalThis.fetch = real; rmSync(dir, { recursive: true, force: true }); }
});
test("options that do not exist are errors", () => { for (const a of [["--leverage", "3"], ["--url", "x"], ["--speed"], ["--speed", "1e9"], ["--testnet", "--dry"], ["--market", "DOGE"]]) assert.throws(() => readArgs(["run", ...a])); });
