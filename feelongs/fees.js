// Turns the fees one user's vault shares earned into USDC on that user's road, over contracts/src/FeeBox.sol. Elysium TESTNET only.
//
// The bot may only say "now" and "not for less than this". What is sold, at which price at worst and where the money goes is in the
// contract. Nothing is written down here: a repeat finds no new fees, so a crash or a lost answer cannot take anything twice.

import { encodeFunctionData } from "viem";
import { ABI, MIN_TRIP, reason } from "./road.js";
import { dollars } from "./rules.js";

const ELYSIUM_USDC = "0x7D29d8047B905000459c0E80c34a26CeedcB47b2", LEAST = 998n, MIN_COLLECT = 500_000n;   // LEAST: of a thousand, of what the simulation a moment before gave. MIN_COLLECT: $0.50
const same = (a, b) => a.toLowerCase() === b.toLowerCase();

export class Fees {
  /** road: Road of the same account, with the chain and its bot key. box: address of the FeeBox. */
  constructor({ road, box, log = () => {}, hook = () => {} }) { Object.assign(this, { road, chain: road.elysium, box, log, hook, checked: false }); }

  /** The right box: yours, with your road. */
  async check() {
    if (this.checked) return;
    if (!(await this.chain.there(this.box))) throw new Error("There is no fee box at that address. Look at feeBox in config.json.");
    if (!same(await this.chain.read(this.box, "owner"), this.road.owner)) throw new Error("This fee box belongs to somebody else.");
    if (!same(await this.chain.read(this.box, "road"), this.road.address)) throw new Error("This fee box leads to another road (perhaps an older one). Take your shares out and make a new box.");
    this.checked = true;
  }
  /** What collecting would send to the road now, or why nothing. */
  async due(from) {
    try { return { amount: BigInt(await this.chain.ask("eth_call", [{ from, to: this.box, data: encodeFunctionData({ abi: ABI, functionName: "collect", args: [0n] }) }, "latest"])) }; }
    catch (e) { if (!e.data) throw e; return { amount: 0n, why: reason(e) }; }
  }
  async look() {
    await this.check(); const vault = await this.chain.read(this.box, "vault"), bot = await this.chain.read(this.box, "bot");
    return { box: this.box, vault, shares: await this.chain.read(vault, "balanceOf", [this.box]), sent: await this.chain.read(this.box, "sent"), ...(await this.due(bot)) };
  }
  /** Collects early and lets the USDC wait on the road for the $5 of a trip. Little should wait in the vault. */
  async step() {
    await this.check(); await this.road.build(this.chain);
    if (await this.road.halted(this.chain, "Elysium")) return 0n;
    const { amount, why } = await this.due(this.chain.bot), there = await this.chain.read(ELYSIUM_USDC, "balanceOf", [this.road.address]);
    this.note = why ? `Fees wait: ${why}.` : there + amount < MIN_TRIP ? `Fees wait: ${dollars(there + amount)} of ${dollars(MIN_TRIP)} for a trip.` : "";
    if (amount < MIN_COLLECT) return 0n;
    await this.chain.send(this.box, encodeFunctionData({ abi: ABI, functionName: "collect", args: [(amount * LEAST) / 1000n] }));
    this.log(`About ${dollars(amount)} of vault fees collected.`); this.hook("collected"); return amount;
  }
}
export const feesText = (f) => [
  `Fee box          ${f.box}`,
  `Your shares      ${(Number(f.shares / 10n ** 9n) / 1e9).toFixed(9)} of vault ${f.vault}`,
  `New fees         ${dollars(f.amount)}${f.why ? ` (${f.why})` : ""}`,
  `Sent to the road ${dollars(f.sent)} so far`,
].join("\n");

/** Fees into the road, then everything on the road one step on, then profit one step home. Trouble in one never holds up the others. */
export async function carry({ road, fees, home }) {
  await road.ready(); let trouble = null, r = null;
  const attempt = async (f) => { try { return await f(); } catch (e) { if (e?.crash) throw e; trouble ??= e; return null; } };
  if (fees) await attempt(() => fees.step());
  r = await attempt(() => road.step());
  if (home) await attempt(() => home.step());
  if (trouble) throw trouble; return r;
}
