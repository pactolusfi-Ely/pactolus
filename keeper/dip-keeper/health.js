// Is everything all right? Reads the status files, prints one line for each, exit code 1 when something is wrong.
//   node health.js [/var/lib/pactolus/dip-keeper.json /var/lib/pactolus/dip-poker.json]
import { readFileSync } from "node:fs";

const files = process.argv.length > 2 ? process.argv.slice(2) : ["/var/lib/pactolus/dip-keeper.json", "/var/lib/pactolus/dip-poker.json"];
const MAX_AGE_S = Number(process.env.MAX_AGE_S ?? 180);
let wrong = 0;
for (const f of files) {
  let why = null;
  try {
    const s = JSON.parse(readFileSync(f, "utf8")), age = Math.round(Date.now() / 1000 - s.updated);
    if (!(age <= MAX_AGE_S)) why = `last good block ${age} s ago`;
    else if (s.ok === false) why = (s.problems ?? []).join(" | ") || "not ok";
  } catch (e) { why = `cannot be read (${e.code ?? "not JSON"})`; }
  if (why) wrong++;
  console.log(`${why ? "WRONG" : "ok   "} ${f}${why ? `: ${why}` : ""}`);
}
process.exit(wrong ? 1 : 0);
