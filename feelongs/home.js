// Carries the realised profit of a HomeAccount (contracts/src/HomeAccount.sol, or HomeAccount2.sol, which may have shorts too) home into its owner's vault shares. TESTNETS only.
//
//   Hyperliquid -- pull --> HyperEVM -- send --> the same address on Elysium -- invest --> shares in the owner's fee box
//
// The bot's key only says "now" and pays the gas. How much is profit and where it goes is decided in the contract. Nothing is written
// down here: every look reads the chains anew, so a crash loses nothing, and a repeat finds nothing left to move.

import { concat, encodeAbiParameters, encodeFunctionData, getContractAddress, parseAbiParameters } from "viem";
import { readFileSync } from "node:fs";
import { ABI, reason } from "./road.js";
import { dollars } from "./rules.js";

const ELYSIUM_USDC = "0x7D29d8047B905000459c0E80c34a26CeedcB47b2", USDC = "0x2B3370eE501B4a559b57D449569354196457D8Ab", DEPLOYER = "0x4e59b44847b379578588920cA78FbF26c0B4956C", SALT = `0x${"00".repeat(32)}`;
/** What the bot sends along for the bridge's last step on Elysium. Almost all of it comes back to the bot there. */
export const TICKET = { gas: 300_000n, price: 1_000_000_000n, value: 700_000_000_000_000n };
const MIN_MOVE = 500_000n, LEAST = 998n;                       // $0.50: less is not worth the gas. LEAST: of a thousand, of what the simulation gave
const NONE = `0x${"0".repeat(40)}`, same = (a, b) => a.toLowerCase() === b.toLowerCase();
const data = (functionName, args = []) => encodeFunctionData({ abi: ABI, functionName, args });

export const homeCreation = (owner, bot, assets, version = 1) => concat([JSON.parse(readFileSync(new URL(version === 2 ? "./home2.json" : "./home.json", import.meta.url), "utf8")).creation, encodeAbiParameters(parseAbiParameters("address, address, uint32[]"), [owner.toLowerCase(), bot.toLowerCase(), assets])]);
/** The same address on both chains, known before it is there. Version 2 has another one. */
export const homeOf = (owner, bot, assets, version = 1) => getContractAddress({ opcode: "CREATE2", from: DEPLOYER, salt: SALT, bytecode: homeCreation(owner, bot, assets, version) });

export class Home {
  /** road: Road to this account. may: is this a good moment to take profit out of Hyperliquid? */
  constructor({ road, may = () => true, log = () => {}, hook = () => {} }) { Object.assign(this, { road, may, elysium: road.elysium, hyper: road.hyper, address: road.account, log, hook, note: "" }); }

  /** What a call would give now, or why nothing. */
  async #would(chain, call, value = 0n) {
    const from = chain.bot ?? await chain.read(this.address, "bot");
    try { return { amount: BigInt(await chain.ask("eth_call", [{ from, to: this.address, data: call, value: `0x${value.toString(16)}` }, "latest"])) }; }
    catch (e) { if (!e.data || e.data === "0x") throw e; return { amount: 0n, why: reason(e) }; }
  }
  held(chain) { return chain.read(chain === this.hyper ? USDC : ELYSIUM_USDC, "balanceOf", [this.address]); }

  async look() {
    const { address, hyper, elysium } = this, [onHyperEvm, onElysium, pulled, sent, invested, box] = [await this.held(hyper), await this.held(elysium), await hyper.read(address, "pulled"), await hyper.read(address, "sent"), await elysium.read(address, "invested"), await elysium.read(address, "feeBox")];
    let profit = null, why = ""; try { profit = await hyper.read(address, "profit"); } catch (e) { why = reason(e); }
    return { address, profit, why, onHyperEvm, onElysium, pulled, sent, invested, box: same(box, NONE) ? null : box, stopped: [await elysium.read(address, "stopped") && "Elysium", await hyper.read(address, "stopped") && "HyperEVM"].filter(Boolean) };
  }

  /** One step on for whatever can move, the money nearest to the vault first. */
  async step() {
    const notes = []; let trouble = null;
    for (const f of [() => this.#invest(), () => this.#send(), () => this.#pull()]) try { const t = await f(); if (t) notes.push(t); } catch (e) { if (e?.crash) throw e; trouble ??= e; }
    this.note = notes.join(" "); if (trouble) throw trouble;
  }
  async #stopped(chain, name) { return (await chain.read(this.address, "stopped")) ? `You stopped the way home on ${name}.` : ""; }

  async #invest() {
    const c = this.elysium, held = await this.held(c); if (held < MIN_MOVE) return "";
    const off = await this.#stopped(c, "Elysium"); if (off) return off;
    let why = "";
    for (let part = held; part >= MIN_MOVE; part /= 2n) {       // a vault takes only so much USDC alone in one day
      const w = await this.#would(c, data("invest", [part, 0n])); if (w.why) { why ||= w.why; continue; }
      await c.send(this.address, data("invest", [part, (w.amount * LEAST) / 1000n]));
      this.log(`${dollars(part)} of profit became vault shares in your fee box.`); this.hook("invested"); return "";
    }
    return `${dollars(held)} of profit waits before the vault: ${why}.`;
  }
  async #send() {
    const c = this.hyper, held = await this.held(c); if (held < MIN_MOVE) return "";
    const off = await this.#stopped(c, "HyperEVM"); if (off) return off;
    const call = data("send", [TICKET.gas, TICKET.price]), w = await this.#would(c, call, TICKET.value);
    if (w.why) return `${dollars(held)} of profit waits on HyperEVM: ${w.why}.`;
    await c.send(this.address, call, TICKET.value); this.log(`${dollars(w.amount)} of profit left HyperEVM for Elysium.`); this.hook("sent-home"); return "";
  }
  async #pull() {
    const c = this.hyper; if (!this.may() || await c.read(this.address, "stopped")) return "";
    const w = await this.#would(c, data("pull")); if (w.why) return "";
    await c.send(this.address, data("pull")); this.log(`${dollars(w.amount)} of realised profit leaves Hyperliquid.`); this.hook("pulled"); return "";
  }
}

export const homeText = (h) => [
  `Home account     ${h.address}`,
  `Realised profit  ${h.profit === null ? `not known now (${h.why})` : h.profit > 0n ? `${dollars(h.profit)} on Hyperliquid, not home yet` : `none (${dollars(h.profit)} against the fees that came in)`}`,
  `On the way       ${dollars(h.onHyperEvm)} on HyperEVM, ${dollars(h.onElysium)} on Elysium before the vault`,
  `Sent home        ${dollars(h.sent)} so far, ${dollars(h.invested)} of it became vault shares`,
  `Fee box          ${h.box ?? "none set: the profit waits on Elysium. Call setFeeBox"}`,
  ...(h.stopped.length ? [`Stopped by you   on ${h.stopped.join(" and ")}`] : []),
].join("\n");
