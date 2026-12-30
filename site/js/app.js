// Pactolus app: Agora (pool table from the indexer) + Vaults (read on-chain, deposit/withdraw via wallet).
(() => {
  const C = window.PACTOLUS;
  const { batchCall, enc, dec, SEL, W, wallets, connect, sendTx } = window.ETH;
  const NATIVE = "0x0000000000000000000000000000000000000000";
  const $ = (s, r = document) => r.querySelector(s);
  const PAUSED = !!C.depositsPaused;     // config.js switch: every way into a vault is off, every way out stays on

  let POOLS = null;      // pools.json
  let DEPTH = null;      // depth.json via PM.loadDepth(): per-pool liquidity + in-range fee estimate
  let VAULTS = [];       // on-chain vault state
  let PERF = {};         // vault -> since-launch result from the indexer (data/stats.json)
  let STATS = {};        // vault -> its full row in data/stats.json (realised yield, history)
  let sort = { k: "vol24h", asc: false };

  // ------------------------------------------------------------------ formatting
  const usd = window.PM.usd, pct = window.PM.pct;
  const num = (v, d = 4) => !isFinite(v) ? "—" : v === 0 ? "0"
    : Math.abs(v) >= 1e6 ? (v / 1e6).toFixed(2) + "M"
    : Math.abs(v) >= 1000 ? v.toLocaleString("en-US", { maximumFractionDigits: 0 })
    : Math.abs(v) >= 1 ? v.toFixed(Math.min(d, 3)) : window.PM.plain(v, d);
  const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  const feeLabel = (f) => f === 8388608 ? "dynamic" : (f / 1e4).toFixed(f % 100 ? 2 : 2).replace(/\.?0+$/, "") + "%";
  const toUnits = (raw, d) => Number(raw) / 10 ** d;
  const fromUnits = (v, d) => {
    const [i, f = ""] = String(v).trim().split(".");
    return BigInt(i || "0") * 10n ** BigInt(d) + BigInt((f + "0".repeat(d)).slice(0, d) || "0");
  };

  // ------------------------------------------------------------------ pools / agora
  async function loadPools() {
    const depth = window.PM.loadDepth();
    depth.catch(() => {});
    try {
      const r = await fetch(C.poolsUrl, { cache: "no-store" });
      POOLS = await r.json();
    } catch {
      if ($("#poolRows")) $("#poolRows").innerHTML = `<tr><td colspan="7" class="muted">Pool data is not available yet.</td></tr>`;
      return;
    }
    const uni = POOLS.venues["Uniswap v4"] || { vol24h: 0, fees24h: 0 };
    const all = Object.values(POOLS.venues).reduce((a, v) => ({ vol: a.vol + v.vol24h, fees: a.fees + v.fees24h }), { vol: 0, fees: 0 });
    const set = (sel, v) => { const el = $(sel); if (el) el.textContent = v; };
    set('[data-k="vol"]', usd(uni.vol24h));
    set('[data-k="fees"]', usd(all.fees));
    set('[data-k="hype"]', POOLS.hypeUsd ? "$" + POOLS.hypeUsd.toFixed(2) : "—");
    set("#updated", `${POOLS.pools.length} pools · updated ${window.PM.ago(POOLS.updated)}`);
    try { DEPTH = await depth; } catch { DEPTH = null; }
    renderPools();
    renderTopPools();
    renderVaults();
  }

  /** home page: the five pools with the most fees that you can add to directly */
  function renderTopPools() {
    const el = $("#topPools");
    if (!el || !DEPTH) return;
    const top = DEPTH.pools.filter((p) => !p.hooks && !p.thin && p.apr).sort((a, b) => b.fees24h - a.fees24h).slice(0, 5);
    el.innerHTML = top.map((p) => `<a class="mini-row" href="${window.PM.poolUrl(p.id)}"><b>${esc(p.pair)}</b><span>${feeLabel(p.fee)}</span>
      <span>${usd(p.fees24h)} fees</span><span class="apr-hi">${pct(p.apr)}</span><span class="go-arrow">→</span></a>`).join("") || `<p class="muted">No pools yet.</p>`;
  }

  function renderPools() {
    if (!POOLS || !$("#poolRows")) return;
    const q = $("#q").value.trim().toLowerCase();
    const hookless = $("#hookless").checked;
    const minvol = $("#minvol").checked;
    let rows = POOLS.pools.filter((p) =>
      (!q || (p.t0.sym + " " + p.t1.sym + " " + p.t0.addr + " " + p.t1.addr).toLowerCase().includes(q)) &&
      (!hookless || !p.hooks || p.hooks === NATIVE) &&
      (!minvol || p.vol24h >= 1000));
    const k = sort.k;
    const dp = (p) => DEPTH?.byId(p.id);
    const val = (p) => k === "pair" ? p.t0.sym + p.t1.sym : k === "venue" ? p.venue + p.fee : k === "apr" ? dp(p)?.apr ?? -1 : p[k] ?? -1;
    rows.sort((a, b) => {
      const x = val(a), y = val(b);
      return (x > y ? 1 : x < y ? -1 : 0) * (sort.asc ? 1 : -1);
    });
    document.querySelectorAll(".pools th").forEach((th) => {
      th.classList.toggle("sorted", th.dataset.s === k);
      th.classList.toggle("asc", th.dataset.s === k && sort.asc);
    });
    $("#poolRows").innerHTML = rows.slice(0, 200).map((p) => {
      const hooked = p.hooks && p.hooks !== NATIVE;
      const d = p.venue === "Uniswap v4" ? dp(p) : null;
      const url = d ? window.PM.poolUrl(p.id) : null;
      const apr = !d ? `<span class="muted" title="${p.venue === "Uniswap v4" ? "No liquidity map for this pool yet" : "Uniswap v3 pools are view-only here"}">—</span>`
        : d.thin ? `<span class="muted" title="Under $10k of liquidity within ±10%: an APR figure would be noise">thin</span>` : pct(d.apr);
      return `<tr${url ? ` class="go" data-href="${url}" tabindex="0"` : ""}>
        <td class="pair"><b>${esc(p.t0.sym)}</b> / <b>${esc(p.t1.sym)}</b><br><small>${num(p.price)} ${esc(p.t1.sym)} per ${esc(p.t0.sym)}</small></td>
        <td class="v">${esc(p.venue.replace("Uniswap ", ""))} · ${feeLabel(p.fee === 8388608 ? 8388608 : p.fee)}${p.fee === 8388608 ? ` <small>(${(p.lastFee / 1e4).toFixed(2)}% now)</small>` : ""}
          ${hooked ? `<br><span class="hook" title="Custom hook contract ${esc(p.hooks)}">hook ${esc(p.hooks.slice(0, 8))}…</span>` : ""}</td>
        <td class="num">${usd(p.vol24h)}</td>
        <td class="num">${usd(p.fees24h)}</td>
        <td class="num">${usd(d ? d.depth2 : p.depth2)}</td>
        <td class="num ${d?.apr > 0.5 ? "apr-hi" : ""}">${apr}</td>
        <td class="act">${url ? `<a class="btn sm ${hooked ? "" : "gold"}" href="${url}">${hooked ? "View" : "Provide"}</a>` : ""}</td>
      </tr>`;
    }).join("") || `<tr><td colspan="7" class="muted">No pools match.</td></tr>`;
  }

  // whole row opens the pool page
  $("#poolRows")?.addEventListener("click", (e) => { const tr = e.target.closest("tr[data-href]"); if (tr && !e.target.closest("a")) location.href = tr.dataset.href; });
  $("#poolRows")?.addEventListener("keydown", (e) => { const tr = e.target.closest("tr[data-href]"); if (tr && e.key === "Enter") location.href = tr.dataset.href; });

  if ($("#poolRows")) document.querySelectorAll(".pools th").forEach((th) => th.addEventListener("click", () => {
    sort = { k: th.dataset.s, asc: sort.k === th.dataset.s ? !sort.asc : th.dataset.s === "pair" };
    renderPools();
  }));
  ["#q", "#hookless", "#minvol"].forEach((s) => $(s)?.addEventListener("input", renderPools));

  // ------------------------------------------------------------------ token metadata + prices
  const tokenCache = { [NATIVE]: { sym: "HYPE", dec: 18 } };
  async function tokens(addrs) {
    const need = [...new Set(addrs)].filter((a) => !tokenCache[a] || tokenCache[a].snap);   // snap: from a snapshot, the chain has the last word
    if (!need.length) return;
    const res = await batchCall(need.flatMap((a) => [{ to: a, data: SEL.symbol }, { to: a, data: SEL.decimals }]));
    need.forEach((a, i) => {
      tokenCache[a] = { sym: res[2 * i] ? dec.string(res[2 * i]) : a.slice(0, 6), dec: res[2 * i + 1] ? Number(dec.uint(res[2 * i + 1])) : 18 };
    });
  }
  const priceUsd = (addr) => {
    if (!POOLS) return SNAP?.usd?.[addr] ?? null;
    const t = POOLS.tokens?.[addr.toLowerCase()];
    return t && POOLS.hypeUsd ? t.hype * POOLS.hypeUsd : null;
  };
  C.priceUsd = priceUsd;      // for v7.js

  // ------------------------------------------------------------------ vaults
  const VAULT_FIELDS = ["currency0", "currency1", "fee", "tickSpacing", "hooks", "lower", "upper", "getTotalAmounts",
    "totalSupply", "sqrtPrice", "maxTotalSupply", "paused", "name", "symbol", "performanceFeeBps", "refUpdatedAt", "maxRefAge",
    // v4 only (v1-v3 vaults revert these, which reads as null)
    "limitLower", "limitUpper", "limitLiquidity", "creator",
    // V5 single-sided vaults only
    "side", "launcher", "trailing",
    // V5.2 single-sided only
    "mode", "closed", "buyLower", "buyUpper", "buyLiquidity",
    // V6 two-sided only: any-ratio deposits
    "pricer",
    // V7 only: income mode + stop-loss / take-profit tools
    "module",
    // the new V9 contracts: only their vaults answer locked()
    "locked", "oneSidedFee"];

  const VLIST = window.VLIST, V9 = window.V9, V9ON = !!C.v9on;
  const listed = async () => {
    const found = await VLIST.read(W.address, () => { loadVaults(); });
    if (!found) return null;
    const orders = V9ON ? await VLIST.orders(W.address).catch(() => ORDERS) : [];
    ORDERS = orders;
    return VLIST.wanted(orders.map((o) => o.vault));      // shares parked in an order: their vault must show, too
  };
  let ORDERS = [];
  /** where this wallet's shares are parked: its stop-loss / take-profit orders and its Auto-buy positions (o.auto) */
  const parkedOf = (me) => Promise.all([VLIST.orders(me), VLIST.autos(me).catch(() => (W.address === me ? ORDERS.filter((o) => o.auto) : []))]).then((x) => x.flat());

  /** everything the cards need, for these vaults ([{ addr, factory, old, official }]) */
  async function readState(list, orders = ORDERS) {
    const calls = [], me = W.address, ours = (e) => V9ON && !e.old && e.official;
    for (const e of list) {
      const a = e.addr, q = e.kind === "cl" ? { ...SEL, ...CL_ASK } : SEL;
      for (const f of VAULT_FIELDS) calls.push({ to: a, data: q[f] });
      calls.push({ to: a, data: SEL.balanceOf + enc.addr(me || NATIVE) });
    }
    // our own V9 vaults: their prices, and whether the factory still calls them official
    const nine = calls.length, S9 = Object.keys(V9.S), own = list.filter(ours);
    if (own.length) calls.push(V9.CLOCK, ...own.flatMap((e) => [...S9.map((f) => ({ to: e.addr, data: V9.S[f] })), { to: e.factory, data: SEL.official + enc.addr(e.addr) }]));
    const cf0 = calls.length;
    // community-factory vaults: open yet? created when? (they open by themselves after the warm-up)
    const CF = C.communityFactory?.toLowerCase(), cfVaults = CF ? list.filter((x) => x.factory.toLowerCase() === CF).map((x) => x.addr) : [];
    if (CF) {
      calls.push({ to: CF, data: SEL.WARMUP });
      for (const a of cfVaults) calls.push({ to: CF, data: SEL.opened + enc.addr(a) }, { to: CF, data: SEL.createdAt + enc.addr(a) });
    }
    const r = await batchCall(calls);
    orders = await orders;
    const n = VAULT_FIELDS.length + 1;
    const cfInfo = new Map();
    if (CF) {
      const base = cf0, u = (x, d) => (x ? dec.uint(x) : d), warm = Number(u(r[base], 7200n));
      cfVaults.forEach((a, i) => cfInfo.set(a, { opened: !!(r[base + 1 + 2 * i] && dec.bool(r[base + 1 + 2 * i])),
        opensAt: Number(u(r[base + 2 + 2 * i], 0n)) + warm }));
    }
    const pools = [];                                                   // v3-style pools: their fee can change any time, so the pool itself is asked
    const out = list.map((entry, i) => {
      const x = Object.fromEntries(VAULT_FIELDS.map((f, j) => [f, r[i * n + j]])), dev = entry.kind === "cl" ? fromCL(x) : null, v = decode(entry, x, r[i * n + n - 1], me, orders, cfInfo);
      if (dev && v.ok) pools.push(v);
      if (!ours(entry)) return v;
      const at = nine + 1 + own.indexOf(entry) * (S9.length + 1), said = r[at + S9.length];
      if (said && !dec.bool(said)) return { ok: true, gone: true, addr: entry.addr };   // not ours, or not any more: whatever a snapshot said
      if (!said || !v.ok) return { ok: false };
      S9.forEach((f, j) => { x[f] = r[at + j]; });
      if (dev) x.maxDev = dev;
      x.now = r[nine];
      V9.take(v, x, r[nine] ? Number(dec.uint(r[nine])) : null);
      return v;
    });
    const fees = own.length || pools.length ? await V9.check(out.filter((v) => v.ok && v.nine), pools.map((v) => ({ to: v.pool, data: SEL.fee }))) : [];
    pools.forEach((v, i) => { if (fees[i]) { v.raw.fee = fees[i]; v.fee = Number(dec.uint(fees[i])); } else v.ok = false; });
    return out;
  }
  // a vault on a v3-style pool has no fee(), hooks() or maxRefAge() of its own: ask for its pool and its settings in their place
  const CL_ASK = { fee: SEL.pool, hooks: SEL.params }, WHYPE = (C.whype || "").toLowerCase();
  function fromCL(x) {
    const w = (i) => (x.hooks && x.hooks.length >= 2 + 64 * 8 ? "0x" + x.hooks.slice(2 + 64 * i, 66 + 64 * i) : null), dev = w(1);
    Object.assign(x, { pool: x.fee, fee: null, maxRefAge: w(0), hooks: null });
    return dev || "0x" + "0".repeat(64);
  }

  const NEST = (C.nestFactory || "").toLowerCase(), onNest = (entry) => entry.tag === "Nest" || (!!NEST && entry.factory.toLowerCase() === NEST);
  /** one vault from its raw answers (x: name -> hex): read just now, or kept in a snapshot. `me`: whose shares `mine` is */
  function decode(entry, x, mine, me, all = [], cfInfo = new Map()) {
    const cl = entry.kind === "cl";
    if ((cl && !(x.pool && x.maxRefAge)) || VAULT_FIELDS.slice(0, 1).concat("lower", "upper", "sqrtPrice", "getTotalAmounts").some((f) => !x[f])) return { ok: false, stranger: V9ON && !entry.old && !entry.official };
    const a = entry.addr, here = all.filter((o) => o.vault === a), orders = here.filter((o) => !o.auto), autos = here.filter((o) => o.auto);
    return {
      raw: x, me,
      entry, addr: a,
      c0: dec.addr(x.currency0), c1: cl && dec.addr(x.currency1) === WHYPE ? NATIVE : dec.addr(x.currency1),   // cl: HYPE goes in and comes out, the vault wraps it
      cl, pool: cl ? dec.addr(x.pool) : null, hidden: entry.hidden,
      fee: x.fee || !cl ? Number(dec.uint(x.fee)) : null, ts: Number(dec.int(x.tickSpacing)), hooks: x.hooks ? dec.addr(x.hooks) : NATIVE,
      lower: Number(dec.int(x.lower)), upper: Number(dec.int(x.upper)),
      total0: dec.uint(x.getTotalAmounts, 0), total1: dec.uint(x.getTotalAmounts, 1),
      supply: dec.uint(x.totalSupply), sqrtP: dec.uint(x.sqrtPrice, 0), tick: Number(dec.int(x.sqrtPrice, 1)),
      cap: dec.uint(x.maxTotalSupply), paused: dec.bool(x.paused),
      name: dec.string(x.name), symbol: dec.string(x.symbol), perf: Number(dec.uint(x.performanceFeeBps)),
      refAt: Number(dec.uint(x.refUpdatedAt)), refAge: Number(dec.uint(x.maxRefAge)),
      mine: mine ? dec.uint(mine) : 0n,
      orders, autos, parked: here.reduce((t, o) => t + o.shares, 0n),      // parked: in stop-loss orders and in Auto-buy, still this wallet's
      // with V9 on, a vault that is not an official V9 one is withdraw only, whoever opened it
      retired: entry.old || (V9ON && !entry.official), stranger: V9ON && !entry.old && !entry.official, v9: V9ON && !entry.old,
      exits: entry.exits, tag: entry.tag,
      v4: !!(x.limitLower && (x.creator || cl)),
      limitLower: x.limitLower ? Number(dec.int(x.limitLower)) : 0, limitUpper: x.limitUpper ? Number(dec.int(x.limitUpper)) : 0,
      limitL: x.limitLiquidity ? dec.uint(x.limitLiquidity) : 0n, creator: x.creator ? dec.addr(x.creator) : null,
      official: entry.official,
      launch: !!(x.side && x.launcher), side: x.side ? Number(dec.uint(x.side)) : null,
      launcher: x.launcher ? dec.addr(x.launcher) : null, trailing: !!(x.trailing && dec.bool(x.trailing)),
      mode: x.mode ? Number(dec.uint(x.mode)) : (x.trailing && dec.bool(x.trailing) ? 2 : 0), closed: !!(x.closed && dec.bool(x.closed)),
      buyLower: x.buyLower ? Number(dec.int(x.buyLower)) : 0, buyUpper: x.buyUpper ? Number(dec.int(x.buyUpper)) : 0,
      buyL: x.buyLiquidity ? dec.uint(x.buyLiquidity) : 0n,
      anyRatio: !!x.pricer || cl, v7: !!x.module, income: !!x.module && !cl,
      nest: onNest(entry),
      next: !!x.locked && !cl, oneFee: x.oneSidedFee ? Number(dec.uint(x.oneSidedFee)) : 30, to: entry.to,      // next: on the new contracts; to: the new vault that replaces this one
      cv: cfInfo.has(a), cvOpened: cfInfo.get(a)?.opened ?? false, cvOpensAt: cfInfo.get(a)?.opensAt ?? 0,
      ok: !!(x.currency0 && x.lower && x.upper && x.sqrtPrice && x.getTotalAmounts),
    };
  }

  // ------------------------------------------------------------------ V9: the list in three steps
  // 1. a snapshot, at once: what this browser saw last, or the indexer's file. Never a wallet's amounts, and no deposit is
  //    prepared from it (v.snap: the windows wait for the live numbers).
  // 2. our own vaults live: two requests, whatever else is going on.
  // 3. for a connected wallet, behind the scenes: older vaults and strangers' vaults it still has something in.
  let SNAP = null;                                  // { usd, apr }: prices and estimates until pools.json and depth.json are there
  let LIVE = [], REST = [];                         // our own vaults; the older ones of this wallet
  let restFor = null, restDone = false, scanAt = 0; // whose REST is, is it complete, when the factories were last gone through
  let FILES = false, LATE = false;                  // the data files are in; the live numbers keep us waiting
  let run = 0, shownRun = 0, namedAt = 0;
  const KEEP = "pactolus.vaults", ADDR = /^0x[0-9a-f]{40}$/, SCAN = 10 * 60_000, NEW = 50_000;      // how often: this wallet's older vaults; new official ones
  const ourEntry = VLIST.entry;                     // (address, factory)
  let NAMED = [];                                   // every vault the factories named official, also those config.js does not release
  const linkAddr = () => location.hash.slice(1).toLowerCase().match(/^v\/(0x[0-9a-f]{40})$/)?.[1] || "", byLink = (addr) => linkAddr() === addr;
  let ASKED = "";                                   // the linked address the factories were asked about
  /** are this wallet's amounts in the vault known? */
  const known = (v) => !v.snap && v.me === W.address;
  const restOpen = () => !!W.address && !(restDone && restFor === W.address);
  /** something of this wallet may still turn up */
  const looking = () => V9ON && !!W.address && (restOpen() || !LIVE.length || LIVE.some((v) => !known(v)));

  /** list: [{ addr, raw }], at: when it was taken (s), tok: address -> { sym, dec } */
  function fromSnapshot(list, at, tok) {
    const out = [];
    for (const { addr, factory, raw } of list || []) try {
      const entry = ADDR.test(addr) && ourEntry(addr, factory || C.factory);
      if (!entry || entry.hidden || !raw || Object.values(raw).some((x) => x != null && !/^0x([0-9a-f]{64}){1,12}$/.test(x))) continue;
      const v = decode(entry, raw, null, null);
      if (!v.ok || v.fee == null || ![v.c0, v.c1].every((a) => tokenCache[a] || (tok[a] && Number.isInteger(tok[a].dec)))) continue;
      for (const a of [v.c0, v.c1]) tokenCache[a] ||= { sym: String(tok[a].sym), dec: tok[a].dec, snap: true };
      V9.take(v, raw, raw.now ? Number(dec.uint(raw.now)) : at);
      out.push(Object.assign(v, { snap: at }));
    } catch {}
    return out;
  }
  function keep() {
    try {
      const usdOf = {}, tok = {}, apr = {};
      for (const v of LIVE) { for (const a of [v.c0, v.c1]) { usdOf[a] = priceUsd(a); tok[a] = { sym: tokenCache[a].sym, dec: tokenCache[a].dec }; } apr[v.addr] = estApr(v); }
      localStorage.setItem(KEEP, JSON.stringify({ factory: C.factory, at: Math.floor(Date.now() / 1000), list: LIVE.filter((v) => !v.hidden).map((v) => ({ addr: v.addr, factory: v.entry.factory, raw: v.raw })), usd: usdOf, tok, apr, stats: LIVE.map((v) => STATS[v.addr]).filter(Boolean) }));
    } catch {}
  }
  function kept() {
    try {
      const k = JSON.parse(localStorage.getItem(KEEP));
      if (k?.factory !== C.factory || !(Date.now() / 1000 - k.at < 3 * 86400)) return;
      LIVE = fromSnapshot(k.list, k.at, k.tok);
      if (LIVE.length) { SNAP = { usd: k.usd || {}, apr: k.apr || {} }; useStats(k.stats || []); }
    } catch { LIVE = []; SNAP = null; }
  }
  function useStats(list) {
    PERF = Object.fromEntries(list.filter((x) => x.perf).map((x) => [x.vault.toLowerCase(), x.perf]));
    STATS = Object.fromEntries(list.map((x) => [x.vault.toLowerCase(), x]));
  }
  let CARDS = null, statsAsked = false;
  /** since-launch results and snapshots from the indexer (every ~3 min) */
  async function loadStats() {
    try {
      const d = await (statsAsked || !C.stats ? fetch("data/stats.json", { cache: "no-store" }).then((r) => r.json()) : C.stats), list = d.vaults?.list || [];
      useStats(list);
      CARDS = { at: d.updated, list: list.filter((x) => x.card).map((x) => ({ addr: x.vault.toLowerCase(), factory: x.factory || C.factory, raw: x.card })) };
    } catch {} finally { statsAsked = true; }
  }
  /** a first visit starts from the indexer's file, a later one takes it when it is newer than what the browser kept */
  function useCards() {
    if (!V9ON || !POOLS || !CARDS || !LIVE.every((v) => v.snap && v.snap < CARDS.at)) return;
    const l = fromSnapshot(CARDS.list, CARDS.at, POOLS.tokens || {});
    if (l.length) LIVE = l;
  }

  /** VAULTS from its two parts, in the order of the page */
  function merge() {
    const rank = (v) => (v.retired ? 3 : v.launch ? 2 : v.v4 && !v.official ? 1 : 0);
    VAULTS = [...LIVE, ...(restFor === W.address ? REST.filter((v) => !LIVE.some((o) => o.addr === v.addr)) : [])]
      .sort((a, b) => rank(a) - rank(b) || (C.shown.length ? (vaultValue(b) || 0) - (vaultValue(a) || 0) : b.supply > a.supply ? 1 : b.supply < a.supply ? -1 : 0));   // on different exchanges shares cannot be compared, dollars can
    C.listed = LIVE.filter((v) => !v.hidden).map((v) => v.addr);
    C.openVaults = new Set(VAULTS.filter((v) => v.v9 && v.official && !v.snap && !v.to).map((v) => v.addr));   // the only ones sendTx lets a deposit through to
  }
  const draw = () => { merge(); if (FILES || SNAP || !VAULTS.length) renderVaults(); };

  async function live(me, orders, mine) {
    const names = Date.now() - namedAt > NEW ? VLIST.named().then((x) => {
      namedAt = Date.now();
      if (x.length) NAMED = x;                      // kept: a new vault whose first read fails is asked again in the next round
      return x;
    }) : Promise.resolve([]);
    names.catch(() => {});
    // a link to a vault we do not know (yet): the factories are asked about it directly
    const link = linkAddr(), linked = link && !LIVE.some((v) => v.addr === link) && !NAMED.some((e) => e.addr === link) ? VLIST.find(link).then((e) => {
      if (e && !NAMED.some((x) => x.addr === link)) NAMED = [...NAMED, e];
      ASKED = link; if (!e) draw();
      return e ? [e] : [];
    }).catch(() => []) : Promise.resolve([]);
    const take = async (list, had) => {
      const toks = tokens(LIVE.flatMap((v) => [v.c0, v.c1]));           // from a snapshot: confirmed along the way
      toks.catch(() => {});
      const next = await readState(list, orders);
      if (next.some((v, i) => !v.ok && !list[i].tag)) throw new Error("busy");
      // a vault on another exchange that gives no answer does not hold up the rest: as it was, until the next round
      const all = [...had, ...next.map((v, i) => (v.ok ? v : LIVE.find((o) => o.addr === list[i].addr))).filter((v) => v && !v.gone)];
      if (next.some((v) => v.gone)) { NAMED = NAMED.filter((e) => !next.some((v) => v.gone && v.addr === e.addr)); scanAt = 0; }   // look whether this wallet holds it
      await toks; await tokens(all.flatMap((v) => [v.c0, v.c1]));
      if (mine < shownRun) return all;                                  // a later round was quicker
      shownRun = mine; LIVE = all; LATE = false; vaultTries = 0;
      NONE = false; draw(); if (POOLS) keep();
      return all;
    };
    const seen = new Map([...LIVE.map((v) => v.entry), ...(shownRun ? [] : CARDS?.list || []).map((x) => ADDR.test(x.addr) && ourEntry(x.addr, x.factory)), ...NAMED]
      .filter((e) => e && (!e.hidden || byLink(e.addr))).map((e) => [e.addr, e]));   // where to look; the factory says whether each is ours
    let all = seen.size ? await take([...seen.values()], []) : [];
    const said = [...new Map([...await names, ...await linked].map((e) => [e.addr, e])).values()];
    const more = said.filter((e) => !seen.has(e.addr) && (!e.hidden || byLink(e.addr)));
    if (more.length) all = await take(more, all);
    if (!all.length && mine >= shownRun) { shownRun = mine; LIVE = []; NONE = true; LATE = false; draw(); }
  }

  /** this wallet's older vaults. The factories are gone through once per wallet (and every ten minutes), not on every refresh */
  async function rest(me, orders) {
    const add = async () => {
      if (W.address !== me) return;
      const list = VLIST.wanted((await orders).map((o) => o.vault)).filter((x) => !x.official || x.hidden), next = await readState(list, orders);
      if (next.some((v) => !v.ok && !v.stranger)) throw new Error("busy");
      const got = next.filter((v) => v.ok && v.mine + v.parked > 0n);
      await tokens(got.flatMap((v) => [v.c0, v.c1]));
      if (W.address !== me) return;
      REST = got; restFor = me; restDone ||= !VLIST.scanning(); draw();
    };
    if (Date.now() - scanAt > SCAN) {
      scanAt = Date.now();
      try { if (!await VLIST.read(me, () => { add().catch(() => {}); })) return; } catch (e) { scanAt = 0; throw e; }
      VLIST.settled().then(add).catch(() => {});
      if (VLIST.scanning()) await add();
      return;
    }
    await add();
  }

  async function loadVaultsV9() {
    const me = W.address, mine = ++run;
    if (restFor !== me) { REST = []; restFor = me; restDone = !me; scanAt = 0; ORDERS = []; draw(); }
    const orders = me ? parkedOf(me).then((o) => (W.address === me ? (ORDERS = o) : o)).catch(() => (W.address === me ? ORDERS : [])) : Promise.resolve([]);
    const late = setTimeout(() => { if (LIVE.some((v) => v.snap) && !LATE) { LATE = true; draw(); } }, 7000);
    const stats = loadStats().then(() => { useCards(); draw(); });
    if (!LIVE.length) await stats;
    const older = () => (me && $("#vaultList") ? rest(me, orders).catch(() => {}) : null);
    try {
      await live(me, orders, mine);
      older();
    } catch {
      older();
      if (mine < run) return;
      LATE = LIVE.some((v) => v.snap);
      if (vaultTries++ < 6) setTimeout(() => { if (mine === run) loadVaults(); }, 1500 * vaultTries);
      else if (!VAULTS.length) {
        const msg = `<p class="muted">The Elysium network is busy, so the vaults can't be read right now. <a href="">Reload</a> in a moment.</p>`;
        for (const el of [$("#vaultList"), $("#vaultMini")]) if (el && !($("#appSide") && viewNow() === "guide")) { el.innerHTML = msg; delete el.drawn; }
        return;
      }
      draw();
    } finally { clearTimeout(late); }
    await stats;
  }

  /** for the windows: this vault with live numbers for the connected wallet, or null (closed meanwhile, or no answer) */
  async function fresh(v, title) {
    const now = () => VAULTS.find((x) => x.addr === v.addr);
    if (!V9ON || known(v)) return v;
    if (now() && known(now())) return now();
    show(`<h3>${title}</h3><p class="sub" id="dlgWait">Reading the live numbers…</p>`);
    const el = $("#dlgWait");
    for (let i = 0; i < 200 && el.isConnected; i++) { await new Promise((ok) => setTimeout(ok, 100)); if (now() && known(now())) return el.isConnected ? now() : null; }
    if (el.isConnected) el.textContent = "The Elysium network is slow to answer, so the live numbers are not here yet. Nothing was sent. Please try again in a moment.";
    return null;
  }

  let vaultTries = 0;
  async function loadVaults() {
    if (V9ON) return loadVaultsV9();
    if (!C.factory) { VAULTS = []; renderVaults(); return; }
    try {
      const me = W.address, list = await listed();
      if (!list || W.address !== me) return loadVaults();   // the wallet changed meanwhile
      const next = await readState(list);
      if (W.address !== me) return loadVaults();
      if (next.some((v) => !v.ok && !v.stranger)) throw new Error("busy");
      VAULTS = next.filter((v) => v.ok);
      C.openVaults = new Set(VAULTS.filter((v) => v.v9 && v.official).map((v) => v.addr));   // the only ones sendTx lets a deposit through to
      // official vaults first, then community vaults by size (empty ones last); retired at the end
      const rank = (v) => (v.retired ? 3 : v.launch ? 2 : v.v4 && !v.official ? 1 : 0);
      VAULTS.sort((a, b) => rank(a) - rank(b) || (b.supply > a.supply ? 1 : b.supply < a.supply ? -1 : 0));
      await tokens(VAULTS.flatMap((v) => [v.c0, v.c1]));
      await loadStats();   // since-launch result vs holding, computed by the indexer every ~3 min
      NONE = !VAULTS.length;
    } catch (e) {
      // the public Elysium RPC sheds load in bursts: keep what we had and try again shortly
      if (vaultTries++ < 6) { setTimeout(loadVaults, 1500 * vaultTries); if (!VAULTS.length) return; }
      else if (!VAULTS.length) {
        const msg = `<p class="muted">The Elysium RPC is busy, so the vaults can't be read right now. <a href="">Reload</a> in a moment.</p>`;
        if ($("#vaultList") && !($("#appSide") && viewNow() === "guide")) $("#vaultList").innerHTML = msg;
        if ($("#vaultMini")) $("#vaultMini").innerHTML = msg;
        return;
      }
    }
    vaultTries = 0;
    renderVaults();
    renderCreate();
  }
  let NONE = false;   // read, and there is none

  const tickPrice = (t, d0, d1) => Math.pow(1.0001, t) * 10 ** (d0 - d1);

  /** a price range as "low – high X per Y"; a V9 vault that starts with USDC shows its prices in USDC */
  function pxAt(v, t) { const p = tickPrice(t, tokenCache[v.c0].dec, tokenCache[v.c1].dec); return VLIST.inUsdc(v) ? 1 / p : p; }
  function pxRange(v, lower, upper) {
    const u = VLIST.inUsdc(v), [a, b] = u ? [upper, lower] : [lower, upper], [q, base] = u ? [v.c0, v.c1] : [v.c1, v.c0];
    return `${num(pxAt(v, a))} – ${num(pxAt(v, b))} ${esc(tokenCache[q].sym)} per ${esc(tokenCache[base].sym)}`;
  }

  function vaultValue(v) {
    const t0 = tokenCache[v.c0], t1 = tokenCache[v.c1];
    const p0 = priceUsd(v.c0), p1 = priceUsd(v.c1);
    if (p0 == null || p1 == null) return null;
    return toUnits(v.total0, t0.dec) * p0 + toUnits(v.total1, t1.dec) * p1;
  }

  function poolFor(v) {
    return POOLS?.pools.find((p) => p.t0.addr === v.c0 && p.t1.addr === v.c1 && p.fee === v.fee && p.tickSpacing === v.ts &&
      (p.hooks || NATIVE) === v.hooks);
  }

  /** the pool's liquidity and last 24 hours from depth.json. v3-style pools have a list of their own there */
  const depthOf = (v) => (v.cl ? DEPTH?.cl?.find((p) => p.id === v.pool)
    : DEPTH?.pools.find((p) => p.t0.addr === v.c0 && p.t1.addr === v.c1 && p.fee === v.fee && p.tickSpacing === v.ts && (p.hooks || NATIVE) === v.hooks));
  /** the vault's swap fee; on a v3-style pool the exchange can change it, so it has more digits */
  const vfee = (v) => (v.cl ? `${+(v.fee / 1e4).toFixed(4)}%` : feeLabel(v.fee));
  /** the pair the way people say it: HYPE / USDC, also when the pool has USDC first. two(): something for each token, in that order */
  const order = (v) => (VLIST.inUsdc(v) ? [1, 0] : [0, 1]);
  const two = (v, f, sep) => order(v).map((k) => f(tokenCache[k ? v.c1 : v.c0], k)).join(sep);
  const pair = (v, sep = " / ") => two(v, (t) => esc(t.sym), sep);
  /** what the cap of an empty vault leaves room for, both tokens together. It gives one share for each unit of the token that
   *  has more units (of USDC and HYPE that is HYPE). { raw: [token0, token1], usd } */
  function firstRoom(v) {
    if (!v.v9 || !v.anyRatio || v.launch || v.supply > V9.locked(v) || v.cap <= v.supply) return null;
    const sp = Number(v.sqrtP) / 2 ** 96, x = [1 / sp - 1 / Math.pow(1.0001, v.upper / 2), sp - Math.pow(1.0001, v.lower / 2)];
    if (!(x[0] > 0 && x[1] > 0)) return null;
    const room = v.cap - v.supply, most = Math.max(...x), raw = x.map((n) => (n === most ? room : BigInt(Math.floor(Number(room) * n / most)))), p = [priceUsd(v.c0), priceUsd(v.c1)];
    return { raw, usd: p[0] != null && p[1] != null ? toUnits(raw[0], tokenCache[v.c0].dec) * p[0] + toUnits(raw[1], tokenCache[v.c1].dec) * p[1] : null };
  }

  /** how far a vault's range goes up and down from its middle: a range twice as high is half as low, not twice */
  const reach = (v) => { const f = Math.pow(1.0001, (v.upper - v.lower) / 2); return [f - 1, 1 - 1 / f]; };
  const reachTxt = VLIST.reachTxt, width = (v, dot = " · ") => { const x = reachTxt(v); return x && dot + x; };      // in words; two vaults of one pair differ only in this

  /** what is left of a pool's fees for the depositors: after Nest's part (10% of what its pools' liquidity earns) and our performance fee */
  const keeps = (v) => (v.nest ? 0.9 : 1) * (1 - v.perf / 10_000);
  /** est. APR for this vault: the shared in-range estimate (PM.plan) at the vault's width, after its performance fee */
  function estApr(v) {
    if (!DEPTH && SNAP) return SNAP.apr[v.addr] ?? null;
    const q = depthOf(v);
    if (!q || q.thin) return null;
    const r = window.PM.plan(q, Math.max(1000, vaultValue(v) || 0), ...reach(v));
    return r.apr == null ? null : r.apr * keeps(v);
  }

  /** what `amount` USD in this vault would have earned over the last 24h, after the performance fee */
  function estFor(v, amount) {
    const q = depthOf(v);
    if (!q || !(amount > 0)) return null;
    const r = window.PM.plan(q, amount, ...reach(v));
    if (r.apr == null) return { thin: true };
    const apr = r.apr * keeps(v), tvl = vaultValue(v) || 0;
    return { apr, day: amount * apr / 365, month: amount * apr / 12, share: amount / (tvl + amount), timeIn: r.timeIn };
  }

  function rangeBar(v) {
    if (v.launch) {   // single-sided: drawn in the held token's price, rising to the right
      const span = (v.upper - v.lower) * 2, left = v.lower - span / 4, flip = v.side === 1;
      const at = (t) => { const x = Math.max(0, Math.min(100, (t - left) / span * 100)); return flip ? 100 - x : x; };
      const [lo, hi, now] = launchPrices(v), { held, other } = launchTokens(v);
      const a = Math.min(at(v.lower), at(v.upper)), w = Math.abs(at(v.upper) - at(v.lower));
      const hasBuy = v.buyL > 0n && v.buyUpper > v.buyLower;
      const ba = hasBuy ? Math.min(at(v.buyLower), at(v.buyUpper)) : 0, bw = hasBuy ? Math.abs(at(v.buyUpper) - at(v.buyLower)) : 0;
      return `<div class="range" title="Range ${num(lo)} – ${num(hi)} ${esc(other.sym)} per ${esc(held.sym)}">
        <div class="band${hasBuy ? " over" : ""}" style="left:${a}%;width:${w}%"></div>
        ${hasBuy ? `<div class="band limit" style="left:${ba}%;width:${bw}%" title="Proceeds at work just below the price: buys back on dips"></div>` : ""}
        <div class="now${window.PM.edge(at(v.tick))}" style="left:${at(v.tick)}%" data-l="${num(now)}"></div></div>`;
    }
    const hasLimit = v.v4 && v.limitL > 0n && v.limitUpper > v.limitLower;
    const lo = hasLimit ? Math.min(v.lower, v.limitLower) : v.lower, hi = hasLimit ? Math.max(v.upper, v.limitUpper) : v.upper;
    const span = (hi - lo) * 2;
    const left = lo - span / 4;
    const flip = VLIST.inUsdc(v), at = (t) => { const x = Math.max(0, Math.min(100, (t - left) / span * 100)); return flip ? 100 - x : x; };
    const band = (a, b) => `left:${flip ? at(b) : at(a)}%;width:${Math.abs(at(b) - at(a))}%`;
    return `<div class="range" title="Range ${pxRange(v, v.lower, v.upper)}">
      <div class="band${hasLimit ? " over" : ""}" style="${band(v.lower, v.upper)}"></div>
      ${hasLimit ? `<div class="band limit" style="${band(v.limitLower, v.limitUpper)}" title="Reserve range ${pxRange(v, v.limitLower, v.limitUpper).replace(/( – \S+).*/, "$1")}: the leftover token waits here, next to the price, and earns fees when trades cross it"></div>` : ""}
      <div class="now${window.PM.edge(at(v.tick))}" style="left:${at(v.tick)}%" data-l="${num(pxAt(v, v.tick))}"></div></div>`;
  }

  /** since launch: one share now vs just holding the launch token mix (both at today's prices) */
  function perfLine(v) {
    const p = PERF[v.addr.toLowerCase()];
    if (!p || v.retired) return "";
    const age = p.days < 1 ? `${Math.max(1, Math.round(p.days * 24))}h` : `${Math.round(p.days)}d`;
    const r = p.vsHold * 100, sign = r >= 0 ? "+" : "−", cls = r >= 0 ? "up" : "down";
    return `<div class="perf" title="Value of one vault share now vs simply holding the tokens the vault started with, both at today's prices. Includes earned fees, price moves (impermanent loss) and the performance fee.">
      <span><i>Since launch · ${age}</i><b class="${cls}">${sign}${Math.abs(r).toFixed(Math.abs(r) < 1 ? 2 : 1)}%</b><small>vs just holding</small></span>
      <span><i>Fees earned</i><b>${usd(p.feesUsd)}</b><small>for depositors</small></span></div>`;
  }

  // ------------------------------------------------------------------ V5 single-sided vaults
  const QUOTES = new Set(["HYPE", "WHYPE", "USDC", "USDT", "USDT0", "USDE"]);
  const isQuote = (sym) => QUOTES.has(String(sym).toUpperCase());
  /** what the vault holds (sells) and what it receives (buys) */
  const launchTokens = (v) => {
    const t0 = tokenCache[v.c0], t1 = tokenCache[v.c1];
    return v.side === 0 ? { held: t0, other: t1, hi: 0 } : { held: t1, other: t0, hi: 1 };
  };
  /** the range as prices of the held token, in the other token (low → high) */
  function launchPrices(v) {
    const t0 = tokenCache[v.c0], t1 = tokenCache[v.c1];
    const p = (t) => tickPrice(t, t0.dec, t1.dec);              // currency1 per currency0
    return v.side === 0 ? [p(v.lower), p(v.upper), p(v.tick)] : [1 / p(v.upper), 1 / p(v.lower), 1 / p(v.tick)];
  }
  const pausedWord = PAUSED ? "Deposits paused" : "Paused";
  /** V9: why this vault takes no deposit right now (null = it does, or it is not a V9 vault) */
  const waiting = (v) => (!v.v9 || !v.official || v.to || PAUSED ? null : v.snap && LATE ? delayed(v) : V9.closed(v));
  const delayed = (v) => ({ key: "delayed", button: "Waiting for live numbers", badge: "Live numbers delayed",
    text: `The Elysium network is slow to answer. These numbers are from ${new Date(v.snap * 1000).toLocaleString("en-GB", { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" })}. Deposits wait until the live ones are here.` });
  /** the wallet's part of a vault while it is still being read */
  const youWait = (v) => V9ON && !!W.address && !known(v);
  /** the Deposit button on cards, rows and the vault page: off with the reason while the vault takes no deposits */
  const depBtn = (i, off, label = "Deposit") => {
    const w = !PAUSED && waiting(VAULTS[i]);
    return PAUSED || w ? `<button class="btn dep-off" type="button" disabled>${PAUSED ? "Deposits paused" : w.button}</button>`
      : `<button class="btn gold" data-dep="${i}" ${off ? "disabled" : ""}>${label}</button>`;
  };
  /** Withdraw is on for everybody with shares, also when they are all parked in an order: the dialog then helps to get them back first */
  const wdBtn = (v, i) => `<button class="btn${V9ON && (v.retired || v.to) && v.mine + v.parked > 0n ? " gold" : ""}" data-wd="${i}" ${v.mine + v.parked > 0n || youWait(v) ? "" : "disabled"}>Withdraw</button>`;
  const toolsName = (v) => (v.cl ? (VLIST.autoOk(v) ? "Auto-buy &amp; stop-loss" : "Stop-loss") : VLIST.autoOk(v) ? "Income, Auto-buy &amp; stop-loss" : "Stop-loss &amp; income");      // no income switch on v3-style pools
  const toolsBtn = (v, i) => (v.v7 && window.V7 && C.exits && !toolsIn(v) ? `<button class="btn" data-tools="${i}">${toolsName(v)}</button>` : "");
  const showPaused = () => show(`<h3>Deposits paused</h3><p class="sub">${V9ON ? "Vault deposits are paused at the moment." : "Vault deposits are paused while we do a full security review, followed by an external audit."} Withdrawals stay open.</p>
    <button class="btn full" type="button" data-ui="close">Close</button>`);
  /** what the wallet has in a vault, shares parked in an order included: 0 to 1 */
  const isEmpty = (v) => v.supply <= (v.v9 ? V9.locked(v) : 0n);   // V9 keeps its locked starter shares after everybody left
  const shareOf = (v) => (v.supply > 0n ? Number(v.mine + v.parked) / Number(v.supply) : 0);
  const youLine = (v, share) => `${(share * 100).toFixed(share < 0.01 ? 4 : 2)}% of vault${v.parked > 0n ? ` · ${v.mine > 0n ? "part" : "all"} parked ${parkedIn(v)}` : ""}`;
  const parkedIn = (v) => (!v.autos.length ? "in an order" : !v.orders.length ? "in Auto-buy" : "in an order and Auto-buy");
  function launchCard(v, i) {
    const t0 = tokenCache[v.c0], t1 = tokenCache[v.c1];
    const { held, other } = launchTokens(v);
    const [lo, hi, now] = launchPrices(v);
    const mineLauncher = W.address && v.launcher && W.address === v.launcher.toLowerCase();
    const pending = !v.retired && v.cap === 0n && !mineLauncher;
    const inRange = v.tick >= v.lower && v.tick < v.upper;
    const reached = v.side === 0 ? v.tick >= v.upper : v.tick < v.lower;
    const tvl = vaultValue(v);
    const share = shareOf(v);
    const buyWall = isQuote(held.sym) && !isQuote(other.sym);
    const what = buyWall
      ? `Buys ${esc(other.sym)} as it dips, from ${num(1 / lo)} down to ${num(1 / hi)} ${esc(held.sym)}`
      : `Sells ${esc(held.sym)} only into buyers, from ${num(lo)} up to ${num(hi)} ${esc(other.sym)}`
        + (v.mode === 1 ? (v.closed ? `. Sold out and locked in: the proceeds stay put` : `; once sold out, the proceeds are locked in`)
          : v.mode === 2 ? `; the range moves up with the price and never back down`
          : v.mode === 3 ? `; it moves up with the price and puts the proceeds to work just below it, like a pool` : "");
    const state = v.retired ? ["soon", "Retired"] : pending ? ["soon", "Awaiting approval"] : v.closed ? ["in", "Locked in"] : v.paused ? ["out", pausedWord]
      : inRange ? ["in", "Trading"] : reached ? ["in", "Fully converted"] : ["soon", "Waiting for price"];
    return `<article class="vault${v.supply === 0n ? " is-new" : ""}">
      <div class="pair"><h3>${esc(t0.sym)} / ${esc(t1.sym)}</h3><span class="fee-tag">${feeLabel(v.fee)}${v.hooks !== NATIVE ? " · reviewed hook" : ""}${detailLink(v)}</span></div>
      <span class="badges"><span class="badge ${v.official ? "official" : "community"}">${v.official ? "Official" : "Community"}</span>${MODE_BADGE[v.mode] ? `<span class="badge anymix">${MODE_BADGE[v.mode]}</span>` : ""}<span class="badge ${state[0]}"><i class="dot"></i>${state[1]}</span></span>
      ${v.retired ? `<p class="sub">Older vault version · withdraw only.</p>` : PAUSED ? "" : `<p class="depwith"><span>Deposit with</span><b>${esc(held.sym)}</b> only. No swap.</p>`}
      <div class="vstats">
        <div><dt>Deposits</dt><dd>${v.supply === 0n ? "New" : usd(tvl)}</dd><small>${v.supply === 0n ? (PAUSED ? "no deposits yet" : "be the first") : `${num(toUnits(v.total0, t0.dec))} ${esc(t0.sym)} + ${num(toUnits(v.total1, t1.dec))} ${esc(t1.sym)}`}</small></div>
        <div><dt>Now</dt><dd>${num(now)}</dd><small>${esc(other.sym)} per ${esc(held.sym)}</small></div>
        <div><dt>You</dt><dd>${W.address && share > 0 ? usd(tvl != null ? tvl * share : null) : "—"}</dd><small>${W.address ? (share > 0 ? youLine(v, share) : mineLauncher ? "you opened it" : "no shares yet") : "connect wallet"}</small></div>
      </div>
      ${rangeBar(v)}
      <p class="range-cap">${what}.</p>
      ${v.official ? "" : `<p class="warn-line">Opened by <a href="${C.explorer}/address/${v.launcher}" target="_blank" rel="noopener">${window.UI.short(v.launcher)}</a>. Not reviewed by Pactolus.</p>`}
      ${pending && !PAUSED ? `<p class="warn-line">Others can deposit once Pactolus has reviewed it.</p>` : ""}
      ${toolsBox(v, i)}
      <div class="acts">
        ${v.retired ? "" : depBtn(i, v.paused || pending, pending ? "Not open yet" : "Deposit")}
        ${wdBtn(v, i)}${toolsBtn(v, i)}
      </div>
    </article>`;
  }

  /** deposit into a single-sided vault: the held token alone while nothing traded, both in ratio after */
  async function openLaunchDeposit(v) {
    if (PAUSED) return showPaused();
    if (!W.address) return window.UI.openWallets(() => openLaunchDeposit(v));
    const T = [tokenCache[v.c0], tokenCache[v.c1]], C2 = [v.c0, v.c1];
    const k = v.side;                                                   // the held token's index
    const me = W.address;                                              // the account these balances belong to
    const bal = await Promise.all([balanceOf(v.c0, me), balanceOf(v.c1, me)]);
    const GAS = 5n * 10n ** 16n;
    const spend = (i) => C2[i] === NATIVE ? (bal[i] > GAS ? bal[i] - GAS : 0n) : bal[i];
    const single = v.supply === 0n || (k === 0 ? v.total1 === 0n : v.total0 === 0n);
    const ratio = v.total0 > 0n ? Number(v.total1) / Number(v.total0) : 0;  // raw token1 per raw token0
    show(`<h3>Deposit · ${esc(T[0].sym)} / ${esc(T[1].sym)}</h3>
      <p class="sub">${single ? `Single-sided: only ${esc(T[k].sym)} goes in. Nothing is swapped and the price does not move.`
        : `Trades already converted part of this vault, so a deposit takes both tokens in its current ratio. Nothing is swapped.`}</p>
      ${[0, 1].filter((i) => !single || i === k).map((i) => `<label class="field"><span>${esc(T[i].sym)} <button type="button" data-lmax="${i}">Balance ${num(toUnits(bal[i], T[i].dec))}</button></span>
        <input id="la${i}" inputmode="decimal" placeholder="0.0"></label>`).join("")}
      <ol class="flow-steps" id="lsteps"></ol>
      <p class="err" id="lst"></p>
      <button class="btn gold full" type="button" id="lgo">Deposit</button>
      <p class="note muted">Withdraw any time for your share of both tokens and the fees.</p>`);
    const d = [10 ** T[0].dec, 10 ** T[1].dec], st = $("#lst");
    const other = (i, x) => (i === 0 ? x * d[0] * ratio / d[1] : x * d[1] / ratio / d[0]);
    if (!single) for (const i of [0, 1]) $("#la" + i).addEventListener("input", () => {
      const x = parseFloat($("#la" + i).value); $("#la" + (1 - i)).value = isFinite(x) && ratio > 0 ? +other(i, x).toPrecision(8) : "";
    });
    $("#dlgBody").querySelectorAll("[data-lmax]").forEach((b) => b.addEventListener("click", () => {
      let i = +b.dataset.lmax;
      if (!single && isFinite(other(i, toUnits(spend(i), T[i].dec))) && other(i, toUnits(spend(i), T[i].dec)) > toUnits(spend(1 - i), T[1 - i].dec)) i = 1 - i;
      $("#la" + i).value = Math.floor(toUnits(spend(i), T[i].dec) * 1e6 * 0.997) / 1e6;
      $("#la" + i).dispatchEvent(new Event("input"));
    }));
    $("#lsteps").innerHTML = [0, 1].filter((i) => C2[i] !== NATIVE && (!single || i === k)).map((i) => `<li><b>Approve ${esc(T[i].sym)} for the vault (if needed)</b></li>`).join("") + "<li><b>Deposit</b></li>";
    $("#lgo").addEventListener("click", async () => {
      const go = $("#lgo");
      try {
        const m = [0, 1].map((i) => ($("#la" + i) ? fromUnits($("#la" + i).value || "0", T[i].dec) : 0n));
        if (m[0] === 0n && m[1] === 0n) throw new Error("Enter an amount.");
        if (m[0] > bal[0] || m[1] > bal[1]) throw new Error("Amount is above your balance.");
        go.disabled = true;
        for (const i of [0, 1]) if (C2[i] !== NATIVE && m[i] > 0n) await ensureAllowance(C2[i], v.addr, m[i], (t) => (st.textContent = t), me);
        st.textContent = "Confirm the deposit in your wallet…";
        await sendTx({ to: v.addr, value: v.c0 === NATIVE ? m[0] : 0n, data: SEL.deposit + enc.uint(m[0]) + enc.uint(m[1]) + enc.uint(0n) + enc.addr(me), from: me });
        st.innerHTML = `<span class="ok">Deposited. Nothing was swapped; your ${esc(T[k].sym)} waits in the range.</span>`;
        loadVaults(); document.dispatchEvent(new Event("pactolus:stats"));
      } catch (e) {
        const sel = (String(e.data || e.message).match(/0x[0-9a-f]{8}/i) || [])[0]?.toLowerCase();
        st.textContent = sel === "0xa9e46fb8" ? "The price has moved into this range, so it now needs both tokens. Reopen the dialog."
          : sel === "0xa4875a49" ? "This vault is not open for deposits yet." : friendly(e);
        go.disabled = false;
      }
    });
  }

  /** the 24h-fee estimate, capped: on a thin pool a few big trades make it swing into silly numbers */
  const EST_TIP = "Estimate from the last 24h of pool fees at this vault's range width, after the performance fee. On a thin pool a few large trades make it swing a lot; it is not what depositors actually earned.";
  const aprPlain = (a) => (a == null ? "—" : a > 3 ? "&gt;300%" : pct(a));
  const aprTxt = (a) => (a == null ? "—" : `<span${a > 3 ? ` class="capped"` : ""} title="${EST_TIP}">${aprPlain(a)}</span>`);
  /** realised: swap fees depositors actually earned over the last 7 days ÷ the average deposits, annualised (indexer) */
  const REAL_TIP = "Fees this vault actually earned for depositors over the last 7 days (after the performance fee), divided by its average deposits over that time, annualised. Price moves (impermanent loss) not included.";
  function yieldOf(v) {
    const s = STATS[v.addr.toLowerCase()];
    return { real: s && s.realised7d != null ? s.realised7d / 100 : null, real30: s && s.realised30d != null ? s.realised30d / 100 : null,
      days: s ? s.realisedDays || 0 : 0, fees7: s ? s.fees7dUsd : null, hist: (s && s.hist) || [], est: estApr(v), tracked: !!(s && "realisedDays" in s) };
  }
  const realTxt = (r) => `<span title="${REAL_TIP}">${pct(r)}</span>`;
  /** the headline yield for compact rows: realised when we have a week of it, else the capped estimate */
  const headYield = (v) => { if (PAUSED || (V9ON && v.retired)) return ["", "", "", ""]; const y = yieldOf(v); return y.real != null ? [realTxt(y.real), "earned 7d", pct(y.real), REAL_TIP] : [aprTxt(y.est), "est. APR", aprPlain(y.est), EST_TIP]; };
  /** in the app's lists each card links to the vault's own view (#v/<address>); not on that view itself or in the embed */
  let LINK_DETAILS = false;
  const detailLink = (v) => (LINK_DETAILS ? ` · <a href="#v/${v.addr}">details</a>` : "");
  /** what a depositor can bring, in plain words: the first thing that tells two vaults on the same pair apart */
  function depositWith(v) {
    if (v.retired) return "";
    const B = (t) => `<b>${esc(t.sym)}</b>`;
    if (v.v9) return v.supply > V9.locked(v)
      ? `${two(v, B, ", ")} or both. No swap needed.`
      : `${two(v, B, " + ")} for the first deposit, then either one alone, too.`;
    if (v.anyRatio) return v.supply > 1000n
      ? `${two(v, B, ", ")} or both, in any mix. No swap.`
      : `${two(v, B, " + ")} for the first deposit, then any mix with no swap.`;
    return `${two(v, B, " + ")}, or one of them and the site swaps half for you.`;
  }
  // main range out, but the reserve range (leftover tokens) is in range: still earning fees
  const reserveIn = (v) => v.v4 && v.limitL > 0n && v.tick >= v.limitLower && v.tick < v.limitUpper;
  function pairCard(v, i) {
    const t0 = tokenCache[v.c0], t1 = tokenCache[v.c1];
    const inRange = v.tick >= v.lower && v.tick < v.upper;
    const pending = v.v4 && !v.retired && v.cap === 0n;   // community vault not approved yet (deposit cap 0)
    const tvl = vaultValue(v), y = yieldOf(v);
    const share = shareOf(v);
    const capLeft = v.cap > v.supply ? Number(v.cap - v.supply) / Number(v.cap || 1n) : 0;
    const perShare = !isEmpty(v) && tvl != null ? tvl / Number(v.supply) : null;
    const capUsd = perShare != null ? Number(v.cap) * perShare : null;
    const empty = isEmpty(v), first = firstRoom(v);
    const warming = v.cv && !v.cvOpened, wait = waiting(v);
    const opensIn = warming ? Math.max(0, v.cvOpensAt - Date.now() / 1000) : 0;
    const status = v.stranger ? ["out", "Not a Pactolus vault"] : v.retired ? ["soon", "Retired"] : warming ? ["soon", opensIn > 60 ? `Opens in ${opensIn >= 3600 ? Math.floor(opensIn / 3600) + "h " : ""}${Math.ceil(opensIn % 3600 / 60)}m` : "Opening"]
      : wait ? ["soon", wait.badge] : pending ? ["soon", v.v9 ? "Not open yet" : "Awaiting approval"] : v.paused ? ["out", pausedWord] : empty ? ["soon", "New"]
      : inRange ? ["in", "Earning"] : reserveIn(v) ? ["in", "Earning · reserve"] : ["out", "Re-centring"];
    return `<article class="vault${empty && !v.retired ? " is-new" : ""}">
      ${venueTag(v)}
      <div class="pair"><h3>${pair(v)}</h3><span class="fee-tag">${vfee(v)}${width(v)}${detailLink(v)}</span></div>
      <span class="badges">${v.v4 && !v.retired ? `<span class="badge ${v.official ? "official" : "community"}">${v.official ? "Official" : "Community"}</span>` : ""}${v.anyRatio && !v.retired ? `<span class="badge anymix" title="Deposit only one token, or any mix, with no swap">Any mix</span>` : ""}${v.next && v.official && !v.retired ? `<a class="badge audited" href="/audit" title="Zero Cool audited this vault's contracts. An audit lowers the risk, it doesn't remove it.">Audited</a>` : ""}<span class="badge ${status[0]}"><i class="dot"></i>${status[1]}</span></span>
      ${v.stranger ? `<p class="sub">Not a Pactolus vault: somebody else opened it. Withdraw only here.</p>` : v.retired ? `<p class="sub">Older vault version · withdraw only.</p>`
        : PAUSED || v.to ? "" : `<p class="depwith"><span>Deposit with</span>${depositWith(v)}</p>`}
      <div class="vstats">
        <div><dt>Deposits</dt><dd>${empty ? "New" : usd(tvl)}</dd><small>${empty ? (PAUSED ? "no deposits yet" : first?.usd ? `room for about ${usd(first.usd)}` : "be the first") : capUsd != null && !PAUSED && !(V9ON && v.retired) ? `of ~${usd(capUsd)} cap` : ""}</small></div>
        ${PAUSED || (V9ON && v.retired) ? "" : y.real != null
          ? `<div><dt>Earned 7d</dt><dd class="apr-hi">${realTxt(y.real)}</dd><small>APR, realised · est. ${aprTxt(y.est)}</small></div>`
          : `<div><dt>Est. APR</dt><dd class="apr-hi">${aprTxt(y.est)}</dd><small>${y.tracked || PERF[v.addr.toLowerCase()] ? `Earned: new · tracking${y.days ? ` (${y.days.toFixed(1)}d)` : ""}` : "24h fees, if in range"}</small></div>`}
        <div><dt>You</dt><dd>${youWait(v) ? "…" : W.address ? (share > 0 ? usd(tvl != null ? tvl * share : null) : "—") : "—"}</dd><small>${youWait(v) ? "reading your shares" : W.address ? (share > 0 ? youLine(v, share) : "no shares yet") : "connect wallet"}</small></div>
      </div>
      ${rangeBar(v)}
      <p class="range-cap">Range ${pxRange(v, v.lower, v.upper)}${v.v4 && v.limitL > 0n && !v.retired ? ` · <i class="k-limit"></i> reserve for the leftover token` : ""}</p>
      ${perfLine(v)}
      ${v.official || v.retired || !v.v4 ? "" : `<p class="warn-line">Opened by <a href="${C.explorer}/address/${v.creator}" target="_blank" rel="noopener">${window.UI.short(v.creator)}</a>. Not reviewed by Pactolus: ${v.cv ? "a Montra launch token, be cautious and only deposit what you can lose" : "check the pool before you deposit"}.${warming && !PAUSED ? " Deposits open after a 2-hour warm-up, if the price holds." : ""}</p>`}
      ${v.nest && v.paused && !PAUSED && !(V9ON && v.retired) ? `<p class="warn-line">Paused. We pause this vault when Nest changes the pool's hook, until we have tested the new code. You can still withdraw.</p>` : ""}
      ${wait ? `<p class="wait-line">${wait.text}</p>` : ""}${moveLine(v)}
      ${PAUSED || wait || v.to ? "" : pending ? `<p class="warn-line">Deposits open once Pactolus has reviewed this vault.</p>` : !v.retired && !empty && capLeft < 0.05 ? `<p class="warn-line">Deposit cap nearly reached.</p>` : ""}
      ${v.retired || PAUSED || v.to ? "" : `<details class="calc"><summary>Estimate earnings · holds ${two(v, (t, k) => `${num(toUnits(k ? v.total1 : v.total0, t.dec))} ${esc(t.sym)}`, " + ")}</summary>
        <label>If I deposit <span class="calc-in">$<input data-calc="${i}" type="number" min="1" step="100" value="1000" inputmode="decimal"></span></label>
        <p class="calc-out" id="calc${i}"></p></details>`}
      ${toolsBox(v, i)}
      <div class="acts">
        ${v.retired || v.to ? "" : `${depBtn(i, v.paused || pending, pending ? "Not open yet" : "Deposit")}`}
        ${wdBtn(v, i)}${toolsBtn(v, i)}
      </div>
    </article>`;
  }

  /** writes the page's HTML only when it changed, so a refresh does not flicker or close what is open. True if written */
  function put(el, html) {
    if (el.drawn === html) return false;
    el.innerHTML = html; el.drawn = html;
    return true;
  }

  /** home page: one line per live vault, linking to the Vaults page */
  function renderVaultMini() {
    const el = $("#vaultMini");
    if (!el) return;
    if (!C.factory) { el.innerHTML = `<p class="muted">Vaults are opening soon.</p>`; return; }
    if (!VAULTS.length) { put(el, `<p class="muted">${NONE ? "The first vaults open soon." : "Loading vaults…"}</p>`); return; }
    put(el, VAULTS.filter((v) => !v.retired && !v.hidden && !hiddenCommunity(v)).map((v) => {
      const inRange = v.tick >= v.lower && v.tick < v.upper, empty = isEmpty(v);
      // same words as the cards in the app; the type tells two vaults on one pair apart
      return `<a class="mini-row" href="/app#v/${v.addr}"><b>${pair(v, "/")}</b><span>${vfee(v)}${width(v)}${v.launch ? " · single-sided" : v.anyRatio ? " · any mix" : ""}${v.tag ? ` · ${esc(v.tag)}` : ""}${v.next && v.official && !v.retired ? " · ✓ audited" : ""}</span>
        <span>${empty ? "New" : usd(vaultValue(v)) + " deposited"}</span>${v.launch ? `<span class="apr-hi"></span>` : ((h) => `<span class="apr-hi" title="${h[3]}">${h[2]}${h[1] === "earned 7d" ? " 7d" : ""}</span>`)(headYield(v))}<span class="go-arrow">${PAUSED ? "deposits paused" : waiting(v) ? waiting(v).badge.toLowerCase() : v.paused ? "paused" : inRange || empty || v.launch ? "→" : "re-centring"}</span></a>`;
    }).join("") || (V9ON ? `<p class="muted">The first vaults open soon.</p>` : ""));
  }

  // what kind of vault it is decides where it sits, so similar vaults are never confused
  const GROUPS = [
    ["official", "Pactolus vaults", (V9ON ? "Run by Pactolus." : "Run and reviewed by Pactolus.") + " Two tokens, one auto-managed range; fees are folded back in."],
    ["community", "Community vaults", "Opened by other users. Same keeper and safety limits as ours, but the pool and tokens are not reviewed by us."],
    ["launch", "Single-sided vaults", "One token only: a sell wall above the price or a buy wall below it. Nothing is swapped on deposit."],
    ["old", "Other vaults", "Vaults outside our current list that you hold shares in. Withdraw only: take your funds out here any time."],
  ];
  // community vaults are hidden for now (official vaults only); holders still see theirs to withdraw
  function hiddenCommunity(v) { return !C.communityFactory && v.v4 && !v.official && !v.retired; }
  const groupOf = (v) => (v.retired ? "old" : v.launch ? "launch" : v.v4 && !v.official ? "community" : "official");
  const cardOf = ([v, i]) => (v.launch ? launchCard(v, i) : pairCard(v, i));
  const groupBlock = (title, blurb, list) => `<div class="vgroup"><div class="vgroup-head"><h2>${title} <small>${list.length}</small></h2><p>${blurb}</p></div>
    <div class="vault-grid">${list.map(cardOf).join("")}</div></div>`;

  // ------------------------------------------------------------------ the app (/app): category bar left, its vaults right
  // each category: [eyebrow, title, what it is, create action on top of the page]
  const VIEWS = {
    pactolus: ["Two tokens · run by Pactolus", "Pactolus vaults", "Our own vaults. Two tokens in one auto-managed " + (C.shown.length ? "" : "Uniswap v4 ") + "range: the keeper moves it when the price drifts and folds the fees back in. " + (V9ON ? "You can bring one token or both. Audited by Zero Cool. Bugs are still possible, so each vault has a deposit cap." : "\"Any mix\" vaults take just one token, with no swap."), null],
    community: ["Two tokens · opened by users", "Community vaults", "Vaults other users opened for their pairs. Same keeper and safety limits as ours, but we haven't reviewed the pool or the tokens: check them before you deposit.",
      ["pair", "+ Open a vault for any pair", "Earn part of its performance fee as the creator"]],
    single: ["One token", "Single-sided vaults", "Hold one token on one side of the price. A sell wall above the price sells only into buyers; a buy wall below it buys the dips. Nothing is swapped on deposit.",
      ["launch", "+ Create a single-sided vault", "Launching a token? No HYPE needed"]],
    old: ["Withdraw only", "Other vaults", "Vaults outside our current list that your wallet holds shares in. They take no deposits here; withdraw whenever you like.", null],
    mine: ["You", "My vaults", "Every vault you hold shares in. Beside each one: take its fees with Pactolus Income, or " + (PAUSED ? "cancel a stop-loss / take-profit. New ones are paused." : "set a stop-loss / take-profit.") + (C.autoSets.length ? ` With Auto-buy, your fees buy a token you pick${C.autoOff.length ? ` (not for vaults on ${C.autoOff.join(" and ")})` : ""}.` : ""), null],
    guide: ["Help", "How it works", "", null],
    orders: ["Trade", "Range Orders", "", null],
    ...(C.longPreview === true && { long: ["Trade", "Auto long", "", null] }),   // js/long.js draws it
    ranking: ["Leaderboard", "TVL ranking", "Wallets ranked by what they hold in Pactolus vaults right now, at today's prices. Updated every few minutes.", null],
    swap: ["Trade", "Swap", "Best price from KyberSwap and direct pools. Both are quoted live, and your swap takes whichever pays you more.", null],
    stake: ["PCTLS", "Stake PCTLS", "Stake PCTLS and share the Pactolus vault fees, paid in HYPE and USDC.", null],
  };
  // the creator's cut comes from the factory, so the header never disagrees with the contract
  if ($("#appSide") && C.factory) batchCall([{ to: C.factory, data: SEL.creatorShareBps }]).then(([r]) => {
    const bps = r && r !== "0x" ? Number(dec.uint(r)) : 0;
    if (bps > 0) { VIEWS.community[3][2] = `Earn ${+(bps / 100).toFixed(2)}% of its performance fee as the creator`; if (VAULTS.length) renderVaults(); }
  }).catch(() => {});
  const viewNow = () => { const h = decodeURIComponent(location.hash.slice(1)); return h.startsWith("v/") || VIEWS[h] ? h : "pactolus"; };

  // phones get compact rows (tap → the vault's page) instead of full cards, like most dApps
  const PHONE = matchMedia("(max-width: 760px)");
  PHONE.addEventListener("change", () => { if ($("#appSide") && VAULTS.length) renderVaults(); });
  const ROMAN = ["I","II","III","IV","V","VI","VII","VIII","IX","X","XI","XII","XIII","XIV","XV","XVI","XVII","XVIII","XIX","XX"];
  /** which exchange the vault's pool is on: the first thing on every vault card */
  function venueTag(v) {
    const name = v.tag || (v.nest ? "Nest" : v.v4 ? "Uniswap v4" : "");
    return name ? `<span class="venue ${name === "Uniswap v4" ? "uni" : "nest"}" title="Runs on a ${esc(name)} pool">${esc(name)}</span>` : "";
  }
  function rowCard([v, i], n = 0) {
    const t0 = tokenCache[v.c0], t1 = tokenCache[v.c1], tvl = vaultValue(v), empty = isEmpty(v);
    const pending = !v.retired && v.cap === 0n && !(v.launch && W.address && v.launcher && W.address === v.launcher.toLowerCase());
    const inRange = v.tick >= v.lower && v.tick < v.upper;
    const wait = waiting(v);
    const st = v.stranger ? ["out", "Not a Pactolus vault"] : v.retired ? ["soon", "Retired"] : wait ? ["soon", wait.badge] : pending ? ["soon", v.v9 ? "Not open yet" : "In review"] : v.paused ? ["out", pausedWord] : empty ? ["soon", "New"]
      : v.launch ? ["in", "Live"] : inRange ? ["in", "Earning"] : reserveIn(v) ? ["in", "Earning · reserve"] : ["out", "Re-centring"];
    const kind = v.launch ? (MODE_BADGE[v.mode] || "Single-sided") : v.anyRatio ? "Any mix" : "Two tokens";
    const share = shareOf(v);
    const ini = (t) => esc(String(t.sym).slice(0, 1));
    return `<article class="vrow">
      <div class="vrow-top"><span class="vrow-id">#${n + 1}${venueTag(v)}</span><span class="vrow-st ${st[0]}"><i class="dot"></i>${st[1]}</span></div>
      <a class="vrow-main" href="#v/${v.addr}" aria-label="${pair(v)} vault${width(v)}">
        <span class="pairdots" aria-hidden="true">${two(v, (t) => `<i>${ini(t)}</i>`, "")}</span>
        <span class="vrow-name"><b>${pair(v)}</b><small>${vfee(v)}${width(v)} · ${kind}${v.next && v.official && !v.retired ? ` <span class="badge audited">Audited</span>` : ""}</small></span>
        <span class="vrow-apr">${v.launch ? `<b>${empty ? "New" : usd(tvl)}</b><small>deposits</small>` : `<b>${headYield(v)[0]}</b><small>${headYield(v)[1]}</small>`}</span>
      </a>
      <div class="vrow-foot">
        <span class="vrow-tvl"><small>TVL</small>${empty ? "—" : usd(tvl)}</span>
        ${share > 0 ? `<span class="vrow-mine">You ${usd(tvl != null ? tvl * share : null)}</span>` : ""}
        ${v.retired || v.to ? wdBtn(v, i)
          : `${share > 0 ? wdBtn(v, i) : ""}${depBtn(i, v.paused || pending, pending ? "Soon" : "Deposit")}`}
      </div>
      ${wait ? `<p class="wait-line">${wait.text}</p>` : ""}${moveLine(v)}
      ${v.retired || v.launch || PAUSED || v.to ? "" : `<details class="calc vrow-calc"><summary>Estimate earnings</summary>
        <label>If I deposit <span class="calc-in">$<input data-calc="${i}" type="number" min="1" step="100" value="1000" inputmode="decimal"></span></label>
        <p class="calc-out" id="calc${i}"></p></details>`}
      ${toolsBox(v, i)}
    </article>`;
  }

  let stakeAt = 0, stakeFor = null;
  function renderApp(shown, loading) {
    const view = viewNow(), app = $(".app"), el = $("#vaultList");
    app.dataset.view = view.startsWith("v/") ? "vault" : view;
    const by = (g) => shown.filter(([v]) => groupOf(v) === g && (!v.hidden || (v.to && v.mine + v.parked > 0n)));      // a replaced vault stays there for those who hold it
    const lists = { pactolus: by("official"), community: by("community"), single: by("launch"), old: by("old"), mine: shown.filter(([v]) => v.mine + v.parked > 0n) };
    const hit = view.startsWith("v/") ? shown.find(([v]) => v.addr.toLowerCase() === view.slice(2).toLowerCase()) : null;
    const backTo = hit ? { official: "pactolus", community: "community", launch: "single", old: "old" }[groupOf(hit[0])] : null;
    $("#appSide").querySelectorAll("[data-cat]").forEach((a) => {
      const k = a.dataset.cat, n = lists[k];
      a.classList.toggle("on", k === view || k === backTo);
      const em = a.querySelector("em");
      if (em) em.textContent = loading || (k === "mine" && (!W.address || looking())) ? "" : n ? n.length : "";
      if (k === "old") a.hidden = !n.length;
      if (k === "stake") a.hidden = !C.staking;
      if (k === "single") a.hidden = !C.factoryV5;
      if (k === "community") a.hidden = !C.communityFactory;
    });

    const head = (k) => {
      const [eb, t, p, mk] = VIEWS[k];
      const make = (c) => (PAUSED ? `<button type="button" class="btn dep-off" disabled>Deposits paused</button><small>New vaults can't be opened for now</small>`
        : `<button type="button" class="btn gold" data-create="${c[0]}">${c[1]}</button><small>${c[2]}</small>`);
      const acts = mk ? `<div class="app-create">${make(mk)}</div>`
        : k === "mine" && (C.communityFactory || C.factoryV5) ? `<div class="app-create">${C.communityFactory ? make(VIEWS.community[3]) : ""}${C.factoryV5 ? make(VIEWS.single[3]) : ""}</div>` : "";
      return `<div class="app-head"><div><p class="eyebrow">${eb}</p><h1>${t}</h1>${p ? `<p class="app-desc">${p}</p>` : ""}</div>${acts}</div>`;
    };
    const grid = (list, empty) => (!list.length ? `<div class="app-empty">${empty}</div>`
      : PHONE.matches ? `<div class="vrows">${list.map(rowCard).join("")}</div>` : `<div class="vault-grid">${list.map(cardOf).join("")}</div>`);
    // money in an older vault: say so on every page of the app, wherever its owner lands
    const mineOld = lists.old.filter(([v]) => !v.stranger), oldUsd = mineOld.reduce((a, [v]) => a + (vaultValue(v) || 0) * shareOf(v), 0), nOld = mineOld.length;
    const oldNote = V9ON && nOld && view !== "old" && backTo !== "old" ? `<aside class="old-note"><p><b>You still have ${oldUsd >= 0.01 ? `about ${usd(oldUsd)}` : "shares"} in ${nOld === 1 ? "an older vault" : `${nOld} older vaults`}.</b> ${nOld === 1 ? "It takes" : "They take"} no new deposits. You can withdraw any time.</p><a class="btn gold" href="#old">See and withdraw</a></aside>` : "";
    let html;
    LINK_DETAILS = !view.startsWith("v/");
    const wait = looking();
    if (view.startsWith("v/")) html = !hit && (wait || !namedAt || (linkAddr() && ASKED !== linkAddr()) || NAMED.some((e) => byLink(e.addr))) ? `<p class="muted">Reading this vault…</p>` : !hit ? `<div class="app-empty">This vault isn't listed. <a href="#pactolus">Back to the vaults</a></div>` : vaultDetail(hit, groupOf(hit[0]));
    else if (view === "pactolus") html = head(view) + grid(lists.pactolus, V9ON ? "The first vault opens soon." : "No Pactolus vaults yet.");
    else if (view === "community") html = head(view) + grid(lists.community, "No community vaults yet." + (PAUSED ? "" : " Open the first one with the button above."));
    else if (view === "single") html = head(view) + grid(lists.single, "No single-sided vaults yet." + (PAUSED ? "" : " Create the first one with the button above: one token, no swap."));
    else if (view === "old") html = head(view) + (V9ON && !W.address ? `<div class="app-empty">Connect a wallet to see what you have in other vaults. <button type="button" class="btn gold" id="appConnect">Connect wallet</button></div>`
      : (wait && lists.old.length ? `<p class="muted">Looking for more…</p>` : "") + grid(lists.old, wait ? "Looking for your other vaults…" : "This wallet has nothing in other vaults."));
    else if (view === "mine") {
      const myUsd = lists.mine.reduce((a, [v]) => a + (vaultValue(v) || 0) * shareOf(v), 0);
      html = head(view) + (!W.address ? `<div class="app-empty">Connect a wallet to see your vaults. <button type="button" class="btn gold" id="appConnect">Connect wallet</button></div>`
        : (lists.mine.length ? `<div class="app-tiles"><div><dt>Your deposits</dt><dd>${wait ? "…" : usd(myUsd)}</dd></div><div><dt>Vaults</dt><dd>${wait ? "…" : lists.mine.length}</dd></div></div><div id="myPnl"></div>` : "")
          + grid(lists.mine, wait ? "Reading your vaults…" : `You don't hold shares in any vault yet. <a href="#pactolus">Find one</a>.`));
    } else if (view === "stake") html = head(view) + `<div id="stakeBox"><p class="muted">Reading…</p></div>`;
    else if (view === "ranking") html = head(view) + `<div id="rankBox"><p class="muted">Reading…</p></div>`;
    else if (view === "swap") html = head(view) + `<div id="swapBox"><p class="muted">Loading…</p></div>`;
    else if (view === "orders" || view === "long") html = "";
    else html = head(view);
    html = (view === "orders" || view === "long" ? "" : oldNote) + html;
    const changed = put(el, html);
    if (changed) {
      bindCards(el);
      el.querySelectorAll("[data-v7box]").forEach((box) => { box.innerHTML = window.V7?.cached(VAULTS[box.dataset.v7box]) || box.innerHTML; });
    }
    // the tools read the chain themselves: again only when the vault was read again, never from a snapshot
    const stale = (box, v) => box && box.of !== v && (!W.address || !V9ON || known(v)) && (box.of = v);
    if (hit && view.startsWith("v/") && window.V7 && stale($("#v7tools"), hit[0])) window.V7.mount(hit[0], tokenCache[hit[0].c0], tokenCache[hit[0].c1], loadVaults).catch(() => {});
    if (window.V7) el.querySelectorAll("[data-v7box]").forEach((box) => {
      const v = VAULTS[box.dataset.v7box];
      if (!stale(box, v)) return;
      window.V7.mount(v, tokenCache[v.c0], tokenCache[v.c1], loadVaults, box).catch(() => { box.innerHTML = `<p class="muted small">The Elysium RPC is busy; reload in a moment.</p>`; });
    });
    if (view === "stake" && window.V7 && (changed || stakeFor !== W.address || Date.now() - stakeAt > 25_000) && (stakeFor = W.address, stakeAt = Date.now())) window.V7.stake($("#stakeBox")).catch(() => { $("#stakeBox").innerHTML = `<p class="muted">The Elysium RPC is busy; reload in a moment.</p>`; });
    if (view === "ranking") renderRanking($("#rankBox"));
    if (view === "mine") renderMine($("#myPnl"));
    if (view === "swap" && changed && window.SWAPR) window.SWAPR.render($("#swapBox"));
    if (changed) el.querySelectorAll("[data-create]").forEach((b) => b.addEventListener("click", () => (b.dataset.create === "launch" ? openLaunchCreate() : openCreate())));
    if (changed) $("#appConnect")?.addEventListener("click", () => window.UI.openWallets());
  }

  /** TVL ranking: wallets by the USD value of their vault shares (data/leaderboard.json, written by the indexer) */
  const NAMES = { "0x4e431a0b9be857419c26bd6fffc9966b9cb7a639": "Pactolus Treasury" };   // known wallets, by name
  async function renderRanking(box) {
    let d;
    try { d = await (await fetch("data/leaderboard.json", { cache: "no-store" })).json(); }
    catch { box.innerHTML = `<div class="app-empty">The ranking isn't available right now. Try again in a minute.</div>`; return; }
    if (!box.isConnected) return;
    const me = (W.address || "").toLowerCase(), list = d.wallets || [];
    if (!list.length) { box.innerHTML = `<div class="app-empty">No deposits yet.${PAUSED ? "" : ` <a href="#pactolus">Be the first</a>.`}</div>`; return; }
    const mine = list.find((w) => w.addr === me);
    const ago = Math.max(0, Math.round((Date.now() / 1000 - d.updated) / 60));
    const fee = (v) => (v == null ? "—" : v < 100 ? "$" + v.toFixed(2) : usd(v));   // fees are small: keep the cents
    const vname = (x, dash = " / ") => { const v = VAULTS.find((y) => y.addr.toLowerCase() === x.vault?.toLowerCase()), twin = v && VAULTS.some((y) => y !== v && y.v9 && pair(y) === pair(v));
      return v && (v.tag || twin) ? `${two(v, (t) => t.sym, " / ")}${twin ? width(v) : ""}${v.tag ? ` · ${v.tag}` : ""}` : x.symbol.replace(/^p/, "").replace("-", dash); };
    const rows = list.map((w) => `<tr class="${w.addr === me ? "you" : ""}">
        <td class="rk">${w.rank <= 3 ? `<span class="medal m${w.rank}">${w.rank}</span>` : w.rank}</td>
        <td><a href="${C.explorer}/address/${w.addr}" target="_blank" rel="noopener">${NAMES[w.addr] ? `<b class="rk-name">${NAMES[w.addr]}</b>` : `<code>${window.UI.short(w.addr)}</code>`}</a>${w.addr === me ? ` <em class="you-tag">You</em>` : ""}</td>
        <td class="rk-v">${w.vaults.map((x) => `<span>${esc(vname(x))}</span>`).join("")}</td>
        <td class="num"><b>${usd(w.usd)}</b></td>
        <td class="num rk-fee"${w.vaults.some((x) => x.feesUsd) ? ` title="${esc(w.vaults.filter((x) => x.feesUsd).map((x) => `${vname(x, "-")}: ${fee(x.feesUsd)}`).join(" · "))}"` : ""}>${fee(w.feesUsd)}</td>
        <td class="num rk-sh"><span class="shbar"><i style="width:${Math.max(2, w.share * 100).toFixed(1)}%"></i></span>${(w.share * 100).toFixed(1)}%</td>
      </tr>`).join("");
    box.innerHTML = `<div class="app-tiles">
        <div><dt>Vault TVL</dt><dd>${usd(d.tvl)}</dd></div>
        <div><dt>Wallets</dt><dd>${d.holders ?? list.length}</dd></div>
        <div><dt>Your rank</dt><dd>${mine ? `#${mine.rank}` : me ? "—" : `<button type="button" class="rank-cta" id="rankConnect">Connect</button>`}</dd></div>
      </div>
      <div class="table-wrap rank-wrap"><table class="pools rank">
        <thead><tr><th>#</th><th>Wallet</th><th>Vaults</th><th class="num">Value</th><th class="num">Fees earned</th><th class="num">Share</th></tr></thead>
        <tbody>${rows}</tbody></table></div>
      <p class="muted rank-note">Value = your share of each vault's tokens at today's prices. Fees earned = all the swap fees this wallet's shares have earned in Pactolus vaults since it first deposited, including vaults it has since left, after the performance fee, at today's prices.${d.feesUsd != null ? ` All depositors together: ${fee(d.feesUsd)}.` : ""} Updated ${ago < 1 ? "just now" : `${ago} min ago`}.</p>`;
    $("#rankConnect")?.addEventListener("click", () => window.UI.openWallets());
  }

  /** income mode + stop-loss, shown in the card itself for every V7 vault you hold shares in */
  // (and wherever an order of yours is open, old vaults included: cancelling must always be in reach)
  const toolsIn = (v) => !!(window.V7 && W.address && ((v.v7 && !v.retired && v.mine > 0n) || v.parked > 0n));
  const toolsBox = (v, i) => (toolsIn(v) ? `<div class="v7tools v7in" data-v7box="${i}"><p class="muted small">Reading your ${v.income ? "Income and " : ""}stop-loss…</p></div>` : "");

  /** realised vs estimated yield, for the vault's own page */
  function yieldRows(v, row) {
    if (PAUSED) return "";   // no yield figures while nobody can deposit
    const y = yieldOf(v);
    const r7 = y.real != null ? `<b>${realTxt(y.real)}</b> APR · ${usd(y.fees7)} in fees for depositors over the last 7 days`
      : y.tracked ? `New · tracking (${y.days.toFixed(1)} days so far; shown from 2 days)` : "Not tracked yet";
    const r30 = y.real30 != null ? `<b>${pct(y.real30)}</b> APR` : y.tracked ? "Shown from 10 days of tracking" : "—";
    return row("Earned (7d)", r7) + row("Earned (30d)", r30)
      + row("Est. APR", `${aprTxt(y.est)} <small class="muted">from the last 24h of pool fees, if in range${y.est > 3 ? "; thin pool, take with salt" : ""}</small>`);
  }

  /** a tiny SVG line: pts = [[t, value]]; zero = draw a baseline at 0 (for vs-hold) */
  function spark(pts, fmt, zero) {
    const W_ = 300, H = 56, P = 4;
    const ts = pts.map((p) => p[0]), vs = pts.map((p) => p[1]);
    let lo = Math.min(...vs, ...(zero ? [0] : [])), hi = Math.max(...vs, ...(zero ? [0] : []));
    if (hi - lo < 1e-9) { hi += Math.abs(hi) * 0.05 || 1; lo -= Math.abs(lo) * 0.05 || 1; }
    const t0 = ts[0], t1 = ts[ts.length - 1] || t0 + 1;
    const x = (t) => P + (t - t0) / ((t1 - t0) || 1) * (W_ - 2 * P), y = (val) => H - P - (val - lo) / (hi - lo) * (H - 2 * P);
    const line = pts.map((p) => `${x(p[0]).toFixed(1)},${y(p[1]).toFixed(1)}`).join(" ");
    const last = vs[vs.length - 1], cls = zero ? (last >= 0 ? "up" : "down") : "";
    const base = zero ? y(0) : H - P;
    return `<svg class="spark-svg ${cls}" viewBox="0 0 ${W_} ${H}" preserveAspectRatio="none" role="img" aria-label="from ${fmt(vs[0])} to ${fmt(last)}">
      ${zero ? `<line class="spark-zero" x1="${P}" x2="${W_ - P}" y1="${base.toFixed(1)}" y2="${base.toFixed(1)}"/>` : ""}
      <polygon class="spark-area" points="${x(t0).toFixed(1)},${base.toFixed(1)} ${line} ${x(t1).toFixed(1)},${base.toFixed(1)}"/>
      <polyline class="spark-line" points="${line}"/></svg>`;
  }
  const dayFmt = (t) => new Date(t * 1000).toLocaleDateString("en-US", { month: "short", day: "numeric" });
  const signPct = (r) => `${r >= 0 ? "+" : "−"}${Math.abs(r * 100).toFixed(Math.abs(r) < 0.01 ? 2 : 1)}%`;
  function histBox(v) {
    const h = yieldOf(v).hist;
    const tvl = h.filter((p) => p.tvl != null).map((p) => [p.t, p.tvl]), vs = h.filter((p) => p.vs != null).map((p) => [p.t, p.vs]);
    if (tvl.length < 2) return PERF[v.addr.toLowerCase()] ? `<p class="muted small">History chart appears after a few hours of tracking.</p>` : "";
    const span = `${dayFmt(tvl[0][0])} – ${dayFmt(tvl[tvl.length - 1][0])}`;
    return `<div class="vhist"><h3>History <small>${span}</small></h3>
      <div class="spark"><header><i>Deposits</i><b>${usd(tvl[tvl.length - 1][1])}</b></header>${spark(tvl, usd)}</div>
      ${vs.length >= 2 ? `<div class="spark"><header><i title="One share now vs simply holding the vault's launch tokens, at the prices of each moment. Includes fees, price moves and the performance fee.">vs just holding</i><b class="${vs[vs.length - 1][1] >= 0 ? "up" : "down"}">${signPct(vs[vs.length - 1][1])}</b></header>${spark(vs, signPct, true)}</div>` : ""}
    </div>`;
  }

  /** My vaults: each position's value now vs holding the tokens deposited (data/positions.json, from the indexer) */
  let PNL = {};
  async function renderMine(box) {
    const me = (W.address || "").toLowerCase();
    if (!box || !me) return;
    if (!box.innerHTML && PNL.me === me) box.innerHTML = PNL.html;     // the page was redrawn: no gap while the file is asked for
    let d;
    try { d = await (await fetch("data/positions.json", { cache: "no-store" })).json(); } catch { box.innerHTML = ""; return; }
    if (!box.isConnected) return;
    const list = ((d.wallets || {})[me] || []).filter((p) => VAULTS.some((v) => v.addr.toLowerCase() === p.vault));
    if (!list.length) { box.innerHTML = `<p class="muted small">Profit vs holding shows up here a few minutes after your first deposit.</p>`; return; }
    const ago = Math.max(0, Math.round((Date.now() / 1000 - d.updated) / 60));
    const sgn = (x) => `<b class="${x >= 0 ? "up" : "down"}">${x >= 0 ? "+" : "−"}${usd(Math.abs(x))}</b>`;
    let tot = 0;
    const rows = list.map((p) => {
      const v = VAULTS.find((x) => x.addr.toLowerCase() === p.vault);
      const all = p.vsHoldUsd + p.realisedUsd;
      tot += all;
      return `<tr><td><a href="#v/${v.addr}">${pair(v)}${width(v)}${v.tag ? ` · ${esc(v.tag)}` : ""}</a><small class="muted"> · deposited ${two(v, (t, k) => `${num(k ? p.dep1 : p.dep0)} ${esc(t.sym)}`, " + ")}${p.paidUsd != null ? `<br>income paid out ${two(v, (t, k) => `${num(k ? p.paid1 : p.paid0)} ${esc(t.sym)}`, " + ")} (${p.paidUsd < 0.01 ? "under $0.01" : "$" + p.paidUsd.toFixed(2)})` : ""}</small></td>
        <td class="num">${usd(p.usd)}</td><td class="num">${usd(p.holdUsd)}</td><td class="num">${sgn(p.vsHoldUsd)}</td>
        <td class="num">${Math.abs(p.realisedUsd) >= 0.01 ? sgn(p.realisedUsd) : "—"}</td></tr>`;
    }).join("");
    box.innerHTML = `<div class="table-wrap mypnl"><table class="pools">
        <thead><tr><th>Vault</th><th class="num">Now</th><th class="num">If held</th><th class="num">vs holding</th><th class="num" title="On shares you already withdrew: what you got out vs holding their deposited tokens. Income paid out counts here, too">Withdrawn</th></tr></thead>
        <tbody>${rows}</tbody></table></div>
      <p class="muted rank-note">Overall vs just holding the tokens you put in: ${sgn(tot)}. "If held" = the exact tokens you deposited, at today's prices; includes fees earned and price moves.${list.some((p) => p.paidUsd != null) ? " Income paid out is part of the result: it counts like a withdrawal." : ""} Shares sent to another wallet (e.g. a stop-loss order) take their share of the basis with them. Updated ${ago < 1 ? "just now" : `${ago} min ago`}.</p>`;
    PNL = { me, html: box.innerHTML };
  }

  /** one vault on its own: the card plus everything worth checking before depositing */
  /** USD of token k alone that fits into a V9 vault now */
  const oneRoom = (v, k) => { const p = priceUsd(k ? v.c1 : v.c0); return p == null ? null : toUnits(V9.mostOf(v, k), tokenCache[k ? v.c1 : v.c0].dec) * p; };
  /** what the uneven part of a deposit pays */
  const oneFee = (v) => `${(v.oneFee / 100).toFixed(2)}%`;
  /** a vault that has been replaced: one line on its card, and the two steps on its own page */
  const moveLine = (v) => (!v.to ? "" : LINK_DETAILS ? `<p class="wait-line">There is a new version of this vault. <a href="#v/${v.addr}">How to move</a></p>`
    : E ? `<p class="wait-line">There is a new version of this vault. To move, withdraw here and deposit there.</p>` : "");
  function moveBox(v, i) {
    if (!v.to) return "";
    const j = VAULTS.findIndex((x) => x.addr === v.to), n = VAULTS[j], out = !!W.address && known(v) && v.mine + v.parked === 0n, w = n && waiting(n);
    return `<div class="vfacts-box move-box"><h3>Move to the new vault</h3>
        <p>There is a new version of this vault. This one takes no new deposits. Your shares stay yours, and you can withdraw any time.</p>
        <ol class="flow-steps"><li class="${out ? "done" : "now"}"><b>Withdraw</b><small>${out ? "You have nothing left in this vault." : "Both tokens come to your wallet."}</small>${out ? "" : wdBtn(v, i)}</li>
          <li class="${out ? "now" : ""}"><b>Deposit into the new vault</b><small>Same form as before. <a href="#v/${v.to}">See the new vault</a></small>${n ? depBtn(j, n.paused || n.cap === 0n) : ""}</li></ol>
        ${w && !out ? `<p class="wait-line">The new vault takes no deposits right now. Wait with step 1 until it does.</p>` : ""}
        <p class="muted small">You confirm each step in your wallet. Between the two your tokens are in your wallet and earn no fees. Income and stop-loss settings do not move along: set them again in the new vault.${!n || !VLIST.autoOk(v) ? "" : VLIST.autoOk(n) ? " Auto-buy does not move along either: start it again there." : " Auto-buy does not work with the new vault yet."}</p></div>`;
  }
  function aloneTxt(v) {
    const sym = (k) => esc(tokenCache[k ? v.c1 : v.c0].sym), no = order(v).filter((k) => V9.moved(v, k)), yes = order(v).filter((k) => !no.includes(k));
    return `Pays ${oneFee(v)} to the other holders.${yes.length ? ` Room today: about ${yes.map((k) => `${usd(oneRoom(v, k))} in ${sym(k)}`).join(" or ")}` : ""}${no.length
      ? `${yes.length ? "." : ""} After the recent price move the vault does not take ${no.map(sym).join(" or ")} alone right now. Both tokens in the vault's own mix always work` : ""}`;
  }
  function vaultDetail([v, i], g) {
    const t0 = tokenCache[v.c0], t1 = tokenCache[v.c1], pool = poolFor(v);
    const back = { official: "pactolus", community: "community", launch: "single", old: "old" }[g];
    const row = (k, val) => `<tr><th>${k}</th><td>${val}</td></tr>`;
    const link = (a) => `<a href="${C.explorer}/address/${a}" target="_blank" rel="noopener"><code>${window.UI.short(a)}</code></a>`;
    return `<p class="crumb"><a href="#${back}">← ${VIEWS[back][1]}</a></p>
      <div class="vd-bar">${v.retired || v.to ? "" : depBtn(i, v.paused || (v.cap === 0n && !v.launch))}
        ${wdBtn(v, i)}${toolsBtn(v, i)}</div>
      <div class="vdetail">${moveBox(v, i)}${cardOf([v, i])}
        <div class="vfacts-box"><h3>About this vault</h3><table class="spec">
          ${row("Type", v.launch ? `Single-sided (${esc((MODE_BADGE[v.mode] || "fixed range").toLowerCase())})` : v.v9 ? "Two tokens · bring one or both" : v.anyRatio ? "Two-sided · any mix" : "Two-sided")}
          ${row("Pool", `${pair(v)} · ${v.tag ? esc(v.tag) : "Uniswap v4"} · ${vfee(v)}${v.cl ? ` now, ${esc(v.tag)} can change it · ${link(v.pool)}` : ""}${pool ? ` · <a href="${window.PM.poolUrl(pool.id)}" target="_blank" rel="noopener">chart</a>` : ""}`)}
          ${row("Vault contract", link(v.addr))}
          ${row(v.v9 ? "Run by" : "Reviewed", v.official ? v.v9 ? "Pactolus" : "Yes, run by Pactolus" : v.launch || v.creator ? "No, opened by " + link(v.launch ? v.launcher : v.creator) : "No")}
          ${row("Performance fee", `${(v.perf / 100).toFixed(0)}% of swap fees earned; nothing on deposit or withdrawal${v.nest ? ". Before that, Nest keeps 10% of the pool's fees" : ""}`)}
          ${v.launch ? "" : yieldRows(v, row)}
          ${v.v9 && v.nine ? row("Fee goes to", `${v.nine.feeTo.toLowerCase() === (v.next && C.nextOn ? C.next : C.v9).feeRouter.toLowerCase() ? "The fee router, for PCTLS stakers" : "Another address"} · ${link(v.nine.feeTo)}`) : ""}
          ${v.v9 && v.nine && v.official && !PAUSED && !waiting(v) && !v.to && v.supply > V9.locked(v) ? row("One token alone", aloneTxt(v)) : ""}
          ${v.v9 ? row("Outside audit", v.next ? `Zero Cool, December 2026 · <a href="/audit">see the findings</a>` : "Not of this version") : ""}
          ${row("Withdraw", "Any time, even when paused")}
        </table>
        ${histBox(v)}
        <p class="muted small">${v.next ? "Capped. An audit lowers the risk, it does not remove it." : "Unaudited and capped."} <a href="#guide">How it works and the risks</a></p></div>
        ${window.V7 && !v.retired && !toolsIn(v) ? window.V7.tools(v) : ""}
      </div>`;
  }

  function renderVaults() {
    renderVaultMini();
    const el = $("#vaultList");
    if (!el) return;
    if (!C.factory) {
      // pre-launch: show which pools the first vaults will target
      const picks = (DEPTH?.pools || []).filter((p) => !p.hooks && !p.thin && p.apr)
        .sort((a, b) => b.fees24h - a.fees24h).slice(0, 3);
      el.innerHTML = `<article class="vault"><div class="pair"><h3>The treasury is being built</h3><span class="badge soon">Opening soon</span></div>
        <p class="sub">Vaults move your range for you. They go live after a final review; until then you can provide liquidity directly in these pools. ${picks.length ? "Front-runners, by fees earned today:" : ""}</p>
        ${picks.map((p) => `<a class="pick" href="${window.PM.poolUrl(p.id)}"><dl class="kv"><div><dt>${esc(p.t0.sym)} / ${esc(p.t1.sym)} · ${feeLabel(p.fee)}</dt><dd>${usd(p.fees24h)} fees</dd></div>
          <div><dt>Est. APR ±5%</dt><dd>${pct(p.apr)}</dd></div></dl></a>`).join("")}</article>`;
      return;
    }
    if (!VAULTS.length) {
      // the guide needs no chain data: show it right away, also while the vaults load or the RPC is busy
      if ($("#appSide")) { if (["guide", "orders", "long"].includes(viewNow())) return renderApp([], true); $(".app").dataset.view = "loading"; }
      if (!NONE) { put(el, `<p class="muted">Loading vaults…</p>`); return; }
    }
    const shown = VAULTS.map((v, i) => [v, i]).filter(([v]) => embedShows(v) && !(E && v.hidden && !v.to) && !(v.retired && !(v.mine + v.parked > 0n)) && !(hiddenCommunity(v) && !(v.mine + v.parked > 0n)));
    if ($("#appSide")) { renderApp(shown); return; }
    const html = GROUPS.map(([g, title, blurb]) => {
      const list = shown.filter(([v]) => groupOf(v) === g);
      if (!list.length) return "";
      return groupBlock(title, blurb, list);
    }).join("") || `<p class="muted">No vaults to show here yet.</p>`;
    const note = E && V9ON && VAULTS.some((v) => v.retired && !v.stranger && v.mine + v.parked > 0n) ?
      `<aside class="old-note"><p><b>You still have shares in an older vault.</b> It takes no new deposits. You can withdraw any time.</p><a class="btn gold" href="https://pactolus.fun/app#old" target="_blank" rel="noopener">See and withdraw</a></aside>` : "";
    if (put(el, note + html)) bindCards(el);
  }

  function bindCards(el) {
    el.querySelectorAll("[data-dep]").forEach((b) => b.addEventListener("click", () => openDeposit(VAULTS[b.dataset.dep])));
    // earnings calculator on each card
    const calc = (inp) => {
      const v = VAULTS[inp.dataset.calc], amount = parseFloat(inp.value) || 0, r = estFor(v, amount), out = $("#calc" + inp.dataset.calc);
      const tvl = vaultValue(v), perShare = !isEmpty(v) && tvl != null ? tvl / Number(v.supply) : null;
      const room = perShare != null ? Number(v.cap > v.supply ? v.cap - v.supply : 0n) * perShare : null;
      out.innerHTML = !r ? `<span class="muted">No estimate for this pool right now.</span>`
        : r.thin ? `<span class="muted">This pool is too thin for an honest estimate.</span>`
        : `≈ <b>${usd(r.day)}</b> a day · <b>${usd(r.month)}</b> a month · est. <b>${pct(r.apr)}</b> APR`
          + `<br><small class="muted">You'd hold ${(r.share * 100).toFixed(1)}% of the vault. Based on the last 24h of fees while price was in the vault's range; price moves (impermanent loss) not included.`
          + (room != null && amount > room ? ` Only about ${usd(room)} of room is left under the cap.` : "") + `</small>`;
    };
    el.querySelectorAll("[data-calc]").forEach((inp) => { inp.addEventListener("input", () => calc(inp)); calc(inp); });
    el.querySelectorAll("[data-wd]").forEach((b) => b.addEventListener("click", () => openWithdraw(VAULTS[b.dataset.wd])));
    el.querySelectorAll("[data-tools]").forEach((b) => b.addEventListener("click", () => {
      const v0 = VAULTS[b.dataset.tools], go = async () => { const v = await fresh(v0, toolsName(v0)); if (v) window.V7.open(v, tokenCache[v.c0], tokenCache[v.c1], loadVaults); };
      W.address ? go() : window.UI.openWallets(go);
    }));
  }

  // ------------------------------------------------------------------ dialogs
  const { show } = window.UI;
  const dlg = $("#dlg");

  async function balanceOf(token, who) {
    if (token === NATIVE) return BigInt(await window.ETH.rpc("eth_getBalance", [who, "latest"]));
    const [r] = await batchCall([{ to: token, data: SEL.balanceOf + enc.addr(who) }]);
    return dec.uint(r);
  }

  async function ensureAllowance(token, spender, amount, status, me = W.address) {
    if (token === NATIVE) return;
    const [r] = await batchCall([{ to: token, data: SEL.allowance + enc.addr(me) + enc.addr(spender) }]);
    if (dec.uint(r) >= amount) return;
    status(`Approve ${tokenCache[token].sym} in your wallet…`);
    await sendTx({ to: token, data: SEL.approve + enc.addr(spender) + enc.uint(amount), from: me });
  }

  /** Vault deposit. Pay with both tokens, or with only one: type a dollar amount, and one click runs it all
   *  — the Troy Router buys the part of the other token the vault needs (0.15% Pactolus fee on
   *  that swap, see config), approvals happen as needed, then both go into the vault at its ratio. */
  async function openDeposit(v) {
    if (PAUSED) return showPaused();
    if (V9ON && !(v.v9 && v.official && !v.to)) return;                         // earlier vaults and strangers' vaults: withdraw only
    if (waiting(v)) return show(`<h3>${waiting(v).badge}</h3><p class="sub">${waiting(v).text}</p><button class="btn full" type="button" data-ui="close">Close</button>`);
    if (v.launch) return openLaunchDeposit(v);
    if (!W.address) return window.UI.openWallets(() => openDeposit(v));
    if (!known(v) && V9ON) { const now = await fresh(v, `Deposit · ${pair(v)}`); return now && openDeposit(now); }
    const LP = window.LP, CFG = window.PACTOLUS;
    const t0 = tokenCache[v.c0], t1 = tokenCache[v.c1], T = [t0, t1], C2 = [v.c0, v.c1];
    const px = [priceUsd(v.c0), priceUsd(v.c1)];                       // USD per whole token
    const key = { currency0: v.c0, currency1: v.c1, fee: v.fee, tickSpacing: v.ts, hooks: v.hooks };
    // a v3-style pool is out of the swap router's reach: a swap for such a vault goes through the direct HYPE / USDC pools
    const pool = !v.cl ? depthOf(v) : DEPTH?.pools.filter((p) => !p.hooks && p.t0.addr === v.c1 && p.t1.addr === v.c0).sort((a, b) => (b.L || 0) - (a.L || 0))[0];
    // a vault holding only the locked starter shares (everyone withdrew) is empty again: no-swap deposits
    // can be at most 20% of what's inside, so it first needs a balanced deposit, exactly like a new vault
    const seeded = v.supply > V9.locked(v);
    const LIMITS = v.v9 && seeded && v.nine ? [V9.mostOf(v, 0), V9.mostOf(v, 1)] : null;   // V9: how much of one token alone fits now, raw
    const S = { mode: null, bal: [0n, 0n], noswap: !!v.anyRatio && seeded, picked: false };
    const mix = !!v.anyRatio && seeded;                 // any mix needs a first, balanced deposit to price against
    const sp = Number(v.sqrtP) / 2 ** 96, pRaw = sp * sp;
    // swap fee in millionths: a dynamic-fee pool (Montra) stores the flag 0x800000, not a fee, so use what it
    // actually charged over the last 24h (fallback 1%)
    const DYN = 0x800000, eff = pool && pool.vol24h > 0 ? Math.round(pool.fees24h / pool.vol24h * 1e6) : 0;
    const swapFee = v.fee & DYN ? (eff > 0 && eff < 200_000 ? eff : 10_000) : v.cl ? pool?.fee ?? 3000 : v.fee;
    // V6: one token can go in as it is; the unbalanced part may be at most 20% of the vault per deposit
    const vaultUsd = vaultValue(v), oldCap = vaultUsd != null ? vaultUsd * 0.2 : null;
    const capFor = (k) => (LIMITS ? (px[k] ? toUnits(LIMITS[k], T[k].dec) * px[k] : null) : oldCap);
    // V9: one token alone fits only up to a daily part of the vault. In a small vault that is next to nothing, so "swap part of it" is on there from the start
    const SMALL = 25, tight = (k) => !!v.v9 && seeded && capFor(k) != null && capFor(k) < SMALL;
    const moved = (k) => !!LIMITS && V9.moved(v, k, LIMITS[k]);          // one token alone is not taken at all, after a big price move
    const start = () => { if (v.v9 && !S.picked && S.mode !== "both") S.noswap = mix && !tight(S.mode); };
    // ratio the vault takes deposits at: token1 raw per token0 raw (its holdings, or its range when empty)
    let ratio;
    if (v.supply > (v.v9 ? V9.locked(v) : 0n) && v.total0 > 0n) ratio = Number(v.total1) / Number(v.total0);
    else { const sa = Math.pow(1.0001, v.lower / 2), sb = Math.pow(1.0001, v.upper / 2); const x0 = 1 / sp - 1 / sb, x1 = sp - sa; ratio = x0 > 0 ? x1 / x0 : Infinity; }
    const WH = (CFG.whype || "").toLowerCase(), wi = C2.findIndex((c) => c.toLowerCase() === WH);
    const me = W.address;                                               // every step belongs to this account; a change stops the flow
    const readBal = async () => {
      S.bal = await Promise.all([balanceOf(v.c0, me), balanceOf(v.c1, me)]);
      if (wi >= 0) S.hype = await balanceOf(NATIVE, me);
      if (v.cl) S.wrapped = await balanceOf(CFG.whype, me).catch(() => 0n);
    };
    await readBal();
    const GAS = 5n * 10n ** 16n;                                         // keep 0.05 HYPE for gas
    const spendable = (i) => C2[i] === NATIVE ? (S.bal[i] > GAS ? S.bal[i] - GAS : 0n) : S.bal[i];
    const nat = C2.indexOf(NATIVE), h0 = nat === 1 ? 1 : 0, h1 = 1 - h0;  // where HYPE is, if it is one of the two
    S.mode = S.bal[h1] > 0n && S.bal[h0] <= GAS * 2n && nat >= 0 ? h1 : S.bal[0] > 0n && S.bal[1] > 0n && px[0] && px[1] &&
      toUnits(S.bal[h1], T[h1].dec) * px[h1] > 5 ? "both" : h0;           // default: pay with HYPE
    if (v.tag && nat < 0 && S.mode === 0 && S.bal[0] === 0n && S.bal[1] > 0n) S.mode = 1;
    const feeBps = Number(CFG.swapFeeBps || 0), feeTo = CFG.swapFeeRecipient;
    const quote = (side, inRaw) => {                                     // inside the pool's active liquidity
      const f = 1 - swapFee / 1e6, dx = Number(inRaw) * f, L = pool?.L || 0;
      if (!(L > 0)) return { out: side === 0 ? dx * pRaw : dx / pRaw, impact: 0 };
      if (side === 0) { const n = L * sp / (L + dx * sp); return { out: L * (sp - n), impact: 1 - (n / sp) ** 2 }; }
      const n = sp + dx / L; return { out: L * (1 / sp - 1 / n), impact: 1 - (sp / n) ** 2 };
    };

    function render(keep) {
      start();
      const capUsd = S.mode === "both" ? null : capFor(S.mode);
      const modes = [...order(v).map((k) => [k, `Only ${esc(T[k].sym)}`]), ["both", pair(v, " + ")]], first = firstRoom(v);
      const one = S.mode !== "both", i = S.mode;
      show(`<h3>Deposit · ${pair(v)}${width(v)}</h3>
        ${first ? `<p class="wait-line">This vault is still empty. Its deposit cap leaves room for ${first.usd != null ? `about <b>${usd(first.usd)}</b> right now: ` : ""}at most ${two(v, (t, k) => `${num(toUnits(first.raw[k], t.dec))} ${esc(t.sym)}`, " together with ")}.</p>` : ""}
        ${v.cl && S.wrapped >= 10n ** 15n ? `<div class="field wrapbox"><span>You also have ${num(toUnits(S.wrapped, 18))} WHYPE (wrapped HYPE, 1:1). Unwrap it if you want to deposit it.</span>
          <div class="wraprow"><button type="button" class="btn sm" id="unwrapGo">Unwrap to HYPE</button></div><small class="muted" id="wrapSt"></small></div>` : ""}
        ${wi >= 0 ? `<div class="field wrapbox"><span>This pool uses WHYPE (wrapped HYPE, 1:1). You have ${num(toUnits(S.hype || 0n, 18))} HYPE and ${num(toUnits(S.bal[wi], 18))} WHYPE.</span>
          <div class="wraprow"><input id="wrapIn" inputmode="decimal" placeholder="HYPE to wrap"><button type="button" class="btn sm" id="wrapGo">Wrap to WHYPE</button></div>
          <small class="muted" id="wrapSt"></small></div>` : ""}
        <div class="field"><span>Pay with</span><div class="zoom paywith" role="group">${modes.map(([m, l]) => `<button type="button" data-mode="${m}" class="${String(m) === String(S.mode) ? "on" : ""}">${l}</button>`).join("")}</div></div>
        ${one ? `${mix ? `<label class="field check"><input type="checkbox" id="noswap" ${S.noswap ? "checked" : ""}> <span>No swap: put ${esc(T[i].sym)} in as it is. ${v.v9 ? `The part that does not match the vault's mix pays ${oneFee(v)} to the other holders.${capUsd != null ? ` ${moved(i) ? `Not possible right now, after the recent price move.` : tight(i) ? `This vault is still small, so there is room for only about ${usd(capUsd)} this way today.` : `Room right now: about ${usd(capUsd)}. It refills over 24 hours.`}` : ""}` : `Nothing is sold; 0.3% of it goes to the vault's other holders instead of swap fees.${capUsd != null ? ` Up to about ${usd(capUsd)} at a time; above that, part is swapped instead.` : ""}`}</span></label>` : ""}
            <label class="field"><span>Amount (USD) <button type="button" id="maxUsd">Max ${usd(Math.min(toUnits(spendable(i), T[i].dec) * (px[i] || 0), S.noswap ? Infinity : roomUsd()))}</button></span>
            <input id="usdIn" inputmode="decimal" placeholder="10" value="${keep || 10}"></label>
            <p class="note" id="eq"></p>`
          : two(v, (t, k) => `<label class="field"><span>${esc(t.sym)} <button type="button" data-max="${k}">Balance ${num(toUnits(S.bal[k], t.dec))}</button></span><input id="a${k}" inputmode="decimal" placeholder="0.0"></label>`, "")}
        <ol class="flow-steps" id="steps"></ol>
        ${v.v9 ? `<p class="note" id="get"></p><div class="ways" id="ways" hidden></div>` : ""}
        <p class="err" id="st"></p>
        <button class="btn gold full" type="button" id="go">Deposit</button>
        ${v.v9 ? `<p class="note muted">The contracts have not been audited by an outside firm yet. Deposit only what you can afford to lose.</p>` : ""}
        <p class="note muted">${one && S.noswap
          ? `Nothing is swapped. The vault takes your ${esc(T[i].sym)} as it is and its keeper puts it to work; ${v.v9 ? "your shares are priced at the least favourable of the recent prices, so nobody can enter at the cost of the others." : "the shares are priced at the worse of the pool price and the keeper's reference price."}`
          : one
          ? `One click does it all: the Troy Router buys the ${esc(T[1 - i].sym)} the vault needs with part of your ${esc(T[i].sym)} (pool fee ${feeLabel(v.cl ? swapFee : v.fee)}${feeTo && feeBps ? ` + ${(feeBps / 100).toFixed(2)}% Pactolus fee` : ""} on that part; refused below 99% of the quote), then everything goes into the vault. Confirm each step in your wallet.`
          : mix ? `Both amounts go in fully, in any mix. The part that doesn't match the vault's ratio pays ${oneFee(v)} to its other holders.`
          : `Both tokens go in at the vault's current ratio.${nat >= 0 ? " Unused HYPE is refunded in the same transaction." : ""}${v.anyRatio ? v.cl ? " The first deposit goes in at the ratio of the vault's range. After that any mix works." : " This vault is empty: the first deposit sets the ratio, after that any mix works." : ""}`}</p>`);
      if (v.v9 && !seeded && one) $("#steps").insertAdjacentHTML("beforebegin", `<p class="note">This vault is still empty. Its first deposit needs both tokens, so part of your ${esc(T[i].sym)} is swapped into ${esc(T[1 - i].sym)} for you.</p>`);
      $("#dlgBody").querySelectorAll("[data-mode]").forEach((b) => b.addEventListener("click", () => { S.mode = b.dataset.mode === "both" ? "both" : +b.dataset.mode; render(); }));
      $("#unwrapGo")?.addEventListener("click", async () => {
        const ws = $("#wrapSt"), b = $("#unwrapGo");
        try {
          b.disabled = true; ws.textContent = "Confirm in your wallet…";
          await sendTx({ to: CFG.whype, data: "0x2e1a7d4d" + enc.uint(S.wrapped), from: me });   // WHYPE.withdraw(amount)
          await readBal(); render();
        } catch (e) { ws.textContent = friendly(e); b.disabled = false; }
      });
      $("#wrapGo")?.addEventListener("click", async () => {
        const ws = $("#wrapSt"), b = $("#wrapGo");
        try {
          const amt = fromUnits(($("#wrapIn").value || "0").trim(), 18);
          if (amt <= 0n) throw new Error("Enter how much HYPE to wrap.");
          if (amt + GAS > (S.hype || 0n)) throw new Error("Keep a little HYPE for gas: that's more than you can wrap.");
          b.disabled = true; ws.textContent = "Confirm the wrap in your wallet…";
          await sendTx({ to: CFG.whype, data: "0xd0e30db0", value: amt, from: me });   // WHYPE.deposit()
          await readBal(); render();
          $("#wrapSt").innerHTML = `<span class="ok">Wrapped. Your WHYPE is ready to deposit.</span>`;
        } catch (e) { ws.textContent = friendly(e); b.disabled = false; }
      });
      if (one) {
        $("#noswap")?.addEventListener("change", (e) => { S.noswap = e.target.checked; S.picked = true; render(v.v9 && $("#usdIn").value); });
        $("#usdIn").addEventListener("input", preview);
        $("#maxUsd").addEventListener("click", () => { $("#usdIn").value = (Math.floor(Math.min(toUnits(spendable(i), T[i].dec) * (px[i] || 0), S.noswap ? Infinity : roomUsd() * 0.99) * 100) / 100).toString(); preview(); });
      } else {
        const d = [10 ** t0.dec, 10 ** t1.dec], a0 = $("#a0"), a1 = $("#a1");
        // never scientific notation (3.6e-7): the amount parser reads plain decimals only
        const plain = (n) => { const t = String(+n.toPrecision(8)); return /e/i.test(t) ? n.toFixed(18).replace(/\.?0+$/, "") : t; };
        // a vault that takes any mix: filling in one side suggests the other, but never overwrites what was typed there
        let typed = [false, false];
        const own = (k) => { typed[k] = true; return v.v9 && mix && typed[1 - k]; };
        a0.addEventListener("input", (e) => { if (e.isTrusted && own(0)) return preview(); const x = parseFloat(a0.value); a1.value = isFinite(x) && isFinite(ratio) ? plain(x * d[0] * ratio / d[1]) : ""; preview(); });
        a1.addEventListener("input", (e) => { if (e.isTrusted && own(1)) return preview(); const x = parseFloat(a1.value); a0.value = isFinite(x) && ratio > 0 ? plain(x * d[1] / ratio / d[0]) : ""; preview(); });
        // Max: as much as both balances allow at the vault's ratio (the clicked side, or less if the other side runs out)
        $("#dlgBody").querySelectorAll("[data-max]").forEach((b) => b.addEventListener("click", () => {
          let k = +b.dataset.max;
          const o = 1 - k, need = toUnits(spendable(k), T[k].dec) * (k === 0 ? ratio * d[0] / d[1] : d[1] / ratio / d[0]);
          if (spendable(o) === 0n && spendable(k) > 0n) {   // none of the other token: pay with this one alone (part is swapped)
            S.mode = k; render(); $("#maxUsd").click();
            $("#st").textContent = `You have no ${T[o].sym}, so this pays with ${T[k].sym} only: part of it is swapped into ${T[o].sym} for you.`;
            return;
          }
          if (isFinite(need) && need > toUnits(spendable(o), T[o].dec)) k = o;     // the other token is the limit
          $("#a" + k).value = Math.floor(Math.min(toUnits(spendable(k), T[k].dec) * 0.997, roomOf(k) * 0.99) * 1e6) / 1e6;  // a hair under, for the 0.3% drift headroom
          $("#a" + k).dispatchEvent(new Event("input"));
        }));
      }
      preview();
      $("#go").addEventListener("click", go);
    }

    /** one-token plan from the dollar amount: how much to swap, what comes back, the steps */
    function swapPlan() {
      const i = S.mode, dollars = Math.max(0, parseFloat($("#usdIn").value) || 0);
      if (!px[i]) return { err: "No price for this token right now." };
      let have = fromUnits((dollars / px[i]).toFixed(Math.min(T[i].dec, 12)), T[i].dec);
      if (have > spendable(i)) return { err: `You have ${usd(toUnits(spendable(i), T[i].dec) * px[i])} of ${T[i].sym} to spend (keeping a little HYPE for gas).`, have };
      const swapIn = BigInt(Math.floor(LP.zapSplit(have, i, ratio === Infinity ? 0 : 1, ratio === Infinity ? 1 : ratio, pRaw, swapFee)));
      const q = quote(i, swapIn), feeOut = feeTo ? q.out * feeBps / 10_000 : 0;
      return { i, have, dollars, swapIn, out: q.out - feeOut, impact: q.impact, minOut: BigInt(Math.floor(q.out * 0.99)) };
    }

    /** V9: what the cap leaves room for: of token k when both go in at the vault's ratio (whole tokens), and in dollars */
    function roomOf(k) {
      const f = firstRoom(v), left = v.cap > v.supply ? v.cap - v.supply : 0n;
      if (!v.v9 || (!seeded && !f)) return Infinity;
      return toUnits(f ? f.raw[k] : (k ? v.total1 : v.total0) * left / v.supply, T[k].dec);
    }
    const roomUsd = () => (px[0] == null || px[1] == null || roomOf(0) === Infinity ? Infinity : roomOf(0) * px[0] + roomOf(1) * px[1]);
    const overCap = () => ({ err: `That is more than the vault's deposit cap leaves room for${roomUsd() < Infinity ? ` (about ${usd(roomUsd())})` : ""}. Deposit less.` });
    /** V9: what this deposit gets, or why it does not fit. Same sums as the vault. */
    function v9Quote(m0, m1) {
      const f = firstRoom(v);
      if (f && m0 > f.raw[0] && m1 > f.raw[1]) return overCap();
      if (!v.v9 || !seeded || (m0 === 0n && m1 === 0n)) return {};
      const q = V9.quote(v, m0, m1), room = v.cap > v.supply ? v.cap - v.supply : 0n, k = m0 === 0n ? 1 : 0, alone = m0 === 0n || m1 === 0n;
      if (q.refused) return alone && moved(k)
        ? { ways: ["swap", "both"], err: `The price has moved a lot, so the vault does not take ${T[k].sym} alone right now. It counts a single token at the least favourable price of the past days, and you would get too little for it. This ends by itself, within about a week. The vault's own mix always works. ${mixTxt(m0, m1)}` }
        : alone
        ? { ways: ["swap", "both"], err: `The vault has room for only about ${capFor(k) != null ? usd(capFor(k)) : "a small amount"} of ${T[k].sym} alone right now. This works for any amount up to the vault's cap:` }
        : { ways: ["match"], err: `These two amounts are too far from the vault's mix. ${mixTxt(m0, m1)}` };
      if (q.shares > room) return overCap();
      const part = Number(q.shares) / Number(v.supply + q.shares), inUsd = px[0] != null && px[1] != null ? toUnits(m0, t0.dec) * px[0] + toUnits(m1, t1.dec) * px[1] : null;
      const cost = inUsd != null && vaultUsd != null ? inUsd - part * (vaultUsd + inUsd) : null;
      return { text: `You get about ${(part * 100).toFixed(part < 0.01 ? 4 : 2)}% of the vault.${cost > 0.005 ? ` Cost of bringing an uneven mix: about ${usd(cost)}, paid to the other holders.` : ""}`, ways: alone && q.takeover ? ["swap", "both"] : null };
    }
    /** the worth of these amounts, split in the vault's own mix, raw */
    function inMix(m0, m1) {
      const whole = Number(v.total0) * pRaw + Number(v.total1), part = whole > 0 ? (Number(m0) * pRaw + Number(m1)) / whole : 0;
      return held().map((x) => BigInt(Math.floor(Number(x) * part)));
    }
    /** what the vault holds, without a token that is next to nothing (V9.dustPart): the vault does not count that one either */
    function held() {
      const a = Number(v.total0) * pRaw, b = Number(v.total1), dust = (a + b) / Number(V9.dustPart(v));
      return [a <= dust ? 0n : v.total0, b <= dust ? 0n : v.total1];
    }
    const mixFor = (m0, m1) => trim(...inMix(m0, m1).map((n, j) => (n > spendable(j) ? spendable(j) : n)));   // as far as the wallet has both
    const mixOf = (m0, m1) => { const m = inMix(m0, m1); return order(v).filter((k) => m[k] > 0n).map((k) => `${num(toUnits(m[k], T[k].dec))} ${T[k].sym}`).join(" + "); };
    function mixTxt(m0, m1) {
      const worth = px[0] != null && px[1] != null ? toUnits(m0, t0.dec) * px[0] + toUnits(m1, t1.dec) * px[1] : null;
      return `For ${worth != null ? usd(worth) : "this amount"} that is ${mixOf(m0, m1)}:`;
    }
    /** V9: buttons for the ways that do work, shown when the amounts typed do not fit */
    function showWays(ways) {
      const el = $("#ways"), k = S.mode;
      el.hidden = !ways;
      if (!ways) return;
      if (k !== "both" && spendable(1 - k) === 0n) ways = ways.filter((w) => w !== "both");   // nothing of the other token in the wallet
      const label = { swap: `Swap part into ${k === "both" ? "" : esc(T[1 - k]?.sym)} for me`, both: `Use ${pair(v, " + ")}`, match: "Match the vault's mix" };
      el.innerHTML = ways.map((w) => `<button class="btn sm" type="button" data-way="${w}">${label[w]}</button>`).join("");
      el.querySelectorAll("[data-way]").forEach((b) => b.addEventListener("click", () => {
        const w = b.dataset.way;
        if (w === "swap") { S.noswap = false; S.picked = true; return render($("#usdIn").value); }
        if (w === "both") {   // the same money, split in the vault's mix, as far as the wallet has both
          const have = swapPlan().have || 0n;
          S.mode = "both"; render();
          return fill(mixFor(k ? 0n : have, k ? have : 0n));
        }
        fill(mixFor(...typedAmounts()));
      }));
    }
    const exact = (x, d) => { const t = x.toString().padStart(d + 1, "0"); return d ? `${t.slice(0, -d)}.${t.slice(-d)}`.replace(/\.?0+$/, "") : t; };
    const fill = (m) => { m.forEach((x, k) => { $("#a" + k).value = x > 0n ? exact(x, T[k].dec) : ""; }); preview(); };
    /** the largest part of these amounts that is exactly in the vault's mix; the rest stays in the wallet */
    function trim(m0, m1) {
      const [h0, h1] = held();
      if (h0 === 0n) return [0n, m1];
      if (h1 === 0n) return [m0, 0n];
      const other = m0 * h1 / h0;
      return other <= m1 ? [m0, other] : [m1 * h0 / h1, m1];
    }
    const typedAmounts = () => [$("#a0"), $("#a1")].map((el, k) => { try { return fromUnits(el.value || "0", T[k].dec); } catch { return 0n; } });

    function preview() {
      const btn = $("#go"), steps = [];
      if (v.v9) {
        const p = S.mode === "both" ? null : S.noswap ? swapPlan() : { err: 1 }, [m0, m1] = S.mode === "both" ? typedAmounts() : p.err ? [0n, 0n] : S.mode === 0 ? [p.have, 0n] : [0n, p.have];
        S.fit = v9Quote(m0, m1);
        if (S.mode !== "both" && !S.noswap && (swapPlan().dollars || 0) > roomUsd()) S.fit = overCap();   // before anything is swapped
        else if (S.mode !== "both" && !S.noswap && moved(S.mode)) {
          const h = swapPlan().have || 0n, k = S.mode;
          if (h > 0n) S.fit = { text: `The price has moved a lot, so the vault does not take ${T[k].sym} alone right now. The vault's own mix always works. For this amount that is about ${mixOf(k ? 0n : h, k ? h : 0n)}. Part of your ${T[k].sym} is swapped to get there${spendable(1 - k) > 0n ? ", or bring both yourself:" : "."}`, ways: ["both"] };
        }
        $("#get").textContent = S.fit.err || S.fit.text || "";
        $("#get").className = S.fit.err ? "note warn-line" : "note";
        showWays(S.fit.ways);
        btn.disabled = !!S.fit.err;
      }
      if (S.mode === "both") {
        steps.push(...[0, 1].filter((k) => C2[k] !== NATIVE).map((k) => `Approve ${T[k].sym} for the vault (if needed)`), "Deposit");
        btn.textContent = "Deposit";
      } else if (S.noswap) {
        const p = swapPlan(), k = S.mode;
        $("#eq").textContent = p.err ? p.err : p.have > 0n ? `= ${num(toUnits(p.have, T[k].dec))} ${T[k].sym}, deposited as it is. No swap.` : "";
        if (C2[k] !== NATIVE) steps.push(`Approve ${T[k].sym} for the vault (if needed)`);
        steps.push("Deposit into the vault");
        btn.textContent = p.dollars ? `Deposit ${usd(p.dollars)}` : "Deposit";
        btn.disabled = !!p.err || !p.have || !!S.fit?.err;
      } else {
        const p = swapPlan(), o = 1 - S.mode;
        $("#eq").textContent = p.err ? p.err : p.have > 0n
          ? `= ${num(toUnits(p.have, T[p.i].dec))} ${T[p.i].sym}: swap ${num(toUnits(p.swapIn, T[p.i].dec))} for about ${num(p.out / 10 ** T[o].dec)} ${T[o].sym} (price impact ${pct(p.impact)}), deposit the rest with it.` : "";
        if (C2[S.mode] !== NATIVE) steps.push(`Approve ${T[S.mode].sym} for the swap (if needed)`);
        steps.push(`Buy ${T[o].sym} with part of your ${T[S.mode].sym}`);
        if (C2[o] !== NATIVE) steps.push(`Approve ${T[o].sym} for the vault (if needed)`);
        if (C2[S.mode] !== NATIVE) steps.push(`Approve ${T[S.mode].sym} for the vault (if needed)`);
        steps.push("Deposit into the vault");
        btn.textContent = p.dollars ? `Deposit ${usd(p.dollars)}` : "Deposit";
        btn.disabled = !!p.err || !p.have || !!S.fit?.err;
      }
      $("#steps").innerHTML = steps.map((t, k) => `<li id="sx${k}"><b>${esc(t)}</b></li>`).join("");
    }

    const mark = (k, cls) => { const li = $("#sx" + k); if (li) li.className = cls; };

    async function depositAmounts(m0, m1, exact, stepBase, say) {
      if (m0 === 0n && m1 === 0n) throw new Error("Enter an amount.");
      if (m0 > S.bal[0] || m1 > S.bal[1]) throw new Error("Amount is above your balance.");
      if (v.v9) return depositV9(m0, m1, stepBase, say);
      if (v.anyRatio && !seeded && v.supply > 0n && v.total0 > 0n && v.total1 > 0n) {
        // emptied vault (only dust and the locked starter shares): it takes a deposit only in exactly its own
        // ratio, so put in the largest exact multiple of what it holds; the rest stays in the wallet
        const k = m0 / v.total0 < m1 / v.total1 ? m0 / v.total0 : m1 / v.total1;
        if (k === 0n) throw new Error("This vault is empty again and needs both tokens for its next deposit.");
        m0 = k * v.total0; m1 = k * v.total1; exact = true;
      }
      // a hair of headroom for price drift between reading and mining (never above the balance)
      const max0 = exact || m0 * 1003n / 1000n > S.bal[0] ? m0 : m0 * 1003n / 1000n;
      const max1 = exact || m1 * 1003n / 1000n > S.bal[1] ? m1 : m1 * 1003n / 1000n;
      let minShares = 0n;
      if (v.anyRatio && v.supply > 0n) {   // V6: value the whole deposit against the whole vault at the pool price
        const D = Number(m0) * pRaw + Number(m1), V = Number(v.total0) * pRaw + Number(v.total1);
        if (V > 0) minShares = BigInt(Math.floor(Number(v.supply) * D / V * 0.997 * 0.98));
      } else if (v.supply > 0n) {
        const s0 = v.total0 > 0n ? m0 * v.supply / v.total0 : 2n ** 255n;
        const s1 = v.total1 > 0n ? m1 * v.supply / v.total1 : 2n ** 255n;
        minShares = (s0 < s1 ? s0 : s1) * 99n / 100n;   // 1%: caps what a sandwich inside the price band can take
      }
      let k = stepBase;
      for (const [c, m] of [[v.c0, max0], [v.c1, max1]]) if (c !== NATIVE) { mark(k, "now"); await ensureAllowance(c, v.addr, m, say, me); mark(k++, "done"); }
      const depData = SEL.deposit + enc.uint(max0) + enc.uint(max1) + enc.uint(minShares) + enc.addr(me), depValue = v.c0 === NATIVE ? max0 : 0n;
      // dry-run first: a deposit the vault would refuse fails here with a clear message, not as a wallet gas warning
      await window.ETH.rpc("eth_call", [{ from: me, to: v.addr, data: depData, value: "0x" + depValue.toString(16) }, "latest"]);
      mark(k, "now"); say("Confirm the deposit in your wallet…");
      await sendTx({ to: v.addr, value: depValue, data: depData, from: me });
      mark(k, "done");
    }

    /** V9: a vault with deposits takes the amounts as they are; an empty one takes them in its range's ratio and
     *  hands back (HYPE) or never pulls (tokens) the rest. The vault itself says what it would give; at least 99% of that must arrive. */
    async function depositV9(m0, m1, k, say) {
      if (v.cl) return depositCL(m0, m1, k, say);
      for (const [c, m] of [[v.c0, m0], [v.c1, m1]]) if (c !== NATIVE) { mark(k, "now"); if (m > 0n) await ensureAllowance(c, v.addr, m, say, me); mark(k++, "done"); }
      const data = (least) => SEL.deposit + enc.uint(m0) + enc.uint(m1) + enc.uint(least) + enc.addr(me), value = v.c0 === NATIVE ? m0 : 0n;
      say("Checking the deposit…");
      const shares = dec.uint(await window.ETH.rpc("eth_call", [{ from: me, to: v.addr, data: data(0n), value: "0x" + value.toString(16) }, "latest"]));
      if (shares === 0n) throw new Error("This amount is too small.");
      mark(k, "now"); say("Confirm the deposit in your wallet…");
      await sendTx({ to: v.addr, value, data: data(shares * (seeded ? 99n : 97n) / 100n), from: me });
      mark(k, "done");
    }

    /** a vault on a v3-style pool. The least number of shares is worked out here, never taken from the vault's own answer: from the
     *  worth of a share, 1% below it, and for the first deposit from the HYPE put in (one share each), 10% below it. */
    async function depositCL(m0, m1, k, say) {
      const hype = nat ? m1 : m0;
      let least;
      if (seeded) least = V9.quote(v, m0, m1).shares * 99n / 100n;
      else {
        if (!(m0 > 0n && m1 > 0n)) throw new Error("The first deposit needs both tokens.");
        const fits = (nat ? Number(m0) * ratio : Number(m1) / ratio) * 0.999;       // HYPE that the USDC goes with
        least = (fits < Number(hype) ? BigInt(Math.floor(fits)) : hype) * 90n / 100n;
      }
      if (least <= 0n) throw new Error("This amount is too small.");
      for (const [c, m] of [[v.c0, m0], [v.c1, m1]]) if (c !== NATIVE) { mark(k, "now"); if (m > 0n) await ensureAllowance(c, v.addr, m, say, me); mark(k++, "done"); }
      const data = SEL.deposit + enc.uint(m0) + enc.uint(m1) + enc.uint(least) + enc.addr(me), value = nat < 0 ? 0n : hype;
      say("Checking the deposit…");
      if (!seeded) {
        const [s] = await batchCall([{ to: v.addr, data: SEL.totalSupply }]);
        if (!s) throw new Error("The Elysium network is busy right now. Try again in a moment.");
        if (dec.uint(s) !== v.supply) throw new Error("Somebody was faster. Nothing was deposited. Close this window and open it again.");
      }
      const plain = (e) => { const m = String(e?.data || "") + String(e?.message || e);
        return /CapExceeded|0xa4875a49/i.test(m) ? new Error("The vault is full for now. Nothing was deposited.")
          : !seeded && /Slippage|0x7dd37f70/i.test(m) ? new Error("Somebody was faster. Nothing was deposited.") : e; };
      try {
        await window.ETH.rpc("eth_call", [{ from: me, to: v.addr, data, value: "0x" + value.toString(16) }, "latest"]);
        mark(k, "now"); say("Confirm the deposit in your wallet…");
        await sendTx({ to: v.addr, value, data, from: me });
      } catch (e) { throw plain(e); }
      mark(k, "done");
    }

    async function go() {
      if (S.done || S.busy) return S.done && window.UI.close();   // the finished dialog's button only closes it
      const btn = $("#go"), st = $("#st");
      S.busy = true;
      const say = (m) => { st.className = "err"; st.textContent = m; };
      btn.disabled = true;
      try {
        if (v.v9) {   // prices, pause and cap may have changed since the dialog opened: look again before anything is sent
          say("Checking the vault…");
          const [now] = await readState([v.entry]);
          if (!now?.ok) throw new Error("The Elysium network is busy right now. Try again in a moment.");
          if (now.gone) throw new Error("This vault takes no deposits any more. Nothing was sent.");
          if (now.supply > V9.locked(v) && !seeded) throw new Error(`Somebody was faster: this vault is not empty any more${(now.cap - now.supply) * 100n < now.cap ? ", and its small cap is used up" : ""}. Nothing was sent. Close this window and look at the vault again.`);
          if (now.supply <= V9.locked(v) && seeded) throw new Error("This vault just changed. Nothing was sent. Close this window and open it again.");
          Object.assign(v, now);
          const w = V9.closed(v);
          if (w) throw new Error(w.text);
          preview(); btn.disabled = true;
          if (S.fit?.err) throw new Error(S.fit.err);
        } else if (S.noswap && S.mode !== "both" && oldCap != null) {
          const capUsd = oldCap;
          // the vault takes one token as it is only up to ~20% of its size per deposit: above that, swap instead
          const p0 = swapPlan();
          if (!p0.err && p0.dollars > capUsd * 0.9) { S.noswap = false; say(`Above the ~${usd(capUsd)} no-swap limit, so part is swapped first…`); }
        }
        if (S.mode === "both") {
          await depositAmounts(fromUnits($("#a0").value || "0", t0.dec), fromUnits($("#a1").value || "0", t1.dec), false, 0, say);
        } else if (S.noswap) {
          const p = swapPlan();
          if (p.err) throw new Error(p.err);
          if (!p.have) throw new Error("Enter an amount.");
          await depositAmounts(S.mode === 0 ? p.have : 0n, S.mode === 1 ? p.have : 0n, true, 0, say);
        } else {
          const p = swapPlan();
          if (p.err) throw new Error(p.err);
          if (!p.have) throw new Error("Enter an amount.");
          if (p.impact > 0.05) throw new Error("That swap would move the price more than 5%. Try a smaller amount.");
          const t = C2[p.i], o = 1 - p.i;
          let k = 0;
          const TR = window.SWAPR.ROUTER;                                  // the swap goes through the Troy Router, on this vault's pool
          const before = [...S.bal];
          // KyberSwap gets a say too: if it gives more of the other token than the Troy swap (after our fee), use it
          const direct = v.cl ? (await window.SWAPR.direct(t, C2[o], p.swapIn)).best : null, cut = feeTo ? feeBps : 0;
          if (v.cl && direct) { p.minOut = direct.out * 99n / 100n; p.net = direct.out * BigInt(10_000 - cut) / 10_000n; }
          const ky = window.SWAPR.kyberOn ? await window.SWAPR.kyberIfBetter(t, C2[o], p.swapIn, v.cl ? p.net || 0n : BigInt(Math.floor(p.out)), say, me) : null;
          if (v.cl && !ky && !(direct && Number(p.net) > p.out * 0.97)) throw new Error("There is no good price for the swap right now. Nothing was sent. Try again in a moment, or deposit both tokens.");
          if (ky) {
            if (t !== NATIVE) mark(k++, "done");                           // its approval already happened inside kyberIfBetter
            mark(k, "now"); say(`Confirm the swap (${T[p.i].sym} → ${T[o].sym}, via KyberSwap) in your wallet…`);
            await sendTx(ky);
            mark(k++, "done");
          } else {
          if (t !== NATIVE) {                                              // ERC-20 in: a plain approval of this amount
            mark(k, "now");
            const [al] = await batchCall([{ to: t, data: SEL.allowance + enc.addr(me) + enc.addr(TR) }]);
            if (dec.uint(al) < p.swapIn) { say(`Approve ${T[p.i].sym} for the swap in your wallet…`); await sendTx({ to: t, data: SEL.approve + enc.addr(TR) + enc.uint(p.swapIn), from: me }); }
            mark(k++, "done");
          }
          mark(k, "now"); say(`Confirm the swap (${T[p.i].sym} → ${T[o].sym}) in your wallet…`);
          const rBps = feeTo ? Math.min(feeBps, 100) : 0;
          const data = window.SWAPR.encodeSwap({ tokenIn: t, tokenOut: C2[o], amountIn: p.swapIn, minOut: p.minOut * BigInt(10_000 - rBps) / 10_000n,
            recipient: me, deadline: BigInt(Math.floor(Date.now() / 1000) + 1200), ref: feeTo || NATIVE, refBps: rBps,
            legs: direct ? direct.legs.map((l) => ({ kind: 0, amountIn: l.amountIn, key: l.c.key })) : [{ kind: 0, amountIn: p.swapIn, key: { ...key, hooks: key.hooks || NATIVE } }] });
          await sendTx({ to: TR, data, value: t === NATIVE ? p.swapIn : 0n, from: me });
          mark(k++, "done");
          }
          await readBal();
          const got = S.bal[o] - before[o] > 0n ? S.bal[o] - before[o] : 0n;
          let left = p.have - p.swapIn;
          if (left > S.bal[p.i]) left = S.bal[p.i];
          if (C2[p.i] === NATIVE) left = left > 10n ** 15n ? left - 10n ** 15n : 0n;   // tiny margin for gas
          let put = p.i === 0 ? [left, got] : [got, left];
          if (v.v9) {   // the swap may have moved the vault's mix a little: what does not fit any more stays in the wallet
            S.swapped = put;
            const [now] = await readState([v.entry]);
            if (now?.ok && (now.supply > V9.locked(v)) === seeded) Object.assign(v, now);
            const q = seeded && v.nine ? V9.quote(v, ...put) : {};
            if (q.short || q.refused) S.swapped = put = trim(...put);
          }
          await depositAmounts(...put, true, k, say);
        }
        st.className = "ok"; st.innerHTML = `Deposited. Your gold is in the river. See it under <a href="#mine">My vaults</a>.`;
        S.done = true; S.busy = false;
        btn.textContent = "Done"; btn.disabled = false;
        loadVaults(); document.dispatchEvent(new Event("pactolus:stats"));
        return;
      } catch (e) {
        if (S.swapped && st.isConnected) {   // the swap is done, the deposit is not: go on with both tokens, never swap a second time
          const m = S.swapped, why = friendly(e);
          S.swapped = null; S.busy = false; S.mode = "both"; render(); fill(m);
          $("#st").textContent = `${why} The swap went through and both tokens are in your wallet. Press Deposit to put them in.`;
          return;
        }
        say(friendly(e));
      }
      S.busy = false;
      btn.disabled = false;
    }

    render();
  }

  async function openWithdraw(v) {
    v = await fresh(v, `Withdraw · ${pair(v)}`);
    if (!v) return;
    const t0 = tokenCache[v.c0], t1 = tokenCache[v.c1];
    const inOrder = v.autos.length ? `<p class="wait-line">${v.mine > 0n ? "Some" : "All"} of your shares are parked ${parkedIn(v)}. ${v.orders.length ? "Cancel the order and take your shares back" : "Take them back"} first, then withdraw. <button type="button" class="btn sm" id="wdOrders">Show my tools</button></p>`
      : v.parked > 0n ? `<p class="wait-line">${v.mine > 0n ? "Some" : "All"} of your shares are parked in a stop-loss / take-profit order. Cancel the order to get them back, then withdraw. <button type="button" class="btn sm" id="wdOrders">Show my orders</button></p>` : "";
    const toOrders = () => $("#wdOrders")?.addEventListener("click", () => window.V7 ? window.V7.open(v, t0, t1, loadVaults) : window.open("https://pactolus.fun/app#v/" + v.addr, "_blank", "noopener"));
    if (v.mine === 0n && inOrder) { show(`<h3>Withdraw · ${pair(v)}${width(v)}</h3>${inOrder}`); return toOrders(); }
    show(`<h3>Withdraw · ${pair(v)}${width(v)}</h3>
      <p class="sub">You receive both tokens in the vault's current mix, plus earned fees. Type either amount; the other follows.</p>${inOrder}
      ${two(v, (t, k) => `<label class="field"><span>${esc(t.sym)} <small class="muted" id="has${k}"></small></span><input id="w${k}" inputmode="decimal" placeholder="0"></label>`, "")}
      <div class="v7acts"><button type="button" class="btn sm" data-f="0.25">25%</button><button type="button" class="btn sm" data-f="0.5">50%</button><button type="button" class="btn sm" data-f="1">All</button></div>
      <p class="note" id="est"></p>
      <p class="err" id="st"></p>
      <button class="btn gold full" type="button" id="go">Withdraw</button>`);
    toOrders();
    // on the new contracts a withdrawal takes the income of its shares along. What parked shares earned before would go with it unpaid
    if (v.next && v.parked > 0n) batchCall([{ to: v.addr, data: SEL.incomeOf + enc.addr(W.address) }]).then(([r]) => {
      if (r && dec.uint(r, 0) + dec.uint(r, 1) > 0n) $("#est")?.insertAdjacentHTML("afterend", `<p class="wait-line">You have income that is not paid out yet, some of it from the shares you parked. Take it first with "Pay out now" in your tools. Otherwise part of it stays in the vault.</p>`);
    }).catch(() => {});
    const st = $("#st"), w0 = $("#w0"), w1 = $("#w1");
    const my0 = v.supply ? v.total0 * v.mine / v.supply : 0n, my1 = v.supply ? v.total1 * v.mine / v.supply : 0n;
    $("#has0").textContent = `you have ${num(toUnits(my0, t0.dec))}`;
    $("#has1").textContent = `you have ${num(toUnits(my1, t1.dec))}`;
    const SCALE = 1_000_000n;
    let frac = SCALE; // share of your position, 1e6 = all
    const fmtIn = (raw, d) => { const x = toUnits(raw, d); return x === 0 ? "0" : String(+x.toPrecision(8)); };
    const show_ = (from) => {
      if (from !== 0) w0.value = fmtIn(my0 * frac / SCALE, t0.dec);
      if (from !== 1) w1.value = fmtIn(my1 * frac / SCALE, t1.dec);
      $("#est").textContent = frac >= SCALE ? "Your whole position." : `${(Number(frac) / 1e4).toFixed(2)}% of your position.`;
    };
    const fromInput = (el, mine, d, i) => {
      let raw = 0n;
      try { raw = fromUnits(el.value || "0", d); } catch { raw = 0n; }
      frac = mine > 0n ? (raw >= mine ? SCALE : raw * SCALE / mine) : 0n;
      show_(i);
    };
    w0.addEventListener("input", () => fromInput(w0, my0, t0.dec, 0));
    w1.addEventListener("input", () => fromInput(w1, my1, t1.dec, 1));
    document.querySelectorAll("[data-f]").forEach((b) => b.addEventListener("click", () => { frac = BigInt(Math.round(+b.dataset.f * 1e6)); show_(-1); }));
    const calc = (mine) => {
      const shares = frac >= SCALE ? mine : mine * frac / SCALE;
      const o0 = v.supply ? v.total0 * shares / v.supply : 0n, o1 = v.supply ? v.total1 * shares / v.supply : 0n;
      return { shares, o0, o1 };
    };
    show_(-1);
    let done = false;
    $("#go").addEventListener("click", async () => {
      const go = $("#go");
      if (done) return window.UI.close();
      try {
        go.disabled = true;
        const held = await balanceOf(v.addr, W.address);   // a fee payout or another tab may have used some shares since the page loaded
        const { shares, o0, o1 } = calc(held < v.mine ? held : v.mine);
        if (shares === 0n) throw new Error("Nothing to withdraw.");
        st.textContent = "Confirm the withdrawal in your wallet…";
        const hasWh = v.cl || [v.c0, v.c1].some((c) => c.toLowerCase() === WHYPE);
        const me = W.address, whBefore = hasWh ? await balanceOf(C.whype, me) : 0n;
        let data = SEL.withdraw + enc.uint(shares) + enc.uint(o0 * 97n / 100n) + enc.uint(o1 * 97n / 100n) + enc.addr(me);
        if (v.cl) {   // HYPE comes out as HYPE; a wallet that is a contract and cannot take it gets WHYPE
          const as = (native) => SEL.withdrawCL + data.slice(10) + enc.uint(native ? 1n : 0n);
          const ok = await window.ETH.rpc("eth_call", [{ from: me, to: v.addr, data: as(true) }, "latest"]).then(() => true, (e) => !/TransferFailed|0x90b8ec18/i.test(String(e?.data || "") + String(e?.message || e)));
          data = as(ok);
        }
        await sendTx({ to: v.addr, data, from: me });
        const to = v.to && VAULTS.find((x) => x.addr === v.to);
        st.innerHTML = `<span class="ok">Withdrawn to your wallet.</span>${to ? ` <button type="button" class="btn sm" id="wdNext">Step 2: deposit into the new vault</button>` : ""}`;
        $("#wdNext")?.addEventListener("click", () => openDeposit(VAULTS.find((x) => x.addr === v.to) || to));
        done = true; go.textContent = "Done"; w0.disabled = w1.disabled = true;
        if (hasWh) {
          const after = await balanceOf(C.whype, me), wb = after > whBefore ? after - whBefore : 0n;   // only what came out
          if (wb > 0n) {
            st.insertAdjacentHTML("afterend", `<p class="note">You got WHYPE (wrapped HYPE). <button type="button" class="btn sm" id="unwrap">Unwrap ${num(toUnits(wb, 18))} WHYPE to HYPE</button> <small class="muted" id="unSt"></small></p>`);
            $("#unwrap").addEventListener("click", async () => {
              try { $("#unwrap").disabled = true; $("#unSt").textContent = "Confirm in your wallet…";
                await sendTx({ to: C.whype, data: "0x2e1a7d4d" + enc.uint(wb), from: me });   // WHYPE.withdraw(amount)
                $("#unSt").innerHTML = `<span class="ok">Unwrapped to HYPE.</span>`;
              } catch (e) { $("#unSt").textContent = friendly(e); $("#unwrap").disabled = false; }
            });
          }
        }
        loadVaults(); document.dispatchEvent(new Event("pactolus:stats"));
      } catch (e) {
        st.textContent = friendly(e);
      } finally { go.disabled = false; }
    });
  }

  // ------------------------------------------------------------------ open a vault (v4 factory)
  const WIDTHS = [[0.03, "±3%", "tight: most fees, re-centres often"], [0.06, "±6%", "balanced"], [0.12, "±12%", "wide: calmer, fewer fees"]];
  const widthTicks = (pct, ts) => 2 * Math.max(2 * ts, Math.round(Math.log(1 + pct) / Math.log(1.0001) / ts) * ts);
  const CREATE_ERR = { "0x846ec056": "This pool already has a vault with this range width. Deposit into that one instead.",
    "0x4ce125e2": "Pools with a hook can't get a vault: a hook could block withdrawals.",
    "0x486aa307": "This pool doesn't exist on Uniswap v4 yet.", "0xb2c02722": "Only pools with Montra's hook can get a community vault.",
    "0x8a0fb224": "One side must be a Montra launch token and the other a supported base token (HYPE, USDC, KNTQ, MONTRA).",
    "0x6c3d3d79": "Montra's hook changed: community vaults are paused until it is reviewed again.", "0x07cc321c": "This range width doesn't fit this pool's tick spacing." };

  function renderCreate() {
    const box = $("#createBox");
    if (!box || V9ON || !(C.factoryVersion >= 4) || !POOLS) { if (box) box.innerHTML = ""; return; }
    if (box.dataset.ready) return;
    box.dataset.ready = "1";
    box.innerHTML = (C.factoryV5 ? `<article class="create-card" id="cLaunch"><div><h3>Add single-sided liquidity</h3>
      <p class="sub">Provide just one token, with no swap and no sell pressure on deposit. Launching a token? Put it above the price and it is sold only into buyers. Holding HYPE or USDC? Put it below and it buys the dips. You can fund it right away.</p></div>
      <button class="btn gold" type="button" id="openLaunch" ${PAUSED ? "disabled" : ""}>${PAUSED ? "Deposits paused" : "Add single-sided"}</button></article>` : "") + `<article class="create-card" id="cPair"><div><h3>Open a vault for any pair</h3>
      <p class="sub">Pick a Uniswap v4 pool without a hook, or any Montra launch pool, and a range width. The vault gets the same keeper and safety limits as ours; you receive a share of its performance fee as the creator. Montra vaults open by themselves after a 2-hour warm-up; others wait for our review.</p></div>
      <button class="btn ${PAUSED ? "dep-off" : "gold"}" type="button" id="openCreate" ${PAUSED ? "disabled" : ""}>${PAUSED ? "Deposits paused" : "Open a vault"}</button></article>`;
    $("#openCreate").addEventListener("click", openCreate);
    $("#openLaunch")?.addEventListener("click", openLaunchCreate);
  }

  const LAUNCH_SPANS = [[0.25, "+25%"], [1, "+100%"], [3, "+300%"], [9, "+900%"]];
  const MODE_BADGE = { 1: "Locks in", 2: "Rises with price", 3: "Grows into a pool" };
  const MODES = [
    [3, "Grow into a pool", "Moves up with the price and puts what it sells to work just below it: a two-sided pool that climbs with your token."],
    [2, "Rise with the price", "Moves up with the price and keeps what it sells aside. Never moves down."],
    [1, "Sell, then lock in", "Stays put. Once fully sold, the proceeds are taken out so a price coming back can't trade them back."],
    [0, "Stay put", "A fixed range. If the price comes back through it, it trades back."],
  ];
  async function openLaunchCreate() {
    if (PAUSED) return showPaused();
    if (!W.address) return window.UI.openWallets(openLaunchCreate);
    let pools = POOLS.pools.filter((p) => /v4/.test(p.venue) && p.tickSpacing > 0).sort((a, b) => (b.vol24h || 0) - (a.vol24h || 0)).slice(0, 200);
    // hookless pools, or hooks Pactolus has reviewed (allowlisted in the factory)
    const hooks = [...new Set(pools.map((p) => p.hooks || NATIVE).filter((h) => h !== NATIVE))];
    const ok = new Set([NATIVE]);
    try {
      const r = await batchCall(hooks.map((h) => ({ to: C.factoryV5, data: SEL.hookUsable + enc.addr(h) })));
      hooks.forEach((h, i) => { if (r[i] && dec.bool(r[i])) ok.add(h); });
    } catch {}
    pools = pools.filter((p) => ok.has(p.hooks || NATIVE));
    if (E?.token) pools = pools.filter((p) => p.t0.addr === E.token || p.t1.addr === E.token);
    const S = { q: "", pool: null, k: 1, span: 1 };
    const label = (p) => `${p.t0.sym} / ${p.t1.sym} · ${feeLabel(p.fee)}${(p.hooks || NATIVE) !== NATIVE ? " · hook" : ""}`;
    show(`<h3>Add single-sided liquidity</h3>
      <label class="field"><span>Pool <small class="muted">(Uniswap v4: hookless or a reviewed hook)</small></span><input id="lq" placeholder="Search a token…" autocomplete="off"></label>
      <div class="pool-pick" id="lpick"></div>
      <div class="field"><span>Token you provide</span><div class="zoom paywith" role="group" id="ltok"></div></div>
      ${C.launchModes ? `<div class="field"><span>After deposit</span><div class="pool-pick" id="lmode">${MODES.map(([m, t, d], i) => `<button type="button" data-mode="${m}" class="${i === 0 ? "on" : ""}"><b>${t}</b><span>${d}</span></button>`).join("")}</div></div>`
        : `<label class="field check"><input type="checkbox" id="ltrail" checked> <span>Rise with the price: when buyers push the price up, the unsold part moves up too, so it keeps selling higher. It never moves down.</span></label>`}
      <div class="field"><span>Range</span><div class="zoom paywith" role="group" id="lspan">${LAUNCH_SPANS.map(([, l], i) => `<button type="button" data-span="${i}">${l}</button>`).join("")}</div></div>
      <p class="note" id="linfo"></p>
      <p class="err" id="lcst"></p>
      <button class="btn gold full" type="button" id="lcgo">Create, then deposit</button>
      <p class="note">Costs gas only. You can fund it right away; others can join once Pactolus has reviewed it.</p>`);
    const ts = () => S.pool.tickSpacing;
    const widthFor = (p) => Math.max(ts(), Math.ceil(Math.log(1 + p) / Math.log(1.0001) / ts()) * ts());
    const draw = () => {
      const q = S.q.trim().toLowerCase();
      const list = pools.filter((p) => !q || `${p.t0.sym} ${p.t1.sym} ${p.t0.addr} ${p.t1.addr}`.toLowerCase().includes(q)).slice(0, 8);
      if (!list.includes(S.pool)) {
        S.pool = list[0] || null;
        if (S.pool) S.k = E?.token ? (S.pool.t0.addr === E.token ? 0 : 1) : isQuote(S.pool.t1.sym) && !isQuote(S.pool.t0.sym) ? 0 : 1;
      }
      $("#lpick").innerHTML = list.map((p) => `<button type="button" data-id="${p.id}" class="${p === S.pool ? "on" : ""}"><b>${esc(label(p))}</b><span>${usd(p.vol24h)} vol</span></button>`).join("")
        || `<p class="muted">No matching pool.</p>`;
      $("#lpick").querySelectorAll("[data-id]").forEach((b) => b.addEventListener("click", () => {
        S.pool = pools.find((p) => p.id === b.dataset.id); S.k = isQuote(S.pool.t1.sym) && !isQuote(S.pool.t0.sym) ? 0 : 1; draw();
      }));
      const p = S.pool;
      $("#ltok").innerHTML = p ? [p.t0, p.t1].map((t, i) => `<button type="button" data-k="${i}" class="${i === S.k ? "on" : ""}">${esc(t.sym)}</button>`).join("") : "";
      $("#ltok").querySelectorAll("[data-k]").forEach((b) => b.addEventListener("click", () => { S.k = +b.dataset.k; draw(); }));
      $("#lspan").querySelectorAll("[data-span]").forEach((b) => b.classList.toggle("on", +b.dataset.span === S.span));
      if (!p) { $("#linfo").textContent = ""; return; }
      const held = S.k === 0 ? p.t0 : p.t1, oth = S.k === 0 ? p.t1 : p.t0;
      const now = S.k === 0 ? p.price : 1 / p.price, top = now * (1 + LAUNCH_SPANS[S.span][0]);
      $("#linfo").innerHTML = isQuote(held.sym) && !isQuote(oth.sym)
        ? `Your <b>${esc(held.sym)}</b> buys <b>${esc(oth.sym)}</b> only if it falls, from about ${num(1 / now)} down to ${num(1 / top)} ${esc(held.sym)}. Nothing is bought now.`
        : `Your <b>${esc(held.sym)}</b> is sold only when buyers push its price from about ${num(now)} up to ${num(top)} ${esc(oth.sym)}. Nothing is sold now.`;
    };
    $("#lmode")?.addEventListener("click", (e) => {
      const b = e.target.closest("[data-mode]"); if (!b) return;
      $("#lmode").querySelectorAll("[data-mode]").forEach((x) => x.classList.toggle("on", x === b));
    });
    $("#lq").addEventListener("input", (e) => { S.q = e.target.value; draw(); });
    $("#lspan").addEventListener("click", (e) => { const b = e.target.closest("[data-span]"); if (b) { S.span = +b.dataset.span; draw(); } });
    draw();
    $("#lcgo").addEventListener("click", async () => {
      const go = $("#lcgo"), st = $("#lcst"), p = S.pool;
      if (!p) return;
      const hooks = p.hooks || NATIVE, w = widthFor(LAUNCH_SPANS[S.span][0]);
      const last = C.launchModes ? enc.uint(+($("#lmode .on")?.dataset.mode ?? 3)) : enc.bool($("#ltrail").checked);
      const data = (C.launchModes ? SEL.createLaunchVault52 : SEL.createLaunchVault) + enc.addr(p.t0.addr) + enc.addr(p.t1.addr) + enc.uint(p.fee) + enc.uint(p.tickSpacing) + enc.addr(hooks)
        + enc.uint(S.k) + enc.uint(w) + enc.uint(0) + enc.addr(E?.partner || NATIVE) + last;
      try {
        go.disabled = true; st.textContent = "Checking…";
        try { await window.ETH.rpc("eth_call", [{ from: W.address, to: C.factoryV5, data }, "latest"]); }
        catch (e) {
          const sel = (String(e.data || e.message).match(/0x[0-9a-f]{8}/i) || [])[0]?.toLowerCase();
          throw new Error({ "0x6e11e93f": "This pool's hook isn't reviewed by Pactolus.", "0x486aa307": "This pool doesn't exist yet.", "0x07cc321c": "That range doesn't fit this pool." }[sel] || friendly(e));
        }
        st.textContent = "Confirm in your wallet…";
        await sendTx({ to: C.factoryV5, data });
        st.innerHTML = `<span class="ok">Vault created. Opening the deposit…</span>`;
        await loadVaults();
        const mine = VAULTS.filter((v) => v.launch && v.launcher && v.launcher.toLowerCase() === W.address && v.c0 === p.t0.addr && v.c1 === p.t1.addr && v.side === S.k);
        if (mine.length) openLaunchDeposit(mine[mine.length - 1]);
      } catch (e) { st.textContent = e.message && !/revert|RPC/i.test(e.message) ? e.message : friendly(e); go.disabled = false; }
    });
  }

  async function openCreate() {
    if (PAUSED) return showPaused();
    if (!W.address) return window.UI.openWallets(openCreate);
    const montra = (p) => !!C.communityFactory && (p.hooks || "").toLowerCase() === C.montraHook;
    const pools = POOLS.pools.filter((p) => /v4/.test(p.venue) && p.tickSpacing > 0
        && (montra(p) || ((p.hooks || NATIVE) === NATIVE && p.fee !== 8388608)))
      .filter((p) => !E?.token || p.t0.addr === E.token || p.t1.addr === E.token)
      .sort((a, b) => (b.vol24h || 0) - (a.vol24h || 0)).slice(0, 150);
    let share = 0;
    try { const [r] = await batchCall([{ to: C.factory, data: SEL.creatorShareBps }]); share = r ? Number(dec.uint(r)) : 0; } catch {}
    const S = { q: "", pool: pools[0], w: 1 };
    const label = (p) => `${p.t0.sym} / ${p.t1.sym} · ${montra(p) ? "Montra" : feeLabel(p.fee)}`;
    show(`<h3>Open a vault</h3>
      <label class="field"><span>Pool <small class="muted">(Uniswap v4, no hook${C.communityFactory ? ", or a Montra pool" : ""})</small></span><input id="cq" placeholder="Search a token…" autocomplete="off"></label>
      <div class="pool-pick" id="cpick"></div>
      <div class="field"><span>Range width</span><div class="zoom paywith" role="group" id="cw">${WIDTHS.map(([, l], i) => `<button type="button" data-width="${i}">${l}</button>`).join("")}</div></div>
      <p class="note" id="cinfo"></p>
      <p class="err" id="cst"></p>
      <button class="btn gold full" type="button" id="cgo">Open vault</button>
      <p class="note">Costs gas only (about 0.6M). The range starts centred on the current price. ${share ? `As creator you get ${share / 100}% of the vault's performance fee${E?.partner && E.name ? ` (shared with ${esc(E.name)})` : ""}.` : ""} Withdrawals always work. On Montra pools the cap sizes itself (about $2,500 per vault) and nobody can pause it; on other pools Pactolus keeps pause and cap.</p>`);
    const pick = $("#cpick"), st = $("#cst");
    const keyOf = (p) => ({ c0: p.t0.addr, c1: p.t1.addr, fee: p.fee, ts: p.tickSpacing });
    // depth.json marks pools with < $10k within ±10% of the price as thin (same rule as the APR estimates)
    const isThin = (p) => { const q = DEPTH?.pools.find((d) => d.t0.addr === p.t0.addr && d.t1.addr === p.t1.addr && d.fee === p.fee && d.tickSpacing === p.tickSpacing && !d.hooks); return q ? !!q.thin : !(p.tvl >= 10_000); };
    const draw = () => {
      const q = S.q.trim().toLowerCase();
      const list = pools.filter((p) => !q || `${p.t0.sym} ${p.t1.sym} ${p.t0.addr} ${p.t1.addr}`.toLowerCase().includes(q)).slice(0, 8);
      if (!list.includes(S.pool)) S.pool = list[0] || null;
      pick.innerHTML = list.map((p) => `<button type="button" data-id="${p.id}" class="${p === S.pool ? "on" : ""}"><b>${esc(label(p))}</b><span>${usd(p.vol24h)} vol${p.tvl ? ` · ${usd(p.tvl)} liquidity` : ""}</span></button>`).join("")
        || `<p class="muted">No hookless v4 pool matches.</p>`;
      pick.querySelectorAll("[data-id]").forEach((b) => b.addEventListener("click", () => { S.pool = pools.find((p) => p.id === b.dataset.id); draw(); }));
      $("#cw").querySelectorAll("[data-width]").forEach((b) => b.classList.toggle("on", Number(b.dataset.width) === S.w));
      const p = S.pool;
      if (!p) { $("#cinfo").textContent = ""; return; }
      const w = widthTicks(WIDTHS[S.w][0], p.tickSpacing), k = keyOf(p);
      const dup = VAULTS.find((v) => !v.retired && v.c0 === k.c0 && v.c1 === k.c1 && v.fee === k.fee && v.ts === k.ts && v.upper - v.lower === w
        && v.hooks.toLowerCase() === (p.hooks || NATIVE).toLowerCase() && (!montra(p) || v.cv));
      $("#cinfo").innerHTML = `<b>${esc(label(p))}</b>, ${WIDTHS[S.w][1]} (${WIDTHS[S.w][2]}).`
        + (montra(p) ? ` <span class="muted">Community vault: no approval needed. It opens for deposits by itself after a 2-hour warm-up, if the price holds. Montra tokens are unreviewed: be cautious.</span>` : "")
        + (dup ? ` <span class="err">A vault for this pool and width already exists: deposit there instead.</span>` : "")
        + (isThin(p) ? ` <span class="muted">Thin pool: little liquidity near the price, so it is easy to push and the starting price may be off.</span>` : "");
      $("#cgo").disabled = !!dup;
    };
    $("#cq").addEventListener("input", (e) => { S.q = e.target.value; draw(); });
    $("#cw").addEventListener("click", (e) => { const b = e.target.closest("[data-width]"); if (b) { S.w = Number(b.dataset.width); draw(); } });
    draw();
    $("#cgo").addEventListener("click", async () => {
      const go = $("#cgo"), p = S.pool;
      if (!p) return;
      const k = keyOf(p), w = widthTicks(WIDTHS[S.w][0], p.tickSpacing);
      const partnerArg = C.factoryVersion >= 6 && E?.partner ? E.partner : null;
      const isM = montra(p), fac = isM ? C.communityFactory : C.factory, usePartner = partnerArg && !isM;
      const data = (usePartner ? SEL.createVaultFor : SEL.createVault) + enc.addr(k.c0) + enc.addr(k.c1) + enc.uint(k.fee) + enc.uint(k.ts)
        + enc.addr(isM ? C.montraHook : NATIVE) + enc.uint(w) + (usePartner ? enc.addr(partnerArg) : "");
      try {
        go.disabled = true; st.textContent = "Checking…";
        // dry run first so a refusal is explained in words, not as a failed transaction
        try { await window.ETH.rpc("eth_call", [{ from: W.address, to: fac, data }, "latest"]); }
        catch (e) { const sel = (String(e.data || e.message).match(/0x[0-9a-f]{8}/i) || [])[0]?.toLowerCase(); throw new Error(CREATE_ERR[sel] || friendly(e)); }
        st.textContent = "Confirm in your wallet…";
        const h = await sendTx({ to: fac, data });
        st.innerHTML = `<span class="ok">Vault opened (${window.UI.txLink(h)}). It shows up in the list in a moment; the keeper starts on it right away.${isM ? " Deposits open after the 2-hour warm-up." : ""}</span>`;
        setTimeout(loadVaults, 4000);
      } catch (e) { st.textContent = e.message && !/revert|RPC/i.test(e.message) ? e.message : friendly(e); go.disabled = false; }
    });
  }

  const friendly = window.UI.friendly;

  // ------------------------------------------------------------------ white-label embed
  const E = C.embed;
  if (E) {
    if (E.name) { $("#embedName").textContent = `${E.name} liquidity`; document.title = `${E.name} liquidity · Pactolus`; }
    if (E.accent) document.documentElement.style.setProperty("--gold-deep", E.accent);
  }
  /** in the embed with a token set, show only that token's vaults (and no retired ones) */
  const embedShows = (v) => !E || (!v.retired && (!E.token || v.c0 === E.token || v.c1 === E.token));
  document.addEventListener("pactolus:account", () => ($("#vaultList") || $("#vaultMini")) && loadVaults());

  window.addEventListener("hashchange", () => { if ($("#appSide")) { renderVaults(); window.scrollTo({ top: 0 }); if (linkAddr() && !VAULTS.some((v) => byLink(v.addr))) loadVaults(); } });
  const wantsVaults = $("#vaultList") || $("#vaultMini");
  if (V9ON && wantsVaults) {
    kept(); draw();                                                   // what this browser saw last, before anything is asked
    loadPools().finally(() => { FILES = true; useCards(); draw(); if (LIVE.length && LIVE.every((v) => !v.snap)) keep(); });
    loadVaults();
  } else loadPools().then(() => wantsVaults && loadVaults());
  if (wantsVaults) setInterval(loadVaults, 30_000);
  setInterval(loadPools, 5 * 60_000);
})();
