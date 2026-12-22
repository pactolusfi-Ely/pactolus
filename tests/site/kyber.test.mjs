// node --test tests/site/kyber.test.mjs   Checks site/js/kyber.js against answers recorded from Kyber's API (recipient 0x1111…, never signed).
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import vm from "node:vm";

const at = (p) => new URL(p, import.meta.url);
const ctx = { window: {} };
vm.runInNewContext(readFileSync(at("../../site/js/kyber.js"), "utf8"), ctx);
const { check, decode, isChecked } = ctx.window.KYBER;
const honest = JSON.parse(readFileSync(at("kyber-honest.json"), "utf8"));

const ME = "0x1111111111111111111111111111111111111111", EVIL = "0x2222222222222222222222222222222222222222";
const K = "0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", ZERO = "0x0000000000000000000000000000000000000000";
const site = (a) => (a === K ? ZERO : a);
const want = (h, o = {}) => ({ router: "0x6131B5fae19EA4f9D964eAc0408E4408b66337b5", tokenIn: site(h.in), tokenOut: site(h.out),
  wrapped: "0xba876237b0f021a6c6d852d6c26e107997cc5e81", amountIn: BigInt(h.amountIn), minOut: BigInt(h.quoted) * 99n / 100n, account: ME,
  feeBps: 15, feeTo: "0x4e431A0b9be857419C26bD6fFFC9966b9cB7a639", ...o });

// ---- encoder, to rebuild a call with one field changed
const w = (x) => BigInt(x).toString(16).padStart(64, "0");
const bytes = (h) => { h = h.replace(/^0x/, ""); return w(h.length / 2) + h.padEnd(Math.ceil(h.length / 64) * 64, "0"); };
const tuple = (parts) => { let head = "", tail = ""; const n = parts.length * 32;
  for (const p of parts) if (p.dyn !== undefined) { head += w(n + tail.length / 2); tail += p.dyn; } else head += w(p); return head + tail; };
const dyn = (d) => ({ dyn: d }), arr = (a) => dyn(w(a.length) + a.map(w).join(""));
const desc = (d) => dyn(tuple([d.tokenIn, d.tokenOut, arr(d.payTo), arr(d.payAmounts), arr(d.feeTo), arr(d.feeAmounts), d.recipient, d.amount, d.minimum, d.flags, dyn(bytes(d.permit || ""))]));
const swap = (d) => "0xe21fd0e9" + tuple([dyn(tuple([EVIL, 0, dyn(bytes("abcdef")), desc(d), dyn(bytes("7b7d"))]))]);
const simple = (d) => "0x8af033fb" + tuple([EVIL, desc(d), dyn(bytes("abcdef")), dyn(bytes("7b7d"))]);
const fields = (h) => ({ ...decode(h.built.data), permit: "" });
const refused = (h, built, field, o) => assert.throws(() => check({ ...h.built, ...built }, want(h, o)), (e) => { assert.equal(e.refused, field, e.message); assert.match(e.message, /Nothing was sent/); return true; });

