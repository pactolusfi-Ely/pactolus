// What a deposit gets (site/js/v9.js) has to be what the vault's maths contract says, for the vaults on the new contracts and for the earlier ones.
// The expected numbers come from the contracts themselves (PactolusMathV9.sharesFor), asked once: v9-shares.json.
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const window = { ETH: {} };
new Function("window", readFileSync(new URL("../../site/js/v9.js", import.meta.url), "utf8"))(window);
const cases = JSON.parse(readFileSync(new URL("v9-shares.json", import.meta.url), "utf8"));

for (const kind of ["new", "earlier"]) test(`${kind} contracts: shares and refusals match (${cases[kind].length} deposits)`, () => {
  for (const { q, shares } of cases[kind]) {
    const n = Object.fromEntries(Object.entries(q).map(([k, x]) => [k, BigInt(x)]));
    const r = window.V9.sharesFor({ ...n, next: kind === "new", dust: window.V9.dustPart({ next: kind === "new" }) });
    assert.equal(r.refused ? "refused" : String(r.shares), shares);
  }
});

test("locked starter shares", () => {
  assert.equal(window.V9.locked({ next: true }), 1_000_000n);
  assert.equal(window.V9.locked({ next: false }), 1000n);
});
