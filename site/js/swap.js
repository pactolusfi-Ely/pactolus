// Swap any token on Elysium through the Troy Router.
//  - Pools come from our own index (data/pools.json, every Uniswap v4 pool on Elysium, refreshed every few minutes).
//  - Every direct pool between the two tokens is quoted with Uniswap's V4 Quoter (an exact simulation of the real
//    swap, hooks included: Hermes capture, Montra fees…), then also a split across the two best pools.
//  - The swap is one Troy Router transaction: exact-in, reverts below the minimum, refunds anything unspent.
//  - Pactolus takes a small integrator fee (C.swapFeeBps) from the output, paid by the router in the same tx.
// The vault deposit flow (app.js) reuses encodeSwap + ROUTER for its one-token deposits.
(() => {
  const C = window.PACTOLUS;
  const { batchCall, enc, dec, W, sendTx, rpc } = window.ETH;
  const ROUTER = "0x354E68281C7090725b2934199e09B61F400BeeAD";
  const QUOTER = "0x379F556c5a748BD7Cc9baF0F7A344094Ac1814f5";   // Uniswap V4Quoter on Elysium
  const NATIVE = "0x0000000000000000000000000000000000000000";
  const WHYPE = "0xba876237b0f021a6c6d852d6c26e107997cc5e81";
  const HOOK_NAMES = { "0x2378c8f9c005c3f46545779e6219f37a4f9220c0": "Hermes", "0x6b1216a40b65c83e9c9e18a562c446697b8cf8ec": "Montra" };
  const SWAP = "0xadbf6dd0"; // swap((address,address,uint256,uint256,address,uint40,address,uint16,(uint8,uint256,(address,address,uint24,int24,address),bytes,address)[]))
  const QUOTE = "0xaa9d21cb"; // quoteExactInputSingle(((address,address,uint24,int24,address),bool,uint128,bytes))
  const REF_BPS = Math.min(Number(C.swapFeeBps || 0), 100);
  const REF = C.swapFeeRecipient || NATIVE;
  const SLIP_BPS = 100; // 1%

  const $ = (s, r = document) => r.querySelector(s);
  const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  const fmt = (x) => !isFinite(x) ? "—" : x === 0 ? "0" : Math.abs(x) >= 1000 ? x.toLocaleString("en-US", { maximumFractionDigits: 0 })
    : Math.abs(x) >= 1 ? x.toFixed(4).replace(/\.?0+$/, "") : x.toPrecision(4);
  const fromUnits = (v, d) => {
    const s = String(v).trim();
    if (!/^\d*\.?\d*$/.test(s) || s === "" || s === ".") return 0n;
    const [i, f = ""] = s.split(".");
    return BigInt(i || "0") * 10n ** BigInt(d) + BigInt((f + "0".repeat(d)).slice(0, d) || "0");
  };
  const toNum = (raw, d) => Number(raw) / 10 ** d;
  const lc = (a) => String(a || "").toLowerCase();
  const err = (e) => {
    const m = String(e?.message || e);
    if (/rejected|denied|4001/i.test(m)) return "Cancelled in your wallet.";
    if (/0xe20a4c5d|TooLittleOut/i.test(m)) return "The price moved more than 1% since the quote. Get a new quote and try again.";
    if (/insufficient funds/i.test(m)) return "Not enough HYPE for this amount plus gas.";
    return m.slice(0, 160);
  };

  // ---- ABI encoding
  const w = (x) => BigInt.asUintN(256, BigInt(x)).toString(16).padStart(64, "0");
  const a = (x) => lc(x).replace(/^0x/, "").padStart(64, "0");
  const keyWords = (k) => a(k.currency0) + a(k.currency1) + w(k.fee) + w(k.tickSpacing) + a(k.hooks || NATIVE);
  function encodeSwap(p) {
    const legs = p.legs.map((l) => w(l.kind) + w(l.amountIn) + keyWords(l.key) + w(9 * 32) + a(l.v3 || NATIVE) + w(0)); // hookData: empty
    let offs = "", at = legs.length * 32;
    for (const l of legs) { offs += w(at); at += l.length / 2; }
    return SWAP + w(32)
      + a(p.tokenIn) + a(p.tokenOut) + w(p.amountIn) + w(p.minOut) + a(p.recipient) + w(p.deadline) + a(p.ref) + w(p.refBps) + w(9 * 32)
      + w(legs.length) + offs + legs.join("");
  }
  const quoteData = (key, zeroForOne, amount) => QUOTE + w(32) + keyWords(key) + w(zeroForOne ? 1 : 0) + w(amount) + w(8 * 32) + w(0);

  // ---- data
  const S = { tokens: null, pools: null, from: NATIVE, to: null, amt: "", q: null, seq: 0, busy: false, msg: "", bal: {}, pick: null };
  const tok = (addr) => S.tokens.get(lc(addr));
  const isHype = (addr) => lc(addr) === NATIVE || lc(addr) === WHYPE;

  async function load() {
    const d = await (await fetch("data/pools.json", { cache: "no-store" })).json();
    const pools = (d.pools || []).filter((p) => p.venue === "Uniswap v4" && BigInt(p.liquidity || "0") > 0n);
    const tokens = new Map(), vol = new Map();
    for (const p of pools) for (const t of [p.t0, p.t1]) {
      const addr = isHype(t.addr) ? NATIVE : lc(t.addr);
      if (!tokens.has(addr)) tokens.set(addr, { addr, sym: addr === NATIVE ? "HYPE" : t.sym, name: addr === NATIVE ? "Hyperliquid" : (t.name || t.sym), dec: t.dec });
      vol.set(addr, (vol.get(addr) || 0) + (p.vol24h || 0) + (p.depth2 || 0));
    }
    for (const [k, t] of tokens) t.rank = vol.get(k) || 0;
    S.pools = pools; S.tokens = tokens;
    if (!S.to) S.to = [...tokens.values()].filter((t) => t.addr !== NATIVE).sort((x, y) => y.rank - x.rank)[0]?.addr;
    const troy = [...tokens.values()].find((t) => String(t.sym).toUpperCase() === "TROY"); if (troy && S.to !== troy.addr && !S.touched) S.to = troy.addr;
  }

  /** every direct pool between the two tokens, HYPE and WHYPE treated as one (the router wraps for you) */
  function poolsFor(from, to) {
    const same = (x, y) => (isHype(x) && isHype(y)) || lc(x) === lc(y);
    return S.pools.filter((p) => (same(p.t0.addr, from) && same(p.t1.addr, to)) || (same(p.t1.addr, from) && same(p.t0.addr, to)))
      .map((p) => ({ p, key: { currency0: p.t0.addr, currency1: p.t1.addr, fee: p.fee, tickSpacing: p.tickSpacing, hooks: p.hooks || NATIVE }, z: same(p.t0.addr, from) }));
  }
  const poolName = (p) => {
    const h = HOOK_NAMES[lc(p.hooks)];
    const fee = p.fee === 8388608 ? "dynamic fee" : `${+(p.fee / 1e4).toFixed(2)}%`;
    return h ? `${h} pool` : `Uniswap v4 · ${fee}${p.hooks && lc(p.hooks) !== NATIVE ? " · hook" : ""}`;
  };

  async function quote(from, to, amountIn) {
    const cands = poolsFor(from, to).sort((x, y) => (y.p.depth2 || 0) - (x.p.depth2 || 0)).slice(0, 8);
    if (!cands.length) return { none: true };
    const r = await batchCall(cands.map((c) => ({ to: QUOTER, data: quoteData(c.key, c.z, amountIn) })));
    const routes = cands.map((c, i) => ({ ...c, out: r[i] ? dec.uint(r[i]) : 0n })).filter((c) => c.out > 0n).sort((x, y) => (y.out > x.out ? 1 : -1));
    if (!routes.length) return { routes: [], best: null };
    let best = { legs: [{ c: routes[0], amountIn }], out: routes[0].out };
    if (routes.length > 1) {   // try splitting across the two best pools
      const [A, B] = routes, shares = [3000n, 5000n, 7000n];
      const calls = [];
      for (const s of shares) { const ia = amountIn * s / 10_000n; calls.push({ to: QUOTER, data: quoteData(A.key, A.z, ia) }, { to: QUOTER, data: quoteData(B.key, B.z, amountIn - ia) }); }
      const rr = await batchCall(calls);
      shares.forEach((s, i) => {
        if (!rr[2 * i] || !rr[2 * i + 1]) return;
        const ia = amountIn * s / 10_000n, out = dec.uint(rr[2 * i]) + dec.uint(rr[2 * i + 1]);
        if (out > best.out) best = { legs: [{ c: A, amountIn: ia }, { c: B, amountIn: amountIn - ia }], out, split: s };
      });
    }
    return { routes, best };
  }

  async function balanceOf(addr) {
    if (!W.address) return null;
    if (addr === NATIVE) return BigInt(await rpc("eth_getBalance", [W.address, "latest"]));
    const [r] = await batchCall([{ to: addr, data: "0x70a08231" + enc.addr(W.address) }]);
    return r ? dec.uint(r) : 0n;
  }
  async function refreshBal() {
    if (!W.address) return;
    const [x, y] = await Promise.all([balanceOf(S.from), S.to ? balanceOf(S.to) : null]).catch(() => [null, null]);
    S.bal = { [S.from]: x, [S.to]: y };
  }

  // ---- view
  function tokenBtn(which) {
    const t = tok(which === "from" ? S.from : S.to);
    return `<button type="button" class="sw-tok" data-pick="${which}">${t ? `<b>${esc(t.sym)}</b>` : "Pick a token"}<i>▾</i></button>`;
  }
  function picker(which) {
    const other = which === "from" ? S.to : S.from;
    const direct = new Set([...S.tokens.values()].filter((t) => other && poolsFor(t.addr, other).length).map((t) => t.addr));
    const list = [...S.tokens.values()].filter((t) => t.addr !== other).sort((x, y) => (direct.has(y.addr) - direct.has(x.addr)) || y.rank - x.rank);
    return `<div class="sw-pick"><input id="swFind" placeholder="Search a name or paste an address" autocomplete="off">
      <div class="sw-list" id="swList">${list.slice(0, 400).map((t) => `<button type="button" data-tok="${t.addr}"><b>${esc(t.sym)}</b><span>${esc(t.name)}</span><small>${t.addr === NATIVE ? "native" : t.addr.slice(0, 6) + "…" + t.addr.slice(-4)}</small></button>`).join("")}</div>
      <p class="muted small">Tokens with a direct pool to ${esc(tok(other || NATIVE)?.sym || "HYPE")} come first.</p></div>`;
  }

  function paint(el) {
    const tf = tok(S.from), tt = tok(S.to), q = S.q;
    const net = q?.best ? toNum(q.best.out, tt.dec) * (1 - REF_BPS / 1e4) : 0;
    const bf = S.bal[S.from], bt = S.bal[S.to];
    const routeRow = (r) => { const on = q.best.legs.some((l) => l.c === r);
      return `<div class="sw-route${on ? " best" : ""}"><span>${esc(poolName(r.p))}</span><b class="num">${fmt(toNum(r.out, tt.dec))} ${esc(tt.sym)}</b>${on ? `<em>${q.best.legs.length > 1 ? "split" : "best"}</em>` : ""}</div>`; };
    const via = q?.best ? (q.best.legs.length > 1 ? `${q.best.legs.map((l) => `${Math.round(Number(l.amountIn * 100n / fromUnits(S.amt, tf.dec)))}% ${esc(poolName(l.c.p))}`).join(" + ")}` : esc(poolName(q.best.legs[0].c.p))) : "";
    el.innerHTML = `<div class="sw-wrap">
      <div class="vfacts-box sw-box">
        <label class="field"><span>You pay${bf != null ? ` <button type="button" id="swMax">Max</button> <small class="muted">wallet ${fmt(toNum(bf, tf.dec))}</small>` : ""}</span>
          <div class="sw-line"><input id="swAmt" inputmode="decimal" placeholder="0" value="${esc(S.amt)}">${tokenBtn("from")}</div></label>
        <button type="button" class="sw-flip" id="swFlip" aria-label="Swap direction">⇅</button>
        <label class="field"><span>You get${bt != null && tt ? ` <small class="muted">wallet ${fmt(toNum(bt, tt.dec))}</small>` : ""}</span>
          <div class="sw-line"><input readonly tabindex="-1" value="${q?.best ? fmt(net) : ""}" placeholder="0">${tokenBtn("to")}</div></label>
        ${S.pick ? picker(S.pick) : ""}
        <div class="sw-routes">${q?.none ? `<p class="muted small">No direct pool between ${esc(tf.sym)} and ${esc(tt.sym)}. Swap to HYPE first, then from HYPE.</p>`
          : q?.best ? q.routes.slice(0, 4).map(routeRow).join("") : q && !q.best ? `<p class="muted small">No pool can fill this amount right now.</p>`
          : `<p class="muted small">${S.busy ? "Quoting every pool…" : "Enter an amount."}</p>`}</div>
        ${q?.best ? `<dl class="sw-sum">
          <div><dt>Minimum</dt><dd class="num">${fmt(net * (1 - SLIP_BPS / 1e4))} ${esc(tt.sym)} <small class="muted">1% slippage max</small></dd></div>
          <div><dt>Route</dt><dd>${via}</dd></div>
          ${REF_BPS ? `<div><dt>Pactolus fee</dt><dd>${(REF_BPS / 100).toFixed(2)}% of the output</dd></div>` : ""}</dl>` : ""}
        <button class="btn gold sw-go" id="swGo" ${q?.best && !S.busy ? "" : W.address ? "disabled" : ""}>${!W.address ? "Connect wallet" : q?.best ? `Swap ${esc(tf.sym)} → ${esc(tt.sym)}` : "Swap"}</button>
        <p class="err small" id="swMsg">${esc(S.msg)}</p>
      </div>
      <div class="unstake-note sw-why"><b>How it works</b>
        <ul><li>Any token with a pool on Elysium: every direct pool between the two is quoted live with Uniswap's own quoter, hooks included, and your swap takes the best one or splits across the two best.</li>
          <li>Troy coins also trade in a Hermes pool next to their launch pool; when the Hermes pool pays more, the swap goes there, and the Hermes cashback goes to the wallet that signs: yours.</li>
          <li>Everything runs through the <a href="${C.explorer}/address/${ROUTER}" target="_blank" rel="noopener">Troy Router</a> in one transaction. If the price moves more than 1% before it lands, it reverts and you keep your funds.</li>
          <li>The router never holds funds between transactions, and anything it doesn't spend is refunded.</li></ul></div>
    </div>`;
    bind(el);
  }

  function bind(el) {
    el.querySelectorAll("[data-pick]").forEach((b) => b.addEventListener("click", () => { S.pick = S.pick === b.dataset.pick ? null : b.dataset.pick; paint(el); $("#swFind")?.focus(); }));
    el.querySelectorAll("[data-tok]").forEach((b) => b.addEventListener("click", () => choose(el, b.dataset.tok)));
    $("#swFind")?.addEventListener("input", (e) => {
      const f = e.target.value.trim().toLowerCase();
      el.querySelectorAll("#swList [data-tok]").forEach((b) => { b.hidden = !!f && !b.textContent.toLowerCase().includes(f) && !b.dataset.tok.includes(f); });
    });
    $("#swFlip").addEventListener("click", () => { [S.from, S.to] = [S.to, S.from]; S.amt = ""; S.q = null; refreshBal().then(() => paint(el)); });
    let t = null;
    $("#swAmt").addEventListener("input", (e) => { S.amt = e.target.value; clearTimeout(t); t = setTimeout(() => requote(el), 450); });
    $("#swMax")?.addEventListener("click", () => {
      const b = S.bal[S.from] || 0n, raw = S.from === NATIVE ? b - 10n ** 16n : b;   // keep 0.01 HYPE for gas
      S.amt = raw > 0n ? String(toNum(raw, tok(S.from).dec)) : "0"; requote(el);
    });
    $("#swGo").addEventListener("click", () => (W.address ? go(el) : window.UI.openWallets(async () => { await refreshBal(); paint(el); })));
  }

  async function choose(el, addr) {
    S.touched = true;
    if (S.pick === "from") { if (addr === S.to) S.to = S.from; S.from = addr; } else { if (addr === S.from) S.from = S.to; S.to = addr; }
    S.pick = null; S.q = null; S.msg = "";
    await refreshBal(); paint(el); requote(el);
  }

  async function requote(el) {
    const tf = tok(S.from), seq = ++S.seq, amountIn = tf ? fromUnits(S.amt, tf.dec) : 0n;
    S.q = null; S.busy = amountIn > 0n && !!S.to;
    const focused = document.activeElement?.id === "swAmt", pos = focused ? document.activeElement.selectionStart : null;
    paint(el);
    if (focused) { const i = $("#swAmt"); i.focus(); try { i.setSelectionRange(pos, pos); } catch {} }
    if (!S.busy) return;
    try { const q = await quote(S.from, S.to, amountIn); if (seq !== S.seq) return; S.q = q; S.msg = ""; }
    catch (e) { if (seq !== S.seq) return; S.msg = err(e); }
    S.busy = false;
    const f2 = document.activeElement?.id === "swAmt", p2 = f2 ? document.activeElement.selectionStart : null;
    paint(el);
    if (f2) { const i = $("#swAmt"); i.focus(); try { i.setSelectionRange(p2, p2); } catch {} }
  }

  async function go(el) {
    const tf = tok(S.from), tt = tok(S.to), amountIn = fromUnits(S.amt, tf.dec);
    const say = (m) => { S.msg = m; const e = $("#swMsg"); if (e) e.textContent = m; };
    const btn = $("#swGo"); btn.disabled = true;
    try {
      if (amountIn <= 0n) throw new Error("Enter an amount.");
      const have = await balanceOf(S.from);
      if (amountIn > have) throw new Error("More than your wallet holds.");
      say("Checking the latest price…");
      const q = await quote(S.from, S.to, amountIn); S.q = q;
      if (!q.best) throw new Error("No pool can fill this amount right now.");
      const net = q.best.out * BigInt(10_000 - REF_BPS) / 10_000n;
      const p = { tokenIn: S.from, tokenOut: S.to, amountIn, minOut: net * BigInt(10_000 - SLIP_BPS) / 10_000n, recipient: W.address,
        deadline: BigInt(Math.floor(Date.now() / 1000) + 300), ref: REF, refBps: REF_BPS,
        legs: q.best.legs.map((l) => ({ kind: 0, amountIn: l.amountIn, key: l.c.key })) };
      const data = encodeSwap(p), value = S.from === NATIVE ? amountIn : 0n;
      if (S.from !== NATIVE) {
        const [r] = await batchCall([{ to: S.from, data: "0xdd62ed3e" + enc.addr(W.address) + enc.addr(ROUTER) }]);
        if (!r || dec.uint(r) < amountIn) { say(`Approve ${tf.sym} for the Troy Router in your wallet (this amount only)…`); await sendTx({ to: S.from, data: "0x095ea7b3" + enc.addr(ROUTER) + enc.uint(amountIn) }); }
      }
      // dry-run the exact transaction first, so a bad quote fails here and not on-chain
      await rpc("eth_call", [{ from: W.address, to: ROUTER, data, value: "0x" + value.toString(16) }, "latest"]);
      say("Confirm the swap in your wallet…");
      const h = await sendTx({ to: ROUTER, data, value });
      S.amt = ""; S.q = null; S.msg = ""; await refreshBal();
      paint(el);
      $("#swMsg").innerHTML = `<span class="ok">Swapped ${esc(tf.sym)} → ${esc(tt.sym)}. ${window.UI.txLink ? window.UI.txLink(h) : ""}</span>`;
    } catch (e) { say(err(e)); btn.disabled = false; }
  }

  async function render(el) {
    el.innerHTML = `<p class="muted">Loading pools…</p>`;
    try { await load(); } catch { el.innerHTML = `<div class="app-empty">The pool list isn't available right now. Reload in a moment.</div>`; return; }
    await refreshBal();
    if (!S.amt) S.amt = "0.1";
    requote(el);
  }

  window.SWAPR = { render, encodeSwap, ROUTER };
})();
