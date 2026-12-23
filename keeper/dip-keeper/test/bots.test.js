import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { bot, fakeChain, pause, until } from "./fakechain.js";

const SERVER = { MIN_BALANCE: "0.015", TRAIL_GAS_BUDGET: "0.002", SETTLE_MAX_GAS_GWEI: "20", MAX_GAS_GWEI: "5" };
const FILL = -234200, ABOVE = -234000;
function withBot(name, file, env, fn) {
  test(name, { timeout: 60_000 }, async () => {
    const c = await fakeChain(); let b = null;
    const go = async (more = {}) => { b = bot(c, file, { ...env, ...more }); return b; };
    try { await fn(c, go); } finally { await b?.stop(); c.close(); }
  });
}
const keeper = (name, fn, env = {}) => withBot(name, "dip-keeper.js", env, fn), poster = (name, fn, env = {}) => withBot(name, "poker.js", env, fn);
const settled = (c, id, ms) => until(() => c.orders.get(id).status === 2, ms);

keeper("a filled order is settled", async (c, go) => {
  const id = c.place(), b = await go(); await b.ready(); await pause(400); c.tick = FILL;
  assert.ok(await settled(c, id));
});
keeper("a new order whose first read fails is settled later", async (c, go) => {
  c.place(); const b = await go(); await b.ready(); await pause(500);
  c.fail = "orders"; const id = c.place(); await pause(700); c.fail = null; await pause(300);
  c.tick = FILL;
  assert.ok(await settled(c, id));
});
keeper("a start during a bad moment does not lose the open orders", async (c, go) => {
  const id = c.place(); c.fail = "orders"; const b = await go(); await b.ready(); await pause(700); c.fail = null; await pause(300);
  c.tick = FILL;
  assert.ok(await settled(c, id));
});
keeper("many orders on a node that takes few requests at once", async (c, go) => {
  for (let i = 0; i < 300; i++) c.place(); c.most = 6; const b = await go(); await b.ready(); await pause(1500);
  c.tick = FILL;
  assert.ok(await settled(c, 300n, 15_000)); assert.ok(c.most_seen <= 6, `${c.most_seen} at once`);
});
keeper("an order the node does not have yet stays on the list", async (c, go) => {
  const b = await go(); await b.ready(); await pause(400);
  const id = c.place({ status: 0 }); await pause(500); c.orders.get(id).status = 1; await pause(300);
  c.tick = FILL;
  assert.ok(await settled(c, id));
});
keeper("one wrong block number does not stop the bot", async (c, go) => {
  const id = c.place(), b = await go(); await b.ready(); await pause(400);
  c.blockNumber = 2_000_000_000; await pause(300); c.blockNumber = null; c.tick = FILL;
  assert.ok(await settled(c, id));
});
keeper("a node that stands still shows in health, in the status file and in an alert, and so does the end of it", async (c, go) => {
  c.place(); const b = await go(); await b.ready(); assert.ok(await until(async () => (await b.health()).code === 200));
  c.blockNumber = c.height; assert.ok(await until(async () => (await b.health()).code === 503, 5000), "health");
  assert.ok(await until(() => b.status().ok === false), "status file"); assert.ok(b.alerts().length >= 1);
  c.blockNumber = null; assert.ok(await until(async () => (await b.health()).code === 200, 5000)); assert.ok(await until(() => b.alerts().some((x) => x.startsWith("Over"))));
});
keeper("every outage raises an alert, and health recovers without a transaction", async (c, go) => {
  c.place(); const b = await go({ STALL_S: "3" }); await b.ready(); await pause(400);
  const outage = async () => { const n = b.alerts().length; c.fail = "down"; const told = await until(() => b.alerts().length > n, 20_000); c.fail = null; return told; };
  assert.ok(await outage(), "first"); assert.ok(await until(async () => (await b.health()).code === 200, 6000), "well again"); await pause(300);
  assert.ok(await outage(), "second");
});
keeper("a lasting problem is repeated", async (c, go) => {
  c.balance = 10n ** 15n; c.place(); const b = await go(); await b.ready();
  assert.ok(await until(() => b.alerts().length >= 3, 6000));
}, { ALERT_REPEAT_S: "1" });
keeper("one order that is refused does not hold up the others", async (c, go) => {
  const bad = c.place(), good = c.place(); c.refuse.add(bad); const b = await go(); await b.ready(); await pause(400);
  c.tick = FILL;
  assert.ok(await settled(c, good)); assert.equal(c.orders.get(bad).status, 1);
  assert.ok(await until(async () => (await b.health()).problems?.some((x) => x.includes("order 1 "))));
});
keeper("only what the contract settled is counted", async (c, go) => {
  c.place(); const b = await go(); await b.ready(); await pause(400);
  c.onSend = () => { c.tick = ABOVE; }; c.tick = FILL;               // the price is back before the transaction
  assert.ok(await until(() => b.lines.some((x) => x.event === "tx"))); await pause(300);
  assert.equal((await b.health()).settled, 0); assert.ok(!b.lines.some((x) => x.event === "settled"));
});
keeper("a start without a node waits for it", async (c, go) => {
  const id = c.place(); c.fail = "down"; const b = await go(); await pause(4000); c.fail = null; assert.equal(b.exit(), null);
  c.tick = FILL; assert.ok(await settled(c, id, 25_000));
});

