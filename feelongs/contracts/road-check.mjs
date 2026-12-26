// Asks the real testnets, without sending anything: would the road be built where we think, and would a real USDC withdrawal of
// somebody else be paid out with the proof road.js makes? Run after `forge build`: node contracts/road-check.mjs [account]
import { concat, decodeEventLog, decodeFunctionData, encodeEventTopics } from "viem";
import { ABI, Chain, HYPER_RPC, Road, creationOf, roadOf } from "../road.js";
import { RPC } from "../elysium.js";

const account = process.argv[2] ?? "0x22310fA58B512Acaa8Bf18caF4ca84F57aFaD77f", GATEWAY = "0x792487eF5E423104bec94e8c58E814e5E0450cEA";
const elysium = new Chain({ rpc: RPC, id: 99801 }), hyper = new Chain({ rpc: HYPER_RPC, id: 998 });
for (const c of [elysium, hyper]) {
  await c.check();
  const at = await c.ask("eth_call", [{ from: account, to: "0x4e59b44847b379578588920cA78FbF26c0B4956C", data: concat([`0x${"00".repeat(32)}`, creationOf(account)]) }, "latest"]).catch((e) => e.message);
  console.log(`chain ${c.id}: the road would be at ${at}, expected ${roadOf(account)}${await c.there(roadOf(account)) ? " (is there)" : ""}`);
}
const road = new Road({ elysium, hyper, api: null, account }), upTo = await road.confirmed();
console.log(`HyperEVM has confirmed withdrawals up to number ${upTo.count}`);
const top = Number(await elysium.ask("eth_blockNumber", [])), tried = { paid: 0, spent: 0, waiting: 0, failed: 0 };
hyper.send = async (to, data) => { await hyper.ask("eth_call", [{ from: account, to, data }, "latest"]); };     // only asks
search: for (let b = top; b > top - 6_000_000 && b > 0; b -= 500_000) {
  const logs = await elysium.ask("eth_getLogs", [{ address: "0x0000000000000000000000000000000000000064", fromBlock: `0x${Math.max(0, b - 499_999).toString(16)}`, toBlock: `0x${b.toString(16)}`, topics: encodeEventTopics({ abi: ABI, eventName: "L2ToL1Tx", args: { destination: GATEWAY } }) }]);
  for (const l of logs.reverse()) {
    const t = decodeEventLog({ abi: ABI, eventName: "L2ToL1Tx", topics: l.topics, data: l.data }).args, { args } = decodeFunctionData({ abi: ABI, data: t.data });
    if (args[0].toLowerCase() !== "0x2b3370ee501b4a559b57d449569354196457d8ab") continue;
    if (t.position >= upTo.count) { tried.waiting += 1; continue; }
    const spent = await hyper.ask("eth_call", [{ to: "0x87391D602aaffB3Fe8051EcCDb75d6EEe8C31060", data: `0x5a129efe${t.position.toString(16).padStart(64, "0")}` }, "latest"]);
    const said = await road.claim(t, upTo).then(() => "would be paid", (e) => e.message);
    console.log(`withdrawal ${t.position} of ${Number(args[3]) / 1e6} USDC, claimed before: ${BigInt(spent) === 1n}, claiming now: ${said}`);
    tried[BigInt(spent) === 1n ? "spent" : said === "would be paid" ? "paid" : "failed"] += 1;
    if (tried.paid + tried.spent + tried.failed > 4) break search;
  }
}
console.log(tried);