for (const h of honest) {
  const native = h.in === K, d0 = fields(h), wrap = d0.feeTo.length === 0;
  test(`${h.pair}: honest answer passes`, () => {
    const tx = check(h.built, want(h));
    assert.equal(tx.data, h.built.data); assert.equal(tx.value, native ? BigInt(h.amountIn) : 0n); assert.equal(tx.from, ME);
    assert.ok(Object.isFrozen(tx) && isChecked(tx) && !isChecked({ ...tx }));
    check({ ...h.built, data: swap(d0) }, want(h));                             // the encoder itself is sound
  });
  test(`${h.pair}: each changed field is refused`, () => {
    const bad = (field, o) => refused(h, { data: swap({ ...d0, ...o }) }, field);
    refused(h, { routerAddress: EVIL }, "router");
    bad("recipient", { recipient: EVIL }); bad("recipient", { recipient: ZERO });
    bad("token", { tokenIn: EVIL }); bad("token", { tokenOut: EVIL });
    bad("amount", { amount: d0.amount + 1n }); bad("amount", { amount: d0.amount - 1n });
    if (native) bad("amount", { payTo: [EVIL], payAmounts: [d0.amount] });
    else { bad("amount", { payAmounts: [d0.amount + 1n] }); bad("amount", { payTo: [EVIL, EVIL], payAmounts: [d0.amount, 1n] }); bad("amount", { payTo: [], payAmounts: [] }); }
    bad("minimum", { minimum: 0n }); bad("minimum", { minimum: 1n }); bad("minimum", { minimum: d0.minimum * 999n / 1000n }); bad("minimum", { minimum: want(h).minOut - 4n });
    bad("fee", { feeTo: [EVIL], feeAmounts: [15n], flags: 0x2c0n });
    bad("fee", { feeTo: [want(h).feeTo], feeAmounts: [16n], flags: 0x2c0n });
    bad("fee", { feeTo: [want(h).feeTo, EVIL], feeAmounts: [15n, 1n], flags: 0x2c0n });
    if (!wrap) { bad("fee", { feeTo: [], feeAmounts: [] }); bad("fee", { flags: 0x240n }); bad("fee", { flags: 0x280n }); }
    for (const f of [1n, 2n, 4n, 8n, 16n, 0x100n, 0x400n, 1n << 200n]) bad("flags", { flags: d0.flags | f });
    bad("permit", { permit: "00".repeat(224) });
    for (const v of ["1", String(BigInt(h.amountIn) + 1n), native ? "0" : h.amountIn, undefined, null, "", "abc"]) refused(h, { transactionValue: v }, "value");
  });
  test(`${h.pair}: unreadable calls are refused`, () => {
    const x = h.built.data;
    for (const data of ["0x59e50fed" + x.slice(10), "0x095ea7b3" + w(EVIL) + w(2n ** 256n - 1n), "0xa9059cbb" + w(EVIL) + w(1), "0x", "", null, undefined, {}, x.slice(0, 10), x.slice(0, 200), x.slice(0, 1500), x + "0", x.slice(2), "0xe21fd0e9" + "f".repeat(4000),
      "0xe21fd0e9" + w(32) + w((1n << 160n) | 5n) + x.slice(138)]) refused(h, { data }, "form");
    refused(h, { data: swap({ ...d0, recipient: (1n << 160n) | BigInt(ME) }) }, "form");      // junk above the address
  });
}
test("simple mode (second encoding of the router): same rules", () => {
  const h = honest.find((x) => x.pair === "USDC-HYPE"), d = fields(h), S = { ...d, payTo: [], payAmounts: [] };
  check({ ...h.built, data: simple(S) }, want(h)); check({ ...h.built, data: simple(d) }, want(h));
  check({ ...h.built, data: swap({ ...S, flags: d.flags | 0x20n }) }, want(h));
  for (const [f, o] of [["recipient", { recipient: EVIL }], ["token", { tokenOut: EVIL }], ["amount", { amount: 1n }], ["minimum", { minimum: 1n }], ["fee", { feeTo: [EVIL] }], ["flags", { flags: d.flags | 1n }]])
    refused(h, { data: simple({ ...S, ...o }) }, f);
  const n = honest.find((x) => x.pair === "HYPE-USDC");
  refused(n, { data: simple({ ...fields(n) }) }, "form");                          // the router can't take HYPE this way
});
test("rounding room: at most 3 units and 0.01%", () => {
  const h = honest.find((x) => x.pair === "HYPE-USDC"), d = fields(h), m = 9_000n;
  check({ ...h.built, data: swap({ ...d, minimum: m }) }, want(h, { minOut: m }));
  refused(h, { data: swap({ ...d, minimum: m - 1n }) }, "minimum", { minOut: m });
  refused(h, {}, "minimum", { minOut: 0n });
});
test("wrong account, no fee configured", () => {
  const h = honest.find((x) => x.pair === "HYPE-USDC");
  refused(h, {}, "recipient", { account: EVIL }); refused(h, {}, "fee", { feeBps: 0 });
});
