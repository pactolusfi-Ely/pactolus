// What stakers have earned so far: everything that came in, less what still waits or streams.
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const window = { ETH: { W: {} } }, location = new URL("https://example.org/app"), src = (f) => readFileSync(new URL(`../../site/js/${f}`, import.meta.url), "utf8");
for (const f of ["config.js", "v7.js"]) new Function("window", "document", "location", src(f))(window, { querySelector: () => null, querySelectorAll: () => [], addEventListener() {} }, location);
const { earnedSoFar } = window.V7, HYPE = `0x${"0".repeat(40)}`, USDC = "0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65";
const w = (n) => BigInt(n).toString(16).padStart(64, "0"), log = (token, n) => ({ topics: ["0x", `0x${token.slice(2).toLowerCase().padStart(64, "0")}`], data: `0x${w(n)}` });
const state = (end, last, rate, queued) => `0x${w(end)}${w(last)}${w(BigInt(rate) * 10n ** 18n)}${w(0)}${w(queued)}`;

test("a stream that is over counts in full, one that runs only up to now", () => {
  const logs = [log(HYPE, 700), log(USDC, 1000), log(USDC, 400)];
  assert.deepEqual(earnedSoFar(logs, { [HYPE]: state(100, 100, 1, 0), [USDC]: state(300, 150, 2, 0) }, 200n), [700n, 1200n]);
});
test("what waits in the queue is not earned yet", () => {
  assert.deepEqual(earnedSoFar([log(USDC, 1000)], { [USDC]: state(0, 0, 0, 250) }, 200n), [750n]);
});
test("a clock behind the chain: the last update counts, and nothing goes below zero", () => {
  assert.deepEqual(earnedSoFar([], { [HYPE]: state(300, 100, 5, 0) }, 200n), [0n]);
  assert.deepEqual(earnedSoFar([log(HYPE, 100)], { [HYPE]: state(300, 250, 1, 0) }, 200n), [50n]);
});
