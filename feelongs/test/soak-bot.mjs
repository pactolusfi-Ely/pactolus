// The bot's side of soak.mjs: the real Shared, with a clock and a start of each round that come from outside.
import { readFileSync } from "node:fs"; import { join } from "node:path"; import { privateKeyToAccount } from "viem/accounts";
import { agentOf } from "./crowd.js"; import { Shared } from "../shared.js"; import { GAS } from "../sender.js";

const [dir, rpc, url, t0, boxes] = process.argv.slice(2); let t = Number(t0);
const s = new Shared({ dir, key: privateKeyToAccount(readFileSync(join(dir, "bot.key"), "utf8")), local: true, rpc, url, behind: 0n, timeoutMs: 3_000, gas: { ...GAS, boxes: Number(boxes), total: GAS.box * BigInt(boxes) }, official: async (box) => agentOf(box),
  now: () => t, sleep: async (ms) => { t += ms; process.send({ slept: ms }); await new Promise((ok) => setTimeout(ok, 1)); }, log: (said) => process.send({ said }) });
process.on("disconnect", () => process.exit(0));
await s.switch.locked(() => new Promise(() => {
  process.on("message", async (m) => { t = Math.max(t, m.t); await s.round(); globalThis.gc?.(); process.send({ done: true, heap: process.memoryUsage().heapUsed }); }); process.send({ up: true });
}), 5_000);
