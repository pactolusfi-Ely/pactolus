// Many owners, each with a wallet, an account and a box, for the slow checks: soak.mjs and timing.mjs.
import { encodeFunctionData, keccak256, parseAbi } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { elysium } from "./chain.js";

const SET = parseAbi(["function setBot(address)", "function setLeverage(uint32)", "function setAverage(uint32)", "function setAllowance(uint256)", "function pause()", "function resume()", "function setTakeProfit(uint32,uint16)", "function setTrend(uint16,uint32)", "function setBrake(uint16,uint256)", "function setDip(uint16,uint16)", "function ask() payable"]);
export const agentOf = (box) => `0x${keccak256(box).slice(-40)}`;
export async function crowd() {
  const w = await elysium({ prune: true }), key = privateKeyToAccount(generatePrivateKey()); w.key = key; await w.rpc("anvil_setBalance", [key.address, "0x56bc75e2d63100000"]);
  w.owner = (n) => `0x${n.toString(16).padStart(2, "0").repeat(20)}`;
  w.set = (o, functionName, args = [], value) => w.from(o.owner, { to: o.box, data: encodeFunctionData({ abi: SET, functionName, args }), ...(value ? { value } : {}) });
  /** rules: [["setLeverage", [3]], ...]. approve: does Hyperliquid know the signer? */
  w.person = async (n, { rules = [], dollars = "0", approve = true, allowance = 100_000_000_000n, side = "long" } = {}) => {
    const owner = w.owner(n), o = { n, owner }; if (!w.people.has(owner)) w.join(owner);
    o.box = (await w.from(owner, { data: w.boxData([owner, owner, w.key.address, 1, 2, w.table.max, allowance], side) })).contractAddress.toLowerCase(); w.accountOf.set(o.box, owner);
    if (approve) w.agents.set(agentOf(o.box), owner); if (dollars !== "0") w.fund(owner, dollars);
    for (const [f, a] of rules) await w.set(o, f, a); return o;
  };
  return w;
}
