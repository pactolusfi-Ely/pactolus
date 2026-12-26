// Fee-funded longs, play money: node cli.js help

import { existsSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { setTimeout as sleep } from "node:timers/promises";
import { generatePrivateKey } from "viem/accounts";
import { Client, testnetOnly } from "./exchange.js";
import { Engine } from "./engine.js";
import { MARKETS, readConfig } from "./rules.js";
import { PaperAccount, PaperClient } from "./paper.js";
import { accountOf } from "./sign.js";
import { Store, writeSafely } from "./store.js";
import { serve } from "./server.js";

const HELP = `Fee-funded longs. PLAY MONEY, Hyperliquid testnet. The fees are pretend.

  node cli.js run          the bot, and a page on http://127.0.0.1:4317
  node cli.js status       what it has and what it waits for
  node cli.js add-fees 12  add $12 of pretend fees
  node cli.js pause        buy nothing more
  node cli.js resume       go on
  node cli.js close        sell the whole long, then stay paused
  node cli.js new-agent    make an agent key for real testnet orders (see README.md)

  --testnet      real orders on the testnet with test money. Without it: a dry run with live
                 testnet prices and pretend fills, no key needed
  --market BTC   HYPE or BTC, instead of the one in config.json. An open long keeps its market
  --speed 5000   let pretend fees come in faster (run only, 1 to 10000)
  --user demo    which user of config.json      --port 4317      --no-page      --seconds 60 (stop after)
`;
const HERE = fileURLToPath(new URL(".", import.meta.url));

export function readArgs(argv) {
  const o = { words: [] }, flags = ["testnet", "dry", "no-page"], values = ["market", "speed", "user", "port", "seconds"];
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (!a.startsWith("--")) { o.words.push(a); continue; }
    const k = a.slice(2);
    if (flags.includes(k)) o[k] = true;
    else if (values.includes(k) && argv[i + 1] && !argv[i + 1].startsWith("--")) o[k] = argv[++i];
    else throw new Error(`Unknown or incomplete option ${a}. See: node cli.js help`);
  }
  if (o.dry && o.testnet) throw new Error("Choose --dry or --testnet, not both.");
  for (const k of ["speed", "port", "seconds"]) if (o[k] !== undefined && !/^[1-9]\d{0,5}$/.test(o[k])) throw new Error(`--${k} must be a whole number`);
  if (o.market && !MARKETS.includes(o.market)) throw new Error(`--market must be ${MARKETS.join(" or ")}`);
  return o;
}

function lines(s, paused) {
  const p = s.view?.page; if (!p) return "Nothing yet. Start it with: node cli.js run";
  return [
    `PLAY MONEY, Hyperliquid testnet${p.mode === "dry" ? " (dry run: pretend fills at live testnet prices)" : ""}`,
    `Pretend fees     ${p.fees} collected, ${p.spent} used, ${p.unspent} left`,
    `Next order       ${p.need ? `${p.progress}% of about ${p.need}` : "no price yet"}`,
    `Long             ${p.size} ${p.market}, 1x${p.entry ? `, average entry ${p.entry}` : ""}, price now ${p.mark ?? "-"}`,
    `Worth            ${p.value ?? "-"} (limit ${p.limit})`,
    `Profit or loss   ${p.profit ?? "-"} open, ${p.closedResult} from closed longs`,
    `Costs            ${p.tradingFees} trading fees and ${p.funding} funding, both counted above`,
    `State            ${p.halted ? "STOPPED" : p.closing ? "closing" : paused ? "paused" : "running when started"}. ${p.note}${p.problem ? ` Problem: ${p.problem}` : ""}`,
    `As of            ${new Date(s.view.time).toISOString()}`,
  ].join("\n");
}

function loadKey(path) {
  if (!existsSync(path)) throw new Error("No agent key yet. Run: node cli.js new-agent");
  if (statSync(path).mode & 0o077) throw new Error("Other people on this computer can read the agent key. Run: chmod 600 on it.");
  return accountOf(readFileSync(path, "utf8").trim());
}

