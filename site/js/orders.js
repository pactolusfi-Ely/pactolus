// Pactolus Range Orders (orders.html): place, watch, cancel and claim orders on the PactolusRangeOrders contract
// (PACTOLUS.rangeOrders). With no address set the page shows "Opening soon" and no deposit buttons.
// Pool: hookless HYPE / USDC 0.3% on Elysium, currency0 = native HYPE (18 decimals), currency1 = USDC (6 decimals),
// tick spacing 60. A Buy Order (sell0 = false) puts USDC in a band below the price; a Sell Order (sell0 = true) puts
// HYPE in a band above it. Launch caps: open0 / maxOpen0 (HYPE wei), open1 / maxOpen1 (USDC units).
(() => {
  const C = window.PACTOLUS, $ = (id) => document.getElementById(id);
  const box = $("roBox"), pill = $("roStatus");
  if (!box) return;
  const RO = C.rangeOrders, FOLLOW = C.ordersFollow === true;      // Follow the price for new orders
  const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));

  if (!RO || !/^0x[0-9a-fA-F]{40}$/.test(RO)) {
    if (pill) pill.textContent = "Opening soon · no deposits yet";
    box.innerHTML = `<p class="eyebrow">Opening soon</p>
      <p>Range Orders are not open yet. They will start with small launch caps on the total open in Buy Orders and in
        Sell Orders, and we will announce the opening on X. Until then nothing on this page takes deposits or touches your wallet.</p>
      <div class="soon-cta"><a class="btn gold" href="https://x.com/pactolus_fi" target="_blank" rel="noopener">Follow @pactolus_fi for the opening</a></div>`;
    return;
  }

  const E = window.ETH, UI = window.UI, enc = E.enc, dec = E.dec;
  const SPACING = 60, D0 = 18, D1 = 6;
  // PactolusRangeOrders selectors (keccak of the signatures in contracts/src/dip/PactolusRangeOrders.sol)
  const SEL = {
    place: "0x5794ffb5",        // place(bool sell0, int24 lower, int24 upper, uint256 amountIn, bool trailing, int24 capTick) payable
    settle: "0x8df82800",       // settle(uint256 id)
    claim: "0xddd5e1b2",        // claim(uint256 id, address to)
    cancel: "0x70963d7f",       // cancel(uint256 id, address to, uint256 min0, uint256 min1)
    ordersOf: "0xfaae3a6c",     // ordersOf(address) -> uint256[]
    getOrder: "0xd09ef241",     // getOrder(uint256) -> Order
    orderValue: "0x3ff0401f",   // orderValue(uint256) -> (a0, a1)
    pendingFees: "0xa2b93478",  // pendingFees(uint256) -> (f0, f1), gross
    isFilled: "0x3dd6aa6c",     // isFilled(uint256) -> bool
    sqrtPrice: "0xb83d2683",    // sqrtPrice() -> (uint160, int24)
    minAmount0: "0xf3cfcbcf", minAmount1: "0x6b8c16f3", maxCapOffsetTicks: "0x9dcf24b3", paused: "0x5c975abb",
    maxOpen0: "0x48b0aa11", maxOpen1: "0x6ea747be", open0: "0x7615cb02", open1: "0x9c2d7905",
    perfFeeBps: "0xc2f7e23e", currency1: "0x10d737b8",
    // ERC-20
    balanceOf: "0x70a08231", allowance: "0xdd62ed3e", approve: "0x095ea7b3",
  };
  // custom errors -> plain words (selector or name, whichever the node / wallet passes back)
  const ERRORS = [
    [/CapReached|0xd7e991d2/i, () => `The launch cap is full for this side: this order would take the total open past ${capLine(S.side === "sell")}. Try a smaller amount, or wait for orders to fill or be cancelled.`],
    [/IsPaused|0x1309a563/i, () => "New orders are paused right now. Open orders can still be cancelled."],
    [/BadRange|0x9aab2bb0/i, () => "The price moved into or past your band. Move the band a little further from the price and try again."],
    [/TooSmall|0xd313d3a2/i, () => "This order is below the minimum size."],
    [/Slippage|0x7dd37f70/i, () => "The price moved while closing the order. Try again."],
    [/NotFilled|0x6cb6fbf0/i, () => "This order is not fully filled yet."],
    [/BadStatus|0x5c975bda/i, () => "This order is already closed."],
    [/NotOrderOwner|0xf6412b5a/i, () => "Only the wallet that placed this order can close it."],
    [/TransferFailed|0x90b8ec18/i, () => "The USDC transfer failed. Check your USDC balance and approval."],
    [/BadValue|0x0bba69fb/i, () => "The amount sent didn't match the order. Reload the page and try again."],
  ];
  const friendly = (e) => {
    const m = `${e?.message || e} ${e?.data || ""}`;
    for (const [re, f] of ERRORS) if (re.test(m)) return f();
    return UI.friendly(e);
  };

  // ---- maths + formatting
  const i24 = (v) => (BigInt(v) < 0n ? (1n << 256n) + BigInt(v) : BigInt(v)).toString(16).padStart(64, "0");
  const priceAt = (t) => Math.pow(1.0001, t) * 10 ** (D0 - D1);            // USDC per HYPE at a tick
  const tickFor = (tick, pct) => tick + Math.log(1 + pct / 100) / Math.log(1.0001);
  const down = (t) => Math.floor(t / SPACING) * SPACING, up = (t) => Math.ceil(t / SPACING) * SPACING;
  const units = (v, d) => Number(v) / 10 ** d;
  const fmtTok = (v, d, dp) => units(v, d).toLocaleString("en-US", { maximumFractionDigits: dp });
  const usdc = (v) => fmtTok(v, D1, 2), hype = (v) => fmtTok(v, D0, 4);
  const px = (p) => "$" + (p >= 10 ? p.toFixed(2) : p >= 1 ? p.toFixed(3) : p.toPrecision(3));
  /** an amount as people write it: "0.5", "0,5", "1,000.50", "1.000,50". Returns { v } (null when empty) or { why }. */
  function readAmount(str, d) {
    const s = String(str || "").replace(/[\s\u00a0\u202f'’]/g, "");
    if (s === "") return { v: null };
    if (!/^[\d.,]+$/.test(s) || !/\d/.test(s)) return { why: "Use digits only, for example 12.5." };
    const odd = { why: `Can't tell what amount "${s}" is. Write it without separators, for example 1250.5.` };
    const seps = s.replace(/\d/g, ""), last = seps.at(-1), grouped = (x, c) => /^\d{1,3}$/.test(x.split(c)[0]) && x.split(c).slice(1).every((g) => /^\d{3}$/.test(g));
    let i = s, f = "";
    if (seps && (seps.length === 1 || seps.indexOf(last) === seps.length - 1)) {      // the last sign stands alone: decimals follow it
      [i, f] = [s.slice(0, s.lastIndexOf(last)), s.slice(s.lastIndexOf(last) + 1)];
      if (seps === "," && /^[1-9]\d{0,2}$/.test(i) && f.length === 3) return { why: `"${s}" can be read in two ways. Write ${i}${f} or ${+`${i}.${f}`}.` };
      if (seps.length > 1 && !grouped(i, seps[0])) return odd;
    } else if (seps && !(new Set(seps).size === 1 && grouped(s, last))) return odd;
    return { v: BigInt(i.replace(/[.,]/g, "") || "0") * 10n ** BigInt(d) + BigInt((f + "0".repeat(d)).slice(0, d) || "0") };
  }
  const call = (to, data) => ({ to, data });

  // ---- state
  const S = { side: "buy", dist: 5, width: 5, trail: false, lim: 0, built: false, busy: false };
  let K = null;        // contract state
  let U = null;        // connected user: balances, allowance, orders
  let readAt = 0;      // when K and U were read

  /** "X of 5,000 USDC" / "X of 75 HYPE" */
  function capLine(sell) {
    if (!K) return sell ? "the HYPE cap" : "the USDC cap";
    return sell ? `${hype(K.open0)} of ${hype(K.maxOpen0)} HYPE` : `${usdc(K.open1)} of ${usdc(K.maxOpen1)} USDC`;
  }

  async function load() {
    const r = await E.batchCall([SEL.paused, SEL.sqrtPrice, SEL.open0, SEL.open1, SEL.maxOpen0, SEL.maxOpen1,
      SEL.minAmount0, SEL.minAmount1, SEL.perfFeeBps, SEL.currency1].map((s) => call(RO, s)));
    if (r.some((x) => x == null)) throw new Error("Couldn't read the Range Orders contract.");
    const sp = dec.uint(r[1], 0);
    const k = {
      paused: dec.bool(r[0]), tick: Number(dec.int(r[1], 1)), price: (Number(sp) / 2 ** 96) ** 2 * 10 ** (D0 - D1),
      open0: dec.uint(r[2]), open1: dec.uint(r[3]), maxOpen0: dec.uint(r[4]), maxOpen1: dec.uint(r[5]),
      min0: dec.uint(r[6]), min1: dec.uint(r[7]), perfBps: Number(dec.uint(r[8])), usdc: dec.addr(r[9]),
    };
    const me = E.W.address;
    let u = null;
    if (me) {
      const [bal0, rr] = await Promise.all([
        E.rpc("eth_getBalance", [me, "latest"]).then(BigInt),
        E.batchCall([call(k.usdc, SEL.balanceOf + enc.addr(me)), call(k.usdc, SEL.allowance + enc.addr(me) + enc.addr(RO)),
          call(RO, SEL.ordersOf + enc.addr(me))]),
      ]);
      const w = (rr[2] || "0x").slice(2).match(/.{64}/g) || [];
      const ids = w.slice(2, 2 + Number(BigInt("0x" + (w[1] || "0")))).map((x) => BigInt("0x" + x)).reverse();
      // every order's own record, however many there are; a closed one never changes again and is read once
      const ask = ids.filter((id) => !closed.has(id)), got = ask.length ? await E.batchCall(ask.map((id) => call(RO, SEL.getOrder + enc.uint(id)))) : [];
      const known = new Map(ask.map((id, i) => [id, got[i] && readOrder(id, got[i])]));
      for (const [id, o] of known) if (o?.status === 3) closed.set(id, o);
      const all = ids.map((id) => closed.get(id) || known.get(id)).filter(Boolean), live = all.filter((o) => o.status !== 3);
      const det = live.length ? await E.batchCall(live.flatMap((o) => [SEL.orderValue, SEL.pendingFees, SEL.isFilled].map((x) => call(RO, x + enc.uint(o.id))))) : [];
      live.forEach((o, i) => {
        const [v, f, fl] = det.slice(i * 3, i * 3 + 3);
        Object.assign(o, { unread: !v, v0: v ? dec.uint(v, 0) : 0n, v1: v ? dec.uint(v, 1) : 0n, f0: f ? dec.uint(f, 0) : 0n, f1: f ? dec.uint(f, 1) : 0n, filled: fl ? dec.bool(fl) : false });
      });
      u = { me, bal0, bal1: rr[0] ? dec.uint(rr[0]) : 0n, allow: rr[1] ? dec.uint(rr[1]) : 0n, orders: all, missing: rr[2] ? ids.length - all.length : -1 };
    }
    if (me !== E.W.address) throw new Error("The account changed while reading.");
    K = k; U = u; readAt = Date.now();      // all of it or nothing
  }
  const closed = new Map();
  function readOrder(id, g) {
    // Order: owner, sell0, trail, status, perfFeeBps, lower, upper, capTick, movedAt, liquidity, drift, trailBuffer,
    //        amountIn, owed0, owed1 (all static, so encoded inline)
    return {
      id, owner: dec.addr(g, 0), sell0: dec.bool(g, 1), trail: dec.bool(g, 2), status: Number(dec.uint(g, 3)),
      perfBps: Number(dec.uint(g, 4)), lower: Number(dec.int(g, 5)), upper: Number(dec.int(g, 6)), capTick: Number(dec.int(g, 7)),
      movedAt: Number(dec.uint(g, 8)), liquidity: dec.uint(g, 9), drift: Number(dec.uint(g, 10)), trailBuffer: Number(dec.uint(g, 11)),
      amountIn: dec.uint(g, 12), owed0: dec.uint(g, 13), owed1: dec.uint(g, 14), v0: 0n, v1: 0n, f0: 0n, f1: 0n, filled: false,
    };
  }

  /** what closing one order pays now, and the least of each token to accept: what the band would hold if the price moved by
   *  MOVE before the transaction. Read from one block. Along the band the total, counted at the price of this moment, is
   *  never less than now, so the two limits only bound how far the mix may shift. */
  const MOVE = 0.01;
  async function quote(id) {
    const [g, v, p] = await E.batchCall([call(RO, SEL.getOrder + enc.uint(id)), call(RO, SEL.orderValue + enc.uint(id)), call(RO, SEL.sqrtPrice)]);
    if (!g || !v || !p) throw new Error("Couldn't read this order right now. Try again in a moment.");
    const o = readOrder(id, g), v0 = dec.uint(v, 0), v1 = dec.uint(v, 1), sq = Number(dec.uint(p, 0)) / 2 ** 96;
    let min0 = v0, min1 = v1;
    if (o.status === 1) {
      const a = Math.pow(1.0001, o.lower / 2), b = Math.pow(1.0001, o.upper / 2), L = Number(o.liquidity), at = (x) => Math.min(b, Math.max(a, x));
      const less0 = L * (1 / at(sq) - 1 / at(sq * Math.sqrt(1 + MOVE))), less1 = L * (at(sq) - at(sq * Math.sqrt(1 - MOVE)));
      const least = (x, less) => { const y = ((x - BigInt(Math.ceil(less))) * 999n) / 1000n; return y > 0n ? y : 0n; };      // a thousandth for rounding
      min0 = least(v0, less0); min1 = least(v1, less1);
    }
    const price = sq * sq * 10 ** (D0 - D1);
    return { o, v0, v1, min0, min1, price, total: units(v0, D0) * price + units(v1, D1) };
  }

  // ---- the order form
  function build() {
    box.innerHTML = `
      <div class="ro-tabs" role="group" id="roSide" aria-label="Order side">
        <button type="button" data-side="buy" class="on">Buy Order</button><button type="button" data-side="sell">Sell Order</button></div>
      <div class="ro-px"><span>HYPE price</span><b id="roPx">—</b></div>
      <label class="ro-field"><span><b id="roAmtL">Amount (USDC)</b><button type="button" class="ro-bal" id="roMax" hidden></button></span>
        <input id="roAmt" inputmode="decimal" autocomplete="off" placeholder="0.0"></label>
      <label class="ro-slider"><span>Band starts <output id="roDistO"></output></span>
        <input type="range" id="roDist" min="1" max="30" step="0.5" value="${S.dist}"></label>
      <label class="ro-slider"><span>Band width <output id="roWidthO"></output></span>
        <input type="range" id="roWidth" min="0.5" max="20" step="0.5" value="${S.width}"></label>
      <label class="ro-toggle" id="roTrailRow" hidden><input type="checkbox" id="roTrail"><span><b>Follow the price</b> while unfilled, never past a limit</span></label>
      <label class="ro-slider" id="roLimRow" hidden><span>Limit <output id="roLimO"></output></span>
        <input type="range" id="roLim" min="0" max="${S.dist}" step="0.5" value="0"></label>
      <dl class="ro-sum" id="roSum"></dl>
      <p class="warn-note" id="roMsg"></p>
      <button type="button" class="btn gold ro-go" id="roPlace" disabled>Place Buy Order</button>
      <div class="ro-caps">
        <div><span>Buy Orders open</span><b id="roCap1">—</b><div class="meter"><i id="roCap1Bar" style="width:0%"></i></div></div>
        <div><span>Sell Orders open</span><b id="roCap0">—</b><div class="meter"><i id="roCap0Bar" style="width:0%"></i></div></div>
      </div>
      <p class="ro-fine" id="roMin"></p>
      <p class="ro-fine">Capped launch · unaudited · cancel any time</p>
      <p class="warn-note" id="roAge" role="status"></p>`;
    const group = $("roSide");
    group.addEventListener("click", (e) => {
      const b = e.target.closest("[data-side]"); if (!b) return;
      group.querySelectorAll("[data-side]").forEach((x) => x.classList.toggle("on", x === b));
      S.side = b.dataset.side; $("roAmt").value = ""; update();
    });
    $("roDist").addEventListener("input", (e) => { S.dist = +e.target.value; update(); });
    $("roWidth").addEventListener("input", (e) => { S.width = +e.target.value; update(); });
    $("roAmt").addEventListener("input", update);
    $("roTrail").addEventListener("change", (e) => { S.trail = e.target.checked; update(); });
    $("roLim").addEventListener("input", (e) => { S.lim = +e.target.value; update(); });
    $("roMax").addEventListener("click", () => {
      if (!U) return;
      const sell = S.side === "sell", gas = 10n ** 16n;   // leave 0.01 HYPE for gas
      const v = sell ? (U.bal0 > gas ? U.bal0 - gas : 0n) : U.bal1;
      $("roAmt").value = String(units(v, sell ? D0 : D1));
      update();
    });
    $("roPlace").addEventListener("click", () => UI.withWallet(place));
    S.built = true;
  }

  /** band ticks for the current form at the current price (ticks multiples of 60, entirely on the input side) */
  function plan() {
    const t = K.tick, sell = S.side === "sell", trail = FOLLOW && S.trail && !sell;      // only Buy Orders follow the price
    let lower, upper, cap = 0;
    if (!sell) {
      upper = down(tickFor(t, -S.dist)); lower = down(tickFor(t, -(S.dist + S.width)));
      if (upper > t) upper = down(t);
      if (lower >= upper) lower = upper - SPACING;
      if (trail) cap = Math.max(upper, down(tickFor(t, -S.lim)));
    } else {
      lower = up(tickFor(t, S.dist)); upper = up(tickFor(t, S.dist + S.width));
      if (lower <= t) lower = up(t + 1);
      if (upper <= lower) upper = lower + SPACING;
    }
    const { v: amt = null, why } = readAmount($("roAmt").value, sell ? D0 : D1);
    return { sell, lower, upper, cap, amt, trail, why };
  }

  /** why the order can't be placed right now ("" when it can) */
  function blocker(p) {
    if (K.paused) return "New orders are paused right now. Open orders can still be cancelled.";
    const room = p.sell ? K.maxOpen0 - (K.open0 < K.maxOpen0 ? K.open0 : K.maxOpen0) : K.maxOpen1 - (K.open1 < K.maxOpen1 ? K.open1 : K.maxOpen1);
    const f = p.sell ? (v) => `${hype(v)} HYPE` : (v) => `${usdc(v)} USDC`;
    if (room === 0n) return `The launch cap is full: ${capLine(p.sell)} open. New ${p.sell ? "Sell" : "Buy"} Orders open up again as orders fill or are cancelled.`;
    const min = p.sell ? K.min0 : K.min1;
    if (room < min) return `The launch cap is almost full: ${f(room)} of room left, and the smallest order is ${f(min)}. New ${p.sell ? "Sell" : "Buy"} Orders open up again as orders fill or are cancelled.`;
    if (p.why) return p.why;
    if (p.amt == null || (p.amt === 0n && !/[1-9]/.test($("roAmt").value))) return null;          // nothing typed yet: no message, button off
    if (p.amt < min) return `The smallest ${p.sell ? "Sell" : "Buy"} Order is ${f(min)}.`;
    if (p.amt > room) return `Only ${f(room)} of room left under the launch cap (${capLine(p.sell)} open). Enter ${f(room)} or less.`;
    if (U && p.amt > (p.sell ? U.bal0 : U.bal1)) return `That's more than your balance (${f(p.sell ? U.bal0 : U.bal1)}).`;
    return "";
  }

  function update() {
    if (!K) return;
    if (!S.built) build();
    const sell = S.side === "sell";
    if (pill) pill.textContent = K.paused ? "Live · new orders paused" : "Live · capped launch · unaudited";
    $("roCap1").textContent = `${capLine(false)} open`;
    $("roCap0").textContent = `${capLine(true)} open`;
    const share = (a, b) => (b > 0n ? Math.min(100, Number((a * 10000n) / b) / 100) : 100);
    $("roCap1Bar").style.width = `${share(K.open1, K.maxOpen1)}%`;
    $("roCap0Bar").style.width = `${share(K.open0, K.maxOpen0)}%`;
    $("roMin").textContent = `Smallest order: ${usdc(K.min1)} USDC to buy, ${hype(K.min0)} HYPE to sell`;
    $("roPx").textContent = px(K.price);
    $("roDistO").textContent = `${S.dist}% ${sell ? "above" : "below"} · ${px(K.price * (1 + (sell ? S.dist : -S.dist) / 100))}`;
    document.dispatchEvent(new CustomEvent("ro:form", { detail: { side: S.side, dist: S.dist, width: S.width } }));
    $("roWidthO").textContent = `${S.width}% wide`;
    $("roAmtL").textContent = sell ? "Amount (HYPE)" : "Amount (USDC)";
    box.classList.toggle("sell", sell);
    const lim = $("roLim");
    lim.max = String(S.dist);
    if (S.lim > S.dist) { S.lim = S.dist; lim.value = String(S.dist); }
    $("roTrailRow").hidden = !FOLLOW || sell;
    $("roLimRow").hidden = !FOLLOW || sell || !S.trail;
    const mx = $("roMax");
    mx.hidden = !U;
    if (U) mx.textContent = `Balance ${sell ? hype(U.bal0) + " HYPE" : usdc(U.bal1) + " USDC"}`;

    const p = plan(), pa = priceAt(p.lower), pb = priceAt(p.upper), avg = Math.sqrt(pa * pb);
    if (p.trail) $("roLimO").textContent = `band top never above ${px(priceAt(p.cap))}`;
    const n = p.amt ? units(p.amt, sell ? D0 : D1) : 0;
    const lo = Math.min(pa, pb), hi = Math.max(pa, pb);
    const getTxt = n ? (sell ? `≈ ${(n * avg).toLocaleString("en-US", { maximumFractionDigits: 2 })} USDC` : `≈ ${(n / avg).toLocaleString("en-US", { maximumFractionDigits: 4 })} HYPE`) + " + fees" : "—";
    const row = (k, v) => `<div><dt>${k}</dt><dd>${v}</dd></div>`;
    const exact = (v, d) => units(v, d).toLocaleString("en-US", { maximumFractionDigits: sell ? 8 : 6 });
    $("roSum").innerHTML = row("You put in", p.amt ? `${exact(p.amt, sell ? D0 : D1)} ${sell ? "HYPE" : "USDC"}` : "—")
      + row(sell ? "Sells between" : "Buys between", `${px(lo)} – ${px(hi)}`)
      + row("Average fill price", px(avg))
      + row("You get", getTxt)
      + row("Pactolus fee", `${(K.perfBps / 100).toLocaleString("en-US", { maximumFractionDigits: 2 })}% of fees earned`);
    const why = blocker(p), btn = $("roPlace");
    $("roMsg").textContent = why || "";
    const label = `Place ${sell ? "Sell" : "Buy"} Order`;
    if (!E.W.address) { btn.textContent = "Connect wallet"; btn.disabled = S.busy || K.paused; return; }
    btn.textContent = !sell && p.amt && U && U.allow < p.amt ? `Approve USDC and ${label.toLowerCase()}` : label;
    btn.disabled = S.busy || why !== "";
  }

  // ---- transactions
  async function simulate(tx) {
    await E.rpc("eth_call", [{ from: tx.from, to: tx.to, data: tx.data, value: "0x" + BigInt(tx.value || 0).toString(16) }, "latest"]);
  }

  function progress(title, sub) {
    const body = UI.show(`<h3>${esc(title)}</h3><p class="sub">${sub}</p><p class="note" id="roStep">Checking…</p><p class="err" id="roErr"></p>`);
    return { step: (t) => { const s = body.querySelector("#roStep"); if (s) s.innerHTML = t; },
      fail: (e) => { const s = body.querySelector("#roErr"); if (s) s.textContent = friendly(e); const st = body.querySelector("#roStep"); if (st) st.textContent = ""; } };
  }

  async function place() {
    if (S.busy) return;
    const me = E.W.address;
    try { await load(); }
    catch (e) { progress("Place order", "Nothing was sent.").fail(e); return; }
    update();
    if (!K || !U) return;
    const p = plan(), why = blocker(p);
    if (why !== "" || !p.amt) { if (why) $("roMsg").textContent = why; return; }
    const sideName = p.sell ? "Sell Order" : "Buy Order";
    const amtTxt = p.sell ? `${hype(p.amt)} HYPE` : `${usdc(p.amt)} USDC`;
    const ui = progress(`Place ${sideName}`, `${esc(amtTxt)} between ${px(Math.min(priceAt(p.lower), priceAt(p.upper)))} and ${px(Math.max(priceAt(p.lower), priceAt(p.upper)))}`);
    S.busy = true; update();
    try {
      if (!p.sell && U.allow < p.amt) {
        ui.step("Step 1 of 2: approve this USDC amount in your wallet…");
        const h = await E.sendTx({ to: K.usdc, data: SEL.approve + enc.addr(RO) + enc.uint(p.amt), from: me });
        ui.step(`Approved (${UI.txLink(h)}). Step 2 of 2: place the order in your wallet…`);
      } else ui.step("Confirm the order in your wallet…");
      const tx = { to: RO, data: SEL.place + enc.bool(p.sell) + i24(p.lower) + i24(p.upper) + enc.uint(p.amt) + enc.bool(p.trail) + i24(p.cap),
        value: p.sell ? p.amt : 0n, from: me };
      await simulate(tx);
      const h = await E.sendTx(tx);
      ui.step(`<span class="ok">${esc(sideName)} placed.</span> ${UI.txLink(h)}`);
      $("roAmt").value = "";
      document.dispatchEvent(new CustomEvent("pactolus:stats"));
    } catch (e) { ui.fail(e); }
    S.busy = false;
    refresh();
  }

  async function closeOrder(o, how) {
    const me = E.W.address;
    if (!me) return;
    const claim = how === "claim", amounts = (q) => `${hype(q.v0)} HYPE + ${usdc(q.v1)} USDC`;
    const money = (v) => "$" + v.toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
    const body = UI.show(`<h3>${claim ? "Claim" : o.filled ? "Take out" : "Cancel"} ${o.sell0 ? "Sell" : "Buy"} Order #${o.id}</h3>
      <p class="sub">${claim ? "Sends the filled order and its fees to your wallet." : "Takes the order out of the pool and sends what it holds, plus fees, to your wallet."}</p>
      <p>You get about <b id="roGet">…</b></p>
      ${claim ? "" : `<p class="note">Inside your band the mix of the two tokens moves with the price. If the price moves more than about 1% in there before it confirms, nothing is closed: you pay only the network's gas and can try again.</p>`}
      <p class="note" id="roStep">Reading the order…</p><p class="err" id="roErr"></p>
      <button type="button" class="btn gold full" id="roGo" disabled>${claim ? "Claim" : o.filled ? "Take out" : "Cancel order"}</button>`);
    const go = body.querySelector("#roGo"), step = body.querySelector("#roStep"), err = body.querySelector("#roErr");
    let seen = null;      // what the window says now
    const show = (q) => { seen = q; body.querySelector("#roGet").textContent = `${amounts(q)} (${money(q.total)} in all)`; };
    const read = async () => { const q = await quote(o.id); if (q.o.status !== 1 && q.o.status !== 2) throw new Error("This order is already closed."); return q; };
    go.addEventListener("click", async (ev) => {
      ev.preventDefault();
      go.disabled = true; err.textContent = ""; step.textContent = "Reading the order…";
      try {
        const q = await read(), old = seen;      // every try starts from the price of that moment
        show(q);
        if (old && q.total < old.total * 0.99) { step.textContent = "The price has moved. These are the new amounts: press again if you agree."; go.disabled = false; return; }
        const data = q.o.status === 2 ? SEL.claim + enc.uint(o.id) + enc.addr(me) : SEL.cancel + enc.uint(o.id) + enc.addr(me) + enc.uint(q.min0) + enc.uint(q.min1);
        await simulate({ to: RO, data, from: me });
        step.textContent = "Confirm in your wallet…";
        const h = await E.sendTx({ to: RO, data, from: me });
        step.innerHTML = `<span class="ok">Done.</span> ${UI.txLink(h)}`;
        go.hidden = true;
        document.dispatchEvent(new CustomEvent("pactolus:stats"));
      } catch (e) { step.textContent = ""; err.textContent = friendly(e); go.disabled = false; }
      refresh();
    });
    try { show(await read()); step.textContent = ""; } catch (e) { step.textContent = ""; err.textContent = friendly(e); }
    go.disabled = false;
  }

  // ---- your orders
  function stateOf(o) {
    if (o.status === 3) return ["Closed", "closed"];
    if (o.status === 2) return ["Filled · ready to claim", "filled"];
    if (o.filled) return ["Filled · not settled yet", "filled"];
    const t = K.tick, inside = t >= o.lower && t < o.upper;
    return inside ? ["Partly filled", "part"] : ["Waiting for the price", "open"];
  }

  function renderMine() {
    const sec = $("roMineSec"), el = $("roMine");
    if (!U || (!U.orders.length && !U.missing)) { sec.hidden = !U; el.innerHTML = U ? `<p class="muted">No orders from this wallet yet.</p>` : ""; return; }
    sec.hidden = false;
    const missing = U.missing ? `<p class="warn-note">${U.missing > 0 ? `${U.missing} of your orders` : "Your orders"} couldn't be read just now. Press Refresh.</p>` : "";
    const live = U.orders.filter((o) => o.status !== 3), closed = U.orders.filter((o) => o.status === 3);
    const card = (o) => {
      const [label, cls] = stateOf(o), pa = priceAt(o.lower), pb = priceAt(o.upper);
      const net = (f) => f - (f * BigInt(o.perfBps)) / 10000n;
      const fees = o.status === 1 ? `<div><dt>Swap fees so far</dt><dd>${hype(net(o.f0))} HYPE + ${usdc(net(o.f1))} USDC</dd></div>` : "";
      const acts = o.status === 2 ? `<button type="button" class="btn gold sm" data-claim="${o.id}">Claim</button>`
        : o.status === 1 ? `<button type="button" class="btn sm" data-cancel="${o.id}">${o.filled ? "Take out" : "Cancel"}</button>` : "";
      return `<article class="ro-card ${cls}">
        <header><b>${o.sell0 ? "Sell" : "Buy"} Order #${o.id}</b><span class="ro-chip ${cls}">${label}</span></header>
        <dl>
          <div><dt>Band</dt><dd>${px(pa)} – ${px(pb)}</dd></div>
          <div><dt>Placed</dt><dd>${o.sell0 ? hype(o.amountIn) + " HYPE" : usdc(o.amountIn) + " USDC"}</dd></div>
          ${o.status !== 3 ? `<div><dt>${o.status === 2 ? "To claim" : "Worth now"}</dt><dd>${o.unread ? "not readable just now" : `${hype(o.v0)} HYPE + ${usdc(o.v1)} USDC`}</dd></div>` : ""}
          ${fees}
          ${o.trail && !o.sell0 && o.status === 1 ? `<div><dt>Follows the price</dt><dd>never above ${px(priceAt(o.capTick))}</dd></div>` : ""}
        </dl>
        ${o.status === 1 && o.filled ? `<p class="ro-fine">The price is past your whole band. Until the order is settled it can still turn back. Settling is automatic; Take out does it at once and pays you.</p>` : ""}
        ${acts ? `<div class="ro-acts">${acts}</div>` : ""}
      </article>`;
    };
    el.innerHTML = missing + (live.length ? `<div class="vault-grid">${live.map(card).join("")}</div>` : `<p class="muted">No open orders.</p>`)
      + (closed.length ? `<details class="ro-closed"><summary>Closed orders (${closed.length})</summary><div class="vault-grid">${closed.map(card).join("")}</div></details>` : "");
  }
  $("roMine")?.addEventListener("click", (e) => {
    const b = e.target.closest("[data-claim],[data-cancel]"); if (!b || !U) return;
    const id = BigInt(b.dataset.claim || b.dataset.cancel), o = U.orders.find((x) => x.id === id);
    if (o) closeOrder(o, b.dataset.claim ? "claim" : "cancel");
  });
  $("roReload")?.addEventListener("click", () => refresh());

  let loading = false, again = false;
  async function refresh() {
    if (loading) { again = true; return; }   // e.g. the wallet connected mid-load: read once more when this one ends
    loading = true; again = false;
    try { await load(); update(); renderMine(); age(); }
    catch (e) {
      if (K && U && U.me !== E.W.address) { U = null; update(); renderMine(); }      // never another account's orders
      if (!K) box.innerHTML = `<p class="warn-note">Couldn't load Range Orders right now: ${esc(UI.friendly(e))}</p><button type="button" class="btn sm" id="roRetry">Try again</button>`;
      $("roRetry")?.addEventListener("click", () => refresh());
    }
    loading = false;
    if (again) refresh();
  }
  /** says so when the numbers on the page are old */
  function age() {
    const el = $("roAge"), s = (Date.now() - readAt) / 1000;
    if (el && K) el.textContent = s < 75 ? "" : `Price and orders are ${s < 120 ? "more than a minute" : `${Math.floor(s / 60)} minutes`} old: the network isn't answering. Placing or closing an order reads them again first.`;
  }
  setInterval(age, 5000);
  document.addEventListener("pactolus:account", () => refresh());
  setInterval(() => { if (!document.hidden && !S.busy) refresh(); }, 30_000);
  refresh();
})();
