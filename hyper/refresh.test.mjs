import test from "node:test";
import assert from "node:assert/strict";
import { encodeFunctionResult } from "viem";
import { due, Refresher, EVERY } from "./refresh.mjs";
import { HYPER, Rpc, sqrtPrice, settings, accessList } from "./lib.mjs";

const E = 10n ** 18n, base = { low: 64n * E, high: 64n * E, last: 1000, mark: 64n * E, oracle: 64n * E, now: 1010, maxGapBps: 100 };

test("refreshes only when it is needed", () => {
  assert.equal(due(base), null);
  assert.ok(due({ ...base, last: 0 }).yes);
  assert.equal(due({ ...base, now: 1000 + EVERY - 1 }), null);
  assert.ok(due({ ...base, now: 1000 + EVERY }).yes);
  for (const p of [6420n, 6380n]) assert.ok(due({ ...base, mark: p * E / 100n }).yes);  // 0.31% away
  for (const p of [6419n, 6381n]) assert.equal(due({ ...base, oracle: p * E / 100n }), null);
  assert.ok(due({ ...base, last: 0, mark: 57n * E, oracle: 110n * E }).no); // HYPE on the testnet
});

test("a dry run asks for an estimate with the access list and sends nothing", async () => {
  const { abi } = HYPER(), asked = [], word = (n) => `0x${n.toString(16).padStart(64, "0")}`;
  const rpc = {
    ask: async (method, params) => { asked.push([method, params]); if (method === "eth_estimateGas") return "0xd24a"; throw new Error(`asked for ${method}`); },
    chain: async () => {}, price: async () => 640000n, now: async () => 5000,
    read: async (_, __, name) => ({ perp: 159, rawToE18: 10n ** 14n, maxGapBps: 100, maxAge: 180, recent: [0n, 0n, 0n, 0n] })[name],
  };
  const bot = new Refresher({ rpc, to: word(1).slice(0, 42), log() {} });
  await bot.start();
  assert.match(await bot.round(), /^would refresh: nothing is stored; 53834 gas/);
  assert.equal(asked.length, 1);
  assert.deepEqual(asked[0][1][0].accessList, accessList(159));
  assert.equal(encodeFunctionResult({ abi, functionName: "perp", result: 159 }), word(159));
});

test("another network is refused", () => { assert.throws(() => new Rpc("https://rpc.elysium.kinetiq.xyz")); assert.throws(() => new Rpc("http://127.0.0.1:8545")); });

test("pool prices by hand: $64 for 18 against 6 decimals, both ways round", () => {
  const c = settings({ szDecimals: 2, assetDecimals: 18 });
  assert.equal(sqrtPrice(640000, c), 633825300114114700748351n);
  assert.equal(sqrtPrice(640000, { ...c, assetIs0: false }), 9903520314283042199192993792000000n);
});

test("turned away for too many requests: it waits and asks again, and gives up in the end", async () => {
  const real = globalThis.fetch, rpc = new Rpc(); let n = 0, no = 2; rpc.pause = 1;
  globalThis.fetch = async () => (++n <= no ? { ok: false, status: 429 } : { ok: true, status: 200, json: async () => ({ result: "0x1" }) });
  try {
    assert.equal(await rpc.ask("eth_blockNumber"), "0x1"); assert.equal(n, 3);
    [n, no] = [0, 99]; await assert.rejects(rpc.ask("eth_blockNumber"), /429/); assert.equal(n, 6);
  } finally { globalThis.fetch = real; }
});