export async function main(argv, { dir = join(HERE, "data"), out = console.log } = {}) {
  const o = readArgs(argv), [cmd = "help", arg] = o.words;
  if (cmd === "help") return out(HELP);
  if (!["run", "status", "add-fees", "pause", "resume", "close", "new-agent"].includes(cmd) || o.words.length > (cmd === "add-fees" ? 2 : 1)) throw new Error(`Unknown command. See: node cli.js help`);
  const raw = JSON.parse(readFileSync(join(HERE, "config.json"), "utf8"));
  const mode = o.testnet ? "testnet" : "dry";
  const plain = readConfig(raw), url = testnetOnly(plain.exchange), user = o.user ? plain.users.find((u) => u.id === o.user) : plain.users[0];
  if (!user) throw new Error("No such user in config.json.");
  const store = new Store(dir, `${mode}-${user.id}`), had = store.load(), open = had && (had.size || had.pending || had.closing) ? had.market : null;
  const cfg = readConfig({ ...raw, market: o.market ?? open ?? raw.market }), keyFile = join(dir, `${user.id}.agent.key`);

  if (cmd === "new-agent") {
    if (existsSync(keyFile)) throw new Error("There is an agent key already. It is kept.");
    const key = generatePrivateKey(); writeSafely(keyFile, `${key}\n`);
    return out(`Made a new agent key for testnet. It stays on this computer.\nIts address, to approve on https://app.hyperliquid-testnet.xyz/API :\n${accountOf(key).address}`);
  }
  if (cmd === "status") { const s = store.load(); return out(s ? lines(s, store.paused) : "Nothing yet. Start it with: node cli.js run"); }
  if (cmd === "pause") { store.pause(); return out("Paused. Nothing more is bought. An order already sent can still be filled."); }

  let logged = "";
  const log = (t) => { logged = t; out(`${new Date().toISOString().slice(11, 19)}  ${t}`); };
  const make = (trades) => {
    const client = mode === "testnet" ? new Client({ url, account: trades ? loadKey(keyFile) : null }) : new PaperClient(new Client({ url }), new PaperAccount({ file: join(dir, `${mode}-${user.id}.exchange.json`) }));
    return new Engine({ store, client, cfg, user, mode, speed: BigInt(o.speed ?? 1), log });
  };
  if (cmd === "add-fees") { if (!arg) throw new Error("How much? For example: node cli.js add-fees 12"); const s = await make(false).addFees(arg); return out(s.note); }
  if (cmd === "resume") { await make(false).resume(); return out("Running again. If the bot is not started: node cli.js run"); }
  const engine = make(true);
  if (cmd === "close") {
    engine.load(); store.askClose();
    for (const end = Date.now() + 120_000; ;) { const s = await engine.tick(); if (!s.closing) return out(lines(s, true)); if (Date.now() > end) return out(`Not closed yet: ${s.note} ${s.problem ?? ""}\nThe bot goes on trying while it runs.`); await sleep(cfg.tickMs); }
  }

  engine.load();
  let over = false, wake = () => {};
  const stop = () => { over = true; wake(); };
  process.once("SIGINT", stop); process.once("SIGTERM", stop);
  const status = () => { const s = store.load(); return { page: s?.view?.page ?? null, time: s?.view?.time ?? null, paused: store.paused, closeAsked: store.closeAsked }; };
  const server = o["no-page"] ? null : await serve({ port: Number(o.port ?? 4317), status, actions: { pause: () => store.pause(), resume: async () => { await engine.resume(); wake(); }, close: () => { store.askClose(); wake(); } } });
  out(`PLAY MONEY, Hyperliquid testnet. ${mode === "dry" ? "Dry run: live testnet prices, pretend fills, no key." : "Real orders with TEST money."}${server ? `\nPage: http://127.0.0.1:${server.address().port}   Stop: Ctrl+C` : ""}`);
  const until = o.seconds ? Date.now() + Number(o.seconds) * 1000 : Infinity;
  for (let said = ""; !over && Date.now() < until;) {
    // A ledger that cannot be read or written ends the program: looking away would be worse
    const s = await engine.tick(), now = `${s.note}${s.problem ? ` (${s.problem})` : ""}`;
    if (now !== said && now !== logged) log(now);
    said = now;
    if (!over) await new Promise((ok) => { const t = setTimeout(ok, Math.min(cfg.tickMs, Math.max(0, until - Date.now()))); wake = () => { clearTimeout(t); ok(); }; });
  }
  if (server) { server.closeAllConnections(); server.close(); }
  out(`\n${lines(store.load(), store.paused)}`);
}

if (process.argv[1] === fileURLToPath(import.meta.url)) main(process.argv.slice(2)).catch((e) => { console.error(String(e?.message ?? e).replace(/0x[0-9a-fA-F]{64}/g, "[hidden]")); process.exitCode = 1; });
