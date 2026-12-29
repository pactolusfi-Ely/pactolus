// "Your positions": every Uniswap v4 position NFT in the connected wallet, read from Uniswap's
// PositionManager and StateView, with collect-fees and remove. window.POSITIONS.mount(el, { poolId, empty })
(() => {
  const E = window.ETH, LP = window.LP, PM = window.PM, UI = window.UI;
  const { esc, usd, num, amt, feeLabel } = PM;
  const NATIVE = LP.NATIVE;
  const now = () => Math.floor(Date.now() / 1000);
  const human = (raw, dec) => Number(raw) / 10 ** dec;
  const call1 = async ([to, data]) => (await E.batchCall([{ to, data }]))[0];
  const calls = (pairs) => E.batchCall(pairs.map(([to, data]) => ({ to, data })));

  const tokenInfo = {};
  async function ensureTokens(addrs) {
    try { const d = await PM.loadDepth(); Object.assign(tokenInfo, d.tokens, tokenInfo); } catch {}
    tokenInfo[NATIVE] ??= { sym: "HYPE", dec: 18, usd: null };
    const need = [...new Set(addrs.map((a) => a.toLowerCase()))].filter((a) => !tokenInfo[a]);
    if (!need.length) return;
    const r = await calls(need.flatMap((a) => [[a, E.SEL.symbol], [a, E.SEL.decimals]]));
    need.forEach((a, i) => { tokenInfo[a] = { sym: r[2 * i] ? E.dec.string(r[2 * i]) : a.slice(0, 8), dec: r[2 * i + 1] ? Number(E.dec.uint(r[2 * i + 1])) : 18, usd: null }; });
  }

  async function read(me) {
    const logs = await E.rpc("eth_getLogs", [LP.transferLogsFilter(me)]);
    const ids = [...new Set(logs.map((l) => BigInt(l.topics[3])))].sort((a, b) => (b > a ? 1 : -1)).slice(0, 60);
    if (!ids.length) return [];
    const owners = await calls(ids.map((id) => LP.callData.owner(id)));
    const mine = ids.filter((id, i) => owners[i] && LP.dec.owner(owners[i]).toLowerCase() === me);
    if (!mine.length) return [];
    const r = await calls(mine.flatMap((id) => [LP.callData.position(id), LP.callData.liquidity(id)]));
    const ps = mine.map((id, i) => ({ id, ...LP.dec.position(r[2 * i]), L: LP.dec.uint(r[2 * i + 1]) }));
    ps.forEach((p) => { p.pid = LP.poolId(p.key); });
    await ensureTokens(ps.flatMap((p) => [p.key.currency0, p.key.currency1]));
    const pids = [...new Set(ps.map((p) => p.pid))];
    const r2 = await calls([...pids.map((pid) => LP.callData.slot0(pid)),
      ...ps.flatMap((p) => [LP.callData.svPosition(p.pid, p.tickLower, p.tickUpper, p.id), LP.callData.feeInside(p.pid, p.tickLower, p.tickUpper)])]);
    const slot = Object.fromEntries(pids.map((pid, i) => [pid, LP.dec.slot0(r2[i])]));
    ps.forEach((p, i) => {
      p.s0 = slot[p.pid];
      p.fees = LP.dec.fees(r2[pids.length + 2 * i], r2[pids.length + 2 * i + 1]);
      p.t0 = tokenInfo[p.key.currency0.toLowerCase()]; p.t1 = tokenInfo[p.key.currency1.toLowerCase()];
      const sp = Number(p.s0.sqrtPriceX96) / 2 ** 96;
      [p.a0, p.a1] = LP.amountsFor(Number(p.L), sp, LP.sqrtAtTick(p.tickLower), LP.sqrtAtTick(p.tickUpper));
      p.inRange = p.s0.tick >= p.tickLower && p.s0.tick < p.tickUpper;
      const priced = p.t0.usd != null && p.t1.usd != null;
      p.value = priced ? p.a0 / 10 ** p.t0.dec * p.t0.usd + p.a1 / 10 ** p.t1.dec * p.t1.usd : null;
      p.feeValue = priced ? human(p.fees[0], p.t0.dec) * p.t0.usd + human(p.fees[1], p.t1.dec) * p.t1.usd : null;
    });
    return ps.filter((p) => p.L > 0n || p.fees[0] > 0n || p.fees[1] > 0n);
  }

  function card(p, showPool) {
    const { t0, t1 } = p;
    const pr = (t) => num(LP.sqrtAtTick(t) ** 2 * 10 ** (t0.dec - t1.dec));
    const nowPx = Number(p.s0.sqrtPriceX96) ** 2 / 2 ** 192 * 10 ** (t0.dec - t1.dec);
    const span = p.tickUpper - p.tickLower, left = p.tickLower - span / 2, at = (t) => Math.max(0, Math.min(100, (t - left) / (span * 2) * 100));
    const hooked = p.key.hooks !== NATIVE;
    return `<article class="vault pos">
      <div class="pair"><h3>${esc(t0.sym)}/${esc(t1.sym)}</h3><span class="badge ${p.L === 0n ? "soon" : p.inRange ? "in" : "out"}">${p.L === 0n ? "Closed" : p.inRange ? "In range · earning" : "Out of range"}</span></div>
      <p class="sub">Uniswap v4 · ${feeLabel(p.key.fee)} · NFT #${p.id}${hooked ? " · hooked pool" : ""}${showPool ? ` · <a href="${PM.poolUrl(p.pid)}">pool</a>` : ""}</p>
      <div class="range" title="Your range ${pr(p.tickLower)} – ${pr(p.tickUpper)} ${esc(t1.sym)} per ${esc(t0.sym)}">
        <div class="band" style="left:${at(p.tickLower)}%;width:${at(p.tickUpper) - at(p.tickLower)}%"></div>
        <div class="now${PM.edge(at(p.s0.tick))}" style="left:${at(p.s0.tick)}%" data-l="${num(nowPx)}"></div></div>
      ${!p.inRange && p.L > 0n ? `<p class="note warn-note">Price is outside your range, so this position earns nothing right now. Remove it and add again around today's price to earn again.</p>` : ""}
      <dl class="kv">
        <div><dt>Value</dt><dd>${usd(p.value)}</dd></div>
        <div><dt>Fees to collect</dt><dd>${p.feeValue == null ? "—" : p.feeValue > 0 && p.feeValue < 0.0001 ? "&lt;$0.0001" : p.feeValue > 0 && p.feeValue < 0.01 ? "$" + PM.plain(p.feeValue, 2) : usd(p.feeValue)}</dd></div>
        <div><dt>Holding</dt><dd class="small-dd">${amt(p.a0 / 10 ** t0.dec)} ${esc(t0.sym)}<br>${amt(p.a1 / 10 ** t1.dec)} ${esc(t1.sym)}</dd></div>
        <div><dt>Range</dt><dd class="small-dd">${pr(p.tickLower)} – ${pr(p.tickUpper)}<br><small class="muted">${esc(t1.sym)} per ${esc(t0.sym)}</small></dd></div>
      </dl>
      <p class="note muted fee-note">Your fees so far: ${amt(human(p.fees[0], t0.dec))} ${esc(t0.sym)} + ${amt(human(p.fees[1], t1.dec))} ${esc(t1.sym)}.
        Uniswap keeps them in the position until you press Collect fees, which sends them to your wallet (they're not part of the value above).</p>
      <div class="acts">
        <button type="button" class="btn" data-collect="${p.id}" ${p.fees[0] || p.fees[1] ? "" : "disabled"}>Collect fees</button>
        <button type="button" class="btn gold" data-remove="${p.id}" ${p.L > 0n ? "" : "disabled"}>Remove</button>
      </div>
    </article>`;
  }

  function openRemove(p, collectOnly, reload) {
    const { t0, t1 } = p;
    let share = collectOnly ? 0 : 100;
    const body = UI.show(`<h3>${collectOnly ? "Collect fees" : "Remove liquidity"}</h3>
      <p class="sub">${esc(t0.sym)}/${esc(t1.sym)} · NFT #${p.id}</p>
      ${collectOnly ? "" : `<div class="zoom pctpick" role="group" aria-label="How much">${[25, 50, 75, 100].map((x) => `<button type="button" data-pct="${x}">${x}%</button>`).join("")}</div>`}
      <p class="note" id="rmOut"></p><p class="err" id="st"></p>
      <button type="button" class="btn gold full" id="rmGo">${collectOnly ? "Collect fees" : "Remove"}</button>
      <p class="note muted">Goes through Uniswap's PositionManager. If the price moves more than 1% before it lands, it is refused and nothing changes.</p>`);
    const $ = (id) => body.querySelector("#" + id);
    const render = () => {
      const part = BigInt(share) * p.L / 100n;
      const sp = Number(p.s0.sqrtPriceX96) / 2 ** 96;
      const [e0, e1] = LP.amountsFor(Number(part), sp, LP.sqrtAtTick(p.tickLower), LP.sqrtAtTick(p.tickUpper));
      $("rmOut").innerHTML = `You receive about <b>${amt(e0 / 10 ** t0.dec + human(p.fees[0], t0.dec))} ${esc(t0.sym)}</b> and <b>${amt(e1 / 10 ** t1.dec + human(p.fees[1], t1.dec))} ${esc(t1.sym)}</b>, including all uncollected fees.`;
      body.querySelectorAll("[data-pct]").forEach((b) => b.classList.toggle("on", +b.dataset.pct === share));
      $("rmGo").onclick = async () => {
        const st = $("st"); $("rmGo").disabled = true; st.className = "err"; st.textContent = "Confirm in your wallet…";
        try {
          const me = E.W.address;
          const s0 = LP.dec.slot0(await call1(LP.callData.slot0(p.pid)));
          const [m0, m1] = LP.amountsFor(Number(part), Number(s0.sqrtPriceX96) / 2 ** 96, LP.sqrtAtTick(p.tickLower), LP.sqrtAtTick(p.tickUpper));
          const h = await E.sendTx({ from: me, ...LP.decreaseTx({ tokenId: p.id, liquidity: part, key: p.key, to: me, deadline: BigInt(now() + 1200),
            amount0Min: BigInt(Math.floor(m0 * 0.99)), amount1Min: BigInt(Math.floor(m1 * 0.99)) }) });
          UI.show(`<h3>${part ? "Liquidity removed" : "Fees collected"}</h3><p class="ok">Sent to your wallet. Transaction ${UI.txLink(h)}.</p>
            <button type="button" class="btn full" data-close>Done</button>`).querySelector("[data-close]").addEventListener("click", UI.close);
          reload();
        } catch (e) { st.textContent = UI.friendly(e); $("rmGo").disabled = false; }
      };
    };
    body.querySelectorAll("[data-pct]").forEach((b) => b.addEventListener("click", () => { share = +b.dataset.pct; render(); }));
    render();
  }

  /** Render positions into `el`. opts.poolId limits to one pool; opts.onState(count) reports back. */
  function mount(el, opts = {}) {
    let POS = [];
    async function load() {
      const me = E.W.address;
      if (!me) { el.innerHTML = opts.signedOut || ""; opts.onState?.(null); return; }
      el.innerHTML = `<p class="muted">Reading your positions from Uniswap…</p>`;
      try {
        POS = await read(me);
        const list = opts.poolId ? POS.filter((p) => p.pid === opts.poolId) : POS;
        opts.onState?.(list);
        el.innerHTML = list.length ? list.map((p) => card(p, !opts.poolId)).join("") : (opts.empty || `<p class="muted">No open Uniswap v4 positions in this wallet.</p>`);
        el.querySelectorAll("[data-collect]").forEach((b) => b.addEventListener("click", () => openRemove(POS.find((p) => p.id === BigInt(b.dataset.collect)), true, load)));
        el.querySelectorAll("[data-remove]").forEach((b) => b.addEventListener("click", () => openRemove(POS.find((p) => p.id === BigInt(b.dataset.remove)), false, load)));
      } catch (e) { el.innerHTML = `<p class="muted">Couldn't read your positions: ${esc(UI.friendly(e))}</p>`; }
    }
    document.addEventListener("pactolus:account", load);
    document.addEventListener("pactolus:positions", load);
    load();
    return { reload: load };
  }

  // ---------------------------------------------------------------- vault deposits (Pactolus vault shares)
  const VSEL = { c0: "0x79f1232b", c1: "0x10d737b8", fee: "0xddca3f43", lower: "0xb951486d", upper: "0x4bdf4a6d",
    sqrtPrice: "0xb83d2683", totals: "0xc4a7761e", supply: "0x18160ddd", paused: "0x5c975abb", bal: "0x70a08231",
    pending: "0x224438d1", perf: "0xb9d4e879" };
  const T_TRANSFER = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef";
  const T_FEES = "0xd26e4be0d81e07d25b9e783e24adfe4f3ffc3dfdbf7e7992b248c09628e7609d";   // FeesEarned(fees0, fees1, perf0, perf1)
  const VAULTS_FROM_BLOCK = "0x13c9000";                                                 // just before the vaults were deployed

  /** Your share of every fee collection since you deposited: replay the vault's share transfers and
   *  FeesEarned events in order (each collection goes to holders pro rata at that moment, net of the
   *  performance fee), then add your share of fees earned but not yet compounded. Raw token amounts. */
  async function vaultFees(v, me, pending, perfBps) {
    const logs = await E.rpc("eth_getLogs", [{ address: v.addr, topics: [[T_TRANSFER, T_FEES]], fromBlock: VAULTS_FROM_BLOCK, toBlock: "latest" }]);
    logs.sort((a, b) => parseInt(a.blockNumber, 16) - parseInt(b.blockNumber, 16) || parseInt(a.logIndex, 16) - parseInt(b.logIndex, 16));
    const meT = "0x" + me.slice(2).padStart(64, "0"), zero = "0x" + "0".repeat(64);
    let supply = 0n, bal = 0n, e0 = 0n, e1 = 0n;
    for (const l of logs) {
      if (l.topics[0] === T_TRANSFER) {
        const val = E.dec.uint(l.data);
        if (l.topics[1] === zero) supply += val; else if (l.topics[1] === meT) bal -= val;
        if (l.topics[2] === zero) supply -= val; else if (l.topics[2] === meT) bal += val;
      } else if (supply > 0n && bal > 0n) {
        e0 += (E.dec.uint(l.data, 0) - E.dec.uint(l.data, 2)) * bal / supply;
        e1 += (E.dec.uint(l.data, 1) - E.dec.uint(l.data, 3)) * bal / supply;
      }
    }
    const keep = BigInt(10_000 - perfBps);
    const p0 = v.supply ? pending[0] * keep / 10_000n * v.mine / v.supply : 0n, p1 = v.supply ? pending[1] * keep / 10_000n * v.mine / v.supply : 0n;
    return { f0: e0 + p0, f1: e1 + p1, pend0: p0, pend1: p1 };
  }

  async function readVaults(me, onMore) {
    // same set as the app, read in pages: official vaults and whatever this wallet has shares in, retired ones last
    const C = window.PACTOLUS;
    if (!C.factory) return [];
    const [stops, autos] = C.v9on ? await Promise.all([window.VLIST.orders(me).catch(() => []), window.VLIST.autos(me)]) : [[], []], orders = [...stops, ...autos];
    if (!await window.VLIST.read(me, onMore)) return null;            // the wallet changed meanwhile
    const shown = [C.factory, ...C.moreFactories, C.factoryV5, ...C.legacyFactories].filter(Boolean).map((a) => a.toLowerCase());
    const all = window.VLIST.wanted(orders.map((o) => o.vault)).filter((x) => shown.includes(x.factory.toLowerCase()));
    all.sort((a, b) => a.old - b.old);
    const v5 = (C.factoryV5 || "").toLowerCase(), legacy = new Set(all.filter((x) => x.old || (C.v9on && !x.official)).map((x) => x.addr));
    const single = new Set(all.filter((x) => v5 && x.factory.toLowerCase() === v5).map((x) => x.addr));
    const vaults = all.map((x) => x.addr);
    const f = ["c0", "c1", "fee", "lower", "upper", "sqrtPrice", "totals", "supply", "paused", "pending", "perf"];
    const r = await calls(vaults.flatMap((v) => [...f.map((k) => [v, VSEL[k]]), [v, VSEL.bal + me.slice(2).padStart(64, "0")]]));
    const n = f.length + 1, out = [];
    // a vault on a v3-style pool has no fee() of its own: its pool says what it is right now
    const cl = vaults.filter((v, i) => all[i].kind === "cl"), poolFee = {};
    if (cl.length) {
      const p = await calls(cl.map((v) => [v, E.SEL.pool])), known = cl.filter((v, i) => p[i]);
      (await calls(known.map((v) => [E.dec.addr(p[cl.indexOf(v)]), VSEL.fee]))).forEach((x, i) => { poolFee[known[i]] = x; });
    }
    vaults.forEach((v, i) => {
      const x = Object.fromEntries(f.map((k, j) => [k, r[i * n + j]]));
      let mine = r[i * n + f.length] ? E.dec.uint(r[i * n + f.length]) : 0n;
      const here = orders.filter((o) => o.vault === v.toLowerCase()), parked = here.reduce((t, o) => t + o.shares, 0n), auto = here.some((o) => o.auto);
      if (!mine && !parked) return;
      mine += parked;                                                  // shares parked in a stop-loss order or in Auto-buy are still yours
      if (!x.supply || !x.sqrtPrice || !x.totals) return;
      const supply = E.dec.uint(x.supply), isCl = all[i].kind === "cl";
      out.push({ addr: v, mine, parked, auto, parkedIn: !auto ? "in an order" : here.every((o) => o.auto) ? "in Auto-buy" : "in an order and Auto-buy", supply, c0: E.dec.addr(x.c0), c1: isCl && E.dec.addr(x.c1) === (C.whype || "").toLowerCase() ? NATIVE : E.dec.addr(x.c1),   // HYPE goes in and comes out, the vault wraps it
        fee: isCl ? null : Number(E.dec.uint(x.fee)), feeNow: poolFee[v] ? `${+(Number(E.dec.uint(poolFee[v])) / 1e4).toFixed(4)}%` : "",
        lower: Number(E.dec.int(x.lower)), upper: Number(E.dec.int(x.upper)), tick: Number(E.dec.int(x.sqrtPrice, 1)),
        a0: supply ? E.dec.uint(x.totals, 0) * mine / supply : 0n, a1: supply ? E.dec.uint(x.totals, 1) * mine / supply : 0n,
        v9: C.v9on && !all[i].old, tag: all[i].tag, to: all[i].to, retired: legacy.has(v.toLowerCase()), stranger: C.v9on && !all[i].old && !all[i].official, single: single.has(v.toLowerCase()), paused: E.dec.bool(x.paused), pending: x.pending ? [E.dec.uint(x.pending, 0), E.dec.uint(x.pending, 1)] : [0n, 0n],
        perf: x.perf ? Number(E.dec.uint(x.perf)) : 1000 });
    });
    await ensureTokens(out.flatMap((v) => [v.c0, v.c1]));
    for (const v of out) {
      v.t0 = tokenInfo[v.c0.toLowerCase()]; v.t1 = tokenInfo[v.c1.toLowerCase()];
      v.inRange = v.tick >= v.lower && v.tick < v.upper;
      v.value = v.t0.usd != null && v.t1.usd != null ? human(v.a0, v.t0.dec) * v.t0.usd + human(v.a1, v.t1.dec) * v.t1.usd : null;
      try { v.fees = v.auto ? null : await vaultFees(v, me, v.pending, v.perf); } catch { v.fees = null; }      // Auto-buy: its fees do not compound
      const fv = (a, b) => v.t0.usd != null && v.t1.usd != null ? human(a, v.t0.dec) * v.t0.usd + human(b, v.t1.dec) * v.t1.usd : null;
      v.feeValue = v.fees ? fv(v.fees.f0, v.fees.f1) : null;
      v.pendValue = v.fees ? fv(v.fees.pend0, v.fees.pend1) : null;
    }
    return out;
  }

  /** the vault's current range vs today's price, same bar as on direct positions */
  function vaultRange(v) {
    const { t0, t1 } = v;
    const usdc = window.VLIST.inUsdc(v);                                // prices in USDC, as in the app
    const pr = (t) => { const p = LP.sqrtAtTick(t) ** 2 * 10 ** (t0.dec - t1.dec); return usdc ? 1 / p : p; };
    const span = v.upper - v.lower, left = v.lower - span / 2, at = (t) => { const x = Math.max(0, Math.min(100, (t - left) / (span * 2) * 100)); return usdc ? 100 - x : x; };
    const [lo, hi, q, base] = usdc ? [v.upper, v.lower, t0, t1] : [v.lower, v.upper, t1, t0];
    return `<div class="range" title="Vault range ${num(pr(lo))} – ${num(pr(hi))} ${esc(q.sym)} per ${esc(base.sym)}">
        <div class="band" style="left:${at(lo)}%;width:${at(hi) - at(lo)}%"></div>
        <div class="now${PM.edge(at(v.tick))}" style="left:${at(v.tick)}%" data-l="${num(pr(v.tick))}"></div></div>
      <p class="note muted range-cap">Range ${num(pr(lo))} – ${num(pr(hi))} ${esc(q.sym)} per ${esc(base.sym)} · now ${num(pr(v.tick))}</p>`;
  }

  function vaultCard(v) {
    const both = (f) => (window.VLIST.inUsdc(v) ? [f(v.t1, 1), f(v.t0, 0)] : [f(v.t0, 0), f(v.t1, 1)]);   // HYPE / USDC, also when the pool has USDC first
    const share = Number(v.mine) / Number(v.supply || 1n);
    return `<article class="vault pos">
      <div class="pair"><h3>${both((t) => esc(t.sym)).join("/")}</h3><span class="badge ${v.retired ? "soon" : v.paused ? "out" : v.inRange ? "in" : "out"}">${v.retired ? "Retired · withdraw" : v.paused ? "Paused" : v.inRange ? "In range · earning" : v.single ? "Waiting for price" : "Re-centring"}</span></div>
      <p class="sub">${v.stranger ? "Not a Pactolus vault: somebody else opened it. You can withdraw in the app any time." : v.retired ? "Older vault version, withdraw only. Take your funds out in the app" + (window.PACTOLUS.depositsPaused || window.PACTOLUS.v9on ? " any time." : " and deposit into a current vault.")
        : v.to ? "There is a new version of this vault. The app shows how to move. You can withdraw any time."
        : v.single ? `Pactolus single-sided vault · Uniswap v4 ${feeLabel(v.fee)}`
        : `Pactolus vault · ${v.tag ? esc(v.tag) : "Uniswap v4"} ${v.fee == null ? v.feeNow : feeLabel(v.fee)}${window.VLIST.reachTxt(v) ? ` · ${window.VLIST.reachTxt(v)}` : ""} · the keeper manages the range and compounds fees`}</p>
      ${vaultRange(v)}
      <dl class="kv">
        <div><dt>Value</dt><dd>${usd(v.value)}</dd></div>
        <div><dt>Your share</dt><dd>${(share * 100).toFixed(share < 0.01 ? 4 : 2)}%${v.parked > 0n ? `<small> · ${v.parked === v.mine ? "all" : "part"} parked ${v.parkedIn}</small>` : ""}</dd></div>
        <div><dt>Holding</dt><dd class="small-dd">${both((t, k) => `${amt(human(k ? v.a1 : v.a0, t.dec))} ${esc(t.sym)}`).join("<br>")}</dd></div>
        <div><dt>Fees earned</dt><dd>${v.feeValue == null ? "—" : v.feeValue > 0 && v.feeValue < 0.0001 ? "&lt;$0.0001" : v.feeValue > 0 && v.feeValue < 0.01 ? "$" + PM.plain(v.feeValue, 2) : usd(v.feeValue)}</dd></div>
      </dl>
      ${v.fees ? `<p class="note muted fee-note">Your share of the fees since you deposited: ${both((t, k) => `${amt(human(k ? v.fees.f1 : v.fees.f0, t.dec))} ${esc(t.sym)}`).join(" + ")}.
        They're compounded into the vault automatically (already part of the value above), so there's nothing to claim${v.pendValue > 0.005 ? `; ${usd(v.pendValue)} of it gets folded in at the next compound` : ""}.</p>` : v.auto ? `<p class="note muted fee-note">Fees of shares in Auto-buy buy your token. The app shows what is waiting and what was bought.</p>` : ""}
      <div class="acts">${v.retired || v.to ? "" : window.PACTOLUS.depositsPaused ? `<button type="button" class="btn dep-off" disabled>Deposits paused</button>` : `<a class="btn" href="/app#v/${v.addr}">Deposit more</a>`}<a class="btn gold" href="/app#v/${v.addr}">Withdraw</a></div>
    </article>`;
  }

  /** Render the wallet's vault deposits into `el`. opts.onState(list|null) reports back. */
  function mountVaults(el, opts = {}) {
    async function load() {
      const me = E.W.address;
      if (!me) { el.innerHTML = ""; opts.onState?.(null); return; }
      el.innerHTML = `<p class="muted">Reading your vault deposits…</p>`;
      try {
        const list = await readVaults(me, load);
        if (!list || E.W.address !== me) return;
        opts.onState?.(list);
        el.innerHTML = list.length ? list.map(vaultCard).join("") : (opts.empty || `<p class="muted">No vault deposits yet.</p>`);
      } catch (e) { el.innerHTML = `<p class="muted">Couldn't read your vault deposits: ${esc(UI.friendly(e))}</p>`; }
    }
    document.addEventListener("pactolus:account", load);
    load();
    return { reload: load };
  }

  window.POSITIONS = { mount, mountVaults };
})();
