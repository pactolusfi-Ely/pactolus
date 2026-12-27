// Fee-funded longs, play money: node cli.js help

import { existsSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { setTimeout as sleep } from "node:timers/promises";
import { generatePrivateKey } from "viem/accounts";
import { Client, testnetOnly } from "./exchange.js";
import { ElysiumClient, RPC } from "./elysium.js";
import { Fees, carry, feesText } from "./fees.js";
import { Home, homeOf, homeText } from "./home.js";
import { Arrivals, Chain, HYPER_RPC, MIN_TRIP, Road, roadOf, roadText } from "./road.js";
import { Engine } from "./engine.js";
import { MARKETS, readConfig } from "./rules.js";
import { PaperAccount, PaperClient } from "./paper.js";
import { accountOf } from "./sign.js";
import { Store, writeSafely } from "./store.js";
import { serve } from "./server.js";

const HELP = `Fee-funded longs. PLAY MONEY, Hyperliquid testnet.

  node cli.js run          the bot, and a page on http://127.0.0.1:4317
  node cli.js status       what it has and what it waits for
  node cli.js add-fees 12  add $12 of pretend fees (dry run only; real orders use only money that arrived)
  node cli.js pause        buy nothing more
  node cli.js resume       go on
  node cli.js leverage 3   show the risk of 3x; add --yes to use it. 1x to 5x, or less where the
                           exchange allows less. Only while no long is open. It starts at 1x
  node cli.js close        sell the whole long, then stay paused
  node cli.js new-agent    make an agent key for real testnet orders (see README.md)

  node cli.js box          how to deploy your contract (with --elysium)
  node cli.js agent        who signs for your contract, to approve (with --elysium)
  node cli.js fee-box 0x.. how to deploy the box that holds your shares of that vault (with --elysium)
  node cli.js fees         your fee box and the new fees in it (with --elysium)
  node cli.js road         where USDC for your Hyperliquid account is on its way from Elysium (with --elysium)
  node cli.js home         the account whose profit comes home by itself: how to deploy it, then how
                           much profit there is and where (with --elysium)
  node cli.js move         collect the fees and carry them (and profit) one step on, or keep going for a while with --seconds 1500 (with --elysium)

  --elysium      real orders on the testnet with test money, sent through your own contract on
                 Elysium's testnet. The bot can buy, and sell only by the rules you set there; leverage,
                 close and allowance are set in the contract, by you (see README.md)
  --testnet      real orders on the testnet with test money. Without it: a dry run with live
                 testnet prices and pretend fills, no key needed
  --market BTC   HYPE, BTC or ETH. It is remembered; the first time config.json says which.
                 Another market starts at 1x again. With a basket: only this coin of it
  --speed 5000   let pretend fees come in faster (run only, 1 to 10000)
  --user demo    which user of config.json      --port 4317      --no-page      --seconds 60 (stop after)
`;
const HERE = fileURLToPath(new URL(".", import.meta.url));

export function readArgs(argv) {
  const o = { words: [] }, flags = ["testnet", "elysium", "dry", "no-page", "yes"], values = ["market", "speed", "user", "port", "seconds"];
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (!a.startsWith("--")) { o.words.push(a); continue; }
    const k = a.slice(2);
    if (flags.includes(k)) o[k] = true;
    else if (values.includes(k) && argv[i + 1] && !argv[i + 1].startsWith("--")) o[k] = argv[++i];
    else throw new Error(`Unknown or incomplete option ${a}. See: node cli.js help`);
  }
  if ([o.dry, o.testnet, o.elysium].filter(Boolean).length > 1) throw new Error("Choose one of --dry, --testnet and --elysium.");
  for (const k of ["speed", "port", "seconds"]) if (o[k] !== undefined && !/^[1-9]\d{0,5}$/.test(o[k])) throw new Error(`--${k} must be a whole number`);
  if (o.market && !MARKETS.includes(o.market)) throw new Error(`--market must be one of ${MARKETS.join(", ")}`);
  return o;
}

