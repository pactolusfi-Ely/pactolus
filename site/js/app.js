// Pactolus app: Agora (pool table from the indexer) + Vaults (read on-chain, deposit/withdraw via wallet).
(() => {
  const C = window.PACTOLUS;
  const { batchCall, enc, dec, SEL, W, wallets, connect, sendTx } = window.ETH;
  const NATIVE = "0x0000000000000000000000000000000000000000";
  const $ = (s, r = document) => r.querySelector(s);

  let POOLS = null;      // pools.json
  let DEPTH = null;      // depth.json via PM.loadDepth(): per-pool liquidity + in-range fee estimate
  let VAULTS = [];       // on-chain vault state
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
    const mins = Math.round((Date.now() / 1000 - POOLS.updated) / 60);
    set("#updated", `${POOLS.pools.length} pools · updated ${mins < 1 ? "just now" : mins + " min ago"}`);
    try { DEPTH = await window.PM.loadDepth(); } catch { DEPTH = null; }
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
    const need = [...new Set(addrs)].filter((a) => !tokenCache[a]);
    const res = await batchCall(need.flatMap((a) => [{ to: a, data: SEL.symbol }, { to: a, data: SEL.decimals }]));
    need.forEach((a, i) => {
      tokenCache[a] = { sym: res[2 * i] ? dec.string(res[2 * i]) : a.slice(0, 6), dec: res[2 * i + 1] ? Number(dec.uint(res[2 * i + 1])) : 18 };
    });
  }
  const priceUsd = (addr) => {
    const t = POOLS?.tokens?.[addr.toLowerCase()];
    return t && POOLS.hypeUsd ? t.hype * POOLS.hypeUsd : null;
  };

  // ------------------------------------------------------------------ vaults
  const VAULT_FIELDS = ["currency0", "currency1", "fee", "tickSpacing", "hooks", "lower", "upper", "getTotalAmounts",
    "totalSupply", "sqrtPrice", "maxTotalSupply", "paused", "name", "symbol", "performanceFeeBps", "refUpdatedAt", "maxRefAge"];

  let vaultTries = 0;
  async function loadVaults() {
    if (!C.factory) { VAULTS = []; renderVaults(); return; }
    try {
      // current factory + retired ones (their vaults stay listed, withdraw-only)
      const facs = [C.factory, ...(C.legacyFactories || [])];
      const lists = await batchCall(facs.map((to) => ({ to, data: SEL.allVaults })));
      // the factory has vaults; an empty answer means the public RPC dropped the call, not "no vaults"
      if (!lists[0] || lists[0] === "0x") throw new Error("busy");
      const legacy = new Set(lists.slice(1).flatMap((l) => (l ? dec.addrArray(l) : [])).map((a) => a.toLowerCase()));
      const addrs = [...dec.addrArray(lists[0]), ...legacy];
      const calls = [];
      for (const a of addrs) {
        for (const f of VAULT_FIELDS) calls.push({ to: a, data: SEL[f] });
        calls.push({ to: a, data: SEL.balanceOf + enc.addr(W.address || NATIVE) });
      }
      const r = await batchCall(calls);
      const n = VAULT_FIELDS.length + 1;
      VAULTS = addrs.map((a, i) => {
        const x = Object.fromEntries(VAULT_FIELDS.map((f, j) => [f, r[i * n + j]]));
        return {
          addr: a,
          c0: dec.addr(x.currency0), c1: dec.addr(x.currency1),
          fee: Number(dec.uint(x.fee)), ts: Number(dec.int(x.tickSpacing)), hooks: dec.addr(x.hooks),
          lower: Number(dec.int(x.lower)), upper: Number(dec.int(x.upper)),
          total0: dec.uint(x.getTotalAmounts, 0), total1: dec.uint(x.getTotalAmounts, 1),
          supply: dec.uint(x.totalSupply), sqrtP: dec.uint(x.sqrtPrice, 0), tick: Number(dec.int(x.sqrtPrice, 1)),
          cap: dec.uint(x.maxTotalSupply), paused: dec.bool(x.paused),
          name: dec.string(x.name), symbol: dec.string(x.symbol), perf: Number(dec.uint(x.performanceFeeBps)),
          refAt: Number(dec.uint(x.refUpdatedAt)), refAge: Number(dec.uint(x.maxRefAge)),
          mine: dec.uint(r[i * n + n - 1]),
          retired: legacy.has(a.toLowerCase()),
          ok: !!(x.currency0 && x.lower && x.upper && x.sqrtPrice && x.getTotalAmounts),
        };
      });
      if (VAULTS.some((v) => !v.ok)) throw new Error("busy");
      await tokens(VAULTS.flatMap((v) => [v.c0, v.c1]));
    } catch (e) {
      // the public Elysium RPC sheds load in bursts: keep what we had and try again shortly
      VAULTS = VAULTS.filter((v) => v.ok);
      if (vaultTries++ < 6) { setTimeout(loadVaults, 1500 * vaultTries); if (!VAULTS.length) return; }
      else if (!VAULTS.length) {
        const msg = `<p class="muted">The Elysium RPC is busy, so the vaults can't be read right now. <a href="">Reload</a> in a moment.</p>`;
        if ($("#vaultList")) $("#vaultList").innerHTML = msg;
        if ($("#vaultMini")) $("#vaultMini").innerHTML = msg;
        return;
      }
    }
    vaultTries = 0;
    renderVaults();
  }

  const tickPrice = (t, d0, d1) => Math.pow(1.0001, t) * 10 ** (d0 - d1);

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

  /** est. APR for this vault: the shared in-range estimate (PM.plan) at the vault's width, after its performance fee */
  function estApr(v) {
    const q = DEPTH?.pools.find((p) => p.t0.addr === v.c0 && p.t1.addr === v.c1 && p.fee === v.fee && p.tickSpacing === v.ts && (p.hooks || NATIVE) === v.hooks);
    if (!q || q.thin) return null;
    const w = Math.pow(1.0001, (v.upper - v.lower) / 2) - 1;
    const r = window.PM.plan(q, Math.max(1000, vaultValue(v) || 0), w);
    return r.apr == null ? null : r.apr * (1 - v.perf / 10_000);
  }

  /** what `amount` USD in this vault would have earned over the last 24h, after the performance fee */
  function estFor(v, amount) {
    const q = DEPTH?.pools.find((p) => p.t0.addr === v.c0 && p.t1.addr === v.c1 && p.fee === v.fee && p.tickSpacing === v.ts && (p.hooks || NATIVE) === v.hooks);
    if (!q || !(amount > 0)) return null;
    const w = Math.pow(1.0001, (v.upper - v.lower) / 2) - 1;
    const r = window.PM.plan(q, amount, w);
    if (r.apr == null) return { thin: true };
    const apr = r.apr * (1 - v.perf / 10_000), tvl = vaultValue(v) || 0;
    return { apr, day: amount * apr / 365, month: amount * apr / 12, share: amount / (tvl + amount), timeIn: r.timeIn };
  }

  function rangeBar(v) {
    const span = (v.upper - v.lower) * 2;
    const left = v.lower - span / 4;
    const at = (t) => Math.max(0, Math.min(100, (t - left) / span * 100));
    const t0 = tokenCache[v.c0], t1 = tokenCache[v.c1];
    const px = tickPrice(v.tick, t0.dec, t1.dec);
    return `<div class="range" title="Range ${num(tickPrice(v.lower, t0.dec, t1.dec))} – ${num(tickPrice(v.upper, t0.dec, t1.dec))} ${esc(t1.sym)} per ${esc(t0.sym)}">
      <div class="band" style="left:${at(v.lower)}%;width:${at(v.upper) - at(v.lower)}%"></div>
      <div class="now" style="left:${at(v.tick)}%" data-l="${num(px)}"></div></div>`;
  }

  /** home page: one line per live vault, linking to the Vaults page */
  function renderVaultMini() {
    const el = $("#vaultMini");
    if (!el) return;
    if (!C.factory) { el.innerHTML = `<p class="muted">Vaults are opening soon.</p>`; return; }
    if (!VAULTS.length) { el.innerHTML = `<p class="muted">Reading the treasury…</p>`; return; }
    el.innerHTML = VAULTS.filter((v) => !v.retired).map((v) => {
      const t0 = tokenCache[v.c0], t1 = tokenCache[v.c1];
      const inRange = v.tick >= v.lower && v.tick < v.upper;
      return `<a class="mini-row" href="vaults.html"><b>${esc(t0.sym)}/${esc(t1.sym)}</b><span>${feeLabel(v.fee)}</span>
        <span>${usd(vaultValue(v))} deposited</span><span class="apr-hi">${pct(estApr(v))}</span><span class="go-arrow">${v.paused ? "paused" : inRange ? "→" : "re-centring"}</span></a>`;
    }).join("");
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
    if (!VAULTS.length) { el.innerHTML = `<p class="muted">Reading the treasury…</p>`; return; }
    el.innerHTML = VAULTS.map((v, i) => {
      if (v.retired && !(v.mine > 0n)) return "";
      const t0 = tokenCache[v.c0], t1 = tokenCache[v.c1];
      const inRange = v.tick >= v.lower && v.tick < v.upper;
      const tvl = vaultValue(v);
      const pool = poolFor(v);
      const apr = estApr(v);
      const share = v.supply > 0n ? Number(v.mine) / Number(v.supply) : 0;
      const capLeft = v.cap > v.supply ? Number(v.cap - v.supply) / Number(v.cap || 1n) : 0;
      // cap is in shares; in dollars it moves with the share price (vault value per share)
      const perShare = v.supply > 0n && tvl != null ? tvl / Number(v.supply) : null;
      const capUsd = perShare != null ? Number(v.cap) * perShare : null, roomUsd = perShare != null ? Number(v.cap - (v.cap > v.supply ? v.supply : v.cap)) * perShare : null;
      return `<article class="vault">
        <div class="pair"><h3>${esc(t0.sym)} / ${esc(t1.sym)}</h3>
          <span class="badge ${v.retired ? "soon" : v.paused ? "out" : inRange ? "in" : "out"}">${v.retired ? "Retired" : v.paused ? "Paused" : inRange ? "In range" : "Re-centring"}</span></div>
        <p class="sub">${v.retired ? "v1 vault · withdraw only. Moved to the safer v3 vault above; withdraw here and deposit there." : `Uniswap v4 · ${feeLabel(v.fee)} pool · ${(v.perf / 100).toFixed(0)}% performance fee`}</p>
        ${rangeBar(v)}
        <dl class="kv">
          <div><dt>Deposits</dt><dd>${usd(tvl)}${capUsd != null ? `<small class="cap-of"> of ~${usd(capUsd)} cap</small>` : ""}</dd></div>
          <div><dt>Est. APR</dt><dd>${pct(apr)}</dd></div>
          <div><dt>${esc(t0.sym)}</dt><dd>${num(toUnits(v.total0, t0.dec))}</dd></div>
          <div><dt>${esc(t1.sym)}</dt><dd>${num(toUnits(v.total1, t1.dec))}</dd></div>
        </dl>
        ${v.retired ? "" : `<div class="calc">
          <label>Estimate for <span class="calc-in">$<input data-calc="${i}" type="number" min="1" step="100" value="1000" inputmode="decimal"></span></label>
          <p class="calc-out" id="calc${i}"></p>
        </div>`}
        <div class="mine">${W.address ? (v.mine > 0n
          ? `Your share: <b>${(share * 100).toFixed(share < 0.01 ? 4 : 2)}%</b> ≈ ${usd(tvl != null ? tvl * share : null)}`
          : "You have no shares in this vault yet.") : "Connect a wallet to see your share."}
          ${capLeft < 0.05 ? `<br><span class="muted">Deposit cap nearly reached.</span>` : ""}</div>
        <div class="acts">
          ${v.retired ? "" : `<button class="btn gold" data-dep="${i}" ${v.paused ? "disabled" : ""}>Deposit</button>`}
          <button class="btn" data-wd="${i}" ${v.mine > 0n ? "" : "disabled"}>Withdraw</button>
        </div>
      </article>`;
    }).join("");
    el.querySelectorAll("[data-dep]").forEach((b) => b.addEventListener("click", () => openDeposit(VAULTS[b.dataset.dep])));
    // earnings calculator on each card
    const calc = (inp) => {
      const v = VAULTS[inp.dataset.calc], amount = parseFloat(inp.value) || 0, r = estFor(v, amount), out = $("#calc" + inp.dataset.calc);
      const tvl = vaultValue(v), perShare = v.supply > 0n && tvl != null ? tvl / Number(v.supply) : null;
      const room = perShare != null ? Number(v.cap > v.supply ? v.cap - v.supply : 0n) * perShare : null;
      out.innerHTML = !r ? `<span class="muted">No estimate for this pool right now.</span>`
        : r.thin ? `<span class="muted">This pool is too thin for an honest estimate.</span>`
        : `≈ <b>${usd(r.day)}</b> a day · <b>${usd(r.month)}</b> a month · est. <b>${pct(r.apr)}</b> APR`
          + `<br><small class="muted">You'd hold ${(r.share * 100).toFixed(1)}% of the vault. Based on the last 24h of fees while price was in the vault's range; price moves (impermanent loss) not included.`
          + (room != null && amount > room ? ` Only about ${usd(room)} of room is left under the cap.` : "") + `</small>`;
    };
    el.querySelectorAll("[data-calc]").forEach((inp) => { inp.addEventListener("input", () => calc(inp)); calc(inp); });
    el.querySelectorAll("[data-wd]").forEach((b) => b.addEventListener("click", () => openWithdraw(VAULTS[b.dataset.wd])));
  }

  // ------------------------------------------------------------------ dialogs
  const { show } = window.UI;
  const dlg = $("#dlg");

  async function balanceOf(token, who) {
    if (token === NATIVE) return BigInt(await window.ETH.rpc("eth_getBalance", [who, "latest"]));
    const [r] = await batchCall([{ to: token, data: SEL.balanceOf + enc.addr(who) }]);
    return dec.uint(r);
  }

  async function ensureAllowance(token, spender, amount, status) {
    if (token === NATIVE) return;
    const [r] = await batchCall([{ to: token, data: SEL.allowance + enc.addr(W.address) + enc.addr(spender) }]);
    if (dec.uint(r) >= amount) return;
    status(`Approve ${tokenCache[token].sym} in your wallet…`);
    await sendTx({ to: token, data: SEL.approve + enc.addr(spender) + enc.uint(amount) });
  }

  /** Vault deposit. Pay with both tokens, or with only one: type a dollar amount, and one click runs it all
   *  — Uniswap's own Universal Router buys the part of the other token the vault needs (0.15% Pactolus fee on
   *  that swap, see config), approvals happen as needed, then both go into the vault at its ratio. */
  async function openDeposit(v) {
    if (!W.address) return window.UI.openWallets(() => openDeposit(v));
    const LP = window.LP, CFG = window.PACTOLUS;
    const t0 = tokenCache[v.c0], t1 = tokenCache[v.c1], T = [t0, t1], C2 = [v.c0, v.c1];
    const px = [priceUsd(v.c0), priceUsd(v.c1)];                       // USD per whole token
    const key = { currency0: v.c0, currency1: v.c1, fee: v.fee, tickSpacing: v.ts, hooks: v.hooks };
    const pool = DEPTH?.pools.find((p) => p.t0.addr === v.c0 && p.t1.addr === v.c1 && p.fee === v.fee && p.tickSpacing === v.ts && !p.hooks);
    const S = { mode: null, bal: [0n, 0n] };
    const sp = Number(v.sqrtP) / 2 ** 96, pRaw = sp * sp;
    // ratio the vault takes deposits at: token1 raw per token0 raw (its holdings, or its range when empty)
    let ratio;
    if (v.supply > 0n && v.total0 > 0n) ratio = Number(v.total1) / Number(v.total0);
    else { const sa = Math.pow(1.0001, v.lower / 2), sb = Math.pow(1.0001, v.upper / 2); const x0 = 1 / sp - 1 / sb, x1 = sp - sa; ratio = x0 > 0 ? x1 / x0 : Infinity; }
    const readBal = async () => { S.bal = await Promise.all([balanceOf(v.c0, W.address), balanceOf(v.c1, W.address)]); };
    await readBal();
    const GAS = 5n * 10n ** 16n;                                         // keep 0.05 HYPE for gas
    const spendable = (i) => C2[i] === NATIVE ? (S.bal[i] > GAS ? S.bal[i] - GAS : 0n) : S.bal[i];
    S.mode = S.bal[1] > 0n && S.bal[0] <= GAS * 2n && v.c0 === NATIVE ? 1 : S.bal[0] > 0n && S.bal[1] > 0n && px[0] && px[1] &&
      toUnits(S.bal[1], t1.dec) * px[1] > 5 ? "both" : 0;                // default: pay with HYPE
    const feeBps = Number(CFG.swapFeeBps || 0), feeTo = CFG.swapFeeRecipient;
    const quote = (side, inRaw) => {                                     // inside the pool's active liquidity
      const f = 1 - v.fee / 1e6, dx = Number(inRaw) * f, L = pool?.L || 0;
      if (!(L > 0)) return { out: side === 0 ? dx * pRaw : dx / pRaw, impact: 0 };
      if (side === 0) { const n = L * sp / (L + dx * sp); return { out: L * (sp - n), impact: 1 - (n / sp) ** 2 }; }
      const n = sp + dx / L; return { out: L * (1 / sp - 1 / n), impact: 1 - (sp / n) ** 2 };
    };

    function render() {
      const modes = [[0, `Only ${esc(t0.sym)}`], [1, `Only ${esc(t1.sym)}`], ["both", `${esc(t0.sym)} + ${esc(t1.sym)}`]];
      const one = S.mode !== "both", i = S.mode;
      show(`<h3>Deposit · ${esc(t0.sym)} / ${esc(t1.sym)}</h3>
        <div class="field"><span>Pay with</span><div class="zoom paywith" role="group">${modes.map(([m, l]) => `<button type="button" data-mode="${m}" class="${String(m) === String(S.mode) ? "on" : ""}">${l}</button>`).join("")}</div></div>
        ${one ? `<label class="field"><span>Amount (USD) <button type="button" id="maxUsd">Max ${usd(toUnits(spendable(i), T[i].dec) * (px[i] || 0))}</button></span>
            <input id="usdIn" inputmode="decimal" placeholder="10" value="10"></label>
            <p class="note" id="eq"></p>`
          : `<label class="field"><span>${esc(t0.sym)} <button type="button" data-max="0">Balance ${num(toUnits(S.bal[0], t0.dec))}</button></span><input id="a0" inputmode="decimal" placeholder="0.0"></label>
             <label class="field"><span>${esc(t1.sym)} <button type="button" data-max="1">Balance ${num(toUnits(S.bal[1], t1.dec))}</button></span><input id="a1" inputmode="decimal" placeholder="0.0"></label>`}
        <ol class="flow-steps" id="steps"></ol>
        <p class="err" id="st"></p>
        <button class="btn gold full" type="button" id="go">Deposit</button>
        <p class="note muted">${one
          ? `One click does it all: Uniswap's own router buys the ${esc(T[1 - i].sym)} the vault needs with part of your ${esc(T[i].sym)} (pool fee ${feeLabel(v.fee)}${feeTo && feeBps ? ` + ${(feeBps / 100).toFixed(2)}% Pactolus fee` : ""} on that part; refused below 99% of the quote), then everything goes into the vault. Confirm each step in your wallet.`
          : `Both tokens go in at the vault's current ratio.${v.c0 === NATIVE ? " Unused HYPE is refunded in the same transaction." : ""}`}</p>`);
      $("#dlgBody").querySelectorAll("[data-mode]").forEach((b) => b.addEventListener("click", () => { S.mode = b.dataset.mode === "both" ? "both" : +b.dataset.mode; render(); }));
      if (one) {
        $("#usdIn").addEventListener("input", preview);
        $("#maxUsd").addEventListener("click", () => { $("#usdIn").value = (Math.floor(toUnits(spendable(i), T[i].dec) * (px[i] || 0) * 100) / 100).toString(); preview(); });
      } else {
        const d = [10 ** t0.dec, 10 ** t1.dec], a0 = $("#a0"), a1 = $("#a1");
        a0.addEventListener("input", () => { const x = parseFloat(a0.value); a1.value = isFinite(x) && isFinite(ratio) ? +(x * d[0] * ratio / d[1]).toPrecision(8) : ""; });
        a1.addEventListener("input", () => { const x = parseFloat(a1.value); a0.value = isFinite(x) && ratio > 0 ? +(x * d[1] / ratio / d[0]).toPrecision(8) : ""; });
        $("#dlgBody").querySelectorAll("[data-max]").forEach((b) => b.addEventListener("click", () => {
          const k = +b.dataset.max; $("#a" + k).value = +toUnits(spendable(k), T[k].dec).toPrecision(8); $("#a" + k).dispatchEvent(new Event("input"));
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
      const swapIn = BigInt(Math.floor(LP.zapSplit(have, i, 1, ratio, pRaw, v.fee)));
      const q = quote(i, swapIn), feeOut = feeTo ? q.out * feeBps / 10_000 : 0;
      return { i, have, dollars, swapIn, out: q.out - feeOut, impact: q.impact, minOut: BigInt(Math.floor(q.out * 0.99)) };
    }

    function preview() {
      const btn = $("#go"), steps = [];
      if (S.mode === "both") {
        steps.push(...[0, 1].filter((k) => C2[k] !== NATIVE).map((k) => `Approve ${T[k].sym} for the vault (if needed)`), "Deposit");
        btn.textContent = "Deposit";
      } else {
        const p = swapPlan(), o = 1 - S.mode;
        $("#eq").textContent = p.err ? p.err : p.have > 0n
          ? `= ${num(toUnits(p.have, T[p.i].dec))} ${T[p.i].sym}: swap ${num(toUnits(p.swapIn, T[p.i].dec))} for about ${num(p.out / 10 ** T[o].dec)} ${T[o].sym} (price impact ${pct(p.impact)}), deposit the rest with it.` : "";
        if (C2[S.mode] !== NATIVE) steps.push(`Approve ${T[S.mode].sym} for Uniswap (if needed)`);
        steps.push(`Buy ${T[o].sym} with part of your ${T[S.mode].sym}`);
        if (C2[o] !== NATIVE) steps.push(`Approve ${T[o].sym} for the vault (if needed)`);
        if (C2[S.mode] !== NATIVE) steps.push(`Approve ${T[S.mode].sym} for the vault (if needed)`);
        steps.push("Deposit into the vault");
        btn.textContent = p.dollars ? `Deposit ${usd(p.dollars)}` : "Deposit";
        btn.disabled = !!p.err || !p.have;
      }
      $("#steps").innerHTML = steps.map((t, k) => `<li id="sx${k}"><b>${esc(t)}</b></li>`).join("");
    }

    const mark = (k, cls) => { const li = $("#sx" + k); if (li) li.className = cls; };

    async function depositAmounts(m0, m1, exact, stepBase, say) {
      if (m0 === 0n && m1 === 0n) throw new Error("Enter an amount.");
      if (m0 > S.bal[0] || m1 > S.bal[1]) throw new Error("Amount is above your balance.");
      // a hair of headroom for price drift between reading and mining (never above the balance)
      const max0 = exact || m0 * 1003n / 1000n > S.bal[0] ? m0 : m0 * 1003n / 1000n;
      const max1 = exact || m1 * 1003n / 1000n > S.bal[1] ? m1 : m1 * 1003n / 1000n;
      let minShares = 0n;
      if (v.supply > 0n) {
        const s0 = v.total0 > 0n ? m0 * v.supply / v.total0 : 2n ** 255n;
        const s1 = v.total1 > 0n ? m1 * v.supply / v.total1 : 2n ** 255n;
        minShares = (s0 < s1 ? s0 : s1) * 99n / 100n;   // 1%: caps what a sandwich inside the price band can take
      }
      let k = stepBase;
      for (const [c, m] of [[v.c0, max0], [v.c1, max1]]) if (c !== NATIVE) { mark(k, "now"); await ensureAllowance(c, v.addr, m, say); mark(k++, "done"); }
      mark(k, "now"); say("Confirm the deposit in your wallet…");
      await sendTx({ to: v.addr, value: v.c0 === NATIVE ? max0 : 0n, data: SEL.deposit + enc.uint(max0) + enc.uint(max1) + enc.uint(minShares) + enc.addr(W.address) });
      mark(k, "done");
    }

    async function go() {
      if (S.done || S.busy) return S.done && window.UI.close();   // the finished dialog's button only closes it
      const btn = $("#go"), st = $("#st");
      S.busy = true;
      const say = (m) => { st.className = "err"; st.textContent = m; };
      btn.disabled = true;
      try {
        if (S.mode === "both") {
          await depositAmounts(fromUnits($("#a0").value || "0", t0.dec), fromUnits($("#a1").value || "0", t1.dec), false, 0, say);
        } else {
          const p = swapPlan();
          if (p.err) throw new Error(p.err);
          if (!p.have) throw new Error("Enter an amount.");
          if (p.impact > 0.05) throw new Error("That swap would move the price more than 5%. Try a smaller amount.");
          const t = C2[p.i], o = 1 - p.i;
          let k = 0;
          if (t !== NATIVE) {                                              // ERC-20 in: Permit2 for the router
            mark(k, "now");
            const [al, p2] = await batchCall([LP.callData.erc20Allowance(t, W.address), LP.callData.p2Allowance(t, W.address, LP.ROUTER)].map(([to, data]) => ({ to, data })));
            if (dec.uint(al) < p.swapIn) { say(`Approve ${T[p.i].sym} for Uniswap's Permit2 in your wallet…`); await sendTx(LP.erc20ApproveTx(t, LP.PERMIT2)); }
            const pa = LP.dec.p2Allowance(p2);
            if (pa.amount < p.swapIn || pa.expiration < Date.now() / 1000 + 120) { say(`Allow ${T[p.i].sym} for the swap in your wallet…`); await sendTx(LP.permit2ApproveTx(t, Math.floor(Date.now() / 1000) + 3600, p.swapIn, LP.ROUTER)); }
            mark(k++, "done");
          }
          const before = [...S.bal];
          mark(k, "now"); say(`Confirm the swap (${T[p.i].sym} → ${T[o].sym}) in your wallet…`);
          await sendTx(LP.swapTx({ key, zeroForOne: p.i === 0, amountIn: p.swapIn, amountOutMin: p.minOut, deadline: BigInt(Math.floor(Date.now() / 1000) + 1200),
            to: W.address, feeBps: feeTo ? feeBps : 0, feeRecipient: feeTo }));
          mark(k++, "done");
          await readBal();
          const got = S.bal[o] - before[o] > 0n ? S.bal[o] - before[o] : 0n;
          let left = p.have - p.swapIn;
          if (left > S.bal[p.i]) left = S.bal[p.i];
          if (C2[p.i] === NATIVE) left = left > 10n ** 15n ? left - 10n ** 15n : 0n;   // tiny margin for gas
          await depositAmounts(p.i === 0 ? left : got, p.i === 0 ? got : left, true, k, say);
        }
        st.className = "ok"; st.innerHTML = `Deposited. Your gold is in the river. See it under <a href="positions.html">Your positions</a>.`;
        S.done = true; S.busy = false;
        btn.textContent = "Done"; btn.disabled = false;
        loadVaults();
        return;
      } catch (e) { say(friendly(e)); }
      S.busy = false;
      btn.disabled = false;
    }

    render();
  }

  async function openWithdraw(v) {
    const t0 = tokenCache[v.c0], t1 = tokenCache[v.c1];
    show(`<h3>Withdraw · ${esc(t0.sym)} / ${esc(t1.sym)}</h3>
      <p class="sub">You receive your share of both tokens plus earned fees.</p>
      <label class="field"><span>Share of your position <button type="button" id="all">All</button></span><input id="pc" inputmode="decimal" value="100"></label>
      <p class="note" id="est"></p>
      <p class="err" id="st"></p>
      <button class="btn gold full" type="button" id="go">Withdraw</button>`);
    const pc = $("#pc"), st = $("#st");
    const calc = () => {
      const p = Math.max(0, Math.min(100, parseFloat(pc.value) || 0));
      const shares = v.mine * BigInt(Math.round(p * 100)) / 10000n;
      const o0 = v.supply ? v.total0 * shares / v.supply : 0n, o1 = v.supply ? v.total1 * shares / v.supply : 0n;
      $("#est").textContent = `≈ ${num(toUnits(o0, t0.dec))} ${t0.sym} + ${num(toUnits(o1, t1.dec))} ${t1.sym}`;
      return { shares, o0, o1 };
    };
    pc.addEventListener("input", calc);
    $("#all").addEventListener("click", () => { pc.value = "100"; calc(); });
    calc();
    $("#go").addEventListener("click", async () => {
      const go = $("#go");
      try {
        const { shares, o0, o1 } = calc();
        if (shares === 0n) throw new Error("Nothing to withdraw.");
        go.disabled = true;
        st.textContent = "Confirm the withdrawal in your wallet…";
        await sendTx({ to: v.addr, data: SEL.withdraw + enc.uint(shares) + enc.uint(o0 * 97n / 100n) + enc.uint(o1 * 97n / 100n) + enc.addr(W.address) });
        st.innerHTML = `<span class="ok">Withdrawn to your wallet.</span>`;
        loadVaults();
      } catch (e) {
        st.textContent = friendly(e);
      } finally { go.disabled = false; }
    });
  }

  const friendly = window.UI.friendly;
  document.addEventListener("pactolus:account", () => ($("#vaultList") || $("#vaultMini")) && loadVaults());

  const wantsVaults = $("#vaultList") || $("#vaultMini");
  loadPools().then(() => wantsVaults && loadVaults());
  if (wantsVaults) setInterval(loadVaults, 30_000);
  setInterval(loadPools, 5 * 60_000);
})();
