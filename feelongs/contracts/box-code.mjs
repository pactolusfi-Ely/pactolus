// Writes feelongs/longbox.json: what a LongBox looks like on the chain, for the shared bot (shared.js). It serves nothing else.
//   (cd contracts && forge build) && node contracts/box-code.mjs     test/shared.test.js compares the file with the build
// The places of the immutables come from the compiler, their names from the order in the source: the compiler numbers them as they are declared.
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { writeSafely } from "../store.js";

export function boxCode() {
  const read = (p) => readFileSync(new URL(p, import.meta.url), "utf8"), a = JSON.parse(read("out/LongBox.sol/LongBox.json")), refs = a.deployedBytecode.immutableReferences;
  const names = [...read("src/LongBox.sol").matchAll(/^\s+(?:address|uint\d+) public immutable (\w+);/gm)].map((m) => m[1]), ids = Object.keys(refs).map(Number).sort((x, y) => x - y);
  if (names.join() !== "owner,account,asset,toE8,maxLeverage" || ids.length !== names.length) throw new Error("LongBox's immutables are not the ones the bot knows");
  return { about: "LongBox.sol compiled with contracts/foundry.toml, by contracts/box-code.mjs. Do not edit.", runtime: a.deployedBytecode.object, immutables: Object.fromEntries(names.map((n, i) => [n, refs[ids[i]].map((r) => { if (r.length !== 32) throw new Error("length"); return r.start; }).sort((x, y) => x - y)])) };
}
if (process.argv[1] === fileURLToPath(import.meta.url)) writeSafely(fileURLToPath(new URL("../longbox.json", import.meta.url)), `${JSON.stringify(boxCode())}\n`, 0o644);