function lines(s, paused) {
  const p = s.view?.page; if (!p) return "Nothing yet. Start it with: node cli.js run";
  return [
    `PLAY MONEY, Hyperliquid testnet${p.mode === "dry" ? " (dry run: pretend fills at live testnet prices, liquidation only approximate)" : ""}`,
    `${p.pretend === false ? "Fees arrived     " : "Pretend fees     "}${p.fees}${p.pretend === false ? "" : " collected"}, ${p.spent} used, ${p.unspent} left${p.notCredited ? `, ${p.notCredited} handed over but not seen on the account yet` : ""}`,
    `Next order       ${p.need ? `${p.progress}% of about ${p.need}` : "no price yet"}`,
    `Long             ${p.size} ${p.market}, ${p.leverage ?? 1}x${p.entry ? `, average entry ${p.entry}` : ""}, price now ${p.mark ?? "-"}`,
    `Worth            ${p.value ?? "-"}, with ${p.margin ?? p.value} of fees in it (limit ${p.limit} of fees)`,
    `Liquidation      ${p.size === "0" ? "no long open" : p.liquidation === "none" ? "no such price" : `at about ${p.liquidation ?? "-"}, ${p.liquidationFall ?? "-"} below the price now. All fees in the long can be lost`}`,
    `Profit or loss   ${p.profit ?? "-"} open, ${p.closedResult} from closed longs`,
    `Costs            ${p.tradingFees} trading fees and ${p.funding} funding, both counted above`,
    ...(p.rules ? [`Take profit      ${p.rules.take}`, `Safety brake     ${p.rules.brake}`, `Lower price      ${p.rules.dip ?? "off"}`, `Trend            ${p.rules.trend ?? "off"}`] : []),
    `State            ${p.halted ? "STOPPED" : p.closing ? "closing" : paused ? "paused" : "running when started"}. ${p.note}${p.problem ? ` Problem: ${p.problem}` : ""}`,
    `As of            ${new Date(s.view.time).toISOString()}`,
  ].join("\n");
}

function loadKey(path) {
  if (!existsSync(path)) throw new Error("No agent key yet. Run: node cli.js new-agent");
  if (statSync(path).mode & 0o077) throw new Error("Other people on this computer can read the agent key. Run: chmod 600 on it.");
  return accountOf(readFileSync(path, "utf8").trim());
}

