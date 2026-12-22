// "Add liquidity" dialog: straight into Uniswap's own v4 PositionManager through Permit2 (see lp.js).
// "Pay with" lets you bring both tokens or only one: with one token, about half is first swapped into the
// other through Uniswap's Universal Router (same pool), then both are added. Pactolus contracts are not
// involved; the user receives the Uniswap position NFT. window.PROVIDE.open(q, w, usd)
(() => {
  const E = window.ETH, LP = window.LP, PM = window.PM, UI = window.UI;
  const { esc, usd, num, amt, pct, feeLabel } = PM;
  const NATIVE = LP.NATIVE;
  const $ = (id) => document.getElementById(id);
  const now = () => Math.floor(Date.now() / 1000);
  const human = (raw, dec) => Number(raw) / 10 ** dec;
  const toInput = (x) => !isFinite(x) || x <= 0 ? "" : String(Number(x.toPrecision(8)));
  const rawStr = (raw, dec) => { const s = raw.toString().padStart(dec + 1, "0"); const f = s.slice(-dec).replace(/0+$/, ""); return s.slice(0, -dec) + (f ? "." + f : ""); };
  const call1 = async ([to, data]) => (await E.batchCall([{ to, data }]))[0];
  const calls = (pairs) => E.batchCall(pairs.map(([to, data]) => ({ to, data })));
  const keyOf = (q) => ({ currency0: q.t0.addr, currency1: q.t1.addr, fee: q.fee, tickSpacing: q.tickSpacing, hooks: q.hooks || NATIVE });
  const GAS_KEEP = 0.05; // HYPE kept back for gas when using "Max"
  const FEE_BPS = Number(window.PACTOLUS.swapFeeBps || 0), FEE_TO = window.PACTOLUS.swapFeeRecipient;

  let A = null;

  async function open(q, w, amountUsd) {
    if (!q || q.hooks) return;
    const key = keyOf(q);
    if (LP.poolId(key) !== q.id) { UI.show(`<h3>Can't add here</h3><p class="err">This pool's key doesn't match its id. Nothing was sent.</p>`); return; }
    UI.show(`<h3>Add liquidity</h3><p class="sub">${esc(q.pair)} · Uniswap v4 · ${feeLabel(q.fee)}</p><p class="muted">Reading the pool…</p>`);
    try {
      A = { q, key, w, amountUsd, me: E.W.address, mode: null, zapDone: null };
      await readPool();
      await readWallet();
      // one-sided by default when the wallet only holds one of the two tokens
      const has = [0, 1].map((i) => A.bal[i] > (i === 0 && q.t0.addr === NATIVE ? BigInt(1e17) : 0n));
      A.mode = has[0] && !has[1] ? 0 : has[1] && !has[0] ? 1 : "both";
      render();
    } catch (e) { UI.show(`<h3>Add liquidity</h3><p class="err">${esc(UI.friendly(e))}</p>`); }
  }

  async function readPool() {
    const s0 = LP.dec.slot0(await call1(LP.callData.slot0(A.q.id)));
    const [lo, hi] = LP.rangeTicks(s0.tick, A.w, A.q.tickSpacing);
    const sp = Number(s0.sqrtPriceX96) / 2 ** 96;
    const [x0, x1] = LP.amountsFor(1, sp, LP.sqrtAtTick(lo), LP.sqrtAtTick(hi));   // raw tokens per unit of liquidity
    Object.assign(A, { s0, lo, hi, sp, x0, x1 });
  }

  async function readWallet() {
    const { q, me } = A, toks = [q.t0.addr, q.t1.addr];
    const pairs = [];
    toks.forEach((t) => { if (t !== NATIVE) pairs.push(LP.callData.balance(t, me), LP.callData.erc20Allowance(t, me), LP.callData.p2Allowance(t, me), LP.callData.p2Allowance(t, me, LP.ROUTER)); });
    pairs.push(["0xca11bde05977b3631167028862be2a173976ca11", "0x4d2301cc" + me.slice(2).padStart(64, "0")]); // Multicall3.getEthBalance
    const all = await calls(pairs);
    const nat = BigInt(all.pop() || "0x0");
    const r = all;
    let k = 0;
    A.bal = []; A.allow = []; A.p2 = []; A.p2r = [];
    const free = { amount: LP.MAX160, expiration: 2 ** 47 };
    toks.forEach((t, i) => {
      if (t === NATIVE) { A.bal[i] = nat; A.allow[i] = LP.MAX160; A.p2[i] = free; A.p2r[i] = free; return; }
      A.bal[i] = LP.dec.uint(r[k]); A.allow[i] = LP.dec.uint(r[k + 1]); A.p2[i] = LP.dec.p2Allowance(r[k + 2]); A.p2r[i] = LP.dec.p2Allowance(r[k + 3]); k += 4;
    });
  }

  const tok = (i) => (i ? A.q.t1 : A.q.t0);
  const usdOf = (i, x) => x * (i ? A.q.u1 * 10 ** A.q.t1.dec : A.q.u0 * 10 ** A.q.t0.dec);

  // ---------------------------------------------------------------- layout
  function render() {
    const { q } = A;
    const pr = (t) => num(LP.sqrtAtTick(t) ** 2 * 10 ** (q.t0.dec - q.t1.dec));
    const modes = [["both", `${esc(q.t0.sym)} + ${esc(q.t1.sym)}`], [0, `Only ${esc(q.t0.sym)}`], [1, `Only ${esc(q.t1.sym)}`]];
    const body = UI.show(`<h3>Add liquidity</h3>
      <p class="sub">${esc(q.pair)} · Uniswap v4 · ${feeLabel(q.fee)}</p>
      <div class="field"><span>Pay with</span>
        <div class="zoom paywith" role="group" aria-label="Pay with">${modes.map(([m, l]) => `<button type="button" data-mode="${m}" class="${String(m) === String(A.mode) ? "on" : ""}" ${A.zapDone ? "disabled" : ""}>${l}</button>`).join("")}</div></div>
      <div class="range-line"><span>Range ±${(A.w * 100).toFixed(0)}%</span><b>${pr(A.lo)} – ${pr(A.hi)}</b><small>${esc(q.t1.sym)} per ${esc(q.t0.sym)} · now ${num(q.price)}</small></div>
      <div id="inputs"></div>
      <p class="note" id="aVal"></p>
      <ol class="flow-steps" id="fsteps"></ol>
      <p class="err" id="st"></p>
      <button type="button" class="btn gold full" id="go" disabled>…</button>
      <p class="note muted" id="fine"></p>`);
    body.querySelectorAll("[data-mode]").forEach((b) => b.addEventListener("click", () => { A.mode = b.dataset.mode === "both" ? "both" : +b.dataset.mode; render(); }));
    renderInputs();
  }

  function renderInputs() {
    const { q } = A;
    const field = (i, val) => `<label class="field"><span>${esc(tok(i).sym)} <button type="button" data-max="${i}">Max <i>${amt(human(A.bal[i], tok(i).dec))}</i></button></span>
      <input id="a${i}" inputmode="decimal" autocomplete="off" value="${val}" ${A.zapDone ? "readonly" : ""}></label>`;
    const pre = PM.plan(q, A.amountUsd, A.w);
    if (A.mode === "both") {
      const v0 = A.zapDone ? rawStr(A.zapDone[0], q.t0.dec) : toInput(pre.amt0), v1 = A.zapDone ? rawStr(A.zapDone[1], q.t1.dec) : toInput(pre.amt1);
      $("inputs").innerHTML = field(0, v0) + field(1, v1);
      $("fine").textContent = A.zapDone
        ? "These are the tokens left after your swap plus what it returned. You deposit at most these; if the price moves more than about 0.5% first, Uniswap refuses it and nothing is spent."
        : "You deposit at most these amounts. If the price moves more than about 0.5% before your transaction lands, Uniswap refuses it and nothing is spent. Unused HYPE is refunded.";
      if (!A.zapDone) { $("a0").addEventListener("input", () => link(0)); $("a1").addEventListener("input", () => link(1)); }
    } else {
      const i = A.mode, total = A.amountUsd / (i ? q.u1 * 10 ** q.t1.dec : q.u0 * 10 ** q.t0.dec);
      $("inputs").innerHTML = field(i, toInput(Math.min(total, human(A.bal[i], tok(i).dec))));
      $("a" + i).addEventListener("input", update);
      $("fine").textContent = `First Uniswap's own router swaps part of your ${tok(i).sym} into ${tok(1 - i).sym} in this same pool. On that part you pay the pool's ${feeLabel(q.fee)} fee (to its liquidity providers)` +
        (FEE_TO && FEE_BPS ? ` and a ${(FEE_BPS / 100).toFixed(2)}% Pactolus fee` : "") + `, and you get at least 99% of the quote or it's refused. Then both go into your position. Paying with both tokens has no Pactolus fee.`;
    }
    $("dlgBody").querySelectorAll("[data-max]").forEach((b) => b.addEventListener("click", () => {
      const i = +b.dataset.max;
      let v = human(A.bal[i], tok(i).dec);
      if (tok(i).addr === NATIVE) v = Math.max(0, v - GAS_KEEP);
      $("a" + i).value = toInput(v);
      A.mode === "both" ? link(i) : update();
    }));
    A.mode === "both" && !A.zapDone ? link(0) : update();
  }

  /** both-token mode: keep the two amounts in the ratio the range needs */
  function link(from) {
    const { q, x0, x1 } = A, other = from ? 0 : 1;
    const v = Number($("a" + from).value);
    const xf = from ? x1 : x0, xo = from ? x0 : x1;
    if (xf === 0) $("a" + from).value = "";
    else if (isFinite(v) && v > 0) $("a" + other).value = toInput(v * 10 ** tok(from).dec / xf * xo / 10 ** tok(other).dec);
    else if (!$("a" + from).value) $("a" + other).value = "";
    $("a0").disabled = x0 === 0; $("a1").disabled = x1 === 0;
    update();
  }

  /** swap quote inside the active liquidity (exact while price stays in the current tick range) */
  function quote(side, amountInRaw) {
    const { q, sp } = A, L = q.L, f = 1 - q.fee / 1e6, dx = Number(amountInRaw) * f;
    if (!(L > 0)) return { out: 0, impact: 1 };
    if (side === 0) { const spn = L * sp / (L + dx * sp); return { out: L * (sp - spn), impact: 1 - (spn / sp) ** 2 }; }
    const spn = sp + dx / L; return { out: L * (1 / sp - 1 / spn), impact: 1 - (sp / spn) ** 2 };
  }

  // ---------------------------------------------------------------- what to sign next
  function plan() {
    const { q } = A;
    if (A.mode !== "both") {                                   // one-sided: swap first
      const i = A.mode, t = tok(i);
      let have;
      try { have = LP.toRaw($("a" + i).value || "0", t.dec); } catch { return { err: "Enter a valid amount." }; }
      if (have === 0n) return { err: " " };
      if (have > A.bal[i]) return { err: `You only have ${amt(human(A.bal[i], t.dec))} ${t.sym}.` };
      const swapIn = BigInt(Math.floor(LP.zapSplit(have, i, A.x0, A.x1, A.sp * A.sp, q.fee)));
      const qu = quote(i, swapIn);
      const minOut = BigInt(Math.floor(qu.out * 0.99));
      const feeOut = FEE_TO ? qu.out * FEE_BPS / 10_000 : 0;
      const info = { swapIn, out: qu.out - feeOut, feeOut, impact: qu.impact, have };
      const steps = [];
      if (t.addr !== NATIVE) {
        steps.push({ done: A.allow[i] >= swapIn, label: `Approve ${t.sym}`, hint: "once per token, lets Uniswap's Permit2 move it", tx: LP.erc20ApproveTx(t.addr, LP.PERMIT2), what: `${t.sym} approved` });
        steps.push({ done: A.p2r[i].amount >= swapIn && A.p2r[i].expiration >= now() + 120, label: `Allow ${t.sym} for the swap`, hint: "exact amount for Uniswap's router, expires in 1 hour",
          tx: LP.permit2ApproveTx(t.addr, now() + 3600, swapIn, LP.ROUTER), what: `${t.sym} allowed for the swap` });
      }
      steps.push({ done: false, label: `Swap ${amt(human(swapIn, t.dec))} ${t.sym} → ${tok(1 - i).sym}`, hint: "through Uniswap's Universal Router, same pool",
        tx: LP.swapTx({ key: A.key, zeroForOne: i === 0, amountIn: swapIn, amountOutMin: minOut, deadline: BigInt(now() + 1200),
          to: A.me, feeBps: FEE_TO ? FEE_BPS : 0, feeRecipient: FEE_TO }), swap: { i, have, swapIn } });
      steps.push({ done: false, label: "Approve & add liquidity", hint: "next: the usual Permit2 steps, then your position NFT" });
      return { steps, info };
    }
    let raw;
    if (A.zapDone) raw = A.zapDone;
    else try { raw = [LP.toRaw($("a0").value || "0", q.t0.dec), LP.toRaw($("a1").value || "0", q.t1.dec)]; } catch { return { err: "Enter a valid amount." }; }
    if (raw[0] === 0n && raw[1] === 0n) return { err: " " };
    for (const i of [0, 1]) if (raw[i] > A.bal[i]) {
      const other = 1 - i;
      return { err: `You only have ${amt(human(A.bal[i], tok(i).dec))} ${tok(i).sym}.` + (A.bal[other] > 0n ? ` Choose "Only ${tok(other).sym}" above to swap part of it.` : "") };
    }
    const steps = [];
    [0, 1].forEach((i) => {
      const t = tok(i);
      if (t.addr === NATIVE || raw[i] === 0n) return;
      steps.push({ done: A.allow[i] >= raw[i], label: `Approve ${t.sym}`, hint: "once per token, lets Uniswap's Permit2 move it", tx: LP.erc20ApproveTx(t.addr, LP.PERMIT2), what: `${t.sym} approved` });
      steps.push({ done: A.p2[i].amount >= raw[i] && A.p2[i].expiration >= now() + 120, label: `Allow this ${t.sym} amount`, hint: "exact amount, expires in 1 hour",
        tx: LP.permit2ApproveTx(t.addr, now() + 3600, raw[i]), what: `${t.sym} allowance set` });
    });
    steps.push({ done: false, label: "Add liquidity", hint: "mints your Uniswap position NFT", mint: raw });
    return { steps, raw };
  }

  function update() {
    const { q } = A, b = $("go");
    const p = plan();
    // value + estimate line
    let total = 0, extra = "";
    if (A.mode === "both") {
      const a0 = A.zapDone ? human(A.zapDone[0], q.t0.dec) : Number($("a0").value) || 0;
      const a1 = A.zapDone ? human(A.zapDone[1], q.t1.dec) : Number($("a1").value) || 0;
      total = usdOf(0, a0) + usdOf(1, a1);
    } else if (p.info) {
      const i = A.mode;
      total = usdOf(i, human(p.info.have, tok(i).dec));
      extra = ` Swap ${amt(human(p.info.swapIn, tok(i).dec))} ${tok(i).sym} for about ${amt(p.info.out / 10 ** tok(1 - i).dec)} ${tok(1 - i).sym}` +
        ` (price impact ${pct(p.info.impact)}` + (p.info.feeOut ? `, Pactolus fee ${(FEE_BPS / 100).toFixed(2)}% ≈ ${usd(usdOf(1 - i, p.info.feeOut / 10 ** tok(1 - i).dec))}` : "") + ")." +
        (p.info.impact > 0.02 ? " That's a large impact for this pool: try a smaller amount." : "");
    }
    const est = PM.plan(q, total, A.w);
    $("aVal").textContent = (total ? `About ${usd(total)} in total` + (est.apr != null ? ` · est. ${pct(est.apr)} APR, ${usd(est.day)} a day while in range.` : ".") : "") + extra;
    const steps = p.steps || plan.lastSteps || [];
    if (p.steps) plan.lastSteps = p.steps;
    const next = p.steps?.find((s) => !s.done);
    $("fsteps").innerHTML = steps.map((s) => `<li class="${s.done ? "done" : s === next && !p.err ? "now" : ""}"><b>${esc(s.label)}</b><small>${esc(s.hint)}</small></li>`).join("");
    if ($("st").className !== "ok") $("st").textContent = (p.err || "").trim();
    b.disabled = !!p.err || !next || (A.mode !== "both" && p.info?.impact > 0.05);
    b.textContent = !next ? "Add liquidity" : A.auto ? next.label + "…" : p.steps.filter((x) => !x.done).length > 1 ? (A.mode !== "both" ? "Swap & add liquidity" : "Approve & add liquidity") : next.label;
    b.onclick = () => { A.auto = true; run(next); };   // one click runs every remaining step in order
  }

  async function run(s) {
    const b = $("go"), st = $("st"), me = A.me;           // every step belongs to the account that opened this
    b.disabled = true; st.className = "err"; st.textContent = "Confirm in your wallet…";
    try {
      if (s.mint) {
        const s0 = LP.dec.slot0(await call1(LP.callData.slot0(A.q.id)));   // size for the pool as it is now
        const tx = LP.mintTx({ key: A.key, tickLower: A.lo, tickUpper: A.hi, sqrtPriceX96: s0.sqrtPriceX96,
          amount0Max: s.mint[0], amount1Max: s.mint[1], owner: me, deadline: BigInt(now() + 1200) });
        const h = await E.sendTx({ ...tx, from: me });
        UI.show(`<h3>Liquidity added</h3><p class="sub">${esc(A.q.pair)} · ±${(A.w * 100).toFixed(0)}%</p>
          <p class="ok">Your Uniswap position NFT is in your wallet. Transaction ${UI.txLink(h)}.</p>
          <p class="note muted">It earns fees while the price stays inside your range. Collect fees or remove it any time from Your positions.</p>
          <div class="acts-col"><a class="btn gold" href="/positions">See your positions</a><button type="button" class="btn" data-close>Stay here</button></div>`)
          .querySelector("[data-close]").addEventListener("click", UI.close);
        document.dispatchEvent(new CustomEvent("pactolus:positions"));
        return;
      }
      if (s.swap) {
        const other = 1 - s.swap.i, before = A.bal[other];
        const h = await E.sendTx({ ...s.tx, from: me });
        await readWallet();
        let got = A.bal[other] - before;
        if (tok(other).addr === NATIVE) got = got > 0n ? got : 0n;           // gas was paid in HYPE too
        const left = s.swap.have - s.swap.swapIn;
        const z = [0n, 0n]; z[s.swap.i] = left < A.bal[s.swap.i] ? left : A.bal[s.swap.i]; z[other] = got;
        if (tok(s.swap.i).addr === NATIVE) z[s.swap.i] = z[s.swap.i] > BigInt(1e15) ? z[s.swap.i] - BigInt(1e15) : 0n; // tiny gas margin
        A.zapDone = z; A.mode = "both"; plan.lastSteps = null;
        await readPool();
        render();
        $("st").className = "ok"; $("st").innerHTML = `Swapped · ${UI.txLink(h)}. ` + (A.auto ? "Continuing…" : "Now add both to your position.");
        return next();
      }
      const h = await E.sendTx({ ...s.tx, from: me });
      await readWallet();
      update();
      st.className = "ok"; st.innerHTML = `${esc(s.what)} · ${UI.txLink(h)}`;
      return next();
    } catch (e) { A.auto = false; st.className = "err"; st.textContent = UI.friendly(e); b.disabled = false; }
  }

  /** after a step lands, go straight on to the next one while the user is running the whole flow */
  function next() {
    if (!A.auto) return;
    const p = plan(), n = p.steps?.find((x) => !x.done);
    if (p.err || !n) { A.auto = false; return; }
    $("go").disabled = true;
    return run(n);
  }

  window.PROVIDE = { open: (q, w, amountUsd) => UI.withWallet(() => open(q, w, amountUsd)) };
})();
