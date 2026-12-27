// Keeps PactolusHyperPrice fresh. Elysium TESTNET only, not audited. Without --send it only shows what it would do.
//   HYPER=0x.. node hyper/refresh.mjs [--once]
//   HYPER=0x.. BOT_KEY=0x.. node hyper/refresh.mjs --send
// The key needs no right in any contract, only a little gas: anybody may refresh, and this program only does it in time.
// If it stops, deposits and the keeper's moves wait; withdrawals do not.
import { pathToFileURL } from "node:url";
import { setTimeout as sleep } from "node:timers/promises";
import { encodeFunctionData } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { Rpc, CHAIN, HYPER, MARK, ORACLE, accessList, why } from "./lib.mjs";

const { abi } = HYPER(), DATA = encodeFunctionData({ abi, functionName: "refresh" }), abs = (n) => (n < 0n ? -n : n);
export const EVERY = 75;      // seconds: two refreshes in a row may fail before the price is too old (180)
export const MOVED_BPS = 30n; // or at once when Hyperliquid is this far outside of what is stored
export const MAX_GAS_PRICE = 5_000_000_000n;

/** Why to refresh now, or null. low, high, mark and oracle: dollars with 18 decimals. */
export function due({ low, high, last, mark, oracle, now, maxGapBps }) {
  if (abs(mark - oracle) * 10_000n > oracle * BigInt(maxGapBps)) return { no: "mark and oracle price are too far apart: the contract would refuse" };
  if (!last) return { yes: "nothing is stored" };
  if (now - last >= EVERY) return { yes: `the last one is ${now - last} s old` };
  const [a, b] = mark < oracle ? [mark, oracle] : [oracle, mark];
  if (a * 10_000n < low * (10_000n - MOVED_BPS) || b * 10_000n > high * (10_000n + MOVED_BPS)) return { yes: "the price has moved" };
  return null;
}

export class Refresher {
  constructor({ rpc, to, key = null, log = console.log }) { Object.assign(this, { rpc, to, log, account: key && privateKeyToAccount(key) }); }
  async start() {
    await this.rpc.chain();
    const get = (n) => this.rpc.read(abi, this.to, n);
    [this.perp, this.scale, this.maxGapBps, this.maxAge] = [await get("perp"), await get("rawToE18"), await get("maxGapBps"), await get("maxAge")];
    this.list = accessList(this.perp);
  }
  async look() {
    const [low, high, , last] = await this.rpc.read(abi, this.to, "recent");
    const [mark, oracle] = [await this.rpc.price(MARK, this.perp) * this.scale, await this.rpc.price(ORACLE, this.perp) * this.scale];
    return { low, high, last: Number(last), mark, oracle, now: await this.rpc.now(), maxGapBps: this.maxGapBps };
  }
  /** One round. Returns what it did, for the log and the tests. */
  async round() {
    const s = await this.look(), d = due(s), age = s.last ? `${s.now - s.last} s old` : "none";
    if (!d) return `waiting (${age})`;
    if (d.no) return `NOT refreshed: ${d.no} (${age})`;
    const call = { from: this.account?.address ?? "0x00000000000000000000000000000000000ca11e", to: this.to, data: DATA, accessList: this.list };
    let gas; // the estimate enforces the access list and says why not before it costs anything
    try { gas = BigInt(await this.rpc.ask("eth_estimateGas", [call])); } catch (e) { if (!e.answered) throw e; return `NOT refreshed: ${why(e, abi)} (${age})`; }
    if (!this.account) return `would refresh: ${d.yes}; ${gas} gas (dry run)`;
    const price = BigInt(await this.rpc.ask("eth_gasPrice"));
    if (price > MAX_GAS_PRICE) return `NOT refreshed: gas costs ${price} wei (${age})`;
    // "latest": a transaction that is stuck is replaced, not followed by more of them
    const nonce = Number(await this.rpc.ask("eth_getTransactionCount", [this.account.address, "latest"]));
    const raw = await this.account.signTransaction({ type: "eip1559", chainId: CHAIN, to: this.to, data: DATA, accessList: this.list, nonce, gas: gas * 3n / 2n, maxFeePerGas: price * 2n, maxPriorityFeePerGas: 0n });
    const hash = await this.rpc.ask("eth_sendRawTransaction", [raw]);
    for (let i = 0; i < 20; i++) {
      const r = await this.rpc.ask("eth_getTransactionReceipt", [hash]);
      if (r) return r.status === "0x1" ? `refreshed: ${d.yes}; ${Number(r.gasUsed)} gas, ${hash}` : `FAILED: ${hash}`;
      await sleep(500);
    }
    return `no receipt yet: ${hash}`;
  }
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  const send = process.argv.includes("--send"), to = process.env.HYPER;
  if (!/^0x[0-9a-fA-F]{40}$/.test(to ?? "")) throw new Error("HYPER: the contract's address");
  if (send && !process.env.BOT_KEY) throw new Error("--send needs BOT_KEY");
  const bot = new Refresher({ rpc: new Rpc(), to, key: send ? process.env.BOT_KEY : null });
  await bot.start();
  for (let wait = 5; ; ) {
    try { console.log(new Date().toISOString(), await bot.round()); wait = 5; } // longer than the network's 1.5 s pause after a dropped read
    catch (e) { console.log(new Date().toISOString(), "no answer:", String(e.message).slice(0, 160)); wait = Math.min(wait * 2, 40); }
    if (process.argv.includes("--once")) break;
    await sleep(wait * 1000 + Math.random() * 500);
  }
}
