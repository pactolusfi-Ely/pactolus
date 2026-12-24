// Pactolus V7 tools: income mode + stop-loss / take-profit on a V7 vault page, and PCTLS staking.
// Loaded after eth.js / wallet.js; app.js calls V7.tools(), V7.mount() and V7.stake().
(() => {
  const C = window.PACTOLUS;
  const { batchCall, enc, dec, W, sendTx, rpc } = window.ETH;
  const NATIVE = "0x0000000000000000000000000000000000000000";
  const $ = (s, r = document) => r.querySelector(s);
  const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  const S = {
    incomeMode: "0x3d785b54", incomeOf: "0x9b03bea6", setIncomeMode: "0x89e15a11", claimIncome: "0x51d4a4e2",
    place: "0x2a3a5718", placeV9: "0x74616c4d", placeCL: "0x8560b11e", cancel: "0x40e58ee5", ordersOf: "0xfaae3a6c", orders: "0xa85c38ef", triggered: "0xdfffcbdb",
    stake: "0xa694fc3a", unstake: "0x2e17de78", claim: "0x4e71d92d", totalStaked: "0x817b1cd2", earned: "0x211dc32d",
    shareBps: "0xb354a414", rewards: "0x0700037d", balanceOf: "0x70a08231", allowance: "0xdd62ed3e", approve: "0x095ea7b3",
  };
  const PCTLS = "0xdcF07e937fc04aC32CA58d5C580753497451e4c0";
  const USDC = "0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65";
  const Q96 = 2 ** 96;
  const PAUSED = !!C.depositsPaused;   // config.js switch: no new stop-loss / take-profit; cancelling, income and staking stay on

  const words = (hex) => (hex || "0x").slice(2).match(/.{64}/g) || [];
  const W256 = (hex, i) => BigInt("0x" + (words(hex)[i] || "0"));
  const uintArray = (hex) => { const w = words(hex); if (w.length < 2) return []; const n = Number(BigInt("0x" + w[1])); return w.slice(2, 2 + n).map((x) => BigInt("0x" + x)); };
  const units = (raw, d) => Number(raw) / 10 ** d;
  const fmt = (x) => !isFinite(x) ? "—" : x === 0 ? "0" : Math.abs(x) >= 1000 ? x.toLocaleString("en-US", { maximumFractionDigits: 0 })
    : Math.abs(x) >= 1 ? x.toFixed(3).replace(/\.?0+$/, "") : x.toPrecision(3);
  const fromUnits = (v, d) => {
    const [i, f = ""] = String(v).trim().split(".");
    return BigInt(i || "0") * 10n ** BigInt(d) + BigInt((f + "0".repeat(d)).slice(0, d) || "0");
  };
  const V9_ERRORS = [
    [/BadOrder|0x98c2c368/, "Check the order: set at least one line, the stop-loss below the take-profit, a cost limit up to 10% and a waiting time from 5 minutes to 24 hours."],
    [/TooSmall|0xd313d3a2/, "This order is too small. Orders start at about 5 USDC or 0.08 HYPE."],
    [/AlreadyPast|0x3f01c636/, "The price is already past one of your lines. Move the line and try again."],
    [/CostTooHigh|0xea51f487/, "The cost limit is below the pool's own swap fee, so the order could never sell. Set it higher."],
    [/StaleReference|0x84a3d11a|NoFreshPrice|0xec35c292/, "Waiting for a fresh price. Try again in a few minutes. Cancelling always works."],
    [/PriceDeviation|0x94e8dec3/, "The price is moving right now; try again in a few minutes."],
    [/ZeroShares|0x9811e0c7/, "There is nothing to pay out yet."],
    [/Slippage|0x7dd37f70/, "The price moved while you were confirming. Nothing was paid out. Try again."],
    [/UnknownVault|0x48b946d7/, "Stop-loss and take-profit are not available for this vault."],
  ];
  const err = (e) => {
    const m = String(e?.message || e);
    if (/rejected|denied|4001/i.test(m)) return "Cancelled in your wallet.";
    if (C.v9on) for (const [k, text] of V9_ERRORS) if (k.test(m)) return text;
    if (/0x8baa579f|BadOrder/.test(m)) return "Check the prices: set at least one, the stop below the take-profit, slippage 0.01–5%.";
    if (/0x84a3d11a|StaleReference|0x94e8dec3|PriceDeviation/.test(m)) return "The price is moving right now; try again in a few minutes.";
    return m.slice(0, 160);
  };
  async function allow(token, spender, amount, st, me) {
    const [r] = await batchCall([{ to: token, data: S.allowance + enc.addr(me) + enc.addr(spender) }]);
    if (dec.uint(r) >= amount) return;
    st("Approve in your wallet…");
    await sendTx({ to: token, data: S.approve + enc.addr(spender) + enc.uint(amount), from: me });
  }

  // price helpers: human price = token1 per token0 in whole units
  const human = (sqrtX96, t0, t1) => { const s = Number(sqrtX96) / Q96; return s * s * 10 ** (t0.dec - t1.dec); };
  const toSqrt = (p, t0, t1) => BigInt(Math.round(Math.sqrt(p / 10 ** (t0.dec - t1.dec)) * Q96));

  // ------------------------------------------------------------------ vault page: income + exits
  /** placeholder on the vault page; filled by mount() */
  const tools = (v) => (v.v7 || v.parked > 0n ? `<div class="vfacts-box v7tools" id="v7tools"><h3>Your tools</h3><p class="muted small">Reading…</p></div>` : "");

  // Income. incomeOf() knows only the fees the vault has collected already, a payout collects the rest first. So the payout itself
  // is asked, as a dry run from the holder's own address: what would arrive now? (a payout is worth the fees, in the vault's mix)
  const CLAIM_GAS = 500_000n;      // a payout takes about this much
  const claimData = (me, min = [0n, 0n]) => S.claimIncome + enc.addr(me) + min.map((x) => enc.uint(x)).join("");
  const dryClaim = async (v, me = W.address) => { const r = await rpc("eth_call", [{ from: me, to: v.addr, data: claimData(me) }, "latest"]); if (words(r).length < 2) throw new Error("not an answer"); return [W256(r, 0), W256(r, 1)]; };
  /** { pay: [raw, raw] } what a payout sends now; { none } nothing; { small } not worth the network fee; { unknown } no answer, or no fresh price */
  async function incomeNow(v, t0, t1) {
    try {
      const [pay, gas] = await Promise.all([dryClaim(v), rpc("eth_gasPrice", []).catch(() => null)]);
      if (!pay[0] && !pay[1]) return { none: true };
      const [p0, p1, h] = [v.c0, v.c1, NATIVE].map((a) => C.priceUsd?.(a) ?? null);
      if (p0 != null && p1 != null && h != null && gas && units(pay[0], t0.dec) * p0 + units(pay[1], t1.dec) * p1 < 2 * units(BigInt(gas) * CLAIM_GAS, 18) * h) return { small: true };
      return { pay };
    } catch (e) { return /ZeroShares|0x9811e0c7/.test(String(e?.data || "") + String(e?.message || e)) ? { none: true } : { unknown: true }; }
  }
  const small = (x) => (x > 0 && x < 1 && window.PM ? window.PM.plain(x, 3) : fmt(x));

  const LAST = {};   // last tools panel per vault, shown while the 30s refresh re-reads it
  const cached = (v) => LAST[v.addr] || "";

  async function mount(v, t0, t1, reload, el) {
    const box = el || $("#v7tools");
    if (!box || !(v.v7 || v.parked > 0n)) return;
    if (!W.address) { box.innerHTML = `<h3>Your tools</h3><p class="muted small">Connect a wallet to ${v.income ? "use Pactolus Income or " : ""}${PAUSED ? "cancel" : "set"} a stop-loss / take-profit.</p>`; return; }
    const calls = [{ to: v.addr, data: S.incomeMode + enc.addr(W.address) }, { to: v.addr, data: S.incomeOf + enc.addr(W.address) }];
    if (C.exits && !C.v9on) calls.push({ to: C.exits, data: S.ordersOf + enc.addr(W.address) });
    const r = await batchCall(calls);
    const NO_NEW = PAUSED || v.retired;            // earlier vaults: cancel only
    const on = r[0] && dec.bool(r[0]);
    const e0 = r[1] ? W256(r[1], 0) : 0n, e1 = r[1] ? W256(r[1], 1) : 0n;
    const due = v.income && v.mine > 0n && (on || e0 || e1) ? incomeNow(v, t0, t1) : null;      // runs beside the reads below
    let orders = [];
    if (C.exits && r[2]) {
      const ids = uintArray(r[2]);
      const o = ids.length ? await batchCall(ids.flatMap((id) => [{ to: C.exits, data: S.orders + enc.uint(id) }, { to: C.exits, data: S.triggered + enc.uint(id) }])) : [];
      orders = ids.map((id, k) => {
        const x = o[2 * k];
        return { id, vault: "0x" + words(x)[1].slice(24), shares: W256(x, 2), lo: W256(x, 3), hi: W256(x, 4), to1: W256(x, 5) === 1n,
          slip: Number(W256(x, 6)), armed: W256(x, 7) > 0n, trig: Number(dec.uint(o[2 * k + 1] || "0x0")) };
      }).filter((x) => x.shares > 0n && x.vault.toLowerCase() === v.addr.toLowerCase());
    }
    if (C.v9on) orders = (await window.VLIST.orders(W.address)).filter((o) => o.vault === v.addr.toLowerCase());   // the current contract and the earlier ones
    const sold = v.v9 ? (await window.VLIST.sales(W.address)).filter((x) => x.vault === v.addr.toLowerCase()) : [];
    const parked = orders.reduce((a, o) => a + o.shares, 0n);
    const pct = (s) => { const all = v.mine + parked; return all > 0n ? (Number(s * 10000n / all) / 100).toFixed(0) + "%" : "—"; };
    const usdc = !!window.VLIST?.inUsdc(v), shown = (s) => (usdc ? 1 / human(s, t0, t1) : human(s, t0, t1));   // USDC first: price in USDC, so the contract's upper line is the stop-loss
    const priceNow = shown(v.sqrtP), lines = (o) => (usdc ? [o.hi, o.lo] : [o.lo, o.hi]), per = usdc ? [t0, t1] : [t1, t0];
    const inc = await due, sums = (a, b) => `<b>${small(units(a, t0.dec))} ${esc(t0.sym)} + ${small(units(b, t1.dec))} ${esc(t1.sym)}</b>`;
    const earned = !inc ? (e0 || e1 ? `Earned, not paid yet: ${sums(e0, e1)}. It can be paid out once you hold shares in your wallet again.` : "")
      : inc.pay ? `Earned, not paid yet: about ${sums(...inc.pay)}` : inc.none ? "Nothing to pay out yet." : inc.small ? "Too little to pay out yet, compared with the network fee."
      : e0 || e1 ? `Earned, not paid yet: at least ${sums(e0, e1)}. Newer fees are collected with the next payout.` : "The amount can't be worked out right now. Your fees are collected with the next payout.";
    box.innerHTML = `${box.closest("dialog, .dlg, #dlg") || box.classList.contains("v7in") ? "" : "<h3>Your tools</h3>"}
      ${!v.income || (v.retired && C.v9on && !on && !e0 && !e1) ? `<button class="incToggle" hidden></button>` : `<div class="v7row"><div><b>Pactolus Income</b> <span class="badge ${on ? "" : "soon"}">${on ? "On" : "Off"}</span>
        <p class="muted small">${on ? "The fees your shares earn are paid out to you (the keeper sends them weekly, or take them now)." : "Fees compound into your position. Turn this on to have them paid out instead."}${v.v9 && parked > 0n ? " Shares parked in an order earn no income: their fees stay in the vault." : ""}</p>
        ${earned ? `<p class="small incDue">${earned}</p>` : ""}</div>
        <div class="v7acts"><button class="btn sm incToggle">${on ? "Turn off" : "Turn on"}</button>
        ${inc?.pay ? `<button class="btn sm gold incClaim">Pay out now</button>` : ""}</div></div>`}
      <div class="v7row"><div><b>Pactolus Stop-Loss / Take-Profit</b>
        <p class="muted small">${v.v9 ? "Sells your share of the vault into one token when the price stays past your line. Not a guaranteed price." : "Exit into one token when the price stays below or above your line."} Now: ${fmt(priceNow)} ${esc(per[0].sym)} per ${esc(per[1].sym)}.${v.retired && C.v9on ? " This older vault takes no new orders; you can cancel yours any time." : PAUSED ? " New orders are paused; you can cancel an existing one any time." : ""}</p>
        ${orders.map((o) => [o, ...lines(o)]).map(([o, lo, hi]) => `<p class="small v7order">${lo ? `stop at ≤ <b>${fmt(shown(lo))}</b>` : ""}${lo && hi ? " · " : ""}${hi ? `take at ≥ <b>${fmt(shown(hi))}</b>` : ""}
          → ${esc((o.to1 ? t1 : t0).sym)} · ${pct(o.shares)} of your position${C.v9on ? status(o) : o.armed ? ` · <span class="badge">triggering</span>` : ""}
          <button class="btn sm" data-cancel="${o.id}" data-exits="${o.exits || C.exits}">Cancel</button></p>`).join("")}
        ${sold.map((x) => `<p class="small v7sold"><b>Sold</b> by your ${x.stop !== usdc ? "stop-loss" : "take-profit"} on ${new Date(x.at * 1000).toLocaleString("en-GB", { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" })}: ${[[x.a0, t0], [x.a1, t1]].filter(([a]) => a > 0n).map(([a, t]) => `<b>${fmt(units(a, t.dec))} ${esc(t.sym)}</b>`).join(" + ")} sent to your wallet.</p>`).join("")}</div>
        <div class="v7acts">${v.retired && C.v9on ? `<button class="exitNew" hidden></button>` : NO_NEW ? `<button class="btn sm dep-off exitNew" disabled>Paused</button>` : `<button class="btn sm gold exitNew" ${v.mine > 0n && C.exits ? "" : "disabled"}>Add</button>`}</div></div>
      <p class="err small v7st"></p>`;
    if (box.dataset.v7box) LAST[v.addr] = box.innerHTML;
    const st = (m) => { box.querySelector(".v7st").textContent = m; };
    const run = async (fn) => { try { await fn(); st(""); reload(); } catch (e) { st(err(e)); } };
    box.querySelector(".incToggle").addEventListener("click", () => run(async () => {
      st("Confirm in your wallet…");
      await sendTx({ to: v.addr, data: S.setIncomeMode + enc.uint(on ? 0n : 1n) });
    }));
    box.querySelector(".incClaim")?.addEventListener("click", () => run(async () => {
      st("Working out the payout…");
      const me = W.address, min = (await dryClaim(v, me)).map((x) => x * 97n / 100n);      // as of now, with the same margin as a withdrawal
      st("Confirm in your wallet…");
      await sendTx({ to: v.addr, data: claimData(me, min), from: me });
    }));
    box.querySelectorAll("[data-cancel]").forEach((b) => b.addEventListener("click", () => run(async () => {
      st("Confirm in your wallet…");
      await sendTx({ to: b.dataset.exits, data: S.cancel + enc.uint(BigInt(b.dataset.cancel)) });
    })));
    box.querySelector(".exitNew").addEventListener("click", () => (v.v9 ? openExitV9 : openExit)(v, t0, t1, priceNow, reload));
  }

  /** where an order stands, in words */
  function status(o) {
    const say = (t, soon) => ` · <span class="badge ${soon ? "" : "soon"}">${t}</span>`;
    if (!o.v9) return o.armedAt ? say("triggering", 1) : "";
    const now = Date.now() / 1000;
    if (!o.armedAt || now > o.armedAt + o.delay + 900) return say("waiting for your price");
    if (now < o.armedAt + o.delay) return say(`past your line, sells after ${wait(o.delay)}`, 1);
    return o.confirmedAt && now < o.confirmedAt + 300 ? say("selling soon", 1) : say("waiting for the second key", 1);
  }
  const wait = (s) => (s < 3600 ? `${Math.round(s / 60)} minutes` : s === 3600 ? "1 hour" : `${+(s / 3600).toFixed(1)} hours`);

  /** V9: a stop-loss / take-profit with its own waiting time, cost limit and (if wanted) least payout */
  function openExitV9(v, t0, t1, now, reload) {
    if (PAUSED || v.retired) return;
    const stable = v.c0.toLowerCase() === USDC.toLowerCase() ? 0 : 1, T = [t0, t1];
    const usdc = window.VLIST.inUsdc(v), per = usdc ? [t0, t1] : [t1, t0], X = v.exits;   // the stop-loss contract of this vault's factory
    const fee = v.fee & 0x800000 ? 1 : v.fee / 1e4;                       // the pool's swap fee in %, part of the cost limit
    const cost0 = Math.min(10, Math.max(1, Math.ceil((fee + 0.7) * 10) / 10));
    window.UI.show(`<h3>Stop-Loss / Take-Profit · ${usdc ? `${esc(t1.sym)} / ${esc(t0.sym)}` : `${esc(t0.sym)} / ${esc(t1.sym)}`}</h3>
      <p class="sub">Price now: <b>${fmt(now)}</b> ${esc(per[0].sym)} per ${esc(per[1].sym)}. Set one line or both. When the price has stayed past a line for your waiting time, your shares are withdrawn and sold into the token you pick.</p>
      <label class="field"><span>Stop-loss: sell if the price falls to</span><input id="xlo" inputmode="decimal" placeholder="e.g. ${fmt(now * 0.85)}"></label>
      <label class="field"><span>Take-profit: sell if the price rises to</span><input id="xhi" inputmode="decimal" placeholder="e.g. ${fmt(now * 1.3)}"></label>
      <label class="field"><span>Sell into</span><select id="xto"><option value="0" ${stable === 0 ? "selected" : ""}>${esc(t0.sym)}</option><option value="1" ${stable === 1 ? "selected" : ""}>${esc(t1.sym)}</option></select></label>
      <label class="field"><span>Share of your position (%)</span><input id="xpc" inputmode="decimal" value="100"></label>
      <label class="field"><span>Waiting time past the line</span><select id="xde"><option value="300">5 minutes</option><option value="900" selected>15 minutes</option><option value="3600">1 hour</option><option value="21600">6 hours</option><option value="86400">24 hours</option></select></label>
      <label class="field"><span>Most the sale may cost, pool fee of ${v.fee & 0x800000 ? "up to about " : ""}${fmt(fee)}% included (%)</span><input id="xsl" inputmode="decimal" value="${cost0}"></label>
      <details class="calc"><summary>Least you want to receive (optional)</summary>
        <p class="note small">If the sale would pay less than this, it does not happen and the order keeps waiting. Leave empty for no limit.</p>
        <label class="field"><span>From the stop-loss, in <span class="xsym"></span></span><input id="xml" inputmode="decimal" placeholder="no limit"></label>
        <label class="field"><span>From the take-profit, in <span class="xsym"></span></span><input id="xmh" inputmode="decimal" placeholder="no limit"></label></details>
      <ul class="note small xnotes"><li>This is not a guaranteed price. In a fast move the sale can come late and well below your line, or not at all.</li>
        <li>Every sale needs two separate keys to agree. If one of them is offline, the order waits.</li>
        <li>While parked in an order your shares keep earning fees inside the vault${v.income ? ", but no income is paid out for them" : ""}.</li>${v.cl ? `
        <li>${esc(v.tag)} can change the pool's fee. If it goes above your cost limit, the order waits.</li>` : ""}
        <li>You can cancel any time.</li></ul>
      <p class="err" id="xst"></p>
      <button class="btn gold full" type="button" id="xgo">Set it</button>`);
    const st = (m) => { $("#xst").textContent = m; };
    const sym = () => document.querySelectorAll(".xsym").forEach((el) => { el.textContent = T[+$("#xto").value].sym; });
    sym(); $("#xto").addEventListener("change", sym);
    let done = false;
    $("#xgo").addEventListener("click", async () => {
      if (done) return window.UI.close();
      const go = $("#xgo"), n = (id) => { const t = $(id).value.trim(); if (!t) return 0; if (!/^\d*\.?\d+$/.test(t)) throw new Error("Use plain numbers, for example 45.5."); return parseFloat(t); };
      try {
        const lo = n("#xlo"), hi = n("#xhi");
        if (!lo && !hi) throw new Error("Set a stop-loss, a take-profit, or both.");
        if (lo && lo >= now) throw new Error("The stop-loss must be below today's price.");
        if (hi && hi <= now) throw new Error("The take-profit must be above today's price.");
        const p = n("#xpc"), cost = n("#xsl"), to = +$("#xto").value;
        if (!(p > 0 && p <= 100)) throw new Error("The share of your position must be between 0 and 100%.");
        if (!(cost > fee)) throw new Error(`The cost limit must be above the pool's own fee of ${fmt(fee)}%, or the order could never sell.`);
        if (cost > 10) throw new Error("The cost limit can be 10% at most.");
        const shares = p === 100 ? v.mine : v.mine * BigInt(Math.round(p * 100)) / 10000n;
        if (shares === 0n) throw new Error("Nothing to protect.");
        const least = [n("#xml") && lo ? fromUnits($("#xml").value, T[to].dec) : 0n, n("#xmh") && hi ? fromUnits($("#xmh").value, T[to].dec) : 0n];
        if (least.some((x) => x >= 1n << 112n)) throw new Error("The least you want to receive is too high.");
        go.disabled = true;
        const me = W.address;
        // the contract's lines are token1 per token0: for a price in USDC of the second token they swap places
        const line = (p) => (p ? toSqrt(usdc ? 1 / p : p, t0, t1) : 0n), L = usdc ? [line(hi), line(lo)] : [line(lo), line(hi)];
        if (usdc) least.reverse();
        await allow(v.addr, X, shares, st, me);
        const data = (v.cl ? S.placeCL : S.placeV9) + enc.addr(v.addr) + enc.uint(shares) + enc.uint(L[0]) + enc.uint(L[1])
          + enc.uint(to) + enc.uint(Math.round(cost * 100)) + enc.uint(least[0]) + enc.uint(least[1]) + enc.uint(+$("#xde").value) + (v.cl ? enc.uint(1n) : "");   // 1: HYPE is paid out as HYPE
        st("Checking the order…");
        await window.ETH.rpc("eth_call", [{ from: me, to: X, data }, "latest"]);   // refused here = a plain reason instead of a wallet warning
        st("Confirm in your wallet…");
        await sendTx({ to: X, data, from: me });
        $("#xst").innerHTML = `<span class="ok">Set. Your shares are parked with the stop-loss contract until it sells or you cancel.</span>`;
        done = true; go.textContent = "Done"; reload();
      } catch (e) { st(err(e)); } finally { go.disabled = false; }
    });
  }

  function openExit(v, t0, t1, now, reload) {
    if (PAUSED) return;
    const stable = v.c1.toLowerCase() === USDC.toLowerCase() ? 1 : v.c0.toLowerCase() === USDC.toLowerCase() ? 0 : 1;
    window.UI.show(`<h3>Pactolus Stop-Loss / Take-Profit · ${esc(t0.sym)} / ${esc(t1.sym)}</h3>
      <p class="sub">Price now: <b>${fmt(now)}</b> ${esc(t1.sym)} per ${esc(t0.sym)}. Set one line or both. When the keeper's slow reference price has stayed past
        a line for at least 5 minutes, the keeper withdraws your shares and swaps them into the token you pick, at no worse than the reference minus your slippage. Cancel any time.</p>
      <label class="field"><span>Stop-loss: exit if the price falls to</span><input id="xlo" inputmode="decimal" placeholder="e.g. ${fmt(now * 0.85)}"></label>
      <label class="field"><span>Take-profit: exit if the price rises to</span><input id="xhi" inputmode="decimal" placeholder="e.g. ${fmt(now * 1.3)}"></label>
      <label class="field"><span>Exit into</span><select id="xto"><option value="0" ${stable === 0 ? "selected" : ""}>${esc(t0.sym)}</option><option value="1" ${stable === 1 ? "selected" : ""}>${esc(t1.sym)}</option></select></label>
      <label class="field"><span>Share of your position</span><input id="xpc" inputmode="decimal" value="100"></label>
      <label class="field"><span>Max slippage on the swap (%)</span><input id="xsl" inputmode="decimal" value="1"></label>
      <p class="note small">In a thin pool, what can't be swapped within that slippage is paid out as it is.</p>
      <p class="err" id="xst"></p>
      <button class="btn gold full" type="button" id="xgo">Set it</button>`);
    const st = (m) => { $("#xst").textContent = m; };
    let done = false;
    $("#xgo").addEventListener("click", async () => {
      if (done) return window.UI.close();
      const go = $("#xgo");
      try {
        const lo = parseFloat($("#xlo").value), hi = parseFloat($("#xhi").value);
        const loS = lo > 0 ? toSqrt(lo, t0, t1) : 0n, hiS = hi > 0 ? toSqrt(hi, t0, t1) : 0n;
        if (!loS && !hiS) throw new Error("Set a stop-loss, a take-profit, or both.");
        if (lo > 0 && lo >= now) throw new Error("The stop-loss must be below today's price.");
        if (hi > 0 && hi <= now) throw new Error("The take-profit must be above today's price.");
        const p = Math.max(0, Math.min(100, parseFloat($("#xpc").value) || 0));
        const shares = v.mine * BigInt(Math.round(p * 100)) / 10000n;
        if (shares === 0n) throw new Error("Nothing to protect.");
        const slip = Math.round(Math.max(0.01, Math.min(5, parseFloat($("#xsl").value) || 1)) * 100);
        go.disabled = true;
        const me = W.address;
        await allow(v.addr, C.exits, shares, st, me);
        st("Confirm in your wallet…");
        await sendTx({ to: C.exits, data: S.place + enc.addr(v.addr) + enc.uint(shares) + enc.uint(loS) + enc.uint(hiS)
          + enc.uint($("#xto").value === "1" ? 1n : 0n) + enc.uint(BigInt(slip)), from: me });
        $("#xst").innerHTML = `<span class="ok">Set. Your shares are parked with the stop-loss contract until it fires or you cancel.</span>`;
        done = true; go.textContent = "Done"; reload();
      } catch (e) { st(err(e)); } finally { go.disabled = false; }
    });
  }

  // ------------------------------------------------------------------ staking
  async function stake(el) {
    if (!C.staking) { el.innerHTML = `<div class="app-empty">PCTLS staking opens soon.</div>`; return; }
    const me = W.address;
    const calls = [{ to: C.staking, data: S.totalStaked }, { to: C.staking, data: S.rewards + enc.addr(NATIVE) }, { to: C.staking, data: S.rewards + enc.addr(USDC) }];
    if (me) calls.push({ to: C.staking, data: S.balanceOf + enc.addr(me) }, { to: C.staking, data: S.shareBps + enc.addr(me) },
      { to: C.staking, data: S.earned + enc.addr(me) + enc.addr(NATIVE) }, { to: C.staking, data: S.earned + enc.addr(me) + enc.addr(USDC) },
      { to: PCTLS, data: S.balanceOf + enc.addr(me) });
    const r = await batchCall(calls);
    const total = dec.uint(r[0]);
    const now = Date.now() / 1000;
    const weekly = (x) => { const fin = Number(W256(x, 0)); return fin > now ? Number(W256(x, 2)) / 1e18 * 7 * 86400 : 0; };
    const wH = weekly(r[1]) / 1e18, wU = weekly(r[2]) / 1e6;
    const mine = me ? dec.uint(r[3]) : 0n, share = me ? Number(dec.uint(r[4])) / 100 : 0;
    const eH = me ? dec.uint(r[5]) : 0n, eU = me ? dec.uint(r[6]) : 0n, wallet = me ? dec.uint(r[7]) : 0n;
    // short numbers (43.42M) and the unit on its own line, so the tiles stay readable on a phone
    const big = (x) => (Math.abs(x) >= 1e6 ? (x / 1e6).toFixed(2) + "M" : fmt(x));
    el.innerHTML = `<div class="app-tiles st-tiles">
        <div><dt>Total staked</dt><dd>${big(units(total, 18))}</dd><small>PCTLS</small></div>
        <div><dt>Paid to stakers</dt><dd>${fmt(wH)} <span>HYPE</span><br>${fmt(wU)} <span>USDC</span></dd><small>per week, right now</small></div>
        ${me ? `<div><dt>Your stake</dt><dd>${big(units(mine, 18))}</dd><small>PCTLS · ${share.toFixed(2)}% of all staked</small></div>
        <div><dt>Your rewards</dt><dd>${fmt(units(eH, 18))} <span>HYPE</span><br>${fmt(units(eU, 6))} <span>USDC</span></dd><small>ready to claim</small></div>` : ""}</div>
      ${!me ? `<div class="app-empty">Connect a wallet to stake. <button type="button" class="btn gold" id="stConnect">Connect wallet</button></div>` : `
      <div class="vfacts-box stakebox">
        <label class="field"><span>PCTLS <button type="button" id="stMax">Max</button> <small class="muted">wallet ${fmt(units(wallet, 18))} · staked ${fmt(units(mine, 18))}</small></span><input id="stAmt" inputmode="decimal" placeholder="0"></label>
        <div class="v7acts"><button class="btn gold" id="stIn">Stake</button><button class="btn" id="stOut" ${mine > 0n ? "" : "disabled"}>Unstake</button>
          <button class="btn" id="stClaim" ${eH || eU ? "" : "disabled"}>Claim rewards</button></div>
        <p class="err small" id="stSt"></p></div>`}
      <div class="unstake-note"><b>Unstake any time.</b>
        <ul><li>No lock and no waiting period: take out some or all of your PCTLS whenever you want.</li>
          <li>Nobody can stop it, not even Pactolus: the staking contract has no owner, no pause and no upgrade.</li>
          <li>Unstaking does not lose your rewards: what you earned stays yours to claim.</li>
          <li>Even if this site is offline, you can unstake on the <a href="${C.explorer}/address/${C.staking}?tab=write_contract" target="_blank" rel="noopener">explorer</a> with <code>unstake</code>.</li></ul></div>
      <p class="muted small">Up to 75% of the Pactolus performance fee from the vaults goes to stakers (the other 25% to each vault's creator; fee tokens the router cannot sell stay in the router), paid in HYPE and USDC over 7 days, in proportion to your share of everything staked.</p>`;
    $("#stConnect")?.addEventListener("click", () => window.UI.openWallets(() => stake(el)));
    if (!me) return;
    const st = (m) => { $("#stSt").textContent = m; };
    const amt = () => { const a = fromUnits($("#stAmt").value || "0", 18); if (a <= 0n) throw new Error("Enter an amount."); return a; };
    let maxFor = null;
    $("#stMax").addEventListener("click", () => { $("#stAmt").value = String(units(wallet > 0n ? wallet : mine, 18)); maxFor = wallet > 0n ? wallet : mine; });
    const run = (fn) => async () => { try { await fn(); st(""); stake(el); } catch (e) { st(err(e)); } };
    $("#stIn").addEventListener("click", run(async () => {
      const a = maxFor && maxFor === wallet ? wallet : amt();
      if (a > wallet) throw new Error("More than your wallet holds.");
      await allow(PCTLS, C.staking, a, st, me);
      st("Confirm in your wallet…");
      await sendTx({ to: C.staking, data: S.stake + enc.uint(a), from: me });
    }));
    $("#stOut").addEventListener("click", run(async () => {
      let a = maxFor && maxFor === mine ? mine : amt();
      if (a > mine) a = mine;
      st("Confirm in your wallet…");
      await sendTx({ to: C.staking, data: S.unstake + enc.uint(a), from: me });
    }));
    $("#stClaim").addEventListener("click", run(async () => { st("Confirm in your wallet…"); await sendTx({ to: C.staking, data: S.claim, from: me }); }));
  }

  /** the same tools in a popup, from the vault card */
  function open(v, t0, t1, reload) {
    window.UI.show(`<h3>${window.VLIST?.inUsdc(v) ? `${esc(t1.sym)} / ${esc(t0.sym)}` : `${esc(t0.sym)} / ${esc(t1.sym)}`} · Stop-Loss${v.cl ? " / Take-Profit" : " & Income"}</h3>
      <div class="v7tools" id="v7tools"><p class="muted small">Reading…</p></div>`);
    mount(v, t0, t1, reload).catch(() => { $("#v7tools").innerHTML = `<p class="muted">The Elysium RPC is busy; try again in a moment.</p>`; });
  }

  window.V7 = { tools, mount, stake, open, cached };
})();
