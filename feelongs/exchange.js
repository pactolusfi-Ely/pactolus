// Talks to Hyperliquid's TESTNET. Any other address is refused, and so is a redirect.

import { signAction } from "./sign.js";

export const TESTNET = "https://api.hyperliquid-testnet.xyz";

/** `local`: also a fake exchange on this machine, for the tests. No setting or command turns that on. */
export function testnetOnly(url, { local = false } = {}) {
  if (url === TESTNET) return url;
  let u; try { u = new URL(url); } catch {}
  if (local && u?.protocol === "http:" && u.hostname === "127.0.0.1" && u.pathname === "/" && !u.username) return u.origin;
  throw new Error("Refused: this is play money and only works with Hyperliquid's testnet.");
}

export class Client {
  #account;
  constructor({ url = TESTNET, account = null, local = false, timeoutMs = 10_000 } = {}) { this.url = testnetOnly(url, { local }); this.#account = account; this.timeoutMs = timeoutMs; }
  get agent() { return this.#account?.address.toLowerCase() ?? null; }
  async #post(path, body) {
    const r = await fetch(this.url + path, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body), redirect: "error", signal: AbortSignal.timeout(this.timeoutMs) });
    const text = await r.text();
    if (!r.ok) throw new Error(`The exchange answered ${r.status}`);
    return JSON.parse(text);
  }
  info(body) { return this.#post("/info", body); }
  async act(action, nonce, expiresAfter) {
    if (!this.#account) throw new Error("No agent key: this can only read.");
    const signature = await signAction(this.#account, action, nonce, expiresAfter);
    return this.#post("/exchange", { action, nonce, signature, vaultAddress: null, expiresAfter });
  }
}
