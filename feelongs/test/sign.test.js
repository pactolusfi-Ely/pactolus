// Vectors: github.com/hyperliquid-dex/hyperliquid-python-sdk, tests/signing_test.py (its published dummy key, not a wallet of anybody)
import test from "node:test"; import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { generatePrivateKey } from "viem/accounts";
import { bytesToHex, hashTypedData, recoverAddress, serializeSignature } from "viem";
import { accountOf, actionHash, pack, signAction, typedAgent } from "../sign.js";
import { Client, TESTNET, testnetOnly } from "../exchange.js";
import { main } from "../cli.js";

const dummy = accountOf("0x0123456789012345678901234567890123456789012345678901234567890123");
const same = (sig, r, s, v) => { assert.equal(BigInt(sig.r), BigInt(r)); assert.equal(BigInt(sig.s), BigInt(s)); assert.equal(sig.v, v); };
const order = (more) => ({ type: "order", orders: [{ a: 1, b: true, p: "100", s: "100", r: false, t: { limit: { tif: "Gtc" } }, ...more }], grouping: "na" });

test("SDK vector: hash of an order", () => {
  const action = { type: "order", orders: [{ a: 4, b: true, p: "1670.1", s: "0.0147", r: false, t: { limit: { tif: "Ioc" } } }], grouping: "na" };
  assert.equal(actionHash(action, 1677777606040), "0x0fcbeda5ae3c4950a548021552a4fea2226858c4453571bf3f24ba017eac2908");
});
test("SDK vectors: testnet signatures", async () => {
  const d = { type: "dummy", num: 100000000000 };
  same(await signAction(dummy, d, 0), "0x542af61ef1f429707e3c76c5293c80d01f74ef853e34b76efffcb57e574f9510", "0x17b8b32f086e8cdede991f1e2c529f5dd5297cbe8128500e00cbaf766204a613", 28);
  same(await signAction(dummy, order(), 0), "0x82b2ba28e76b3d761093aaded1b1cdad4960b3af30212b343fb2e6cdfa4e3d54", "0x6b53878fc99d26047f4d7e8c90eb98955a109f44209163f52d8dc4278cbbd9f5", 27);
  same(await signAction(dummy, order({ c: "0x00000000000000000000000000000001" }), 0), "0xeba0664bed2676fc4e5a743bf89e5c7501aa6d870bdb9446e122c9466c5cd16d", "0x7f3e74825c9114bc59086f1eebea2928c190fdfbfde144827cb02b85bbe90988", 28);
  same(await signAction(dummy, d, 0, null, "0x1719884eb866cb12b2287399b15f7db5e7d775ea"), "0xe281d2fb5c6e25ca01601f878e4d69c965bb598b88fac58e475dd1f5e56c362b", "0x7ddad27e9a238d045c035bc606349d075d5c5cd00a6cd1da23ab5c39d4ef0f60", 27);
  same(await signAction(dummy, { type: "createSubAccount", name: "example" }, 0), "0xa699e3ed5c2b89628c746d3298b5dc1cca604694c2c855da8bb8250ec8014a5b", "0x53f1b8153a301c72ecc655b1c315d64e1dcea3ee58921fd7507e35818fcc1584", 28);
  same(await signAction(dummy, { type: "scheduleCancel", time: 123456789 }, 0), "0x4e4f2dbd4107c69783e251b7e1057d9f2b9d11cee213441ccfa2be63516dc5bc", "0x706c656b23428c8ba356d68db207e11139ede1670481a9e01ae2dfcdb0e1a678", 27);
});
test("a signature is for the testnet: seen as a mainnet one it belongs to somebody else", async () => {
  const s = await signAction(dummy, order(), 0), signature = serializeSignature({ r: s.r, s: s.s, v: BigInt(s.v) }), t = typedAgent(actionHash(order(), 0));
  assert.equal(await recoverAddress({ hash: hashTypedData(t), signature }), dummy.address);
  assert.notEqual(await recoverAddress({ hash: hashTypedData({ ...t, message: { ...t.message, source: "a" } }), signature }), dummy.address);
});
test("msgpack at its edges (examples of the msgpack specification)", () => {
  const h = (v) => bytesToHex(pack(v)).slice(2);
  assert.deepEqual([0, 127, 128, 255, 256, 65535, 65536, 4294967295, 4294967296].map(h), ["00", "7f", "cc80", "ccff", "cd0100", "cdffff", "ce00010000", "ceffffffff", "cf0000000100000000"]);
  assert.equal(h("a".repeat(31)).slice(0, 2), "bf"); assert.equal(h("a".repeat(32)).slice(0, 4), "d920"); assert.equal(h("a".repeat(256)).slice(0, 6), "da0100");
  assert.equal(h({ compact: true, schema: 0 }), "82a7636f6d70616374c3a6736368656d6100"); assert.equal(h(Array(16).fill(null)).slice(0, 6), "dc0010");
  for (const bad of [1.5, -1, undefined, 2 ** 60]) assert.throws(() => pack(bad));
});
test("mainnet and every other address is refused", async () => {
  for (const url of ["https://api.hyperliquid.xyz", "https://api.hyperliquid.xyz/", "http://api.hyperliquid-testnet.xyz", "https://api.hyperliquid-testnet.xyz.evil.example", "https://api.hyperliquid-testnet.xyz@api.hyperliquid.xyz", "https://api-ui.hyperliquid.xyz", "http://127.0.0.1:9", "", undefined]) {
    assert.throws(() => testnetOnly(url), /Refused/); if (url !== undefined) assert.throws(() => new Client({ url }), /Refused/);
  }
  assert.throws(() => testnetOnly("https://127.0.0.1:9", { local: true }), /Refused/);
  assert.equal(testnetOnly(TESTNET), TESTNET);
  for (const f of readdirSync(new URL("..", import.meta.url)).filter((x) => /\.(js|json)$/.test(x))) {
    const text = readFileSync(new URL(`../${f}`, import.meta.url), "utf8");
    assert.ok(!/hyperliquid\.xyz/.test(text), f); assert.ok(!/source: ?"a"|SOURCE = "a"/.test(text), f);
  }
});
test("a key never shows up in an error, and without one nothing can be sent", async () => {
  const key = generatePrivateKey();
  for (const bad of [`${key}0`, key.slice(2), `0x${"f".repeat(64)}`]) assert.throws(() => accountOf(bad), (e) => !e.message.includes(bad.slice(4, 40)) && !String(e.stack).includes(bad.slice(4, 40)));
  await assert.rejects(new Client().act({ type: "order" }, 1, 2), /only read/);
  await assert.rejects(main(["run", "--mainnet"]), /Unknown/);
});
