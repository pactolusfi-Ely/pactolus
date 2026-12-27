// Writes feelongs/longbox.json and homeaccount.json: what a LongBox and a HomeAccount look like on the chain, for the shared bot (shared.js).
//   (cd contracts && forge build) && node contracts/box-code.mjs     test/shared.test.js compares the file with the build
// The places of the immutables come from the compiler, their names from the order in the source: the compiler numbers them as they are declared.
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { writeSafely } from "../store.js";

const code = (file, want) => {
  const read = (p) => readFileSync(new URL(p, import.meta.url), "utf8"), a = JSON.parse(read(`out/${file}.sol/${file}.json`)), refs = a.deployedBytecode.immutableReferences;
  const names = [...read(`src/${file}.sol`).matchAll(/^\s+(?:address|uint\d+) public immutable (\w+);/gm)].map((m) => m[1]), ids = Object.keys(refs).map(Number).sort((x, y) => x - y);
  if (names.join() !== want || ids.length !== names.length) throw new Error(`${file}'s immutables are not the ones the bot knows`);
  return { about: `${file}.sol compiled with contracts/foundry.toml, by contracts/box-code.mjs. Do not edit.`, runtime: a.deployedBytecode.object, immutables: Object.fromEntries(names.map((n, i) => [n, refs[ids[i]].map((r) => { if (r.length !== 32) throw new Error("length"); return r.start; }).sort((x, y) => x - y)])) };
};
export const boxCode = () => code("LongBox", "owner,account,asset,toE8,maxLeverage"), homeCode = () => code("HomeAccount", "owner,road");
if (process.argv[1] === fileURLToPath(import.meta.url)) for (const [file, c] of [["longbox", boxCode()], ["homeaccount", homeCode()]]) writeSafely(fileURLToPath(new URL(`../${file}.json`, import.meta.url)), `${JSON.stringify(c)}\n`, 0o644);