export async function main(argv, { dir = join(HERE, "data"), out = console.log, config = null } = {}) {
  const o = readArgs(argv), [cmd = "help", arg] = o.words;
  if (cmd === "help") return out(HELP);
  if (!["run", "status", "add-fees", "pause", "resume", "close", "leverage", "new-agent", "box", "agent", "road", "move", "fees", "fee-box", "home"].includes(cmd) || o.words.length > (["add-fees", "leverage", "fee-box"].includes(cmd) ? 2 : 1)) throw new Error(`Unknown command. See: node cli.js help`);
  const raw = config ?? JSON.parse(readFileSync(join(HERE, "config.json"), "utf8"));
  const mode = o.elysium ? "elysium" : o.testnet ? "testnet" : "dry";
  const plain = readConfig(raw), url = testnetOnly(plain.exchange), user = o.user ? plain.users.find((u) => u.id === o.user) : plain.users[0];
  if (!user) throw new Error("No such user in config.json.");
  const base = `${mode}-${user.id}`, basket = user.basket;
  // One ledger per coin. Without a basket there is one, and its name has no coin in it.
  const parts = (basket ?? [{ box: user.box, percent: 100 }]).map((b) => {
    const name = basket ? `${base}-${b.market}` : base, store = new Store(dir, name, base), had = store.load();
    return { ...b, name, store, cfg: readConfig({ ...raw, market: b.market ?? o.market ?? had?.market ?? raw.market }), user: { ...user, box: b.box } };
  });
  const chosen = basket && o.market ? parts.filter((p) => p.cfg.market === o.market) : parts;
  if (!chosen.length) throw new Error(`${o.market} is not in your basket.`);
  if (basket && (o.testnet || (cmd === "run" && o.market))) throw new Error(o.testnet ? "A basket needs a contract for each coin: use --elysium, or the dry run." : "The bot runs the whole basket: leave --market away.");
  if (chosen.length > 1 && ["leverage", "box", "agent"].includes(cmd)) throw new Error("Which coin of your basket? Add --market.");
  const [{ store, cfg }] = chosen, keyFile = join(dir, `${user.id}.${mode === "elysium" ? "bot" : "agent"}.key`);

  if (cmd === "new-agent") {
    if (existsSync(keyFile)) throw new Error("There is an agent key already. It is kept.");
    const key = generatePrivateKey(); writeSafely(keyFile, `${key}\n`);
    if (mode === "elysium") return out(`Made a new bot key for Elysium's testnet. It stays on this computer. Its address needs a little test HYPE:\n${accountOf(key).address}`);
    return out(`Made a new agent key for testnet. It stays on this computer.\nIts address, to approve on https://app.hyperliquid-testnet.xyz/API :\n${accountOf(key).address}`);
  }
  const all = () => chosen.map((p) => { const s = p.store.load(); return `${basket ? `--- ${p.cfg.market}, ${p.percent}% of the fees ---\n` : ""}${s ? lines(s, p.store.paused) : "Nothing yet. Start it with: node cli.js run"}`; }).join("\n\n");
  if (cmd === "status") return out(all());
  if (cmd === "pause") { for (const p of chosen) p.store.pause(); return out("Paused. Nothing more is bought. An order already sent can still be filled."); }

  const elysium = ({ user } = chosen[0]) => {
    if (!user.address || !user.box) throw new Error(`Put ${user.address ? "the box's address (box)" : "your HyperCore account (address)"} into config.json first.`);
    return new ElysiumClient({ api: new Client({ url }), box: user.box, user: user.address, bot: existsSync(keyFile) ? loadKey(keyFile) : null });
  };
  if (cmd === "box") {
    const { universe } = (await new Client({ url }).info({ type: "metaAndAssetCtxs" }))[0], asset = universe.findIndex((x) => x.name === cfg.market), bot = loadKey(keyFile).address;
    if (asset < 0) throw new Error(`The testnet has no ${cfg.market} perp.`);
    const me = user.owner || "0x...", account = user.address || me;
    return out(`Your contract for ${cfg.market} on Elysium's testnet. OWNER is the wallet that may set, pause and close it, ACCOUNT the one that trades.\n\n  OWNER=${me} ACCOUNT=${account} BOT=${bot} \\\n    ASSET=${asset} SZ_DECIMALS=${universe[asset].szDecimals} MAX_LEVERAGE=${universe[asset].maxLeverage} ALLOWANCE_USD=100 contracts/deploy.sh --broadcast --interactive`);
  }
  if (cmd === "agent") { const who = await elysium().agent(); return out(who ? `This address signs for your contract. It can trade on your account but not withdraw:\n${who}${user.home ? `\n\nThe account is your home account, so approve it there, on HyperEVM:\n  cast send ${user.home} "approveAgent(address,string)" ${who} ${basket ? cfg.market.toLowerCase() : "box"} --rpc-url ${HYPER_RPC} --interactive` : ""}` : "No answer yet. Call ask() in your contract, wait a minute, and try again. See README.md."); }

  const roadAt = (bot, say) => {
    const road = new Road({ elysium: new Chain({ rpc: RPC, id: 99801, bot }), hyper: new Chain({ rpc: HYPER_RPC, id: 998, bot }), api: new Client({ url }), account: user.address, owner: user.owner, log: say });
    return { road, fees: user.feeBox ? new Fees({ road, box: user.feeBox, log: say }) : null, home: user.home ? new Home({ road, log: say }) : null };
  };
  if (["road", "move", "fees", "fee-box", "home"].includes(cmd) && mode !== "elysium") throw new Error("The road starts on Elysium: add --elysium.");
  if (cmd === "fee-box") {
    if (!/^0x[0-9a-fA-F]{40}$/.test(arg ?? "") || !user.address) throw new Error("Give the vault's address, and put your account (address) into config.json first.");
    return out(`Your fee box on Elysium's testnet. OWNER owns the shares in it, ACCOUNT is the Hyperliquid account the fees go to.\nIts road will be ${roadOf(user.owner, user.address)}\n\n  OWNER=${user.owner} ACCOUNT=${user.address} VAULT=${arg} BOT=${loadKey(keyFile).address} contracts/deploy-fees.sh --broadcast --interactive`);
  }
  if (cmd === "fees") { const { fees } = roadAt(null); if (!fees) throw new Error("Put your fee box (feeBox) into config.json first. See: node cli.js fee-box"); return out(feesText(await fees.look())); }
  if (cmd === "home") {
    if (user.home) return out(homeText(await roadAt(null).home.look()));
    if (!user.owner) throw new Error("Put your wallet (address) into config.json first.");
    const { universe } = (await new Client({ url }).info({ type: "metaAndAssetCtxs" }))[0], assets = ["BTC", "ETH", "HYPE"].map((c) => universe.findIndex((x) => x.name === c)).filter((n) => n >= 0).sort((a, b) => a - b), bot = loadKey(keyFile).address;
    return out(`Your home account. It will be at the same address on both chains:\n${homeOf(user.owner, bot, assets)}\n\n1. Send it 1.10 test USDC on Hyperliquid (1 of it is Hyperliquid's fee for a new account). This must come first.\n2. OWNER=${user.owner} BOT=${bot} ASSETS="[${assets.join(",")}]" contracts/deploy-home.sh --interactive\n3. Put the address into home in config.json. A box, road and fee box from before belong to your old account: make new ones.\n4. Before fees can go to it: send a small deposit through Circle's contract, see it arrive, then call setProven(true) on the road. README, "Profit comes home by itself".`);
  }
  if (cmd === "road") return out(roadText(await roadAt(null).road.look()));

  let logged = "";
  const log = (t) => { logged = t; out(`${new Date().toISOString().slice(11, 19)}  ${t}`); };
  const make = (trades, p = chosen[0]) => {
    const client = mode === "elysium" ? elysium(p) : mode === "testnet" ? new Client({ url, account: trades ? loadKey(keyFile) : null }) : new PaperClient(new Client({ url }), new PaperAccount({ file: join(dir, `${p.name}.exchange.json`) }));
    const arrivals = mode === "dry" || !user.address ? null : new Arrivals({ hyper: new Chain({ rpc: HYPER_RPC, id: 998 }), api: new Client({ url }), account: user.address, owner: user.owner, cacheMs: 30_000 });
    return new Engine({ store: p.store, client, arrivals, cfg: p.cfg, user: p.user, mode, percent: p.percent, speed: BigInt(o.speed ?? 1), log: basket ? (t) => log(`${p.cfg.market}: ${t}`) : log });
  };
  const begin = async () => { for (const p of parts) await make(false, p).begin(); };
  if (cmd === "move") {
    const say = (t) => out(`${new Date().toISOString().slice(11, 19)}  ${t}`), { road, fees, home } = roadAt(loadKey(keyFile), say);
    await begin();                                             // the ledger must know which trips are new
    // The ledger's lock: the same key sends the orders, and two transactions at once would get in each other's way.
    for (const end = Date.now() + Number(o.seconds ?? 0) * 1000; ;) {
      let r = null; try { r = await store.locked(() => carry({ road, fees, home })); } catch (e) { if (!o.seconds) throw e; say(`problem: ${String(e.message).slice(0, 200)}`); }
      if (r && !r.waiting.length && r.onHyperEvm === 0n && r.onElysium < MIN_TRIP || Date.now() + 20_000 > end) { await begin(); return out(`\n${[fees?.note, home?.note].filter(Boolean).map((t) => `${t}\n`).join("")}${roadText(r ?? await road.look())}${home ? `\n\n${homeText(await home.look())}` : ""}`); }
      await sleep(20_000);
    }
  }
  if (cmd === "add-fees") { if (!arg) throw new Error("How much? For example: node cli.js add-fees 12"); for (const p of chosen) out(`${basket ? `${p.cfg.market}: ` : ""}${(await make(false, p).addFees(arg)).note}`); return; }
  if (cmd === "leverage") {
    const e = make(false); if (arg === undefined) return out(`Leverage is ${e.load().leverage}x. To change it: node cli.js leverage 3`);
    if (!/^\d{1,3}$/.test(arg)) throw new Error("Leverage must be a whole number, 1 or more.");
    const r = await e.setLeverage(Number(arg), o.yes === true);
    return out(`${r.text}\n${r.done ? `Leverage is ${r.leverage}x now, always isolated.` : `Nothing is changed yet. To use it, run the same again with --yes at the end.`}`);
  }
  if (cmd === "resume") { for (const p of chosen) await make(false, p).resume(); return out("Running again. If the bot is not started: node cli.js run"); }
  const run = chosen.map((p) => ({ ...p, engine: make(true, p), said: "" }));
  if (cmd === "close") {
    for (const p of run) { p.engine.load(); p.store.askClose(); }
    for (const end = Date.now() + 120_000; ;) {
      const open = []; for (const p of run) { const s = await p.engine.tick(); if (s.closing) open.push(`${basket ? `${p.cfg.market}: ` : ""}Not closed yet: ${s.note} ${s.problem ?? ""}`); }
      if (!open.length) return out(all()); if (Date.now() > end) return out(`${open.join("\n")}\nThe bot goes on trying while it runs.`); await sleep(cfg.tickMs);
    }
  }

  // A ledger that is left out now, because the basket changed, must not have a long nobody looks after
  for (const name of [base, ...MARKETS.map((c) => `${base}-${c}`)]) {
    const s = parts.some((p) => p.name === name) ? null : new Store(dir, name, base).load();
    if (s?.size || s?.pending || s?.closing) throw new Error(`The ledger ${name} still has an open ${s.market} long. Put config.json back as it was and close it first.`);
  }
  for (const p of run) p.engine.load();
  let over = false, wake = () => {};
  const stop = () => { over = true; wake(); };
  process.once("SIGINT", stop); process.once("SIGTERM", stop);
  const servers = [];                                          // a page for each coin, one port after the other
  if (!o["no-page"]) for (const [i, { store, engine }] of run.entries()) {
    const status = () => { const s = store.load(); return { page: s?.view?.page ?? null, time: s?.view?.time ?? null, paused: store.paused, closeAsked: store.closeAsked }; };
    servers.push(await serve({ port: Number(o.port ?? 4317) + i, status, actions: { pause: () => store.pause(), resume: async () => { await engine.resume(); wake(); }, close: () => { store.askClose(); wake(); }, leverage: ({ leverage, confirm }) => engine.setLeverage(leverage, confirm === leverage) } }));
  }
  out(`PLAY MONEY, Hyperliquid testnet. ${mode === "dry" ? "Dry run: live testnet prices, pretend fills, no key." : mode === "elysium" ? "Real orders with TEST money, through your contract on Elysium's testnet." : "Real orders with TEST money."}${servers.map((x, i) => `\nPage${basket ? ` ${run[i].cfg.market}` : ""}: http://127.0.0.1:${x.address().port}`).join("")}${servers.length ? "   Stop: Ctrl+C" : ""}`);
  const way = mode === "elysium" && (user.feeBox || user.home) ? roadAt(loadKey(keyFile), log) : null; let next = 0, trouble = "";
  const until = o.seconds ? Date.now() + Number(o.seconds) * 1000 : Infinity;
  while (!over && Date.now() < until) {
    // A ledger that cannot be read or written ends the program: looking away would be worse
    for (const p of run) {
      if (over) break;
      const s = await p.engine.tick(), now = `${basket ? `${p.cfg.market}: ` : ""}${s.note}${s.problem ? ` (${s.problem})` : ""}`;
      if (now !== p.said && now !== logged) log(now);
      p.said = now;
    }
    if (way && !over && Date.now() >= next) {                  // once a minute: fees into the road, what is on the road one step on, and profit one step home
      next = Date.now() + 60_000; let t = ""; try { await store.locked(() => carry(way)); } catch (e) { t = String(e?.message ?? e).slice(0, 200); }
      if (t && t !== trouble) log(`fees: ${t}`); trouble = t;
    }
    if (!over) await new Promise((ok) => { const t = setTimeout(ok, Math.min(cfg.tickMs, Math.max(0, until - Date.now()))); wake = () => { clearTimeout(t); ok(); }; });
  }
  for (const x of servers) { x.closeAllConnections(); x.close(); }
  out(`\n${all()}`);
}

if (process.argv[1] === fileURLToPath(import.meta.url)) main(process.argv.slice(2)).catch((e) => { console.error(String(e?.message ?? e).replace(/0x[0-9a-fA-F]{64}/g, "[hidden]")); process.exitCode = 1; });
