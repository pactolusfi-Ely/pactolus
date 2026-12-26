// Signs orders the way Hyperliquid wants it, for its TESTNET only: msgpack, keccak, then an EIP-712 "Agent" with source "b".
// The mainnet's source is "a". It is nowhere in this folder except in a test, and signatures made here are worthless there.
// Checked against the vectors of the official Python SDK in sign.test.js.

import { concat, keccak256, numberToHex, parseSignature, toHex } from "viem";
import { privateKeyToAccount } from "viem/accounts";

const SOURCE = "b";
const uint = (n, bytes) => { const b = new Uint8Array(bytes); for (let i = bytes - 1, v = BigInt(n); i >= 0; i--, v >>= 8n) b[i] = Number(v & 255n); return b; };
const join = (list) => { const out = new Uint8Array(list.reduce((n, x) => n + x.length, 0)); let i = 0; for (const x of list) { out.set(x, i); i += x.length; } return out; };

/** The part of msgpack that these actions need. Keys keep their order: it is part of what is signed. */
export function pack(v) {
  if (v === null) return Uint8Array.of(0xc0);
  if (v === false || v === true) return Uint8Array.of(v ? 0xc3 : 0xc2);
  if (typeof v === "number" || typeof v === "bigint") {
    if (typeof v === "number" && !Number.isSafeInteger(v)) throw new Error("only whole numbers can be signed");
    const n = BigInt(v);
    if (n < 0n || n >= 1n << 64n) throw new Error("number out of range");
    if (n < 128n) return uint(n, 1);
    if (n < 256n) return join([[0xcc], uint(n, 1)]);
    if (n < 65_536n) return join([[0xcd], uint(n, 2)]);
    if (n < 1n << 32n) return join([[0xce], uint(n, 4)]);
    return join([[0xcf], uint(n, 8)]);
  }
  if (typeof v === "string") {
    const b = new TextEncoder().encode(v), n = b.length;
    if (n > 65_535) throw new Error("text too long");
    return join([n < 32 ? [0xa0 | n] : n < 256 ? [0xd9, n] : [0xda, n >> 8, n & 255], b]);
  }
  const head = (n, fix, wide) => { if (n > 65_535) throw new Error("too many entries"); return n < 16 ? [fix | n] : [wide, n >> 8, n & 255]; };
  if (Array.isArray(v)) return join([head(v.length, 0x90, 0xdc), ...v.map(pack)]);
  if (typeof v === "object") { const e = Object.entries(v); return join([head(e.length, 0x80, 0xde), ...e.flatMap(([k, x]) => [pack(k), pack(x)])]); }
  throw new Error(`cannot pack ${typeof v}`);
}

export function actionHash(action, nonce, expiresAfter = null, vault = null) {
  const parts = [toHex(pack(action)), numberToHex(nonce, { size: 8 }), vault ? concat(["0x01", vault]) : "0x00"];
  if (expiresAfter !== null) parts.push("0x00", numberToHex(expiresAfter, { size: 8 }));
  return keccak256(concat(parts));
}

export const typedAgent = (connectionId) => ({
  domain: { name: "Exchange", version: "1", chainId: 1337, verifyingContract: "0x0000000000000000000000000000000000000000" },
  types: { Agent: [{ name: "source", type: "string" }, { name: "connectionId", type: "bytes32" }] },
  primaryType: "Agent", message: { source: SOURCE, connectionId },
});

/** Reads a key without ever putting it into an error text. */
export function accountOf(key) {
  if (typeof key !== "string" || !/^0x[0-9a-fA-F]{64}$/.test(key)) throw new Error("The agent key is not a key.");
  try { return privateKeyToAccount(key); } catch { throw new Error("The agent key is not a key."); }
}

export async function signAction(account, action, nonce, expiresAfter = null, vault = null) {
  const { r, s, v, yParity } = parseSignature(await account.signTypedData(typedAgent(actionHash(action, nonce, expiresAfter, vault))));
  return { r, s, v: Number(v ?? BigInt(27 + yParity)) };
}
