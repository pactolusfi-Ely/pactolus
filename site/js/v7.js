// Pactolus V7 tools: income mode + stop-loss / take-profit on a V7 vault page, and PCTLS staking.
// Loaded after eth.js / wallet.js; app.js calls V7.tools(), V7.mount() and V7.stake().
(() => {
  const C = window.PACTOLUS;
  const { batchCall, enc, dec, W, sendTx } = window.ETH;
  const NATIVE = "0x0000000000000000000000000000000000000000";
  const $ = (s, r = document) => r.querySelector(s);
  const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  const S = {
    incomeMode: "0x3d785b54", incomeOf: "0x9b03bea6", setIncomeMode: "0x89e15a11", claimIncome: "0x51d4a4e2",
    place: "0x2a3a5718", cancel: "0x40e58ee5", ordersOf: "0xfaae3a6c", orders: "0xa85c38ef", triggered: "0xdfffcbdb",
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
  const err = (e) => {
    const m = String(e?.message || e);
    if (/rejected|denied|4001/i.test(m)) return "Cancelled in your wallet.";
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
  const tools = (v) => (v.v7 ? `<div class="vfacts-box v7tools" id="v7tools"><h3>Your tools</h3><p class="muted small">Reading…</p></div>` : "");

  const LAST = {};   // last tools panel per vault, shown while the 30s refresh re-reads it
  const cached = (v) => LAST[v.addr] || "";

  async function mount(v, t0, t1, reload, el) {
    const box = el || $("#v7tools");
    if (!box || !v.v7) return;
    if (!W.address) { box.innerHTML = `<h3>Your tools</h3><p class="muted small">Connect a wallet to use Pactolus Income or ${PAUSED ? "cancel" : "set"} a stop-loss / take-profit.</p>`; return; }
    const calls = [{ to: v.addr, data: S.incomeMode + enc.addr(W.address) }, { to: v.addr, data: S.incomeOf + enc.addr(W.address) }];
    if (C.exits) calls.push({ to: C.exits, data: S.ordersOf + enc.addr(W.address) });
    const r = await batchCall(calls);
    const on = r[0] && dec.bool(r[0]);
    const e0 = r[1] ? W256(r[1], 0) : 0n, e1 = r[1] ? W256(r[1], 1) : 0n;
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
    const parked = orders.reduce((a, o) => a + o.shares, 0n);
    const pct = (s) => { const all = v.mine + parked; return all > 0n ? (Number(s * 10000n / all) / 100).toFixed(0) + "%" : "—"; };
    const priceNow = human(v.sqrtP, t0, t1);
    box.innerHTML = `${box.closest("dialog, .dlg, #dlg") || box.classList.contains("v7in") ? "" : "<h3>Your tools</h3>"}
      <div class="v7row"><div><b>Pactolus Income</b> <span class="badge ${on ? "" : "soon"}">${on ? "On" : "Off"}</span>
        <p class="muted small">${on ? "The fees your shares earn are paid out to you (the keeper sends them weekly, or take them now)." : "Fees compound into your position. Turn this on to have them paid out instead."}</p>
        ${on || e0 || e1 ? `<p class="small">Earned, not paid yet: <b>${fmt(units(e0, t0.dec))} ${esc(t0.sym)} + ${fmt(units(e1, t1.dec))} ${esc(t1.sym)}</b></p>` : ""}</div>
        <div class="v7acts"><button class="btn sm incToggle">${on ? "Turn off" : "Turn on"}</button>
        ${e0 || e1 ? `<button class="btn sm gold incClaim">Pay out now</button>` : ""}</div></div>
      <div class="v7row"><div><b>Pactolus Stop-Loss / Take-Profit</b>
        <p class="muted small">Exit into one token when the price stays below or above your line. Now: ${fmt(priceNow)} ${esc(t1.sym)} per ${esc(t0.sym)}.${PAUSED ? " New orders are paused; you can cancel an existing one any time." : ""}</p>
        ${orders.map((o) => `<p class="small v7order">${o.lo ? `stop at ≤ <b>${fmt(human(o.lo, t0, t1))}</b>` : ""}${o.lo && o.hi ? " · " : ""}${o.hi ? `take at ≥ <b>${fmt(human(o.hi, t0, t1))}</b>` : ""}
          → ${esc((o.to1 ? t1 : t0).sym)} · ${pct(o.shares)} of your position${o.armed ? ` · <span class="badge">triggering</span>` : ""}
          <button class="btn sm" data-cancel="${o.id}">Cancel</button></p>`).join("")}</div>
        <div class="v7acts">${PAUSED ? `<button class="btn sm dep-off exitNew" disabled>Paused</button>` : `<button class="btn sm gold exitNew" ${v.mine > 0n && C.exits ? "" : "disabled"}>Add</button>`}</div></div>
      <p class="err small v7st"></p>`;
    if (box.dataset.v7box) LAST[v.addr] = box.innerHTML;
    const st = (m) => { box.querySelector(".v7st").textContent = m; };
    const run = async (fn) => { try { await fn(); st(""); reload(); } catch (e) { st(err(e)); } };
    box.querySelector(".incToggle").addEventListener("click", () => run(async () => {
      st("Confirm in your wallet…");
      await sendTx({ to: v.addr, data: S.setIncomeMode + enc.uint(on ? 0n : 1n) });
    }));
    box.querySelector(".incClaim")?.addEventListener("click", () => run(async () => {
      st("Confirm in your wallet…");
      await sendTx({ to: v.addr, data: S.claimIncome + enc.addr(W.address) + enc.uint(0n) + enc.uint(0n) });
    }));
    box.querySelectorAll("[data-cancel]").forEach((b) => b.addEventListener("click", () => run(async () => {
      st("Confirm in your wallet…");
      await sendTx({ to: C.exits, data: S.cancel + enc.uint(BigInt(b.dataset.cancel)) });
    })));
    box.querySelector(".exitNew").addEventListener("click", () => openExit(v, t0, t1, priceNow, reload));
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
    window.UI.show(`<h3>${esc(t0.sym)} / ${esc(t1.sym)} · Stop-Loss & Income</h3>
      <div class="v7tools" id="v7tools"><p class="muted small">Reading…</p></div>`);
    mount(v, t0, t1, reload).catch(() => { $("#v7tools").innerHTML = `<p class="muted">The Elysium RPC is busy; try again in a moment.</p>`; });
  }

  window.V7 = { tools, mount, stake, open, cached };
})();