const usdc = (n) => ({ amountIn: BigInt(Math.round(n * 1e6)) }), first = (c) => c.sent.find((x) => x.f === "settleMany")?.args[0].map(Number);
keeper("the largest orders are settled first", async (c, go) => {
  const small = [...Array(5)].map(() => c.place(usdc(12))), big = c.place(usdc(900));
  const sell = c.place({ sell0: true, lower: -234360, upper: -234300, amountIn: 5n * 10n ** 18n }), mid = c.place(usdc(100));      // 5 HYPE, about $335
  const b = await go(); await b.ready(); await until(() => c.sent.length >= 1); c.tick = FILL;      // the Sell Order is filled at once, the others now
  assert.ok(await settled(c, big)); assert.ok(await settled(c, mid)); for (const id of small) assert.ok(await settled(c, id));
  const order = c.sent.filter((x) => x.f === "settleMany").flatMap((x) => x.args[0].map(Number));
  assert.deepEqual(order.slice(0, 5), [sell, big, mid, small[0], small[1]].map(Number));
}, { BATCH_MAX: "2" });
keeper("HYPE and USDC orders are compared by their value", async (c, go) => {
  c.place(usdc(200)); c.place({ sell0: true, lower: -234360, upper: -234240, amountIn: 5n * 10n ** 18n }); c.place(usdc(400)); c.tick = FILL;
  const b = await go(); await b.ready(); assert.ok(await until(() => first(c))); assert.deepEqual(first(c), [3, 2, 1]);
});
keeper("many small orders leave gas for a larger one that comes later", async (c, go) => {
  c.spend = true; c.balance = 3n * 10n ** 16n; for (let i = 0; i < 700; i++) c.place(usdc(1));
  const b = await go(); await b.ready(); await pause(1500); c.tick = FILL;
  assert.ok(await until(async () => (await b.health()).problems?.some((x) => /under \$10 wait/.test(x)), 20_000)); assert.ok(c.balance >= 15n * 10n ** 15n, `${c.balance}`);
  const later = c.place(usdc(20)); assert.ok(await settled(c, later)); assert.ok([...c.orders.values()].some((o) => o.status === 1));
  c.balance = 10n ** 18n; assert.ok(await until(() => [...c.orders.values()].every((o) => o.status === 2), 20_000), "the small ones once there is gas again");
});
keeper("small orders are settled while there is enough gas", async (c, go) => {
  const id = c.place(usdc(1)); c.balance = 2n * 10n ** 16n; c.tick = FILL; await go(); assert.ok(await settled(c, id));
});
keeper("a batch is never larger than the gas in the wallet", async (c, go) => {
  c.spend = true; c.gasPrice = 20 * 10 ** 9; c.balance = 3n * 10n ** 16n; for (let i = 0; i < 40; i++) c.place(usdc(100)); const big = c.place(usdc(3000)); c.tick = FILL;
  await go(); assert.ok(await settled(c, big)); assert.ok(first(c).length < 12);
});
keeper("a wallet of 0.03 HYPE with the limits in use", async (c, go) => {
  c.spend = true; c.gasPrice = 5 * 10 ** 8; c.balance = 3n * 10n ** 16n; const a = c.place(usdc(25)), b = await go(); await b.ready(); await pause(400);
  assert.equal((await b.health()).code, 200); c.tick = FILL; assert.ok(await settled(c, a));
  c.gasPrice = 21 * 10 ** 9; const x = c.place(usdc(25)); await pause(800); assert.equal(c.orders.get(x).status, 1, "waits above 20 gwei");
  assert.ok(await until(async () => (await b.health()).problems?.some((p) => /21 gwei/.test(p)), 10_000));
  c.gasPrice = 20 * 10 ** 9; assert.ok(await settled(c, x)); assert.ok(await until(async () => (await b.health()).code === 200));
}, SERVER);
const unread = async (c, go) => {
  c.place(); const b = await go(); await b.ready(); assert.ok(await until(async () => (await b.health()).code === 200));
  const id = c.place({ status: 0 }); await pause(600); assert.equal((await b.health()).code, 200, "not at once");
  assert.ok(await until(async () => (await b.health()).code === 503)); assert.ok(b.alerts().some((x) => x.includes("order 2 could not be read")));
  c.orders.get(id).status = 1; assert.ok(await until(async () => (await b.health()).code === 200)); assert.ok(b.alerts().some((x) => x.startsWith("Over")));
};
keeper("an order that stays unread shows in health and an alert", unread, { UNREAD_S: "2" });
poster("an order that stays unread shows there too", unread, { UNREAD_S: "2" });

