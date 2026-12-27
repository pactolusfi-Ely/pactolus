// Auto long (/app#long): vault fees are added to one long on Hyperliquid, by the rules in the owner's own box (feelongs/contracts/src/LongBox.sol).
// TESTNET PREVIEW: it reads and writes only Elysium's testnet (chain 99801) and Hyperliquid's testnet, whatever the rest of the app does.
// Shown only while PACTOLUS.longPreview is on (config.js). The first part is plain maths and encoding without a page: tests/site/long.test.mjs.
(() => {
  const CHAIN = 99801, CHAIN_HEX = "0x185d9", RPC = "https://testnet-rpc.elysium.kinetiq.xyz", HL = "https://api.hyperliquid-testnet.xyz/info";
  const EXPLORER = "https://test-explorer.elysium.kinetiq.xyz", REGISTRY = "0x0000000000000000000000000000000000003335";
  const COINS = ["BTC", "ETH", "HYPE"], LEVERAGES = [1, 2, 3, 4, 5];
  const EXAMPLE = { boxes: ["0x663b3b4078e87fa20fa0ba4a00b4886f24844f29", "0x0333b762b61821500d202129b8f893770b6a4e7a"] };   // the box shown first, then an earlier one (history only)

  // ================================================================ maths: whole numbers only, the same sums as feelongs/rules.js
  // dollars in millionths, prices and sizes in hundred-millionths ("e8")
  const E8 = 100_000_000n, USD = 1_000_000n, E10 = 10_000_000_000n, MIN_AIM = 10_200_000n, FEE_BPS = 5n;
  const ten = (n) => 10n ** BigInt(n), ceilDiv = (a, b) => (a + b - 1n) / b, min = (a, b) => (a < b ? a : b), max = (a, b) => (a > b ? a : b);
  /** "12.5" -> 12500000n for 6 places; digits beyond that are cut */
  function units(text, places) {
    const m = /^(-?)(\d{1,18})(?:\.(\d{1,40}))?$/.exec(String(text));
    if (!m) throw new Error("not an amount");
    const n = BigInt(m[2] + (m[3] || "").slice(0, places).padEnd(places, "0"));
    return m[1] ? -n : n;
  }
  function wire(n, places = 8) {
    const neg = n < 0n, s = (neg ? -n : n).toString().padStart(places + 1, "0"), frac = s.slice(-places).replace(/0+$/, "");
    return `${neg ? "-" : ""}${s.slice(0, -places)}${frac ? `.${frac}` : ""}`;
  }
  const worth = (sz, px, up) => (up ? ceilDiv(sz * px, E10) : (sz * px) / E10);
  function roundPrice(px, szDecimals, up) {
    if (px <= 0n) return 0n;
    const step = min(E8, max(ten(Math.max(0, px.toString().length - 5)), ten(2 + szDecimals))), down = px - (px % step);
    return up && down !== px ? down + step : down;
  }
  function tiersOf(meta, u) {
    const table = meta.marginTables?.find(([id]) => id === u.marginTableId)?.[1]?.marginTiers ?? (u.marginTableId < 50 ? [{ lowerBound: "0", maxLeverage: u.marginTableId }] : []);
    const tiers = table.map((t) => ({ from: units(t.lowerBound, 6), max: t.maxLeverage }));
    if (!tiers.length || tiers[0].from !== 0n || tiers[0].max !== u.maxLeverage || tiers.some((t) => !Number.isInteger(t.max) || t.max < 1)) throw new Error("Hyperliquid's leverage limits look wrong.");
    return tiers;
  }
  /** one coin out of Hyperliquid's metaAndAssetCtxs. bid: the best buyer's price, 0n when unknown */
  function marketOf([meta, ctxs], coin, bid = 0n) {
    const asset = meta.universe.findIndex((x) => x.name === coin), u = meta.universe[asset], c = ctxs[asset];
    if (!u || u.isDelisted || !c || !Number.isInteger(u.szDecimals) || u.szDecimals < 0 || u.szDecimals > 5) throw new Error(`${coin} is not on Hyperliquid's testnet right now.`);
    return { coin, asset, szDecimals: u.szDecimals, tiers: tiersOf(meta, u), mark: units(c.markPx, 8), oracle: units(c.oraclePx, 8), bid };
  }
  /** the smallest order: Hyperliquid takes $10 or more */
  function smallest(m) {
    const at = max(m.bid > 0n ? min(m.mark, m.bid) : m.mark, (m.mark * 9_500n) / 10_000n), step = ten(8 - m.szDecimals);
    return ceilDiv(ceilDiv(MIN_AIM * E10, at), step) * step;
  }
  /** the price at which a long is liquidated. raw: its margin minus what it was bought for */
  function liquidationPrice(sz, raw, tiers) {
    if (sz <= 0n || raw >= 0n) return 0n;
    let cut = 0n, found = 0n;
    for (const [i, t] of tiers.entries()) {
      const max2 = BigInt(2 * t.max);
      if (i) cut += (t.from * (BigInt(2 * tiers[i - 1].max) - max2)) / (max2 * BigInt(2 * tiers[i - 1].max));
      const owed = -raw - cut; if (owed <= 0n) continue;
      const p = ceilDiv(owed * E10 * max2, sz * (max2 - 1n)), value = worth(sz, p);
      if (value >= t.from && (i + 1 === tiers.length || value < tiers[i + 1].from)) found = p;
    }
    return found;
  }
  const fallBps = (mark, liq) => (liq >= mark ? 0n : ((mark - liq) * 10_000n) / mark);
  /** where a new long bought now would be liquidated, and how far the price has to fall for it */
  function risk(m, lev) {
    const sz = smallest(m), n = worth(sz, m.mark, true), price = liquidationPrice(sz, n / BigInt(lev) - n - ceilDiv(n * FEE_BPS, 10_000n), m.tiers);
    return { price: roundPrice(price, m.szDecimals, true), fall: fallBps(m.mark, price) };
  }
  /** the box's own sum (_inDanger): how far a fresh long is from liquidation, in bps of the price. 1x has no such price there. */
  const freshBps = (lev, maxLev) => (lev <= 1 ? null : 10_000 - (10_000 * (2 * maxLev) / (2 * maxLev - 1)) * (lev - 1) / lev);
  /** take profit: the gain on the fees as a gain on the price. The box never sells under 0.2% over the average entry. */
  const gainOnPrice = (bps, lev) => Math.max(Math.floor(bps / lev), 20);
  /** what stands in a field: "12.5" or "12,5" -> 1250. null: empty or not a number */
  function percent(text) { const m = /^(\d{1,5})(?:[.,](\d{1,2}))?$/.exec(String(text).trim()); return m ? Number(m[1]) * 100 + Number((m[2] || "").padEnd(2, "0")) : null; }
  function whole(text) { const t = String(text).trim(); return /^\d{1,6}$/.test(t) ? Number(t) : null; }
  function dollarsIn(text) { const m = /^(\d{1,9})(?:[.,](\d{1,2}))?$/.exec(String(text).trim()); return m ? units(`${m[1]}${m[2] ? `.${m[2]}` : ""}`, 6) : null; }

  // ================================================================ the calls of LongBox.sol
  const w32 = (v) => BigInt(v).toString(16).padStart(64, "0");
  const READ = { owner: "0x8da5cb5b", account: "0x5dab2420", asset: "0x38d52e0f", toE8: "0x770259cb", maxLeverage: "0xae3302c2", state: "0xc19d93fb", rules: "0x52f6747a", signals: "0x7b3f9ab1", closeQuote: "0x20bcfd90" };
  // what the owner can send from this page: selector and the largest value of each argument's type
  const U16 = 2n ** 16n, U32 = 2n ** 32n, U64 = 2n ** 64n, U160 = 2n ** 160n, U256 = 2n ** 256n;
  const WRITE = {
    setLeverage: ["0xdfeb1150", U32], close: ["0xb15c6c45", U64, U64], setTakeProfit: ["0x3e52816e", U32, U16], setBrake: ["0xc44b5bb5", U16, U256],
    setAverage: ["0x7a031d0a", U32], setDip: ["0x3ede785d", U16, U16], setTrend: ["0x2ab88a75", U16, U32], pause: ["0x8456cb59"], resume: ["0x046f7da2"], ask: ["0x4a896384"], setBot: ["0x6b5caec4", U160],
  };
  function encode(name, args = []) {
    const [sel, ...top] = (Object.hasOwn(WRITE, name) && WRITE[name]) || [];
    if (!sel || top.length !== args.length) throw new Error(`no such call: ${name}`);
    return sel + args.map((a, i) => { const v = BigInt(a); if (v < 0n || v >= top[i]) throw new Error("a number is out of range"); return w32(v); }).join("");
  }
  /** `setLeverage` reads the position from HyperCore. Elysium wants such a read declared in the transaction's access list (EIP-2930), the way
   *  feelongs/elysium.js does it. Without it the transaction fails, although a plain eth_call works: only eth_estimateGas shows the difference. */
  function positionRead(account, asset) {
    const input = w32(account) + w32(asset), key = (head, data) => `0x${(head + data).padEnd(64, "0")}`;
    return [{ address: "0x0000000000000000000000000000000000000e16", storageKeys: [key("0000130040", input.slice(0, 54)), key("0001", input.slice(54, 114)), key("0002", input.slice(114))] }];
  }
  /** did the access list survive the wallet? compares what the chain has with what was asked for */
  const keptList = (tx, list) => list.every((want) => (tx?.accessList || []).some((l) => l.address?.toLowerCase() === want.address && want.storageKeys.every((k) => (l.storageKeys || []).some((x) => x.toLowerCase() === k))));

  const words = (hex) => (String(hex || "0x").slice(2).match(/.{64}/g) || []).map((x) => BigInt("0x" + x));
  const addr = (v) => "0x" + v.toString(16).padStart(40, "0");
  const need = (hex, n) => { const w = words(hex); if (w.length < n) throw new Error("not an answer"); return w; };
  function readState(hex) { const w = need(hex, 7); return { bot: addr(w[0]), leverage: Number(w[1]), paused: w[2] !== 0n, allowance: w[3], buys: Number(w[4]), closes: Number(w[5]), lastDeadline: Number(w[6]) }; }
  function readRules(hex) { const w = need(hex, 5); return { target: Number(w[0]), part: Number(w[1]), brake: Number(w[2]), margin: w[3], sells: Number(w[4]) }; }
  function readSignals(hex) { const w = need(hex, 10); return { hours: Number(w[0]), average: w[1], at: Number(w[2]), ready: w[3] !== 0n, dip: Number(w[4]), hold: Number(w[5]), waiting: w[6], trend: Number(w[7]), rest: Number(w[8]), soldAt: Number(w[9]) * 1000 }; }

  // many reads in one question (Multicall3), because the public node only takes a few questions at a time
  const MULTICALL = "0xca11bde05977b3631167028862be2a173976ca11";
  function encodeMany(calls) {
    let at = 32 * calls.length, head = "", tail = "";
    for (const { to, data } of calls) {
      const d = data.slice(2), t = w32(to) + w32(1) + w32(96) + w32(d.length / 2) + d.padEnd(Math.ceil(d.length / 64) * 64, "0");
      head += w32(at); tail += t; at += t.length / 2;
    }
    return "0x82ad56cb" + w32(32) + w32(calls.length) + head + tail;
  }
  /** -> [{ ok, data }]. A read that failed keeps what the contract said */
  function decodeMany(hex, n) {
    const h = String(hex).slice(2), W = (o) => { const x = h.slice(o * 2, o * 2 + 64); if (x.length !== 64) throw new Error("not an answer"); return Number(BigInt("0x" + x)); }, base = W(0);
    if (W(base) !== n) throw new Error("not an answer");
    return Array.from({ length: n }, (_, i) => { const t = base + 32 + W(base + 32 + 32 * i), b = t + W(t + 32), len = W(b); return { ok: W(t) !== 0, data: "0x" + h.slice((b + 32) * 2, (b + 32 + len) * 2) }; });
  }

  // why the box said no
  const NO = { "0x30cd7471": "Only the box's owner can do that.", "0x10dfc033": "This is the wrong network.", "0xbaf13b3f": "Hyperliquid's numbers on Elysium are old right now. Try again in a minute.", "0x1309a563": "The box is paused." };
  const SAID = {
    "a position is open": "The leverage can only be changed while no long is open.",
    "HyperCore cannot be read": "Elysium could not read Hyperliquid's numbers. Try again in a minute.",
    "the last order is still on its way": "The last order is still on its way. Try again in half a minute.",
    "a rule needs the average": "This rule needs the average price. Switch the average on first, and switch it off last.",
    "dip and trend want the opposite": "Buy the dip and Follow the trend cannot be on together.",
  };
  function refusal(data) {
    const h = String(data || "").toLowerCase();
    if (NO[h.slice(0, 10)]) return NO[h.slice(0, 10)];
    if (!h.startsWith("0xc240271f")) return null;
    const len = Number(BigInt("0x" + (h.slice(74, 138) || "0"))), text = (h.slice(138, 138 + Math.min(len, 200) * 2).match(/../g) || []).map((x) => String.fromCharCode(parseInt(x, 16))).join("");
    return Object.hasOwn(SAID, text) ? SAID[text] : `The box refused: ${text}.`;
  }

  // ================================================================ history: the box's orders, and what Hyperliquid says became of them
  const TOPIC = { Bought: "0xa493a3117ef25878c164cc0f1a4e3a75c797c83179bcd9294e7a78802806ec0c", Closing: "0xf133794e68f1d7f7b7ecb523cc392ab8944d3af0d54ed71ef3ad7d8deda68cc5", Sold: "0x66fdc5d1f8c04b94a57def5d38dacb0a83714f1d1babcf11a2297a7291a230a7",
    SoldOld: "0x533a2917ff611826ad0d180a7ea541605af4aee59603de96eb576a0a32f8838f" };      // boxes from before the trend rule: brake or not, the same two numbers
  const cents = (t) => { try { return units(t, 6); } catch { return 0n; } };
  /** newest first. An order without a fill was sent and bought or sold nothing. */
  function historyOf(logs, fills, coin, now) {
    const byId = new Map(), rows = [], used = new Set();
    for (const f of fills) if (f.coin === coin && f.cloid) byId.set(f.cloid.toLowerCase(), [...(byId.get(f.cloid.toLowerCase()) || []), f]);
    const sum = (list) => {
      const size = list.reduce((n, f) => n + units(f.sz, 8), 0n), dollars = list.reduce((n, f) => n + worth(units(f.sz, 8), units(f.px, 8)), 0n);
      return { size, dollars, price: size ? (dollars * E10) / size : 0n, fee: list.reduce((n, f) => n + cents(f.fee), 0n), result: list.reduce((n, f) => n + cents(f.closedPnl), 0n) };
    };
    for (const l of logs) {
      const buy = l.topics[0] === TOPIC.Bought, sold = l.topics[0] === TOPIC.Sold || l.topics[0] === TOPIC.SoldOld, w = words(l.data);
      if (!Object.values(TOPIC).includes(l.topics[0]) || w.length < (sold ? 6 : 5)) continue;
      const [cloid, size, , deadline] = sold ? w.slice(1) : w, id = "0x" + cloid.toString(16).padStart(32, "0"), list = byId.get(id) || [];
      list.forEach((f) => used.add(f));
      const kind = buy ? "Buy" : !sold ? "Close" : ["Take profit", "Safety brake", "Trend sale"][Number(w[0])] || "Sale", time = list[0]?.time ?? Number(BigInt(l.blockTimestamp || 0)) * 1000;
      rows.push({ kind, buy, time, tx: l.transactionHash, box: String(l.address).toLowerCase(), asked: size, state: list.length ? "filled" : now > Number(deadline) + 60_000 ? "nothing" : "wait", ...sum(list) });
    }
    // not from these boxes: a liquidation, or an order somebody made by hand on the same account
    const other = new Map();
    for (const f of fills) if (f.coin === coin && !used.has(f)) other.set(f.oid, [...(other.get(f.oid) || []), f]);
    for (const list of other.values()) rows.push({ kind: list[0].liquidation ? "Liquidation" : list[0].side === "B" ? "Other buy" : "Other sale", buy: list[0].side === "B", time: list[0].time, tx: null, box: null, state: "filled", ...sum(list) });
    return rows.sort((a, b) => b.time - a.time);
  }

  window.LONG = { CHAIN, COINS, READ, WRITE, TOPIC, units, wire, worth, roundPrice, marketOf, smallest, liquidationPrice, fallBps, risk, freshBps, gainOnPrice, percent, whole, dollarsIn, encode, encodeMany, decodeMany, positionRead, keptList, readState, readRules, readSignals, refusal, historyOf };

  // ================================================================ the page
  const C = window.PACTOLUS;
  if (C?.longPreview !== true || !document.getElementById("appSide")) return;
  const E = window.ETH, UI = window.UI, esc = window.PM.esc, $ = (s, el = document) => el.querySelector(s);

  // menu entry, styles and the view itself exist only while the preview is on
  document.head.append(Object.assign(document.createElement("link"), { rel: "stylesheet", href: "css/long.css?v=3" }));
  $('#appSide [data-cat="orders"]').insertAdjacentHTML("afterend", `<a href="#long" class="side-cat" data-cat="long"><span class="side-ic">↗</span>Auto long</a>`);
  $("#viewOrders").insertAdjacentHTML("beforebegin", `<section id="viewLong" class="app-long" aria-label="Auto long">
    <div class="app-head"><div><p class="eyebrow">Trade</p><h1>Auto long</h1>
      <p class="app-desc">Your Vault fees are carried to Hyperliquid and added to one long, a little each time enough has come together. A long can lose money, up to all the fees in it.</p></div></div>
    <p class="lg-label"><span class="not-live">Testnet preview, test money, not audited</span></p>
    <div id="lgWho"></div>
    <section class="lg-sec" id="lgNewSec" aria-labelledby="lgH0" hidden><h2 id="lgH0"></h2><div id="lgNew"></div></section>
    <section class="lg-sec" id="lgLongSec" aria-labelledby="lgH1"><h2 id="lgH1">Your long</h2><div id="lgLong"></div></section>
    <section class="lg-sec" id="lgSetSec" aria-labelledby="lgH2"><h2 id="lgH2">Set it up</h2><div id="lgSet"></div></section>
    <section class="lg-sec" id="lgRulesSec" aria-labelledby="lgH3"><h2 id="lgH3">Rules</h2><div id="lgRules"></div></section>
    <section class="lg-sec" id="lgWinSec" aria-labelledby="lgH6" hidden><h2 id="lgH6">Compound my wins</h2><div id="lgWin"></div></section>
    <section class="lg-sec" id="lgStopSec" aria-labelledby="lgH4"><h2 id="lgH4">Pause or close</h2><div id="lgStop"></div></section>
    <section class="lg-sec" id="lgPastSec" aria-labelledby="lgH5"><h2 id="lgH5">History</h2><div id="lgPast"></div></section>
  </section>`);

  // ---------------------------------------------------------------- asking the two testnets
  async function post(url, body, type) {
    let r;
    try { r = await fetch(url, { method: "POST", headers: { "content-type": type }, body: JSON.stringify(body), credentials: "omit", referrerPolicy: "no-referrer", redirect: "error", signal: AbortSignal.timeout(12_000) }); }
    catch { throw Object.assign(new Error("No answer."), { offline: url }); }
    if (!r.ok) throw Object.assign(new Error(`It answered ${r.status}.`), { offline: url, status: r.status });
    try { return await r.json(); } catch { throw Object.assign(new Error("Not an answer."), { offline: url }); }
  }
  const bad = (e) => Object.assign(new Error(e.message || "refused"), { data: typeof e.data === "string" ? e.data : e.data?.data, answered: true });
  // The only two networks this page ever writes to. HyperEVM's public node takes few questions and then none for a while, so it is asked rarely.
  // HyperEVM's testnet only for a home account (js/longwin.js)
  const HYPER = { id: 998, hex: "0x3e6", name: "HyperEVM's testnet", rpc: "https://rpc.hyperliquid-testnet.xyz/evm", type: "application/json", tries: 1, pause: 3000, add: { chainName: "HyperEVM Testnet" } };
  const ELYSIUM = { id: CHAIN, hex: CHAIN_HEX, name: "Elysium's testnet", rpc: RPC, type: "text/plain", tries: 5, pause: 600, add: { chainName: "Elysium Testnet", blockExplorerUrls: [EXPLORER] } };
  /** one question to a network. Only questions come here, never a transaction: asked too often means wait a little and ask again */
  async function ask(method, params, net = ELYSIUM) {
    for (let i = 0; ; i++) {
      let a, slow = false;
      try { a = await post(net.rpc, { jsonrpc: "2.0", id: 1, method, params }, net.type); } catch (e) { if (e.status !== 429) throw e; slow = true; }
      if (a?.error && /rate limit|too many/i.test(a.error.message || "")) slow = true;
      if (slow && i < net.tries) { await new Promise((r) => setTimeout(r, net.pause * 2 ** i + Math.random() * 300)); continue; }
      if (slow) throw Object.assign(new Error("Asked too often."), { offline: net.rpc });
      if (a?.error) throw bad(a.error);
      if (!a || !("result" in a)) throw Object.assign(new Error("Not an answer."), { offline: net.rpc });
      return a.result;
    }
  }
  const info = (body) => post(HL, body, "application/json");
  const isAddr = (a) => /^0x[0-9a-fA-F]{40}$/.test(a || "");

  /** everything about some boxes. One that is no LongBox comes back as null. `old`: made before the average, the dip and the trend rule. */
  async function readBoxes(list) {
    const names = ["owner", "account", "asset", "toE8", "maxLeverage", "state", "rules", "signals"], n = names.length;
    if (!list.length) return [];
    const got = decodeMany(await ask("eth_call", [{ to: MULTICALL, data: encodeMany(list.flatMap((to) => names.map((k) => ({ to, data: READ[k] })))) }, "latest"]), n * list.length);
    return list.map((address, i) => {
      const one = got.slice(i * n, i * n + n), [owner, account, asset, toE8, maxLev, state, rules, signals] = one.map((x) => x.data);
      if (!one.slice(0, 7).every((x) => x.ok)) return null;
      try {
        // no such function: nothing comes back. Old numbers on Elysium: the box says so (NotLive)
        const ok = one[7].ok, old = !ok && signals === "0x";
        return { address: address.toLowerCase(), owner: addr(need(owner, 1)[0]), account: addr(need(account, 1)[0]), asset: Number(need(asset, 1)[0]), toE8: need(toE8, 1)[0], maxLeverage: Number(need(maxLev, 1)[0]),
          ...readState(state), rules: readRules(rules), signals: ok ? readSignals(signals) : null, old };
      } catch { return null; }
    });
  }
  /** the boxes that belong to this wallet, by Elysium's registry of who may trade for which account */
  let found = { me: null, at: 0, list: [], left: 0 };
  // Anybody can make a box that names you as its owner and themselves as its bot. So a box counts as yours only if your own wallet created it.
  const made = new Map(), creator = new Map();           // box -> the transaction that made it, box -> who sent that
  async function creatorOf(box) {
    if (!creator.has(box) && made.has(box)) { const t = await ask("eth_getTransactionByHash", [made.get(box)]); if (t?.from) creator.set(box, t.to ? "" : t.from.toLowerCase()); }
    return creator.get(box) ?? "";
  }
  async function findBoxes(me) {
    if (found.me === me && Date.now() - found.at < 300_000) return found.list;
    const logs = await ask("eth_getLogs", [{ address: REGISTRY, fromBlock: "0x0", toBlock: "latest", topics: ["0xd4c6167d67bc4927834b4c709fffe7e13de75b2fe4a71a9be83d27e918f12fd4"] }]);
    for (const l of logs) { const a = "0x" + String(l.topics[1]).slice(26).toLowerCase(); if (!made.has(a)) made.set(a, l.transactionHash); }
    // every contract that is linked to an account; the newest 300 are asked who owns them. The account can be the wallet itself or its home account
    const all = [...new Set(logs.map((l) => "0x" + String(l.topics[1]).slice(26).toLowerCase()))].filter(isAddr).slice(-300);
    const owners = all.length ? decodeMany(await ask("eth_call", [{ to: MULTICALL, data: encodeMany(all.map((to) => ({ to, data: READ.owner }))) }, "latest"]), all.length) : [];
    const named = all.filter((_, i) => owners[i].ok && words(owners[i].data)[0] === BigInt(me)).slice(-20), mine = [];
    for (let i = 0; i < named.length; i += 4) { const who = await Promise.all(named.slice(i, i + 4).map(creatorOf)); mine.push(...named.slice(i, i + 4).filter((_, k) => who[k] === me)); }
    found = { me, at: mine.length ? Date.now() : 0, list: mine.reverse(), left: named.length - mine.length };
    return found.list;
  }

  // ---------------------------------------------------------------- what is shown
  const NOTE = "pactolus.longbox", saved = { get: () => { try { return JSON.parse(localStorage.getItem(NOTE)) || {}; } catch { return {}; } }, set: (v) => { try { localStorage.setItem(NOTE, JSON.stringify(v)); } catch {} } };
  const S = { tab: null, pick: {}, coin: null, lev: null, busy: false, gen: 0, note: "", key: {} };
  let New = null, Win = null;       // js/longnew.js and js/longwin.js, once they are there
  let D = null;                     // the last complete look: { tab, me, box, boxes, m, pos, free, rows, at }
  const active = () => decodeURIComponent(location.hash.slice(1)) === "long";
  const tab = () => (E.W.address ? S.tab || "mine" : "example");

  async function look() {
    const me = E.W.address, which = tab(); let boxes, list;
    if (which === "example") list = EXAMPLE.boxes;
    else {
      const own = saved.get()[me];
      list = [...new Set([...(isAddr(own) ? [own.toLowerCase()] : []), ...await findBoxes(me)])];
    }
    boxes = (await readBoxes(list)).filter(Boolean);
    if (which === "mine") boxes = boxes.filter((b) => b.owner === me);
    const ctx = await info({ type: "metaAndAssetCtxs" }), coinOf = (b) => ctx[0]?.universe?.[b.asset]?.name;
    boxes = boxes.filter((b) => COINS.includes(coinOf(b)) && b.toE8 === ten(2 + ctx[0].universe[b.asset].szDecimals)).map((b) => ({ ...b, coin: coinOf(b) }));
    // the one in use first: the latest order counts, then the newest box. An older kind of box only for its history
    const usable = boxes.filter((b) => !b.old).sort((a, b) => b.lastDeadline - a.lastDeadline), first = usable[0] || boxes[0] || null;
    const coin = S.coin || (which === "mine" && New?.coinOf(me)) || first?.coin || null, box = coin ? usable.find((b) => b.address === S.pick[coin]) || usable.find((b) => b.coin === coin) || boxes.find((b) => b.coin === coin) || null : null;
    const bid = coin ? (await info({ type: "l2Book", coin }))?.levels?.[0]?.[0]?.px : null, m = coin ? marketOf(ctx, coin, bid ? units(bid, 8) : 0n) : null;
    const d = { tab: which, me, boxes, usable, box, coin, m, pos: null, free: null, rows: [], at: Date.now() };
    if (box) {
      const same = boxes.filter((b) => b.coin === coin && b.account === box.account);
      const [acct, fills, logs] = await Promise.all([info({ type: "clearinghouseState", user: box.account }), info({ type: "userFills", user: box.account }),
        ask("eth_getLogs", [{ address: same.map((b) => b.address), fromBlock: "0x0", toBlock: "latest", topics: [Object.values(TOPIC)] }])]);
      if (!Array.isArray(acct?.assetPositions) || !Array.isArray(fills) || !Array.isArray(logs)) throw Object.assign(new Error("Not an answer."), { offline: HL });
      d.pos = positionOf(acct, coin); d.free = units(acct.withdrawable ?? "0", 6); d.rows = historyOf(logs, fills, coin, Date.now());
    }
    if (which === "mine" && New) d.setup = await New.look(d, ctx);
    if (box && Win) d.win = await Win.look(box);
    return d;
  }
  function positionOf(acct, coin) {
    const p = acct.assetPositions.find((x) => x.position?.coin === coin)?.position; if (!p) return null;
    const size = units(p.szi, 8); if (!size) return null;
    const value = units(p.positionValue, 6), gain = units(p.unrealizedPnl, 6), isolated = p.leverage?.type === "isolated";
    const mark = (value * E10) / (size < 0n ? -size : size), liq = p.liquidationPx ? units(p.liquidationPx, 8) : 0n;
    // the margin put in: what the long is worth, minus the gain, minus what is borrowed
    return { size, value, gain, mark, liq, entry: units(p.entryPx, 8), leverage: p.leverage?.value, isolated, fees: isolated ? value - gain + units(p.leverage.rawUsd, 6) : units(p.marginUsed, 6) - gain };
  }

  /** look again and draw. The view keeps what it had when something does not answer. */
  let running = null, again = false;
  function refresh() {
    if (!active()) return Promise.resolve();
    if (running) { again = true; return running; }
    const gen = ++S.gen;
    if (!D) draw();
    running = look().then((d) => { if (d.tab === tab() && d.me === E.W.address && (!S.coin || S.coin === d.coin)) { D = d; S.note = ""; S.key.failed = false; } else again = true; }, (e) => {
      S.key.failed = true;
      S.note = e.offline === HL ? "Hyperliquid's testnet does not answer right now." : e.offline || e.answered ? "Elysium's testnet does not answer right now." : e.message;
      if (!e.offline && !e.answered) console.warn("Auto long:", e);
    }).finally(() => { running = null; if (gen === S.gen) draw(); if (again) { again = false; return refresh(); } });
    return running;
  }
  const reset = () => { D = null; S.coin = S.lev = null; S.note = ""; S.key = { broken: S.key.broken }; };

  // ---------------------------------------------------------------- numbers for people
  const group = (s) => { const [i, f] = s.split("."); return i.replace(/\B(?=(\d{3})+(?!\d))/g, ",") + (f ? `.${f}` : ""); };
  /** dollars from millionths: two decimals, cut and not rounded; under a cent four */
  function money(n, sign) {
    const a = n < 0n ? -n : n, s = a > 0n && a < 10_000n ? `0.${(a / 100n).toString().padStart(4, "0")}` : `${a / USD}.${((a % USD) / 10_000n).toString().padStart(2, "0")}`;
    return `${n < 0n ? "−" : sign && n > 0n ? "+" : ""}$${group(s)}`;
  }
  const price = (px, m, up) => "$" + group(wire(roundPrice(px, m.szDecimals, up)));
  const exact = (px) => "$" + group(wire(px));
  const pct = (bps, places = 2) => `${+(Number(bps) / 100).toFixed(places)}%`;
  const when = (t) => new Date(t).toLocaleString("en-GB", { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" });
  const ago = (t) => { const s = Math.max(0, Math.round((Date.now() - t) / 1000)); return s < 90 ? "about a minute ago" : s < 5400 ? `${Math.round(s / 60)} min ago` : s < 172_800 ? `${Math.round(s / 3600)} h ago` : `${Math.round(s / 86_400)} days ago`; };
  const short = (a) => `${a.slice(0, 6)}…${a.slice(-4)}`;
  const txLink = (h, text) => (/^0x[0-9a-f]{64}$/i.test(h) ? `<a href="${EXPLORER}/tx/${h}" target="_blank" rel="noopener">${text}</a>` : "");
  const boxLink = (a) => (isAddr(a) ? `<a href="${EXPLORER}/address/${a}" target="_blank" rel="noopener">${short(a)}</a>` : "");
  const row = (dt, dd, small, cls) => `<div${cls ? ` class="${cls}"` : ""}><dt>${dt}</dt><dd>${dd}</dd>${small ? `<small>${small}</small>` : ""}</div>`;

  // ---------------------------------------------------------------- drawing
  const mayWrite = () => !!D?.box && D.tab === "mine" && !D.box.old && D.box.owner === E.W.address;
  const whyNot = () => (!D ? "" : D.tab === "example" ? "This is an example. Only its owner can change it." : !D.box ? "You need your own box first." : D.box.old ? "This is an older kind of box. Its rules cannot be changed here." : "");
  function put(el, html) { if (el.drawn !== html) { el.innerHTML = html; el.drawn = html; return true; } return false; }

  function draw() {
    $("#lgSet").classList.toggle("lg-wait", !!(D && S.coin && S.coin !== D.coin && running));
    drawWho(); drawLong();
    const none = D && !D.box && D.tab === "mine";
    if (New) New.draw(D); else if (S.key.broken && none) { $("#lgNewSec").hidden = false; put($("#lgNew"), `<div class="app-empty">A part of this page did not load. Load the page again.</div>`); }
    $("#lgLongSec").hidden = !!none;
    for (const id of ["lgRulesSec", "lgStopSec", "lgPastSec"]) $("#" + id).hidden = !D?.box;
    $("#lgWinSec").hidden = !D?.box || !Win;
    $("#lgSetSec").hidden = !D || !!none;
    if (!D || none) return;
    drawSetup(); if (D.box) { drawRules(); Win?.draw(D); drawStop(); drawPast(); }
  }

  function drawWho() {
    const t = tab(), wallet = E.W.address, b = D?.box;
    let html = wallet ? `<div class="ro-tabs lg-tabs" role="group" aria-label="What to show"><button type="button" data-tab="mine"${t === "mine" ? ' class="on" aria-pressed="true"' : ' aria-pressed="false"'}>My long</button><button type="button" data-tab="example"${t === "example" ? ' class="on" aria-pressed="true"' : ' aria-pressed="false"'}>Example</button></div>` : "";
    if (t === "example") html += `<p class="wait-line"><b>Example from our test.</b> Real numbers from the testnet, bought with test money. ${wallet ? "" : `Connect a wallet to see your own or to create one. <button type="button" class="btn sm" data-ui="wallets">Connect wallet</button>`}</p>`;
    if (S.note) html += `<p class="wait-line lg-off" role="status"><b>${esc(S.note)}</b> ${D ? `You see the numbers from ${new Date(D.at).toLocaleTimeString("en-GB")}.` : "Nothing can be shown until it does."} <button type="button" class="btn sm" data-act="retry">Try again</button></p>`;
    if (b) {
      const more = D.usable.filter((x) => x.coin === b.coin);
      html += `<p class="lg-fine">Box ${boxLink(b.address)} on Elysium's testnet, trading on the Hyperliquid account <span class="lg-mono">${short(b.account)}</span>. Read at ${new Date(D.at).toLocaleTimeString("en-GB")}.</p>`;
      if (D.tab === "mine" && more.length > 1) html += `<label class="lg-which">You have ${more.length} boxes for ${esc(b.coin)}. Show <select data-act="which">${more.map((x) => `<option value="${x.address}"${x === b ? " selected" : ""}>${short(x.address)}${x.lastDeadline ? `, last order ${when(x.lastDeadline)}` : ", no order yet"}</option>`).join("")}</select></label>`;
    }
    put($("#lgWho"), html);
  }

  function drawLong() {
    const el = $("#lgLong");
    if (!D) return put(el, S.note ? `<div class="app-empty">No connection. ${esc(S.note)}</div>` : `<p class="muted">Reading the testnet…</p>`);
    const { box: b, pos: p, m, free } = D;
    if (!b) return put(el, `<div class="app-empty">${D.coin ? `There is no box for ${esc(D.coin)} here yet, so there is no ${esc(D.coin)} long. Each coin needs its own box.` : "This wallet has no box yet, so there is no long to show."}</div>`);
    const g = b.signals, each = `$${+(10 / b.leverage).toFixed(2)}`;
    const wait = row("Fees waiting", money(free), g?.dip ? `${g.hold === 10_000 ? "All of it" : money(min(g.waiting, free))} waits for a lower price` : `Free on the account. The next buy needs a $10 order, so about ${each} at ${b.leverage}x`);
    const seen = g?.at ? `Last sign of life: ${ago(g.at)}` : b.lastDeadline ? `Last order: ${when(b.lastDeadline - 15_000)}` : "No order yet";
    const bot = row("Bot", b.paused ? "Paused" : "Not paused", b.paused ? "It buys and sells nothing, and the rules stand still too" : seen, b.paused ? "lg-warn" : "");
    if (!p) return put(el, `<p class="wait-line">No ${esc(b.coin)} long is open right now.</p><dl class="lg-tiles">${row("Coin", esc(b.coin), `Price now ${price(m.mark, m)}`)}${row("Leverage", `${b.leverage}x`, "Set in the box")}${wait}${bot}</dl>`);
    if (p.size < 0n) return put(el, `<p class="wait-line">This account holds a short in ${esc(b.coin)}. The box never opens one and buys nothing while it is there.</p><dl class="lg-tiles">${wait}${bot}</dl>`);
    const fall = p.liq > 0n ? fallBps(p.mark, p.liq) : null, gainPct = p.fees > 0n ? Number((p.gain * 10_000n) / p.fees) : null;
    const levNote = p.leverage !== b.leverage || !p.isolated ? `The box says ${b.leverage}x, Hyperliquid shows ${esc(p.leverage)}x${p.isolated ? "" : ", not isolated"}` : "Set in the box";
    put(el, `<dl class="lg-tiles">
      ${row("Coin", esc(b.coin), "Long, on Hyperliquid's testnet")}
      ${row("Size", `${esc(wire(p.size))} ${esc(b.coin)}`)}
      ${row("Average entry", exact(p.entry))}
      ${row("Mark price", price(p.mark, m))}
      ${row("Value", money(p.value))}
      ${row("Gain or loss", money(p.gain, true), `${gainPct === null ? "" : `${gainPct < 0 ? "−" : gainPct > 0 ? "+" : ""}${pct(Math.abs(gainPct))} on the fees in it, `}before trading fees`, p.gain < 0n ? "lg-down" : p.gain > 0n ? "lg-up" : "")}
      ${row("Leverage", `${esc(p.leverage)}x`, levNote)}
      ${row("Liquidation price", p.liq > 0n ? price(p.liq, m, true) : "None", p.liq > 0n ? `${pct(fall, 1)} below the price now. There the exchange closes the long by force` : "Nothing is borrowed")}
      ${row("Fees in the long", money(p.fees), "The most this long can lose")}
      ${wait}${bot}
    </dl>`);
  }

  function drawSetup() {
    const el = $("#lgSet"), { box: b, m, coin, pos } = D, has = (c) => D.usable.some((x) => x.coin === c), now = b?.leverage ?? null, lev = S.lev ?? now;
    const fall = LEVERAGES.map((x) => risk(m, x)), most = Math.min(5, m.tiers[0].max);
    const chosen = lev && fall[lev - 1], why = !b ? `There is no box for ${coin} yet.` : whyNot() || (pos ? "The leverage can only be changed while no long is open." : lev === now ? `Your box is set to ${now}x.` : "");
    const html = `<div class="lg-two"><div>
      <fieldset class="ab-pick lg-coins"><legend>Coin</legend>${COINS.map((c) => `<label><input type="radio" name="lgCoin" value="${c}"${c === coin ? " checked" : ""}><span><b>${c}</b><small>${has(c) ? "Has a box" : "No box yet"}</small></span></label>`).join("")}</fieldset>
      <p class="lg-fine">${D.tab === "mine" ? "Each coin needs its own box. Pick one without a box to create it." : "Only a coin with its own box can be used. You can still look at the numbers of the others."}</p>
      ${b ? `<p class="lg-fine">The bot may still send ${money(b.allowance)} of orders in all. That counts the size of the orders, not the fees.</p>` : ""}</div>
      <div><fieldset class="ab-pick lg-levs"><legend>Leverage. You choose it, and a new box starts at 1x</legend>${LEVERAGES.map((x) => `<label><input type="radio" name="lgLev" value="${x}"${x === lev ? " checked" : ""}${x > most ? " disabled" : ""}><span><b>${x}x</b><small>${pct(fall[x - 1].fall, 1)} fall</small></span></label>`).join("")}</fieldset>
      <p class="lg-risk" aria-live="polite">${chosen ? `<b>${lev}x:</b> if ${coin} falls about ${pct(chosen.fall, 1)}, from ${price(m.mark, m)} to about ${price(chosen.price, m, true)}, the exchange closes a new long by force. All fees in it can be lost.` : "Pick one to see how far the price may fall before a new long is closed by force."}</p>
      <div class="lg-act"><button type="button" class="btn gold" data-act="leverage"${why || S.busy ? " disabled" : ""}>Set ${lev ? `${lev}x` : "leverage"}</button><span class="lg-why">${esc(why)}</span></div><p class="lg-say" data-say="leverage" role="status"></p></div></div>`;
    const focus = document.activeElement?.name, say = $('[data-say="leverage"]', el)?.innerHTML;
    if (put(el, html)) { if (say) $('[data-say="leverage"]', el).innerHTML = say; if (focus === "lgCoin" || focus === "lgLev") $(`[name=${focus}]:checked`, el)?.focus({ preventScroll: true }); }
  }

  // ---- the rules. on: is it on in the box; vals: its numbers as text; read: what stands in the fields -> { args } or { why }
  const num = (bps) => (bps ? String(+(bps / 100).toFixed(2)) : "");
  const RULES = {
    take: { name: "Take profit", call: "setTakeProfit", text: "Sells part of the long once the gain you choose is reached, and never below it.",
      fields: [["Gain on the fees in the long", "%"], ["Part of the long to sell", "%"]], on: (b) => b.rules.target > 0, vals: (b) => [num(b.rules.target), num(b.rules.part)],
      read: ([a, p]) => { const t = percent(a), q = percent(p); return !t || t > 1_000_000 ? { why: "Enter the gain in percent, more than 0." } : !q || q > 10_000 ? { why: "The part to sell is more than 0 and at most 100 percent." } : { args: [t, q] }; },
      say: ([t], b) => `At ${b.leverage}x that is a price ${pct(gainOnPrice(t, b.leverage))} over the average entry. After a sale the price has to rise as much again.` },
    brake: { name: "Safety brake", call: "setBrake", warn: "This can sell at a loss. That is what it is for.", text: "Sells part of the long when it comes too close to liquidation, and moves free dollars into it.",
      fields: [["Act when this much of a new long's distance is left", "%"], ["Free dollars it may add in all", "$"]], on: (b) => b.rules.brake > 0, vals: (b) => [num(b.rules.brake), b.rules.brake ? wire(b.rules.margin / 10_000n, 2) : ""],
      read: ([a, d]) => { const t = percent(a), q = dollarsIn(d); return !t || t > 9_000 ? { why: "The distance is more than 0 and at most 90 percent." } : q === null ? { why: "Enter the dollars it may add. 0 is possible." } : { args: [t, q] }; },
      say: ([t], b) => { const f = freshBps(b.leverage, b.maxLeverage); return f === null ? "At 1x it does nothing, because nothing is borrowed." : `At ${b.leverage}x a new long starts about ${pct(f, 1)} away from liquidation, so this acts when less than ${pct(f * t / 10_000, 1)} is left.`; } },
    avg: { name: "Average price", call: "setAverage", text: "The next two rules compare the price with this average. It counts only after the bot has watched for the whole time.",
      fields: [["Hours to average over", "h"]], on: (b) => b.signals?.hours > 0, vals: (b) => [b.signals?.hours ? String(b.signals.hours) : ""],
      read: ([a]) => { const h = whole(a); return !h || h > 2_400 ? { why: "Enter whole hours, 1 to 2400." } : { args: [h] }; },
      say: () => "New hours start the average from nothing.", block: (b, on) => (!on && (b.signals?.dip || b.signals?.trend) ? "A rule below still needs it. Switch that off first." : "") },
    dip: { name: "Buy the dip", call: "setDip", text: "Keeps part of the new fees back until the price is as far under the average as you choose. That price may never come.",
      fields: [["Below the average by", "%"], ["Part of the fees that waits", "%"]], on: (b) => b.signals?.dip > 0, vals: (b) => [num(b.signals?.dip), num(b.signals?.hold)],
      read: ([a, p]) => { const t = percent(a), q = percent(p); return !t || t > 5_000 ? { why: "The distance is more than 0 and at most 50 percent." } : !q || q > 10_000 ? { why: "The part that waits is more than 0 and at most 100 percent." } : { args: [t, q] }; },
      say: ([t], b, m) => (b.signals?.ready ? `With the average now, that is a price of about ${price((b.signals.average * BigInt(10_000 - t)) / 10_000n, m)}. ` : "") + "Saving it again starts the count of waiting fees anew.",
      block: (b, on) => (!on ? "" : !b.signals?.hours ? "Switch on the average price first." : b.signals.trend ? "Not together with Follow the trend. Switch that off first." : "") },
    trend: { name: "Follow the trend", call: "setTrend", warn: "This can sell at a loss.", text: "Buys only while the price is above the average by your distance, and sells the whole long when it is as far below.",
      fields: [["Distance from the average", "%"], ["Hours without buying after a sale", "h"]], on: (b) => b.signals?.trend > 0, vals: (b) => [num(b.signals?.trend), b.signals?.trend ? String(b.signals.rest) : ""],
      read: ([a, h]) => { const t = percent(a), q = whole(h); return !t || t < 100 || t > 5_000 ? { why: "The distance is 1 to 50 percent." } : !q || q > 2_400 ? { why: "Enter whole hours, 1 to 2400." } : { args: [t, q] }; },
      say: ([t], b, m) => (b.signals?.ready ? `With the average now: buys over about ${price((b.signals.average * BigInt(10_000 + t)) / 10_000n, m)}, sells under about ${price((b.signals.average * BigInt(10_000 - t)) / 10_000n, m)}.` : ""),
      block: (b, on) => (!on ? "" : !b.signals?.hours ? "Switch on the average price first." : b.signals.dip ? "Not together with Buy the dip. Switch that off first." : "") },
  };
  const readable = (k) => k === "take" || k === "brake" || !!D.box.signals;     // the average and its rules: not in an older box, and not while the numbers are old
  function drawRules() {
    const b = D.box, key = `${b.address}|${mayWrite()}|${b.leverage}|${JSON.stringify([b.rules, b.signals && [b.signals.hours, b.signals.dip, b.signals.hold, b.signals.trend, b.signals.rest], b.old], (_, v) => (typeof v === "bigint" ? String(v) : v))}`, el = $("#lgRules");
    if (el.key !== key) {                       // only when the box changed: otherwise what somebody is typing would be lost
      el.key = key;
      el.innerHTML = `<p class="lg-intro">All rules start switched off, and all numbers are yours. We do not suggest any. No rule promises a better result than doing nothing.</p><div class="vault-grid lg-rules">${Object.entries(RULES).map(([k, r]) => {
        const on = readable(k) && r.on(b), vals = readable(k) ? r.vals(b) : r.fields.map(() => "");
        return `<article class="vault" data-rule="${k}"><div class="pair"><h3>${r.name}</h3><label class="lg-switch"><input type="checkbox" role="switch" aria-label="${r.name}"${on ? " checked" : ""}${mayWrite() && readable(k) ? "" : " disabled"}><i></i><b></b></label></div>
          <p class="sub">${r.text}${r.warn ? ` <strong>${r.warn}</strong>` : ""}</p>
          <div class="lg-fields">${r.fields.map(([label, unit], i) => `<label>${label}<span><input type="text" inputmode="decimal" autocomplete="off" maxlength="12" value="${esc(vals[i])}"${mayWrite() ? "" : " disabled"}><i>${unit}</i></span></label>`).join("")}</div>
          <p class="lg-calc"></p><div class="lg-act"><button type="button" class="btn" data-act="rule"></button><span class="lg-why"></span></div><p class="lg-say" data-say="${k}" role="status"></p></article>`;
      }).join("")}</div>`;
    }
    el.querySelectorAll("[data-rule]").forEach(ruleState);
  }
  function ruleState(card) {
    const k = card.dataset.rule, r = RULES[k], b = D.box, on = $("input[role=switch]", card).checked, was = readable(k) && r.on(b), vals = [...card.querySelectorAll(".lg-fields input")].map((i) => i.value);
    const same = on === was && (!on || vals.every((v, i) => v.trim() === r.vals(b)[i])), got = on ? r.read(vals) : { args: r.fields.map(() => 0) }, btn = $("[data-act=rule]", card);
    $(".lg-switch b", card).textContent = on ? "On" : "Off"; $(".lg-fields", card).hidden = !on;
    $(".lg-calc", card).textContent = [on && got.args ? r.say(got.args, b, D.m) : "", k === "avg" && was ? (b.signals.ready ? `Average now: ${price(b.signals.average, D.m)}.` : "The average is not ready yet: it has not been watched for the whole time.") : ""].filter(Boolean).join(" ");
    const block = !readable(k) ? (b.old ? "This older box does not have this rule." : "Cannot be read right now.") : whyNot() || (same ? "" : r.block?.(b, on)) || (!same && on && got.why) || "";
    btn.textContent = !on && was ? "Switch off in the box" : on && was ? "Save new numbers" : "Switch on in the box";
    btn.hidden = same || !mayWrite(); btn.disabled = !!block || S.busy;
    $(".lg-why", card).textContent = same && mayWrite() && readable(k) ? (was ? "On in your box." : "Off in your box.") : block;
    return { k, r, args: block ? null : got.args };
  }

  function drawStop() {
    const b = D.box, why = whyNot(), open = D.pos?.size > 0n;
    put($("#lgStop"), `<div class="vault-grid"><article class="vault"><div class="pair"><h3>${b.paused ? "Resume the bot" : "Pause the bot"}</h3><span class="badge ${b.paused ? "out" : "in"}">${b.paused ? "Paused" : "Not paused"}</span></div>
        <p class="sub">${b.paused ? "The bot may buy again and act on your rules." : "The bot stops buying, and your rules stand still too. The long stays open and can still be liquidated."}</p>
        <div class="lg-act"><button type="button" class="btn" data-act="${b.paused ? "resume" : "pause"}"${why || S.busy ? " disabled" : ""}>${b.paused ? "Resume" : "Pause"}</button><span class="lg-why">${esc(why)}</span></div><p class="lg-say" data-say="pause" role="status"></p></article>
      <article class="vault"><div class="pair"><h3>Close the long</h3></div><p class="sub">Sells all of it at today's price, at a gain or at a loss, and pauses the bot. The dollars stay on your Hyperliquid account.</p>
        <div class="lg-act"><button type="button" class="btn" data-act="close"${why || !open || S.busy ? " disabled" : ""}>Close the long…</button><span class="lg-why">${esc(why || (open ? "" : "No long is open."))}</span></div><p class="lg-say" data-say="close" role="status"></p></article></div>`);
  }

  function drawPast() {
    const c = esc(D.coin), rows = D.rows.slice(0, 50);
    put($("#lgPast"), !rows.length ? `<div class="app-empty">Nothing was bought or sold yet.</div>` : `<div class="table-wrap"><table class="pools lg-past"><thead><tr><th>When</th><th>What</th><th>Size</th><th>Price</th><th>Dollars</th><th>Result</th><th>Transaction</th></tr></thead><tbody>${rows.map((r) => {
      const f = r.state === "filled";
      return `<tr><td data-l="When">${when(r.time)}</td><td data-l="What"><b>${r.kind}</b>${r.box && r.box !== D.box.address ? `<small>earlier box</small>` : ""}</td>${f ? `<td data-l="Size">${esc(wire(r.size))} ${c}</td><td data-l="Price">${price(r.price, D.m)}</td><td data-l="Dollars">${money(r.dollars)}<small>fee ${money(r.fee)}</small></td><td data-l="Result">${r.buy ? "" : money(r.result, true)}</td>`
        : `<td colspan="4" data-l="Outcome">${r.state === "wait" ? "Sent, waiting for Hyperliquid" : `Sent, but nothing was ${r.buy ? "bought" : "sold"}`}</td>`}<td data-l="Transaction">${r.tx ? txLink(r.tx, r.tx.slice(0, 10) + "…") : "Not sent by the box"}</td></tr>`;
    }).join("")}</tbody></table></div><p class="lg-fine">Orders come from the box on Elysium, sizes and prices from Hyperliquid. The result of a sale is before trading fees and funding.${D.rows.length > 50 ? ` The latest 50 of ${D.rows.length} are shown.` : ""}</p>`);
  }

  // ---------------------------------------------------------------- sending: only to the owner's own box, only on chain 99801
  const plain = (text) => Object.assign(new Error(text), { plain: true });
  const chainOf = async (p) => { try { return Number(BigInt(await p.request({ method: "eth_chainId" }))); } catch { return NaN; } };
  async function toTestnet(p, net = ELYSIUM) {
    if (await chainOf(p) === net.id) return;
    try { await p.request({ method: "wallet_switchEthereumChain", params: [{ chainId: net.hex }] }); }
    catch (e) {
      if (e?.code !== 4902 && e?.data?.originalError?.code !== 4902) throw e;
      await p.request({ method: "wallet_addEthereumChain", params: [{ chainId: net.hex, ...net.add, rpcUrls: [net.rpc], nativeCurrency: { name: "HYPE", symbol: "HYPE", decimals: 18 } }] });
    }
    for (let i = 0; i < 8; i++) { if (await chainOf(p) === net.id) return; await new Promise((r) => setTimeout(r, 250)); }
    throw plain(`Your wallet is not on ${net.name} (chain ${net.id}). Nothing was sent.`);
  }
  const RABBY = "This wallet leaves out a part of the transaction that Elysium needs for this step (the access list). It would fail and only cost the network fee.";

  /** the wallet that signs, or words for people why it cannot */
  function signerNow() {
    const me = E.W.address, p = E.W.provider;
    if (!p || !me) throw plain("Connect a wallet first.");
    if (E.W.name === "WalletConnect") throw plain("A phone wallet over WalletConnect is connected to Elysium's main network only. Use a wallet in this browser for the testnet.");
    const still = async (net = ELYSIUM) => {          // asked right before every signature: the same account, on the right testnet
      const now = (await p.request({ method: "eth_accounts" }))?.[0]?.toLowerCase();
      if (now !== me || E.W.address !== me || E.W.provider !== p) throw plain("The account in your wallet changed. Nothing was sent. Start again.");
      if (await chainOf(p) !== net.id) throw plain(`Your wallet is not on ${net.name} (chain ${net.id}). Nothing was sent.`);
    };
    return { me, p, still };
  }
  /** a call of the owner's own box -> the transaction's hash once it went through. Throws words for people otherwise. say(text): what is happening */
  async function send(name, args, say, value = 0n) {
    const b = D?.box;
    signerNow();
    if (!mayWrite()) throw plain(whyNot() || "Only the box's owner can do that.");
    return (await transact({ to: b.address, data: encode(name, args), value, list: name === "setLeverage" ? positionRead(b.account, b.asset) : null }, say)).hash;
  }
  /** simulate, estimate, sign, wait. Without `to` it makes a contract. check(answer): looks at what the simulation gave; sent(hash): right after the wallet sent it */
  async function transact({ to, data, value = 0n, list, check, sent, net = ELYSIUM }, say) {
    if (net !== ELYSIUM && net !== HYPER) throw plain("Only the two testnets. Nothing was sent.");
    const on = (method, params) => ask(method, params, net).catch((e) => { throw e?.offline ? Object.assign(plain(`${net.name} does not answer right now. Nothing was sent.`), { offline: e.offline }) : e; });
    const { me, p, still } = signerNow();
    say("Checking…");
    // the real thing in advance: eth_call for the reason, eth_estimateGas because only that one misses an undeclared read
    if (Number(await on("eth_chainId", [])) !== net.id) throw plain(`The network did not answer as ${net.name}. Nothing was sent.`);
    const tx = { from: me, ...(to && { to }), data, value: "0x" + value.toString(16), ...(list && { accessList: list }) };
    { const made = await on("eth_call", [tx, "latest"]); check?.(made); }
    const used = BigInt(await on("eth_estimateGas", [tx])), gas = to ? (used * 3n) / 2n : (used * 6n) / 5n;
    const [has, each] = (await Promise.all([on("eth_getBalance", [me, "latest"]), on("eth_gasPrice", [])])).map(BigInt);
    if (has < gas * each + value) throw plain(`Not enough test HYPE on ${net.name}: this needs about ${wire(ceilDiv(gas * each + value, ten(12)), 6)}. Nothing was sent.`);
    say("Confirm in your wallet…");
    await toTestnet(p, net); await still(net);
    const hash = await p.request({ method: "eth_sendTransaction", params: [{ ...tx, chainId: net.hex, gas: "0x" + gas.toString(16) }] });
    if (!/^0x[0-9a-f]{64}$/i.test(hash)) throw plain("The wallet did not say what became of it. Look into the wallet before you try again.");
    sent?.(hash);
    say(`Sent. Waiting for ${net.name}… ${net === ELYSIUM ? txLink(hash, "See it") : ""}`, true);
    for (let i = 0; i < 40; i++) {
      await new Promise((r) => setTimeout(r, net === HYPER ? 4000 : i < 5 ? 1000 : 2000));
      const rc = await ask("eth_getTransactionReceipt", [hash], net).catch(() => null);
      if (!rc) continue;
      if (rc.status === "0x1") return { hash, rc };
      const got = list && await ask("eth_getTransactionByHash", [hash], net).catch(() => null);
      throw Object.assign(plain(list && got && !keptList(got, list) ? "It failed and nothing changed: your wallet left out the access list, a part that Elysium needs for this step. Use another wallet for it. MetaMask passes it on, Rabby does not." : "It failed on the network and nothing changed."), net === ELYSIUM ? { hash } : {});
    }
    throw Object.assign(plain("It is not in a block yet. Look at it before you try again."), net === ELYSIUM ? { hash } : {});
  }
  function words4(e) {
    const m = String(e?.message || e), said = refusal(e?.data);
    if (e?.plain) return m;
    if (said) return `${said} Nothing was sent.`;
    if (e?.offline) return "Elysium's testnet does not answer right now. Nothing was sent.";
    if (/insufficient funds/i.test(m)) return "Not enough test HYPE on Elysium's testnet for the network fee. Nothing was sent.";
    if (e?.code === 4001 || /user rejected|denied/i.test(m)) return "Cancelled in the wallet.";
    return UI.friendly(e);
  }
  const saying = (k) => (text, html) => document.querySelectorAll(`[data-say="${k}"]`).forEach((el) => { if (html) el.innerHTML = text; else el.textContent = text; });
  /** one at a time; what became of it is said in the place `k`. job(say) -> a transaction's hash, or nothing */
  async function run(k, job, done) {
    if (S.busy) return;
    S.busy = true; draw();
    const say = saying(k); let end = null;
    try { const hash = await job(say); end = [`<span class="lg-ok">${esc(done)}</span> ${hash ? txLink(hash, "Transaction") : ""}`, true]; }
    catch (e) { end = [`<span class="lg-bad">${esc(words4(e))}</span> ${e?.hash ? txLink(e.hash, "Transaction") : ""}`, true]; }
    S.busy = false;
    await refresh(); await running; draw(); say(...end);
    return end[0].startsWith('<span class="lg-ok">');
  }
  const doIt = (k, name, args, done) => run(k, async (say) => { const hash = await send(name, args, say); S.lev = null; return hash; }, done);

  function confirmLeverage() {
    const lev = S.lev, r = risk(D.m, lev), rabby = !!E.W.provider?.isRabby;
    const body = UI.show(`<h3>Set ${lev}x for ${esc(D.coin)}?</h3><p class="sub">Elysium testnet, test money</p>
      <p>If the price falls about <b>${pct(r.fall, 1)}</b>, the exchange closes a new long by force, and all fees in it can be lost. You can change this only while no long is open.</p>
      ${rabby ? `<p class="wait-line">${RABBY} Use another wallet for this step, for example MetaMask.</p>` : ""}
      <div class="acts-col"><button type="button" class="btn gold" data-yes>${rabby ? "Try it anyway" : `Set ${lev}x`}</button><button type="button" class="btn ghost" data-ui="close">Not now</button></div>`);
    $("[data-yes]", body).addEventListener("click", () => { UI.close(); doIt("leverage", "setLeverage", [lev], `Sent: ${lev}x. Hyperliquid takes it over within a few seconds.`); });
  }
  async function confirmClose() {
    const say = saying("close"), { box: b, m, pos } = D;
    say("Asking for the price…");
    let size, limit;
    try { [size, limit] = need(await ask("eth_call", [{ to: b.address, data: READ.closeQuote + w32(100) }, "latest"]), 2); } catch (e) { return say(words4(e)); }
    say("");
    if (D?.box?.address !== b.address || !active()) return;
    const body = UI.show(`<h3>Close the ${esc(b.coin)} long?</h3><p class="sub">Elysium testnet, test money</p>
      <dl class="lg-sum"><div><dt>Sells</dt><dd>${esc(wire(size))} ${esc(b.coin)}</dd></div><div><dt>At this price or better</dt><dd>${price(limit, m)}</dd></div><div><dt>Gain or loss now</dt><dd>${money(pos.gain, true)}</dd></div></dl>
      <p>This cannot be undone. The lowest price is about 1% under the price now. If nobody buys there, nothing or only a part is sold, and you can close again. It also pauses the bot.</p>
      <div class="acts-col"><button type="button" class="btn gold" data-yes>Close the long</button><button type="button" class="btn ghost" data-ui="close">Keep it</button></div>`);
    $("[data-yes]", body).addEventListener("click", async () => {
      UI.close();
      if (!await doIt("close", "close", [size, limit], "The order was sent. Looking at the position…")) return;
      for (let i = 0; i < 6; i++) { if (D && !D.pos) break; await new Promise((r) => setTimeout(r, 1500)); await refresh(); await running; }
      say(D && !D.pos ? "The long is closed." : `Not all of it was sold. ${D?.pos ? `${wire(D.pos.size)} ${D.coin} is still open.` : ""} You can close again.`);
    });
  }
  async function paste(form) {
    const me = E.W.address, a = $("input", form).value.trim(), say = (t) => { $(".lg-say", form).textContent = t; };
    if (!isAddr(a)) return say("An address starts with 0x and has 42 characters.");
    say("Looking…");
    try {
      const [b] = await readBoxes([a]);
      if (!b) return say("There is no box at this address on Elysium's testnet.");
      if (b.owner !== me) return say("This box belongs to another wallet.");
      if (await creatorOf(b.address) !== me) return say("Another wallet made this box and named you as its owner. Do not use it.");
      saved.set({ ...saved.get(), [me]: a.toLowerCase() }); reset(); refresh();
    } catch { say("Elysium's testnet does not answer right now. Try again."); }
  }

  const view = $("#viewLong");
  view.addEventListener("click", (e) => {
    const t = e.target.closest("[data-tab]"), a = e.target.closest("[data-act]")?.dataset.act;
    if (t && !S.busy) { S.tab = t.dataset.tab; reset(); draw(); refresh(); return; }
    if (!a) return;
    if (a === "retry") { S.note = ""; draw(); return void refresh(); }
    if (S.busy || !mayWrite()) return;
    if (a === "pause") doIt("pause", "pause", [], "The bot is paused.");
    else if (a === "resume") doIt("pause", "resume", [], "The bot may act again.");
    else if (a === "leverage" && S.lev) confirmLeverage();
    else if (a === "close") confirmClose();
    else if (a === "rule") {
      const { k, r, args } = ruleState(e.target.closest("[data-rule]")), on = $("input[role=switch]", e.target.closest("[data-rule]")).checked;
      if (args) doIt(k, r.call, args, on ? "Saved in your box." : "Switched off in your box.");
    }
  });
  view.addEventListener("change", (e) => {
    if (e.target.name === "lgCoin") { S.coin = e.target.value; S.lev = null; $("#lgSet").classList.add("lg-wait"); refresh(); }
    else if (e.target.name === "lgLev") { S.lev = Number(e.target.value); drawSetup(); }
    else if (e.target.dataset.act === "which") { S.pick[D.coin] = e.target.value; refresh(); }
    else if (e.target.closest("[data-rule]")) ruleState(e.target.closest("[data-rule]"));
  });
  view.addEventListener("input", (e) => { const c = e.target.closest("[data-rule]"); if (c) ruleState(c); });
  view.addEventListener("submit", (e) => { e.preventDefault(); if (e.target.dataset.form === "paste") paste(e.target); });
  document.addEventListener("pactolus:account", () => { S.tab = null; reset(); if (active()) { draw(); refresh(); } });
  addEventListener("hashchange", refresh);
  setInterval(() => { if (!document.hidden && !S.busy) refresh(); }, 20_000);

  // creating a box, and the way home of its wins: more files, fetched only here, so only while the preview is on
  const script = (src) => new Promise((ok, no) => document.head.append(Object.assign(document.createElement("script"), { src, onload: ok, onerror: () => no(new Error(src)) })));
  Promise.all([script("js/longkeys.js?v=2"), script("js/longnew.js?v=2"), script("js/longwin.js?v=1")]).then(() => {
    const kit = { L: window.LONG, K: window.LONGKEYS, C, E, UI, S, esc, $, view, RPC, MULTICALL, isAddr, addr, need, w32, ask, info, post, readBoxes, creatorOf, saved, money, price, ago, when, short, txLink, boxLink, put, refresh, draw, run, send, transact, signerNow, toTestnet, plain, forget: () => { found.at = 0; found.me = null; }, left: () => found.left, look: () => D, HYPER, ELYSIUM, row, mayWrite };
    New = window.LONGNEW(kit); Win = window.LONGWIN(kit);
  }).catch((e) => { console.warn("Auto long:", e); S.key.broken = true; }).finally(refresh);
})();
