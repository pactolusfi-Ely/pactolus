// What the refresher, the probe and the testnet run share. Elysium TESTNET only, not audited.
import { readFileSync } from "node:fs";
import { decodeErrorResult, decodeFunctionResult, encodeAbiParameters, encodeDeployData, encodeFunctionData, numberToHex, padHex, parseAbiParameters } from "viem";

export const RPC = "https://testnet-rpc.elysium.kinetiq.xyz", CHAIN = 99801;
const at = (n) => padHex(numberToHex(n), { size: 20 }), word = (n) => padHex(numberToHex(n), { size: 32 });
export const MARK = at(0x806), ORACLE = at(0x807), PERP_INFO = at(0x80a);

/** The two reads of refresh(), declared the way EL1Read wants it: address, and the argument as the key. */
export const accessList = (perp) => [MARK, ORACLE].map((address) => ({ address, storageKeys: [word(perp)] }));

export const artifact = (file, name) => JSON.parse(readFileSync(new URL(`../out/${file}/${name}.json`, import.meta.url)));
export const HYPER = () => artifact("PactolusHyperPrice.sol", "PactolusHyperPrice");
const CLOCK_ERRORS = [{ type: "error", name: "NotLive", inputs: [{ name: "status", type: "uint8" }, { name: "coreAgeMs", type: "uint64" }] }];

/** The setting of the proposal: three minutes, two minutes, 2% and 1%. */
export const settings = (o) => ({ assetIs0: true, stableDecimals: 6, maxAge: 180, minSpan: 120, bandBps: 200, maxGapBps: 100, next: at(0), ...o });

export class Rpc {
  #id = 0;
  pause = 1000; // milliseconds after the first "too many requests", then twice as long each time
  constructor(url = RPC, local = false) {
    if (url !== RPC && !(local && /^http:\/\/127\.0\.0\.1:\d+$/.test(url))) throw new Error("Refused: this only works with Elysium's testnet.");
    this.url = url;
  }
  async ask(method, params = []) {
    const body = JSON.stringify({ jsonrpc: "2.0", id: ++this.#id, method, params });
    let r;
    for (let i = 0; i < 6; i++) { // 429 = turned away unread, so asking again is safe, also for a transaction
      r = await fetch(this.url, { method: "POST", headers: { "content-type": "application/json" }, body, signal: AbortSignal.timeout(15_000) });
      if (r.status !== 429) break;
      await new Promise((done) => setTimeout(done, this.pause * 2 ** i));
    }
    if (!r.ok) throw new Error(`The RPC answered ${r.status}`);
    const a = await r.json();
    if (a.error) throw Object.assign(new Error(a.error.message), { data: a.error.data, answered: true });
    return a.result;
  }
  async chain() { if (Number(await this.ask("eth_chainId")) !== CHAIN) throw new Error("This is not Elysium's testnet."); }
  async read(abi, to, functionName, args = [], override) {
    const data = await this.ask("eth_call", [{ to, data: encodeFunctionData({ abi, functionName, args }) }, "latest", ...(override ? [override] : [])]);
    return decodeFunctionResult({ abi, functionName, data });
  }
  /** Hyperliquid's raw price of a perp, as an RPC sees it now (a transaction sees its own block's). */
  async price(what, perp) { return BigInt(await this.ask("eth_call", [{ to: what, data: word(perp) }, "latest"])); }
  async perpInfo(perp) {
    const data = await this.ask("eth_call", [{ to: PERP_INFO, data: word(perp) }, "latest"]);
    const i = decodePerp(data);
    return { name: i.coin, szDecimals: i.szDecimals };
  }
  async now() { return Number((await this.ask("eth_getBlockByNumber", ["latest", false])).timestamp); }
}

const PERP = [{ type: "function", name: "info", stateMutability: "view", inputs: [], outputs: [{ type: "tuple", components: [
  { name: "coin", type: "string" }, { name: "marginTableId", type: "uint32" }, { name: "szDecimals", type: "uint8" }, { name: "maxLeverage", type: "uint8" }, { name: "onlyIsolated", type: "bool" }] }] }];
const decodePerp = (data) => decodeFunctionResult({ abi: PERP, functionName: "info", data });

/** The name of a contract's error, for people. */
export function why(e, ...abis) {
  const text = e?.data ?? e?.cause?.data;
  for (const abi of [...abis, CLOCK_ERRORS]) try { const d = decodeErrorResult({ abi, data: text }); return d.errorName + (d.args?.length ? `(${d.args.join(", ")})` : ""); } catch { /* another one's */ }
  return String(e?.message ?? e).slice(0, 200);
}

export const creation = (config) => { const a = HYPER(); return encodeDeployData({ abi: a.abi, bytecode: a.bytecode.object, args: [config] }); };

/** sqrt(price) * 2^96 of a pool, from Hyperliquid's raw price. The same sum as in the contract, the other way round. */
export function sqrtPrice(raw, { szDecimals, assetDecimals, stableDecimals, assetIs0 }) {
  let num = BigInt(raw) * 10n ** BigInt(stableDecimals + szDecimals), den = 10n ** BigInt(assetDecimals + 6);
  if (!assetIs0) [num, den] = [den, num];
  return root((num << 192n) / den);
}
export function root(n) { if (n < 2n) return n; let x = 1n << BigInt((n.toString(2).length + 1) >> 1); for (;;) { const y = (x + n / x) >> 1n; if (y >= x) return x; x = y; } }

/** One slot of the contract's storage as it packs it: for calls with made-up storage only. */
export const packSlot = ({ low, high, first, last, id }) => word(BigInt(low) | (BigInt(high) << 64n) | (BigInt(first) << 128n) | (BigInt(last) << 168n) | (BigInt(id) << 208n));
export const encodeWord = (n) => encodeAbiParameters(parseAbiParameters("uint256"), [BigInt(n)]);