const FOLLOW = { trail: true, capTick: -234000 }, pokes = (c) => c.sent.filter((x) => x.f === "poke").length;
poster("nothing is sent while no order follows the price", async (c, go) => {
  c.place(); c.place({ trail: true, capTick: -234120 }); c.tick = -234300; const b = await go(); await b.ready(); await pause(1500);
  assert.equal(pokes(c), 0);
});
poster("nothing is sent for a price the window already covers", async (c, go) => {
  c.place(FOLLOW); c.obs.low = -234100; const b = await go(); await b.ready(); await pause(1500);
  assert.equal(pokes(c), 0);
});
poster("an open window gets the pool's price whatever other markets say", async (c, go) => {
  c.place(FOLLOW); c.outside = 100; c.tick = -234110; const b = await go(); await b.ready();
  assert.ok(await until(() => c.obs.low === -234110)); await pause(800); assert.equal(pokes(c), 1);
});
poster("the high counts for a Sell Order", async (c, go) => {
  c.place({ sell0: true, lower: -233700, upper: -233640, trail: true, capTick: -234000 }); c.tick = -233900; const b = await go(); await b.ready();
  assert.ok(await until(() => c.obs.high === -233900)); await pause(600); assert.equal(pokes(c), 1);
});
poster("a new window waits for agreement with the outside price", async (c, go) => {
  c.place(FOLLOW); c.obs.start -= 30_000; c.outside = 100; const b = await go(); await b.ready(); await pause(1200);
  assert.equal(pokes(c), 0); c.outside = "down"; await pause(800); assert.equal(pokes(c), 0);
  c.outside = "same"; assert.ok(await until(() => pokes(c) === 1));
});
poster("nothing is sent while gas is too expensive, and it says so", async (c, go) => {
  c.place(FOLLOW); c.gasPrice = 6 * 10 ** 9; c.tick = -234110; const b = await go(); await b.ready();
  assert.ok(await until(async () => (await b.health()).problems?.some((x) => /6 gwei/.test(x)))); assert.equal(pokes(c), 0);
  c.gasPrice = 5 * 10 ** 9; assert.ok(await until(() => pokes(c) === 1)); assert.ok(await until(async () => (await b.health()).code === 200));
});
poster("out of gas shows in the status file, health and an alert", async (c, go) => {
  c.place(); c.balance = 10n ** 14n; const b = await go(); await b.ready();
  assert.ok(await until(() => b.status()?.ok === false)); assert.match(b.status().problems[0], /out of gas/);
  assert.equal((await b.health()).code, 503); assert.equal(b.alerts().length, 1);
});
poster("a node that is away shows too", async (c, go) => {
  c.place(); const b = await go(); await b.ready(); assert.ok(await until(() => b.status()?.ok === true));
  c.fail = "down"; assert.ok(await until(() => b.status()?.ok === false, 12_000)); c.fail = null; assert.ok(await until(() => b.status()?.ok === true, 12_000));
});
keeper("health.js tells good from bad", async (c, go) => {
  c.place(); const b = await go(), run = (...f) => spawnSync(process.execPath, [fileURLToPath(new URL("../health.js", import.meta.url)), ...f], { encoding: "utf8" });
  assert.ok(await until(() => b.status()?.ok)); assert.equal(run(b.statusFile).status, 0); assert.equal(run(b.statusFile, "/nowhere.json").status, 1);
  c.balance = 0n; assert.ok(await until(() => b.status()?.ok === false)); assert.match(run(b.statusFile).stdout, /WRONG.*low on gas/);
});
