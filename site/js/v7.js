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
    outsidePrice: "0x0a673860", swapFeeOf: "0xafd71c8a", poolId: "0x3e0dc34e", slot0: "0xc815641c",
    stake: "0xa694fc3a", unstake: "0x2e17de78", claim: "0x4e71d92d", totalStaked: "0x817b1cd2", earned: "0x211dc32d",
    shareBps: "0xb354a414", rewards: "0x0700037d", balanceOf: "0x70a08231", allowance: "0xdd62ed3e", approve: "0x095ea7b3",
  };
  const PCTLS = "0xdcF07e937fc04aC32CA58d5C580753497451e4c0";
  const USDC = "0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65";
  const Q96 = 2 ** 96, STATEVIEW = "0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE";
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
    [/NoOutsidePrice|0x2cf063c2/, "This vault takes no orders: we have no price for it from outside its own pool."],
    [/OutsideConfirmed|0x2c876927/, "The price has left the range the second key confirmed. The order waits."],
    [/VaultBusy|0xf8820d59|0x0f2e5b6c/, "The vault is busy right now. Try again in a moment."],
    [/CapExceeded|0xa4875a49/, "The vault is full for now. Nothing was sent."],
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
  /** shares in the wallet right now, at most what the page showed: a fee payout or another tab may have used some since it loaded */
  async function held(v, me) {
    const [r] = await batchCall([{ to: v.addr, data: S.balanceOf + enc.addr(me) }]);
    if (!r) throw new Error("Couldn't read your shares just now. Try again.");
    const now = dec.uint(r);
    return now < v.mine ? now : v.mine;
  }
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
  const wide = (v) => { const x = window.VLIST?.reachTxt(v); return x ? ` · ${x}` : ""; };      // ±6%: tells two vaults of the same pair apart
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

  /** a vault on the new contracts: does its stop-loss contract take orders for it (outsidePrice), and what may the pool take of a sale, in %:
   *  its own fee or, where the factory reports it (Nest), the most the hook charges, and Uniswap's part. null: no answer */
  async function exitRules(v) {
    const [named, hook, id] = await batchCall([{ to: v.exits, data: S.outsidePrice + enc.addr(v.addr) }, { to: v.entry.factory, data: S.swapFeeOf + enc.addr(v.addr) }, { to: v.addr, data: S.poolId }]);
    const [slot] = id ? await batchCall([{ to: STATEVIEW, data: S.slot0 + id.slice(2) }]) : [];
    if (!slot) return null;
    const lp = Number(W256(slot, 3)), most = hook ? Number(dec.uint(hook)) : 0, proto = Number(W256(slot, 2));
    return { named: !named || dec.bool(named), upTo: most > lp, fee: (Math.max(lp, most) + Math.max(proto & 0xfff, proto >> 12)) / 1e4 };
  }

  const LAST = {};   // last tools panel per vault, shown while the 30s refresh re-reads it
  const cached = (v) => LAST[v.addr] || "";

  async function mount(v, t0, t1, reload, el) {
    const box = el || $("#v7tools");
    if (!box || !(v.v7 || v.parked > 0n)) return;
    if (!W.address) { box.innerHTML = `<h3>Your tools</h3><p class="muted small">Connect a wallet to ${v.income ? `use Pactolus Income ${window.VLIST.autoOk(v) ? "and Auto-buy " : ""}or ` : window.VLIST.autoOk(v) ? "use Pactolus Auto-buy or " : ""}${PAUSED ? "cancel" : "set"} a stop-loss / take-profit.</p>`; return; }
    const calls = [{ to: v.addr, data: S.incomeMode + enc.addr(W.address) }, { to: v.addr, data: S.incomeOf + enc.addr(W.address) }];
    if (C.exits && !C.v9on) calls.push({ to: C.exits, data: S.ordersOf + enc.addr(W.address) });
    const r = await batchCall(calls);
    const NO_NEW = PAUSED || v.retired;            // earlier vaults: cancel only
    const on = r[0] && dec.bool(r[0]);
    const e0 = r[1] ? W256(r[1], 0) : 0n, e1 = r[1] ? W256(r[1], 1) : 0n;
    const due = v.income && v.mine > 0n && (on || e0 || e1) ? incomeNow(v, t0, t1) : null;      // runs beside the reads below
    const asked = v.next ? exitRules(v).catch(() => null) : null;
    const auto = window.VLIST.autoOk(v) ? autoRead(v).catch(() => null) : null;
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
    const pct = (s) => { const all = v.mine + parked + (v.autos || []).reduce((a, p) => a + p.shares, 0n); return all > 0n ? (Number(s * 10000n / all) / 100).toFixed(0) + "%" : "—"; };
    const usdc = !!window.VLIST?.inUsdc(v), shown = (s) => (usdc ? 1 / human(s, t0, t1) : human(s, t0, t1));   // USDC first: price in USDC, so the contract's upper line is the stop-loss
    const priceNow = shown(v.sqrtP), lines = (o) => (usdc ? [o.hi, o.lo] : [o.lo, o.hi]), per = usdc ? [t0, t1] : [t1, t0];
    const rules = await asked, noOrders = !v.next || NO_NEW ? "" : !rules ? " New orders can't be set right now. Try again in a moment." : !rules.named ? " This vault takes no orders: we have no price for it from outside its own pool."
      : rules.fee >= 10 ? " New orders can't be set right now: the pool's fee is too high or can't be read." : "";
    v.rules = rules;
    const ab = await auto, inc = await due, sums = (a, b) => `<b>${small(units(a, t0.dec))} ${esc(t0.sym)} + ${small(units(b, t1.dec))} ${esc(t1.sym)}</b>`;
    const earned = !inc ? (e0 || e1 ? `Earned, not paid yet: ${sums(e0, e1)}. It can be paid out once you hold shares in your wallet again.` : "")
      : inc.pay ? `Earned, not paid yet: about ${sums(...inc.pay)}` : inc.none ? "Nothing to pay out yet." : inc.small ? "Too little to pay out yet, compared with the network fee."
      : e0 || e1 ? `Earned, not paid yet: at least ${sums(e0, e1)}. Newer fees are collected with the next payout.` : "The amount can't be worked out right now. Your fees are collected with the next payout.";
    box.innerHTML = `${box.closest("dialog, .dlg, #dlg") || box.classList.contains("v7in") ? "" : "<h3>Your tools</h3>"}
      ${!v.income || (v.retired && C.v9on && !on && !e0 && !e1) ? `<button class="incToggle" hidden></button>` : `<div class="v7row"><div><b>Pactolus Income</b> <span class="badge ${on ? "" : "soon"}">${on ? "On" : "Off"}</span>
        <p class="muted small">${on ? "The fees your shares earn are paid out to you (the keeper sends them weekly, or take them now)." : "Fees compound into your position. Turn this on to have them paid out instead."}${v.v9 && parked > 0n ? " Shares parked in an order earn no income: their fees stay in the vault." : ""}${v.autos?.length ? " This is for shares in your wallet. Fees of shares in Auto-buy buy your token." : ""}</p>
        ${earned ? `<p class="small incDue">${earned}</p>` : ""}</div>
        <div class="v7acts"><button class="btn sm incToggle">${on ? "Turn off" : "Turn on"}</button>
        ${inc?.pay ? `<button class="btn sm gold incClaim">Pay out now</button>` : ""}</div></div>`}
      ${autoRow(ab, v, t0, t1)}
      <div class="v7row"><div><b>Pactolus Stop-Loss / Take-Profit</b>
        <p class="muted small">${v.v9 ? "Sells your share of the vault into one token when the price stays past your line. Not a guaranteed price." : "Exit into one token when the price stays below or above your line."} Now: ${fmt(priceNow)} ${esc(per[0].sym)} per ${esc(per[1].sym)}.${v.retired && C.v9on ? " This older vault takes no new orders; you can cancel yours any time." : PAUSED ? " New orders are paused; you can cancel an existing one any time." : v.autos?.length && v.mine === 0n ? " Your shares are in Auto-buy: take them back first to add an order." : noOrders}</p>
        ${orders.map((o) => [o, ...lines(o)]).map(([o, lo, hi]) => `<p class="small v7order">${lo ? `stop at ≤ <b>${fmt(shown(lo))}</b>` : ""}${lo && hi ? " · " : ""}${hi ? `take at ≥ <b>${fmt(shown(hi))}</b>` : ""}
          → ${esc((o.to1 ? t1 : t0).sym)} · ${pct(o.shares)} of your position${C.v9on ? status(o) : o.armed ? ` · <span class="badge">triggering</span>` : ""}
          <button class="btn sm" data-cancel="${o.id}" data-exits="${o.exits || C.exits}">Cancel</button></p>`).join("")}
        ${sold.map((x) => `<p class="small v7sold"><b>Sold</b> by your ${x.stop !== usdc ? "stop-loss" : "take-profit"} on ${new Date(x.at * 1000).toLocaleString("en-GB", { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" })}: ${[[x.a0, t0], [x.a1, t1]].filter(([a]) => a > 0n).map(([a, t]) => `<b>${fmt(units(a, t.dec))} ${esc(t.sym)}</b>`).join(" + ")} sent to your wallet.</p>`).join("")}</div>
        <div class="v7acts">${v.retired && C.v9on ? `<button class="exitNew" hidden></button>` : NO_NEW ? `<button class="btn sm dep-off exitNew" disabled>Paused</button>` : `<button class="btn sm gold exitNew" ${v.mine > 0n && C.exits && !noOrders ? "" : "disabled"}>Add</button>`}</div></div>
      <p class="err small v7st"></p>`;
    if (box.dataset.v7box) LAST[v.addr] = box.innerHTML;
    const st = (m) => { box.querySelector(".v7st").textContent = m; };
    autoBind(box, ab, v, t0, t1, reload, st);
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

  // ------------------------------------------------------------------ Auto-buy: the fees of parked shares buy a token (PactolusAutoBuy)
  const A = { open: "0x2868801d", setTarget: "0xbe249f0d", close: "0xd3d202fd", take: "0x9963bcfb", routes: "0xd7409659", routeCount: "0xbf539cb4", keeper: "0xaced1661",
    minValue: "0x963e63c7", cap: "0x355274ea", parkedValue: "0x28a1e2ae", valueOf: "0x1eec5a9a", accepted: "0x2b34af70", compound: "0xf69e2046", boxClaim: "0x1e83409a" };
  const KNTQ = "0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0", low = (a) => a.toLowerCase();
  const TARGETS = [[NATIVE, "HYPE", "the network's own token"], [KNTQ, "KNTQ", "Kinetiq's token"], [PCTLS, "PCTLS", "3% tax on every buy"]].map(([addr, sym, note]) => ({ addr: low(addr), sym, note, dec: 18 }));
  const AUTO_ERRORS = [
    [/TooSmall|0xd313d3a2/, "This position is too small for Auto-buy."],
    [/CapExceeded|0xa4875a49/, "Auto-buy does not have room for this position right now."],
    [/NoRoute|0x6586e129/, "One of the swaps this needs is switched off or was replaced just now. Reload the page and look again."],
    [/NotEnoughGas|0xdd629f86/, "The gas limit was too low, so nothing changed. Try again and keep the limit this page suggests."],
    [/SwitchedOff|0xe8664ff8/, "Pasted tokens are switched off at the moment."],
    [/TeamToken|0xc9f1b7f0/, "Auto-buy has a swap of its own for this token, so it cannot be pasted."],
    [/NotAHypePool|0xc2da61d1|NoPool|0xf591b277/, "This token's pool with HYPE is gone. Pick another token."],
    [/PoolTooThin|0x2eb6a853/, "The pool of this token has become too small. Pick another token."],
    [/BadCost|0x9fdaecaf/, "This token takes more than Auto-buy allows. Pick another token."],
    [/UnknownVault|0x48b946d7/, "Auto-buy is not available for this vault."],
    [/IsClosed|0x7e1ebdc9|ZeroAmount|0x1f2a2005/, "This is already done. Reload the page to see where things stand."],
    [/TransferFailed|0x90b8ec18/, "Your wallet did not accept the token. Nothing was moved."],
    [/IsPaused|0x1309a563/, "The vault is paused, so nobody can start right now."],
    [/NoFreshPrice|0xec35c292|StaleReference|0x84a3d11a/, "The vault is waiting for a fresh price. Try again in a few minutes. Taking shares back always works."],
    [/PriceDeviation|0x94e8dec3|OracleDisagrees|0x34b0b712|CheckDisagrees|0xae70ae1b|NoOutsidePrice|0x2cf063c2/, "The vault's price checks do not pass right now. Try again in a few minutes. Taking shares back always works."],
    [/insufficient funds/i, "Not enough HYPE in your wallet for the network fee."],
    [/^ *Transaction reverted/, "It did not go through and nothing changed. If you lowered the gas limit in your wallet, keep the one this page suggests. Then try again."],
    [/revert/i, "The network refused this. Nothing changed. Reload the page and try again."],
  ];
  const autoErr = (e) => { const m = String(e?.data || "") + " " + String(e?.message || e); return /rejected|denied|4001/i.test(m) ? "Cancelled in your wallet." : AUTO_ERRORS.find(([k]) => k.test(m))?.[1] || String(e?.message || e).slice(0, 160); };
  // The vaults on other exchanges hold HYPE wrapped. Their Auto-buy unwraps it, so WHYPE is HYPE here
  const WHYPE = low(C.whype), unwrap = (a) => (low(a) === WHYPE ? NATIVE : low(a));
  const symOf = (a, v, t0, t1) => TARGETS.find((t) => t.addr === unwrap(a)) || (low(a) === low(v.c0) ? t0 : low(a) === low(v.c1) ? t1 : window.ANYTOKEN?.META[low(a)] || { sym: a.slice(0, 6) + "…", dec: 18 });
  const inUsd = (list) => { let s = 0; for (const [a, x, t] of list) { if (!x) continue; const p = C.priceUsd?.(low(a)); if (p == null) return null; s += units(x, t.dec) * p; } return s; };
  const usdTxt = (x) => (x == null ? "" : x > 0 && x < 0.01 ? "under $0.01" : "$" + x.toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 }));
  const hypeTxt = (raw) => { const x = units(raw, 18); return `${x >= 100 ? x.toFixed(0) : +x.toFixed(2)} HYPE`; };
  /** a dry run from the wallet itself, so that a refusal comes as a plain reason and not as a wallet warning; then the transaction.
   *  Gas: the estimate and a third more, never less than `least`: closing goes on when one token cannot be sent, so an estimate alone
   *  could be too low for all of them. Gas that is not used is not charged. */
  const GAS = { open: 1_500_000n, close: 2_500_000n, setTarget: 1_000_000n, take: 600_000n, anyOpen: 3_000_000n, anyClose: 3_000_000n };
  async function autoSend(data, me, st, least, to) {
    st("Checking…");
    const tx = { from: me, to, data };
    await rpc("eth_call", [tx, "latest"]);
    const need = BigInt(await rpc("eth_estimateGas", [tx]).catch(() => 0)) * 4n / 3n, gas = need > least ? need : least;
    st("Confirm in your wallet…");
    await sendTx({ to, data, from: me, gas });
  }

  // Any token (PactolusAutoBuyAny): positions with `any`. js/anytoken.js looks at what was pasted
  const N = { open: "0xd07b33c1", choose: "0x789ad3e9", keepHype: "0x1f40fc90", takeParked: "0xd615a2fe", agree: "0xc8a681bd", on: "0x67b7c034", autoBuy: "0x34e2f9e6", pools: "0xb5217bb4" };
  const TRY_HYPE = 50_000_000_000_000_000n;      // what a test buys for, in js/anytoken.js
  const ANY = C.autoSets.some((s) => s.any) && window.ANYTOKEN, HYPE_BAL = (a) => ({ to: "0xca11bde05977b3631167028862be2a173976ca11", data: "0x4d2301cc" + enc.addr(a) });      // getEthBalance
  const balances = async (who, list) => {      // [[token, raw]] without the empty ones. Pasted tokens each on their own: a hostile one must not spoil the others
    const own = list.filter((t) => !ANY || t === NATIVE || !ANY.META[t]), odd = list.filter((t) => !own.includes(t));
    const r = [...await batchCall(own.map((t) => (t === NATIVE ? HYPE_BAL(who) : { to: t, data: S.balanceOf + enc.addr(who) }))), ...(await Promise.all(odd.map((t) => batchCall([{ to: t, data: S.balanceOf + enc.addr(who) }]).catch(() => [null])))).flat()];
    return [...own, ...odd].map((t, i) => [t, r[i]?.length === 66 ? dec.uint(r[i]) : 0n]).filter(([, n]) => n > 0n);
  };
  const addrLink = (a) => `<a href="${C.explorer}/address/${esc(a)}" target="_blank" rel="noopener" title="${esc(a)}"><code>${esc(a.slice(0, 6))}…${esc(a.slice(-4))}</code></a>`;

  /** what a claim would pay this position now, or null when nobody can say.
   *  As with income: the payout itself is asked, as a dry run from the box. Without an income mode (Ramses) the box works it out: it is asked as its contract asks it */
  async function dueOf(v, set, p) {
    try { const y = await rpc("eth_call", [v.income ? { from: p.parkedBox, to: v.addr, data: claimData(p.parkedBox) } : { from: set.autoBuy, to: p.parkedBox, data: A.boxClaim + enc.addr(v.addr) }, "latest"]); return [W256(y, 0), W256(y, 1)]; }
    catch (e) { return /ZeroShares|0x9811e0c7/.test(String(e?.data || "") + String(e?.message || e)) ? [0n, 0n] : null; }
  }

  /** everything the Auto-buy row shows, or null when it is not for this vault */
  async function autoRead(v) {
    const set = window.VLIST.autoSet(v);
    if (!set) return null;
    const me = W.address, tok = [...new Set([v.c0, v.c1, ...TARGETS.map((t) => t.addr)].map(unwrap))].filter((a) => a !== NATIVE);
    const names = ["accepted", "minValue", "cap", "parkedValue", "routeCount", "keeper", "valueOf"], arg = { accepted: enc.addr(v.addr), valueOf: enc.addr(v.addr) + enc.uint(v.mine) };
    const [r, all, sw] = await Promise.all([batchCall([...names.map((n) => ({ to: set.autoBuy, data: A[n] + (arg[n] || "") })), ...tok.map((t) => ({ to: set.autoBuy, data: A.routes + enc.addr(t) }))]), window.VLIST.autos(me, true),
      ANY && set.any ? batchCall([{ to: set.any, data: N.on }, { to: set.any, data: N.autoBuy }]) : null]);
    const x = Object.fromEntries(names.map((n, i) => [n, r[i]])), here = all.filter((p) => p.set === set), mine = here.filter((p) => p.vault === low(v.addr));
    if (!mine.length && !v.v9) return null;
    const a = { set, pos: mine.filter((p) => p.open), left: [], busy: !x.accepted || !x.keeper, ok: !!(x.accepted && dec.bool(x.accepted)), min: dec.uint(x.minValue || "0x0"), room: x.cap && x.parkedValue ? dec.uint(x.cap) - dec.uint(x.parkedValue) : 0n,
      seen: Number(dec.uint(x.routeCount || "0x0")), bot: !!x.keeper && dec.addr(x.keeper) !== NATIVE, value: x.valueOf ? dec.uint(x.valueOf) : null,
      any: !!(sw?.[0] && sw[1] && dec.bool(sw[0]) && dec.addr(sw[1]) === set.autoBuy),             // pasted tokens: on, and it works through the contract we read
      raw: Object.fromEntries(tok.map((t, i) => [t, r[names.length + i]])),
      agreed: Math.max(0, ...here.map((p) => p.seen)),       // the newest swap setup of this set the wallet has agreed to, in any position; 0: none yet
      setup: Object.fromEntries(tok.map((t, i) => [t, r[names.length + i]]).filter(([, y]) => y).map(([t, y]) => [t, { fee: Number(W256(y, 5)) / 1e4, most: W256(y, 9) }])),   // Route.maxFee in %, Route.maxHype
      route: Object.fromEntries(tok.map((t, i) => [t, r[names.length + i] ? Number(W256(r[names.length + i], 7)) : 0])) };           // Route.id; 0: none
    const pasted = mine.filter((p) => p.any), story = pasted.length ? await window.VLIST.anyStory(set, pasted.map((p) => p.id)).catch(() => null) : {};
    if (pasted.length && ANY) {      // every token such a position ever had: something of it may be left
      const ids = [...new Set(pasted.flatMap((p) => [...(story?.[p.id]?.pools || []), p.pool]))].filter((k) => BigInt(k)), k = await batchCall(ids.map((id) => ({ to: set.any, data: N.pools + id.slice(2) })));
      const of = Object.fromEntries(ids.map((id, i) => [id, k[i] ? dec.addr(k[i], 1) : null]));
      for (const p of pasted) p.had = [...new Set([...(story?.[p.id]?.pools || []), p.pool].map((id) => of[id]).concat([...(story?.[p.id]?.tokens || [])]).filter(Boolean))];
      const t = [...new Set(pasted.flatMap((p) => p.had))], m = await ANY.meta(t);
      t.forEach((y, i) => { if (!m[i]) ANY.META[y] = { addr: y, sym: y.slice(0, 6) + "…", name: "", dec: 18, copy: "", mute: true }; });      // it does not answer (any more)
    }
    // every token Auto-buy ever had a swap for, those that are switched off by now, too: a token picked earlier may be left in the box
    const routed = [...new Set([...TARGETS.map((t) => t.addr), ...(mine.some((p) => !p.any) ? await window.VLIST.routed(set).catch(() => []) : [])])], strange = routed.filter((x) => !TARGETS.some((t) => t.addr === x) && ![v.c0, v.c1].map(unwrap).includes(x));
    if (strange.length) await window.ANYTOKEN?.meta(strange);
    // what lies in the boxes: fees not swapped yet, tokens on their way to the wallet, and those of a token picked earlier
    const base = [v.c0, v.c1, NATIVE].map(unwrap);
    if (v.cl || [v.c0, v.c1].some((x) => low(x) === WHYPE)) base.push(WHYPE);
    await Promise.all(mine.map(async (p) => {
      p.box$ = await balances(p.parkedBox, [...new Set(p.any ? base : [...base, p.target, ...routed])]);
      const wh = p.box$.find(([x]) => x === WHYPE);      // it leaves as HYPE, together with the HYPE that is there; as WHYPE only for a wallet that takes no HYPE
      if (wh) { p.wrapped = wh[1]; p.box$ = [[NATIVE, wh[1] + (p.box$.find(([x]) => x === NATIVE)?.[1] || 0n)], ...p.box$.filter(([x]) => x !== WHYPE && x !== NATIVE)]; }
      p.own$ = p.any ? await balances(p.box, [NATIVE, ...(p.had || [])]) : [];
      if (p.any && p.open && !p.keep && ANY) p.health = await ANY.health(ANY.readKey(p.raw), p.pool, set.any);
    }));
    a.left = mine.filter((p) => !p.open && (p.box$.length || p.own$.length));
    const first = a.pos.filter((p) => !p.any);
    const [got] = await Promise.all([window.VLIST.delivered(set, first.map((p) => p.id)).catch(() => null), ...a.pos.map(async (p) => {
      p.due = await dueOf(v, set, p);
    })]);
    await nowRead(a, v, first).catch(() => {});
    for (const p of a.pos) p.got = p.any ? story && (story[p.id]?.got || new Map()) : got && (got[p.id] || new Map());
    return a;
  }
  /** the tokens Auto-buy has to swap for this target that have no swap right now, and whether a newer swap needs the owner's yes */
  const autoRoute = (a, v, target, seen) => { const need = [v.c0, v.c1, target].map(unwrap).filter((t) => t !== NATIVE); return { gone: need.filter((t) => !a.route[t]), newer: need.some((t) => a.route[t] > seen) }; };
  const routeOf = (a, v, p) => autoRoute(a, v, p.any ? NATIVE : p.target, p.seen);      // a pasted token has no swap there: only the vault's own tokens have

  /** the swap setups that are newer than what was agreed to (`since`), in one line, or "". Agreeing covers all of them, not only the picked token's */
  function autoNews(a, v, since, t0, t1) {
    const list = since ? Object.keys(a.route).filter((t) => a.route[t] > since) : [];
    return list.length ? `New since you last agreed: the swap setup for ${list.map((t) => `${esc(symOf(t, v, t0, t1).sym)} (fee and tax up to ${+a.setup[t].fee.toFixed(2)}%, at most ${hypeTxt(a.setup[t].most)} per swap)`).join(" and ")}. By confirming you agree to it.` : "";
  }

  /** why nothing can be started now, or "" */
  function autoWhy(a, v, t0, t1) {
    const gone = autoRoute(a, v, NATIVE, a.seen).gone, these = a.moving ? "These shares are" : "The shares in your wallet are";
    return PAUSED ? "New Auto-buys are paused at the moment."
      : a.busy ? "The network is busy. Try again in a moment."
      : !a.bot ? "The bot is switched off at the moment, so nothing can be started."
      : !a.ok ? "Auto-buy takes no new positions from this vault."
      : v.mine === 0n ? (v.orders.length && !a.pos.length ? "Your shares are parked in a stop-loss order. Cancel it first to use them here." : "")
      : gone.length ? `The swap for ${esc(symOf(gone[0], v, t0, t1).sym)} is switched off at the moment, so nothing can be started.`
      : a.room < a.min || a.room <= 0n ? "Auto-buy is full at the moment. There is room again when somebody leaves or the limit is raised."
      : a.value == null ? "The network is busy. Try again in a moment."
      : a.value < a.min ? `Starts at a position worth ${hypeTxt(a.min)}. ${these} worth about ${hypeTxt(a.value)}.`
      : a.value > a.room ? `There is room for about ${hypeTxt(a.room)} more at the moment. ${these} worth about ${hypeTxt(a.value)}.` : "";
  }

  const pc = (bps) => `${+(bps / 100).toFixed(1)}%`;
  /** a pasted token that stopped working: [badge, text] or null */
  function anyTrouble(a, p, sym) {
    const h = p.health, wait = "Nothing is bought until that changes, and your HYPE waits.";
    if (p.keep) return null;
    if (!a.any) return ["On hold", `Buying pasted tokens is switched off at the moment. Your HYPE waits.`];
    if (!h) return null;
    if (h.problem || !h.test.buys) return ["On hold", `${sym} stopped working for Auto-buy${h.problem === "0x2eb6a853" ? ": its pool has become too small" : h.problem === "0xd7e2c766" ? ": one unit of it is now worth too much" : h.problem ? ": its pool is gone" : ": our test buy fails"}. ${wait}`];
    const no = ANY.refusal(h.test);
    if (no === "sell") return ["On hold", `In our test ${sym} can be bought but not sold any more. ${wait}`];
    if (no === "sellcost") return ["On hold", `Selling ${sym} now loses ${pc(h.test.sellBps)} to fees and tax. That is more than Auto-buy allows. ${wait}`];
    if (h.test.buyBps > p.cost) return ["On hold", `${sym} now costs ${pc(h.test.buyBps)} per buy in fees and tax. You agreed to ${pc(p.cost)} at most. ${wait}`];
    return null;
  }

  const CAUTIOUS = "On Ramses your fees are counted cautiously: what is not counted stays in the vault, in your shares.";
  function autoRow(a, v, t0, t1) {
    if (!a) return "";
    const why = autoWhy(a, v, t0, t1), badge = (t, on) => `<span class="badge ${on ? "" : "soon"}">${t}</span>`;
    const sum = (list) => list.map(([t, x]) => { const y = symOf(t, v, t0, t1); return `${small(units(x, y.dec))} ${esc(y.sym)}${y.copy ? ` (${esc(t.slice(0, 6))}…${esc(t.slice(-4))})` : ""}`; }).join(" + ");      // a copied name: with its address
    const fetch = (p, x, text, from = "") => `<p class="small">${text} <button class="btn sm" data-abtake="${p.key}" data-from="${from}" data-token="${esc(x)}">Fetch</button></p>`;
    // unwrapped HYPE is what everybody gets; a wallet that is a contract and refuses it can still get the wrapped kind
    const asWrapped = (p, from) => (p.wrapped ? fetch(p, WHYPE, `If your wallet does not take HYPE, get <b>${small(units(p.wrapped, 18))} WHYPE</b> (wrapped HYPE) of it instead.`, from) : "");
    const one = (p) => {
      const t = symOf(p.target, v, t0, t1), sym = esc(t.sym), r = routeOf(a, v, p);
      const val = v.supply ? usdTxt(inUsd([[v.c0, v.total0 * p.shares / v.supply, t0], [v.c1, v.total1 * p.shares / v.supply, t1]])) : "";
      // waiting: not claimed yet, plus what is claimed and not swapped. The token itself goes to the wallet with the next claim (or the
      // wallet did not take it). Any other token was picked earlier: the bot leaves it alone
      const fees = [v.c0, v.c1, NATIVE].map(unwrap), wait = new Map(p.box$.filter(([x]) => (p.any || x !== p.target) && fees.includes(x)));
      const here = p.any ? p.own$.filter(([x]) => x !== NATIVE && x === p.target) : p.box$.filter(([x]) => x === p.target);
      const old = p.any ? p.own$.filter(([x]) => x !== NATIVE && x !== p.target) : p.box$.filter(([x]) => x !== p.target && !fees.includes(x));
      const add = (c, x) => { if (x) wait.set(c, (wait.get(c) || 0n) + x); };
      (p.due || []).forEach((x, i) => add(unwrap(i ? v.c1 : v.c0), x));
      for (const [x, n] of p.own$) if (x === NATIVE) add(NATIVE, n);
      const w = [...wait], wUsd = inUsd(w.map(([x, n]) => [x, n, symOf(x, v, t0, t1)])), bad = p.any && anyTrouble(a, p, sym);
      const state = !a.bot ? ["Bot off", "The bot is switched off at the moment. Nothing is bought until it is back. You can take your shares back any time."]
        : r.gone.length ? ["On hold", `The swap for ${r.gone.map((x) => esc(symOf(x, v, t0, t1).sym)).join(" and ")} is switched off at the moment. Your fees wait. ${r.gone.includes(p.target) ? "You can change the token or take your shares back." : "You can take your shares back any time."}`]
        : r.newer ? ["Needs your OK", p.any ? `${autoNews(a, v, p.seen, t0, t1).replace(/ By confirming.*$/, "")} It is not used for you until you agree. <button class="btn sm" data-abagree="${p.key}">Agree</button>` : "One of the swaps was replaced, its pool or its limits. The new one is not used for you until you agree: press Change token and confirm your token again."]
        : bad ? [bad[0], `${bad[1]} You can keep HYPE instead, pick another token, or take your shares back.`] : null;
      const now = state ? "" : nowOffer(p, sym), flow = nowFlow(p, v, t0, t1);
      return `<div class="ab-pos"><p class="small"><b>${p.keep && p.any ? "Keeps HYPE" : `Buys <bdi>${sym}</bdi>`}</b> ${state ? badge(state[0]) : flow?.n ? badge(`Buy now: step ${flow.n} of 3`) : badge("On", 1)}${p.any && !p.keep ? `<br><span class="ab-addr">Pasted by you: ${addrLink(p.target)}${t.copy ? ` · <b class="err">not the official ${esc(t.copy)}</b>` : ""}</span>` : ""}</p>
        <dl class="ab-kv"><div><dt>Parked</dt><dd>${val || "your shares"}</dd></div>
          <div><dt>Fees waiting</dt><dd>${w.length ? `about ${sum(w)}${wUsd != null ? ` <small>(${usdTxt(wUsd)})</small>` : ""}` : p.due ? "nothing yet" : "can't be read right now"}</dd></div>
          <div><dt>${p.keep && p.any ? "Received" : "Bought so far"}</dt><dd>${!p.got ? "can't be read right now" : p.got.size ? `${sum([...p.got])}${p.any && (here.length || old.length) ? "" : " <small>(sent to your wallet)</small>"}` : "nothing yet"}</dd></div></dl>
        ${state ? `<p class="small wait-line">${state[1]}</p>` : ""}
        ${flow ? flow.html : now ? `<p class="small wait-line">${now}</p>` : ""}
        ${here.map(([x, n]) => fetch(p, x, `<b>${sum([[x, n]])}</b> waits in your Auto-buy box. ${p.any || !a.bot ? "You can fetch it now." : "It is sent with the next claim, or fetch it now."}`) + (x === NATIVE ? asWrapped(p) : "")).join("")}
        ${old.map(([x, n]) => fetch(p, x, `Left over from the token you picked before: <b>${sum([[x, n]])}</b>`)).join("")}
        <div class="v7acts">${now ? `<button class="btn sm gold" data-abnow="${p.key}">Buy now</button>` : ""}${bad ? `<button class="btn sm" data-abkeep="${p.key}">Keep HYPE instead</button>` : ""}<button class="btn sm" data-abchange="${p.key}">Change token</button><button class="btn sm" data-abclose="${p.key}">Take shares back</button></div></div>`;
    };
    const left = (p) => [...p.box$.map((x) => [x, p.any ? "parked" : ""]), ...p.own$.map((x) => [x, ""])].map(([x, from]) => fetch(p, x[0], `Left over from an Auto-buy you ended: <b>${sum([x])}</b>`, from) + (x[0] === NATIVE && (from || !p.any) ? asWrapped(p, from) : "")).join("");
    return `<div class="v7row v7auto"><div><b>Pactolus Auto-buy</b> ${a.pos.length ? "" : badge("Off")}
        <p class="muted small">Your fees buy your token. Your deposit stays in the vault.${v.cl ? ` ${CAUTIOUS}` : ""}${a.pos.length && v.mine > 0n && !why ? " Shares in your wallet are not part of it yet." : ""}</p>
        ${a.pos.map(one).join("")}
        ${a.left.map(left).join("")}
        ${why && (!a.pos.length || v.mine > 0n) ? `<p class="small abWhy">${why}</p>` : ""}</div>
      ${a.pos.length && v.mine === 0n ? "" : `<div class="v7acts"><button class="btn sm ${why || v.mine === 0n ? "" : "gold"} abNew" ${why || v.mine === 0n ? "disabled" : ""}>${a.pos.length ? "Start another" : "Start"}</button></div>`}</div>`;
  }

  const autoClose = (p, me, st) => autoSend(A.close + enc.uint(p.id) + enc.addr(me), me, st, p.any ? GAS.anyClose : GAS.close, p.at);      // the same function in both contracts, as take()
  function autoBind(box, a, v, t0, t1, reload, st) {
    if (!a) return;
    const run = (fn) => async (e) => { const b = e.currentTarget; b.disabled = true; try { await fn(b); st(""); reload(); } catch (x) { st(autoErr(x)); b.disabled = false; } };
    const all = [...a.pos, ...a.left], on = (name, fn) => box.querySelectorAll(`[data-${name}]`).forEach((b) => b.addEventListener("click", run((y) => fn(all.find((p) => p.key === y.dataset[name]), W.address, y))));
    box.querySelector(".abNew")?.addEventListener("click", () => openAuto(a, v, t0, t1, null, reload));
    box.querySelectorAll("[data-abchange]").forEach((b) => b.addEventListener("click", () => openAuto(a, v, t0, t1, a.pos.find((p) => p.key === b.dataset.abchange), reload)));
    box.querySelectorAll("[data-abnow]").forEach((b) => b.addEventListener("click", () => openNow(a, v, t0, t1, a.pos.find((p) => p.key === b.dataset.abnow), reload)));
    on("abback", async (p, me) => {
      if (NOW.has(p.key)) throw Object.assign(new Error("A step of Buy now is still open in your wallet. Finish or cancel it there first."));
      await autoSend(A.setTarget + enc.uint(p.id) + enc.addr(p.span.back) + enc.uint(p.seen), me, st, GAS.setTarget, p.at); BN.set(p, me, null);
    });
    on("abclose", (p, me) => autoClose(p, me, st));
    on("abkeep", (p, me) => autoSend(N.keepHype + enc.uint(p.id), me, st, GAS.setTarget, p.at));
    on("abagree", (p, me) => autoSend(N.agree + enc.uint(p.id) + enc.uint(a.seen), me, st, GAS.setTarget, p.at));
    on("abtake", (p, me, y) => autoSend((y.dataset.from ? N.takeParked : A.take) + enc.uint(p.id) + enc.addr(y.dataset.token) + enc.addr(me), me, st, GAS.take, p.at));
  }

  // ---- Buy now: the owner buys with the waiting fees himself, in three steps. The rules are in js/buynow.js
  const BN = window.LP ? window.BUYNOW : null, NOW = new Set();      // NOW: positions with a wallet window open
  const feeTokens = (v) => [v.c0, v.c1].map(unwrap);
  /** the pools' prices, and what the bot goes by. tokens: with their routes as the contract gave them */
  async function nowPrices(raw) {
    const routes = Object.fromEntries(Object.entries(raw).map(([t, x]) => [t, BN.route(x)]).filter(([, x]) => x)), list = Object.keys(routes);
    const id = (k) => window.LP.poolId({ currency0: k.c0, currency1: k.c1, fee: k.fee, tickSpacing: k.tick, hooks: k.hooks });
    const [r, gasPrice] = await Promise.all([batchCall([{ to: HYPE_BAL(NATIVE).to, data: "0x0f28c97d" }, ...list.map((t) => ({ to: window.LP.STATE_VIEW, data: "0xc815641c" + id(routes[t].key).slice(2) }))]), rpc("eth_gasPrice", [])]);      // getCurrentBlockTimestamp, getSlot0(id)
    return { routes, pools: Object.fromEntries(list.map((t, i) => [t, r[i + 1] ? W256(r[i + 1], 0) : 0n])), now: r[0] ? Number(W256(r[0], 0)) : 0, gasPrice: BigInt(gasPrice) };
  }
  const dueList = (v, due) => due && feeTokens(v).map((t, i) => [t, due[i]]);
  const nowLogs = (set, id) => rpc("eth_getLogs", [{ address: set.autoBuy, topics: [[BN.T.opened, BN.T.target, BN.T.delivered], ["0x" + enc.uint(id)]], fromBlock: "0x13c9000", toBlock: "latest" }]);
  /** for the row: is the button of use (p.now), and is a position on HYPE that bought something else before (p.span, p.nowKind, p.nowStep)? */
  async function nowRead(a, v, list) {
    if (!BN || !list.length) return;
    const x = await nowPrices(a.raw);
    await Promise.all(list.map(async (p) => {
      if (p.target !== NATIVE) { p.now = BN.offer({ p: { ...p, due: dueList(v, p.due), box: p.box$ }, tokens: feeTokens(v), ...x, measured: !v.income, bot: a.bot }); return; }
      const s = BN.span(await nowLogs(a.set, p.id), p.id);
      if (!s) return;
      p.nowKind = BN.kind(p, W.address, s, x.now); p.span = s;
      if (p.nowKind === "flow") p.nowStep = BN.step({ s, rest: restOf(v, p.due, p.box$, x.pools), note: BN.get(p, W.address), now: x.now });
    }));
  }
  /** HYPE that is still to come: fees not claimed, and the vault's other token in the box. HYPE in the box would be there because the wallet refused it */
  const restOf = (v, due, box, pools) => (due ? BN.inHype([...dueList(v, due), ...box.filter(([t]) => t !== NATIVE && feeTokens(v).includes(t))], pools) : null);
  const gapTxt = (g) => `about ${Math.max(1, Math.round(Math.abs(g) * 100))}% ${g > 0 ? "above" : "below"}`;
  /** why the bot waits and what the button does, or "" */
  const nowOffer = (p, sym) => (p.now?.ok ? `The bot waits because ${sym} moved fast: its price is ${gapTxt(p.now.gap)} the slow price the bot goes by. <b>Buy now</b> pays today's market price, without the slow price protection, with three confirmations in your wallet.` : "");
  /** a "Buy now" on its way, or a position that buys HYPE since not long ago: { n: step, html } or null */
  function nowFlow(p, v, t0, t1) {
    if (!p.span || !p.nowKind) return null;
    const sym = esc(symOf(p.span.back, v, t0, t1).sym), back = `<button class="btn sm" data-abback="${p.key}">Switch back to ${sym}</button>`, line = (text, acts, n) => ({ n, html: `<p class="small wait-line">${text}</p><div class="v7acts">${acts}</div>` });
    if (p.nowKind === "hint") return line(`These fees bought ${sym} before. Now they come to your wallet as HYPE.`, back);
    const x = p.nowStep, got = `<b>${small(units(p.span.arrived, 18))} HYPE</b>`, go = `<button class="btn sm gold" data-abnow="${p.key}">Go on</button>`;
    return x.step === "back" ? line(`You bought ${sym}. One step is left: switch back, so that new fees buy ${sym} again. Until then they come to you as HYPE.`, back, 3)
      : x.step === "buy" ? line(`${got} of your fees arrived in your wallet. Buy ${sym} with it, or keep it and switch back.`, go + back, 2)
      : x.step === "unsure" ? line(`Your purchase was handed to your wallet. We don't see it on the network yet.`, go + back, 2)
      : line(x.late ? "The bot takes longer than usual to send your fees as HYPE. You can wait or switch back. Your fees are not lost." : "The bot is turning your fees into HYPE and sends it to your wallet. This usually takes a few minutes.", go + back, 1);
  }

  /** the window with the three steps. It reads the chain again and again, so it can be closed and opened at any point */
  function openNow(a, v, t0, t1, p, reload) {
    const me = W.address, set = a.set, tokenAddr = p.target === NATIVE ? p.span.back : p.target, t = symOf(tokenAddr, v, t0, t1), sym = esc(t.sym), hype = (x) => `${small(units(x, 18))} HYPE`;
    window.UI.show(`<h3>Buy now · ${sym}</h3><p class="sub">Your waiting fees buy ${sym} now, at today's market price.</p>
      <ol class="flow-steps" id="bnSteps"><li><b>Get your fees as HYPE</b></li><li><b>Buy ${sym} with that HYPE</b></li><li><b>Switch back to ${sym}</b></li></ol>
      <div id="bnBody" aria-live="polite"><p class="muted small">Reading…</p></div>
      <p class="err" id="bnSt"></p>
      <button class="btn gold full" type="button" id="bnGo" disabled>Reading…</button>
      <button class="btn full" type="button" id="bnBack" hidden>Switch back to ${sym}</button>`);
    const go = $("#bnGo"), alive = () => $("#bnGo") === go && go.closest("dialog")?.open !== false, st = (m) => { if (alive()) $("#bnSt").textContent = m; };
    let L = null, q = null, busy = false, done = false, timer = 0, gone = false;

    /** where things stand now, from the chain */
    async function look() {
      const names = Object.keys(a.raw), [pos, ...raw] = await batchCall([{ to: set.autoBuy, data: "0x99fbab88" + enc.uint(p.id) }, ...names.map((y) => ({ to: set.autoBuy, data: A.routes + enc.addr(y) }))]);
      const [x, logs, due, bal, box] = await Promise.all([nowPrices(Object.fromEntries(names.map((y, i) => [y, raw[i]]))), nowLogs(set, p.id), dueOf(v, set, p), rpc("eth_getBalance", [me, "latest"]), balances(p.parkedBox, [...new Set(feeTokens(v))].filter((y) => y !== NATIVE))]);
      if (!pos || !x.now) throw new Error("busy");
      const target = dec.addr(pos, 4), s = target === NATIVE ? BN.span(logs, p.id) : null, l = { ...x, target, open: W256(pos, 2) === 1n, s, balance: BigInt(bal), rest: restOf(v, due, box, x.pools) };
      if (target !== NATIVE) return { ...l, step: "start" };
      if (!s) return { ...l, step: "wait" };                                   // the change is there, its event not yet
      BN.kind(p, me, s, x.now);                                                // a change that was begun here gets its start
      const note = BN.get(p, me) || {}, y = BN.step({ s, rest: l.rest, note, now: x.now });
      if (note.asked && !note.bought && note.start === s.start) {      // what became of the purchase?
        const hash = await bought(note.asked).catch(() => undefined);
        if (hash) { BN.set(p, me, { start: s.start, bought: { hash } }); return { ...l, step: "back" }; }
        if (hash === undefined) return { ...l, step: "unsure" };       // could not be read: no second purchase on a guess
      }
      return { ...l, ...y };
    }
    /** the hash of the purchase, null when there is none */
    async function bought(asked) {
      const logs = await rpc("eth_getLogs", [{ address: tokenAddr, topics: [BN.T.transfer, null, "0x" + enc.addr(me)], fromBlock: "0x" + Number(asked.block).toString(16), toBlock: "latest" }]);
      const txs = await Promise.all([...new Set(logs.map((l) => l.transactionHash))].map((h) => rpc("eth_getTransactionByHash", [h])));
      if (txs.some((y) => !y)) throw new Error("not read");
      return BN.landed(txs, asked, me);
    }
    /** a quote, and how much worse it is than for a very small amount */
    async function price(amount) {
      if (amount <= 0n) return null;
      const [x, y] = await Promise.all([window.SWAPR.quote(NATIVE, tokenAddr, amount), window.SWAPR.quote(NATIVE, tokenAddr, amount / 50n)]);
      return x.net > 0n ? { ...x, impact: y.net > 0n ? Math.max(0, 1 - Number(x.net) / (Number(y.net) * 50)) : null, at: Date.now() } : { none: true, amountIn: amount };
    }
    const kv = (rows) => `<dl class="ab-kv">${rows.map(([k, y]) => `<div><dt>${k}</dt><dd>${y}</dd></div>`).join("")}</dl>`, num = (x) => `${small(units(x, t.dec))} ${sym}`;
    const quoteRows = (x) => [["You get", `about ${num(x.net)} <small>(after fees and tax)</small>`], ["At least", `${num(x.min)} <small>(1% slippage max)</small>`], ["Price impact", x.impact == null ? "can't be worked out" : x.impact < 0.001 ? "under 0.1%" : `${(x.impact * 100).toFixed(1)}%`]];
    const impactNote = (x) => (x.impact > 0.03 ? `<p class="warn-line">This amount moves the price by ${(x.impact * 100).toFixed(1)}%. You get that much less.</p>` : "");
    const pay = () => BN.spend(L.s.arrived, L.balance, L.gasPrice);

    function draw() {
      if (!alive() || busy) return;
      const n = done ? 3 : { start: 0, wait: 0, buy: 1, unsure: 1, back: 2 }[L.step], body = $("#bnBody"), back = $("#bnBack"), main = (text, off) => { go.textContent = text; go.disabled = !!off; };
      document.querySelectorAll("#bnSteps li").forEach((li, i) => { li.className = i < n ? "done" : i === n ? "now" : ""; });
      back.hidden = done || L.target !== NATIVE || L.step === "back"; back.disabled = false;
      back.textContent = L.step === "buy" ? "Keep the HYPE and switch back" : `Switch back to ${t.sym}`;
      if (done) return main("Done");
      if (!L.open) { body.innerHTML = `<p class="wait-line">You ended this Auto-buy. Your shares and everything in it are in your wallet.</p>`; back.hidden = true; return main("Done", (done = true, false)); }
      if (L.step === "start") {
        const x = L.offer;
        if (!x?.ok) { body.innerHTML = `<p class="wait-line">Buy now is of no use at the moment. The bot can buy again by itself, or your fees can't be turned into HYPE right now.</p>`; return main("Buy now", true); }
        body.innerHTML = `${kv([["Fees waiting", `worth about ${hype(BigInt(Math.floor(x.worth)))}`], ...(q?.net ? quoteRows(q).filter(([k]) => k !== "At least") : [])])}${q?.net ? impactNote(q) : q?.none ? `<p class="warn-line">No pool can fill this amount right now.</p>` : ""}
          <ul class="note small xnotes"><li>The price of ${sym} is ${gapTxt(x.gap)} the slow price the bot goes by. The bot waits, so that nobody pays for a short jump in price. Buy now has no such protection: you pay today's price.</li>
            <li>You confirm three times in your wallet. After the first one the bot turns your fees into HYPE and sends it to you, usually within a few minutes.</li>
            <li>You see the price once more before you buy. It can change until then.</li>
            <li>You can stop at any step and switch back here. HYPE that has arrived stays in your wallet.</li></ul>`;
        return main("Start step 1", !q?.net);
      }
      if (L.step === "wait") {
        const got = L.s?.arrived ? `<b>${hype(L.s.arrived)}</b> has arrived, the rest is on its way. ` : "";
        body.innerHTML = `<p class="wait-line">${got}${L.late ? `The bot takes longer than usual${L.s?.arrived ? "" : ": nothing has arrived yet"}. You can wait or switch back. Your fees are not lost: what has not come to your wallet waits for the bot as before.` : "The bot is turning your fees into HYPE and sends it to your wallet. This usually takes a few minutes. You can close this window and come back."}</p>`;
        return main("Waiting for the HYPE…", true);
      }
      if (L.step === "unsure") {
        body.innerHTML = `<p class="wait-line">Your purchase was handed to your wallet, but we don't see it on the network yet. Look in your wallet: confirm it or cancel it there. If nothing shows up here within ${Math.max(1, Math.ceil((L.left || 60) / 60))} minutes, you can try again.</p>`;
        return main("Looking for your purchase…", true);
      }
      if (L.step === "buy") {
        const x = pay(), ok = q?.net && q.amountIn === x.amount;
        body.innerHTML = `<p class="wait-line"><b>${hype(L.s.arrived)}</b> of your fees arrived in your wallet. It is yours, also if you stop here.</p>
          ${x.amount <= 0n ? `<p class="warn-line">There is not enough HYPE left in your wallet for this purchase and the network fees.</p>` : `${kv([["You pay", `${hype(x.amount)}${x.less ? ` <small>(${hype(x.keep)} stays for network fees)</small>` : ""}`], ...(ok ? quoteRows(q) : [])])}${ok ? impactNote(q) : q?.none ? `<p class="warn-line">No pool can fill this amount right now.</p>` : ""}`}`;
        return main(ok ? `Buy ${t.sym}` : x.amount <= 0n || q?.none ? `Buy ${t.sym}` : "Getting the price…", !ok);
      }
      const h = BN.get(p, me)?.bought?.hash;
      body.innerHTML = `<p class="wait-line">You bought ${sym}${h ? ` (${window.UI.txLink(h)})` : ""}. Now switch back, so that new fees buy ${sym} again. Until then they come to you as HYPE.</p>`;
      main(`Switch back to ${t.sym}`);
    }
    async function refresh() {
      clearTimeout(timer);
      if (!alive()) return void (gone = true);
      if (!busy && !done) try {
        if (W.address !== me) { st("Your wallet changed to another account. Close this window and open it again."); go.disabled = $("#bnBack").disabled = true; return; }
        const was = L?.step, x = await look();
        if (busy || done || !alive()) return again();
        if (x.step === "start") {
          const [f] = await Promise.all([dueOf(v, set, p)]), box = await balances(p.parkedBox, [...new Set([NATIVE, ...feeTokens(v)])]);
          x.offer = BN.offer({ p: { ...p, target: x.target, due: dueList(v, f), box }, tokens: feeTokens(v), ...x, measured: !v.income, bot: a.bot });
        }
        L = x; draw(); if (was && was !== L.step) reload();
        const want = L.step === "start" ? (L.offer.ok ? BigInt(Math.floor(L.offer.worth)) : 0n) : L.step === "buy" ? pay().amount : 0n;
        if (want > 0n && (!q || q.amountIn !== want || Date.now() - q.at > 20_000)) { const y = await price(want); if (!busy && !done && alive()) { q = y; draw(); } }
      } catch { if (!busy && !L) st("The network is busy. Trying again…"); }
      again();
    }
    const again = () => { clearTimeout(timer); if (!gone && !done) timer = setTimeout(refresh, 6_000); };

    /** one step at a time, whatever window it was started from */
    async function run(fn) {
      if (busy || NOW.has(p.key)) return st("A step is still open in your wallet. Finish or cancel it there first.");
      busy = true; NOW.add(p.key); go.disabled = $("#bnBack").disabled = true;
      let bad = "";
      try { await fn(); } catch (e) { bad = e.say || autoErr(e); } finally { busy = false; NOW.delete(p.key); }
      if (!done) st(bad || ""); if (L && alive()) draw();
      reload(); refresh();
    }
    const target = (to) => autoSend(A.setTarget + enc.uint(p.id) + enc.addr(to) + enc.uint(p.seen), me, st, GAS.setTarget, p.at);      // p.seen: no newer swap setup is agreed to on the way
    const no = (e) => /rejected|denied|4001/i.test(String(e?.message || e));
    async function first() {
      if (!BN.set(p, me, { begun: Math.floor(Date.now() / 1000) })) throw Object.assign(new Error(), { say: "Your browser does not keep data for this page, so Buy now could not make sure that you buy only once. Nothing was sent." });
      try { await target(NATIVE); } catch (e) { if (no(e) || !/timed out/i.test(String(e?.message))) BN.set(p, me, null); throw e; }
      q = null;
    }
    async function second() {
      const note = BN.get(p, me), seen = q, x = pay();
      if (!L.s || note?.start !== L.s.start) throw Object.assign(new Error(), { say: "Your browser does not keep data for this page, so we could not make sure that you buy only once. Switch back, and use the Swap page for this HYPE if you like." });
      if (note.bought || note.asked && (await look()).step !== "buy") return;      // another window was quicker
      if (!seen?.net || seen.amountIn !== x.amount || x.amount > L.s.arrived) throw Object.assign(new Error(), { say: "Wait for the price and try again." });
      const block = Number(await rpc("eth_blockNumber", []));
      let asked = false;
      try {
        const r = await window.SWAPR.trade(seen, { me, say: st, sym: "HYPE", button: `Buy ${t.sym}`, before: () => {
          asked = true;
          if (!BN.set(p, me, { start: L.s.start, asked: { at: Math.max(L.now, Math.floor(Date.now() / 1000)), block, amount: String(seen.amountIn) } })) throw new Error("Nothing was sent: this browser does not keep data for this page.");
        } });
        if (r.again) { q = r.again.net > 0n ? { ...(await price(x.amount)) } : { none: true, amountIn: x.amount }; throw Object.assign(new Error(), { say: r.why }); }
        BN.set(p, me, { start: L.s.start, bought: { hash: r.hash } });
      } catch (e) {
        if (asked && (no(e) || /reverted|Nothing was sent/i.test(String(e?.message)))) BN.set(p, me, { start: L.s.start });      // it is certain that nothing was bought
        throw e.say ? e : Object.assign(e, { say: `${window.SWAPR.reason(e)} ${/timed out/i.test(String(e?.message)) ? "" : `Your ${hype(L.s.arrived)} is in your wallet.`}` });
      }
      L.step = "back"; busy = false; draw(); busy = true; go.disabled = true;
      await third();
    }
    async function third() {
      const s = L.s, x = BN.get(p, me), was = x?.bought;
      await target(s?.back || tokenAddr);
      BN.set(p, me, null); done = true;
      if (alive()) {
        $("#bnBody").innerHTML = `<p class="wait-line">Your fees buy ${sym} again. ${was ? `Your ${sym} is in your wallet.` : x?.asked ? `If your purchase still goes through, the ${sym} comes to your wallet. If not, your HYPE stays there.` : s?.arrived ? `${hype(s.arrived)} is in your wallet and stays there.` : "They wait for the bot as before."}</p>`;
        st("");
      }
    }
    go.addEventListener("click", () => (done ? window.UI.close() : run({ start: first, buy: second, back: third }[L?.step] || (async () => {}))));
    $("#bnBack").addEventListener("click", () => run(third));
    refresh();
  }

  /** what we found out about a pasted token */
  function tokenCard(f) {
    const t = f.token, x = f.test, sym = `<bdi>${esc(t.sym)}</bdi>`, fee = f.key.fee & 0x800000 ? "a fee that can change" : `${+(f.key.fee / 1e4).toFixed(2)}% fee`, line = (k, y) => `<div><dt>${k}</dt><dd>${y}</dd></div>`;
    const costs = (bps) => `works, costs ${pc(bps)} in fees and tax`;
    const notes = [x.buys && !x.sells && "It can be bought but not sold.",
      x.sells && Math.max(x.buyBps, x.sellBps) >= 1000 && "The fees and taxes of this token are very high.",
      f.hook && !f.hook.name && `Its pool runs extra code that we don't know (${addrLink(f.hook.addr)}). That code can raise the fees or stop trading.`].filter(Boolean);
    return `<div class="ab-tok"><p><b>${sym}</b> ${t.name ? `<bdi>${esc(t.name)}</bdi>` : ""} ${addrLink(t.addr)}</p>
      ${t.copy ? `<p class="warn-line">This is <b>not the official ${esc(t.copy)}</b>. It only uses the same name.</p>` : ""}
      <dl class="ab-kv">${line("Pool", `<a href="https://dexscreener.com/elysium/${esc(f.key.id)}" target="_blank" rel="noopener">HYPE / ${sym}</a> on Uniswap v4, ${fee}${f.hook?.name ? `, by ${esc(f.hook.name)}` : ""}${f.pools > 1 ? ` <small>(${f.pools} pools found, the best of the ${f.tested} we tested)</small>` : ""}`)}
        ${line("Price now", `${hypeTxt(TRY_HYPE)} bought ${small(units(f.test.got, t.dec))} ${sym} in our test`)}
        ${line("Pool size", `${hypeTxt(f.depth)} move its price by 2%`)}
        ${line("Test buy", x.buys ? costs(x.buyBps) : "failed")}${x.buys ? line("Test sale", x.sells ? costs(x.sellBps) : "failed") : ""}</dl>
      ${notes.map((n) => `<p class="warn-line">${n}</p>`).join("")}
      ${x.sells ? `<p class="muted small">This only says that a trial buy and a trial sale worked just now. The token can change at any time.</p>` : ""}</div>`;
  }

  /** start (p = null), or change the token of position p */
  function openAuto(a, v, t0, t1, p, reload) {
    if (!p && (PAUSED || autoWhy(a, v, t0, t1))) return;
    const name = `${window.VLIST.inUsdc(v) ? `${esc(t1.sym)} / ${esc(t0.sym)}` : `${esc(t0.sym)} / ${esc(t1.sym)}`}${wide(v)}`, pasted = !!p?.any;
    const off = (t) => autoRoute(a, v, t.addr, a.seen).gone.length > 0 || (pasted && PAUSED && t.addr !== NATIVE), agree = p && routeOf(a, v, p).newer;
    const set = a.set, PASTE = ANY && set.any;
    const anyOff = !a.any || (p && !pasted && PAUSED);
    const now = pasted && p.keep ? TARGETS[0] : !pasted && p && TARGETS.find((t) => t.addr === p.target);
    const first = pasted && !p.keep && !anyOff ? "any" : (now && !off(now) ? now : TARGETS.find((t) => !off(t)))?.addr;
    const news = autoNews(a, v, p ? p.seen : a.agreed, t0, t1);
    const worth = v.supply ? usdTxt(inUsd([[v.c0, v.total0 * v.mine / v.supply, t0], [v.c1, v.total1 * v.mine / v.supply, t1]])) : "";
    const pick = (value, title, note, no) => `<label><input type="radio" name="abt" value="${value}" ${value === first ? "checked" : ""} ${no ? "disabled" : ""}><span><b>${title}</b><small>${no ? "not available right now" : note}</small></span></label>`;
    window.UI.show(`<h3>${p ? "Change token" : "Auto-buy"} · ${name}</h3>
      <p class="sub">${p ? "From now on your fees buy the token you pick here. Fees that wait to be swapped buy it, too." : "Your fees buy your token. Your deposit stays in the vault."}</p>
      <fieldset class="ab-pick ${PASTE ? "four" : ""}"><legend>Buy this token</legend>${TARGETS.map((t) => pick(t.addr, t.sym, t.note, off(t))).join("")}${PASTE ? pick("any", "Any token", "paste its address", anyOff) : ""}</fieldset>
      ${PASTE ? `<div id="abAny" hidden><label class="ab-paste">Contract address of the token<input type="text" id="abAddr" placeholder="0x…" autocomplete="off" autocapitalize="off" spellcheck="false" maxlength="300"></label><div id="abTok" aria-live="polite"></div>
        <p class="wait-line" id="abOwn" hidden>We don't check or recommend pasted tokens. If this one goes bad, you can lose the fees meant for it, not your deposit.</p></div>` : ""}
      ${news ? `<p class="wait-line" id="abNews">${news}</p>` : ""}
      <p class="wait-line" id="abMove" hidden></p>
      ${p ? `<p class="note small" id="abTax">PCTLS has a 3% tax, taken from every buy.</p>` : `<p class="note"><b>Goes in:</b> all your shares in this wallet${worth ? `, worth about ${worth}` : ""}.${v.orders.length ? " Shares in a stop-loss order stay there." : ""}</p>
      <ul class="note small xnotes"><li>Your deposit still moves with the market. It can lose value.</li>
        <li>Fees of parked shares no longer compound. They buy your token instead and it goes straight to your wallet.</li>${v.cl ? `
        <li>${CAUTIOUS}</li>` : ""}
        <li id="abTax">PCTLS has a 3% tax, taken from every buy.</li>
        <li>A bot buys once enough fees have come together. Small positions buy rarely, and the first buy can take a long time.</li>
        <li>While parked, these shares cannot be in a stop-loss order.</li>
        <li>You can take all shares back at any time.</li>
        <li>Not audited yet. This is not a promise of returns.</li></ul>
      <p class="wait-line" id="abInc" hidden>Pactolus Income is on for this wallet. What it has earned so far stays yours, but it can only be paid out while you hold shares in your wallet. Press Pay out now first if you want it before you start.</p>`}
      <ol class="flow-steps" id="abSteps" hidden></ol>
      <p class="err" id="abSt"></p>
      <button class="btn gold full" type="button" id="abGo"></button>`);
    const dlg = $("#abGo"), alive = () => $("#abGo") === dlg;      // another window may have taken its place meanwhile
    const going = () => { if (!alive() || dlg.closest("dialog")?.open === false) throw new Error("Stopped, because the window was closed."); };      // between two steps: closing the window ends it there
    const st = (m) => { if (alive()) $("#abSt").textContent = m; };
    const radio = () => document.querySelector("input[name=abt]:checked")?.value;
    let found = null, asked = 0, moved = false, working = false, done = false;
    // which transactions it takes: one within a contract; from one to the other the shares have to come back and be parked again
    const how = () => { const to = radio(); return !p ? "start" : pasted ? (to === "any" ? "choose" : to === NATIVE ? "keep" : "move") : to === "any" ? "move" : "target"; };
    const steps = (n) => document.querySelectorAll("#abSteps li").forEach((li, i) => { li.className = i < n ? "done" : i === n ? "now" : ""; });
    function draw() {
      if (!alive() || working || done) return;
      const to = radio(), kind = how(), ol = $("#abSteps"), sym = to === "any" ? found?.token.sym || "your token" : TARGETS.find((t) => t.addr === to)?.sym || "";
      const list = kind === "start" ? ["Approve your shares", "Start Auto-buy"] : kind === "move" ? ["Take your shares back", "Approve them again", `Start with <bdi>${esc(sym)}</bdi>`] : [];
      ol.hidden = !list.length; ol.innerHTML = list.map((x) => `<li><b>${x}</b></li>`).join(""); if (moved) steps(1);
      if (PASTE) { $("#abAny").hidden = to !== "any"; $("#abOwn").hidden = !found; }
      $("#abMove").hidden = kind !== "move";
      $("#abMove").innerHTML = moved ? "Your shares are back in your wallet. Go on with step 2, or close this window and leave them there."
        : `This change takes three steps in your wallet, because pasted tokens are kept apart from the others. Your shares come back to you first, with the fees that wait. Then you park them again. If you stop in between, they simply stay in your wallet.`;
      if ($("#abTax")) $("#abTax").hidden = to !== low(PCTLS);
      dlg.disabled = to === "any" && !found;
      dlg.textContent = moved ? "Go on" : kind === "start" ? "Approve and start" : kind === "move" ? "Start the three steps" : kind === "keep" ? "Keep HYPE" : "Change token";
    }
    async function check(quiet) {
      const text = $("#abAddr").value.trim(), n = ++asked, out = $("#abTok"), addr = ANY.parse(text);
      found = null; draw(); st("");
      if (!text) { out.innerHTML = ""; return; }
      if (!addr) { out.innerHTML = `<p class="err small">This is not a contract address. It starts with 0x and has 42 characters.</p>`; return; }
      const quick = TARGETS.find((t) => t.addr === addr);
      if (quick) {
        if (off(quick)) { out.innerHTML = `<p class="err small">${quick.sym} is not available right now.</p>`; return; }
        document.querySelector(`input[name=abt][value="${quick.addr}"]`).checked = true; $("#abAddr").value = ""; out.innerHTML = ""; draw(); st(`That is ${quick.sym}, one of the quick picks, so it is picked above.`); return;
      }
      if (!quiet) out.innerHTML = `<p class="muted small">Looking at the token and testing a buy and a sale…</p>`;
      let f = null, no = "";
      try { f = await ANY.look(addr, W.address, set.any); } catch (e) { no = e.stop ? e.message : "The network is busy. Try again in a moment."; f = e.found; }
      if (n !== asked || !alive()) return;
      out.innerHTML = `${f ? tokenCard(f) : ""}${no ? `<p class="err small">${esc(no)}</p>` : ""}`;
      if (!no) found = f;
      draw();
    }
    document.querySelectorAll("input[name=abt]").forEach((x) => x.addEventListener("change", () => { st(""); draw(); if (x.value === "any") $("#abAddr").focus(); }));
    let typing; $("#abAddr")?.addEventListener("input", () => { clearTimeout(typing); found = null; asked++; draw(); typing = setTimeout(check, 350); });
    draw();
    if (!p) batchCall([{ to: v.addr, data: S.incomeMode + enc.addr(W.address) }]).then(([r]) => { const el = $("#abInc"); if (el && r && dec.bool(r)) el.hidden = false; }).catch(() => {});

    /** can `shares` be parked for this now? Asked before the first signature: the contracts themselves would let you start while the bot is off,
     *  and shares that were taken back for a change must not turn out to be too few */
    async function ready(shares, freed, any, me) {
      const [k, ok, min, cap, sum, worth, count, on] = await batchCall([[A.keeper], [A.accepted, enc.addr(v.addr)], [A.minValue], [A.cap], [A.parkedValue], [A.valueOf, enc.addr(v.addr) + enc.uint(shares)], [A.routeCount]].map(([s, x = ""]) => ({ to: set.autoBuy, data: s + x })).concat(any ? [{ to: set.any, data: N.on }] : []));
      const no = autoWhy({ ...a, moving: !!p, busy: [k, ok, min, cap, sum, count].some((x) => !x), bot: !!k && dec.addr(k) !== NATIVE, ok: !!ok && dec.bool(ok), min: dec.uint(min || "0x0"), room: dec.uint(cap || "0x0") - dec.uint(sum || "0x0") + freed, value: worth ? dec.uint(worth) : null }, { ...v, mine: shares }, t0, t1);
      if (no) throw new Error(no);
      if (any && !(on && dec.bool(on))) throw new Error("Pasted tokens are switched off at the moment.");
      if (Number(dec.uint(count)) !== a.seen) throw new Error("The swap setup was changed just now. Reload the page and look again.");
      await rpc("eth_call", [{ from: me, to: v.addr, data: A.compound }, "latest"]);      // the contract starts with this: does the vault answer now?
    }
    dlg.addEventListener("click", async () => {
      if (done) return window.UI.close();
      const me = W.address, to = radio(), kind = how(), any = to === "any", t = any ? found?.token : TARGETS.find((x) => x.addr === to);
      try {
        if (!t) throw new Error("Pick a token.");
        if (kind === "target" && to === p.target && !agree) throw new Error(`Your fees already buy ${t.sym}.`);
        if (kind === "keep" && p.keep) throw new Error("Your fees already come to you as HYPE.");
        working = true; dlg.disabled = true; document.querySelectorAll("input[name=abt], #abAddr").forEach((x) => { x.disabled = true; });
        if (any && Date.now() - found.at > 60_000) {      // the test was a while ago: once more, so that nothing is signed on old news
          st("Testing the token once more…");
          const was = found; found = null;
          const f = await ANY.look(was.token.addr, me, set.any);
          if (f.key.id !== was.key.id || f.cost > was.cost + 100) { working = false; found = f; $("#abTok").innerHTML = tokenCard(f); throw new Error("Something about this token changed just now. Look at it again."); }
          found = { ...was, at: Date.now() };
        }
        const poolArgs = any ? ANY.keyWords(found.key) + enc.uint(found.cost) : "";
        if (kind === "target") await autoSend(A.setTarget + enc.uint(p.id) + enc.addr(to) + enc.uint(a.seen), me, st, GAS.setTarget, p.at);
        else if (kind === "keep") await autoSend(N.keepHype + enc.uint(p.id), me, st, GAS.setTarget, p.at);
        else if (kind === "choose") {
          if (p.pool === found.key.id && Math.abs(p.cost - found.cost) < 100) throw new Error(`Your fees already buy ${t.sym}.`);
          await autoSend(N.choose + enc.uint(p.id) + poolArgs, me, st, GAS.setTarget, p.at);
        } else {
          let shares = v.mine, n = kind === "move" ? 1 : 0;
          st("Checking…");
          if (kind === "move") {
            const bal = async (who) => dec.uint((await batchCall([{ to: v.addr, data: S.balanceOf + enc.addr(who) }]))[0] || "0x0");
            if (!moved) {
              shares = await bal(p.parkedBox);
              await ready(shares, p.value, any, me);
              p.shares = shares; steps(0);
              await autoClose(p, me, st);
              moved = true; reload();
            } else await ready(p.shares, 0n, any, me);
            const has = await bal(me); shares = has < p.shares ? has : p.shares;
          } else { shares = await held(v, me); await ready(shares, 0n, any, me); }
          going();
          const spender = any ? set.any : set.autoBuy;
          steps(n); await allow(v.addr, spender, shares, st, me);
          going(); steps(n + 1);
          await (any ? autoSend(N.open + enc.addr(v.addr) + enc.uint(shares) + poolArgs + enc.uint(a.seen), me, st, GAS.anyOpen, spender)
            : autoSend(A.open + enc.addr(v.addr) + enc.uint(shares) + enc.addr(to) + enc.uint(a.seen), me, st, GAS.open, spender));
          steps(n + 2);
        }
        if (kind === "target") BN?.set(p, me, to === NATIVE ? { chosen: 1 } : null);      // HYPE for good: not a "Buy now" that was left half-way
        done = true; if (alive()) { $("#abSt").innerHTML = `<span class="ok">${kind === "start" ? "Started" : "Changed"}. ${kind === "keep" ? "Your fees now come to you as HYPE." : `Your fees now buy <bdi>${esc(t.sym)}</bdi>.`}</span>`; $("#abMove").hidden = true; dlg.textContent = "Done"; }
        reload();
      } catch (e) {
        working = false;
        if (alive()) { document.querySelectorAll("input[name=abt], #abAddr").forEach((x) => { x.disabled = moved || (x.name === "abt" && (x.value === "any" ? anyOff : off(TARGETS.find((y) => y.addr === x.value)))); }); draw(); st((e.stop ? e.message : autoErr(e)) + (moved ? " Your shares are safe in your wallet." : "")); }
      } finally { if (done && alive()) dlg.disabled = false; }
    });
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
    const fee = v.rules ? v.rules.fee : v.fee & 0x800000 ? 1 : v.fee / 1e4, upTo = v.rules ? v.rules.upTo : v.fee & 0x800000;      // the pool's swap fee in %, part of the cost limit
    const cost0 = Math.min(10, Math.max(1, Math.ceil((fee + 0.7) * 10) / 10));
    window.UI.show(`<h3>Stop-Loss / Take-Profit · ${usdc ? `${esc(t1.sym)} / ${esc(t0.sym)}` : `${esc(t0.sym)} / ${esc(t1.sym)}`}${wide(v)}</h3>
      <p class="sub">Price now: <b>${fmt(now)}</b> ${esc(per[0].sym)} per ${esc(per[1].sym)}. Set one line or both. When the price has stayed past a line for your waiting time, your shares are withdrawn and sold into the token you pick.</p>
      <label class="field"><span>Stop-loss: sell if the price falls to</span><input id="xlo" inputmode="decimal" placeholder="e.g. ${fmt(now * 0.85)}"></label>
      <label class="field"><span>Take-profit: sell if the price rises to</span><input id="xhi" inputmode="decimal" placeholder="e.g. ${fmt(now * 1.3)}"></label>
      <label class="field"><span>Sell into</span><select id="xto"><option value="0" ${stable === 0 ? "selected" : ""}>${esc(t0.sym)}</option><option value="1" ${stable === 1 ? "selected" : ""}>${esc(t1.sym)}</option></select></label>
      <label class="field"><span>Share of your position (%)</span><input id="xpc" inputmode="decimal" value="100"></label>
      <label class="field"><span>Waiting time past the line</span><select id="xde"><option value="300">5 minutes</option><option value="900" selected>15 minutes</option><option value="3600">1 hour</option><option value="21600">6 hours</option><option value="86400">24 hours</option></select></label>
      <label class="field"><span>Most the sale may cost, pool fee of ${upTo ? "up to about " : ""}${fmt(fee)}% included (%)</span><input id="xsl" inputmode="decimal" value="${cost0}"></label>
      <details class="calc" ${v.next ? "open" : ""}><summary>Least you want to receive (optional)</summary>
        <p class="note small">If the sale would pay less than this, it does not happen and the order keeps waiting. Leave empty for no limit.${v.next ? " The suggestion is what your position should be worth at your line, less your cost limit and 5%." : ""}</p>
        <label class="field${v.next ? " least" : ""}"><span>From the stop-loss, in <span class="xsym"></span> <button type="button" data-least="xml" hidden></button></span><input id="xml" inputmode="decimal" placeholder="no limit"></label>
        <label class="field${v.next ? " least" : ""}"><span>From the take-profit, in <span class="xsym"></span> <button type="button" data-least="xmh" hidden></button></span><input id="xmh" inputmode="decimal" placeholder="no limit"></label></details>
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
    /** on the new contracts: a least payout to pick with one tap. The worth now, taken down with the line as if all of it were in the token that
     *  falls, which is the worst a range can do. So it does not stand in the way of a normal sale */
    function suggest() {
      const num = (id) => { const x = parseFloat($(id).value); return x > 0 ? x : 0; }, to = +$("#xto").value, p = human(v.sqrtP, t0, t1), part = Math.min(100, num("#xpc")) / 100, cost = num("#xsl") / 100;
      const [a, b] = [[v.total0, t0], [v.total1, t1]].map(([x, t]) => (v.supply ? units(x * v.mine / v.supply, t.dec) * part : 0)), worth = to ? a * p + b : a + b / p;
      for (const [id, line] of [["xml", num("#xlo")], ["xmh", num("#xhi")]]) {
        const el = document.querySelector(`[data-least="${id}"]`), at = usdc ? 1 / line : line, least = line ? worth * Math.min(1, to ? at / p : p / at) * (1 - cost) * 0.95 : 0;
        el.hidden = !(least > 0); el.value = least > 0 ? (window.PM ? window.PM.plain(least, 3) : String(+least.toPrecision(3))) : ""; el.textContent = `Use ${el.value}`;
      }
    }
    if (v.next) {
      ["#xlo", "#xhi", "#xto", "#xpc", "#xsl"].forEach((id) => $(id).addEventListener("input", suggest));
      document.querySelectorAll("[data-least]").forEach((b) => b.addEventListener("click", () => { $("#" + b.dataset.least).value = b.value; }));
    }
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
        if (!(Math.round(cost * 100) > fee * 100)) throw new Error(`The cost limit must be above the pool's own fee of ${fmt(fee)}%, or the order could never sell.`);
        if (cost > 10) throw new Error("The cost limit can be 10% at most.");
        const mine = await held(v, W.address), shares = p === 100 ? mine : mine * BigInt(Math.round(p * 100)) / 10000n;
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
        const shares = await held(v, W.address) * BigInt(Math.round(p * 100)) / 10000n;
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
  const T_QUEUED = "0xe114f078c24460cb738328235dcc6af2caa745463f20e476f5dad162812d0a29";   // RewardQueued(token, from, amount)
  /** What stakers have earned since the start, claimed or not: everything that came in, less what still waits or streams. rewards: { token: answer of rewards(token) } */
  function earnedSoFar(logs, rewards, now) {
    return Object.entries(rewards).map(([token, r]) => {
      let sum = logs.reduce((a, l) => (BigInt(l.topics[1]) === BigInt(token) ? a + BigInt(l.data) : a), 0n);
      const end = W256(r, 0), last = W256(r, 1), from = now > last ? now : last;
      sum -= W256(r, 4) + (end > from ? (end - from) * W256(r, 2) / 10n ** 18n : 0n);
      return sum > 0n ? sum : 0n;
    });
  }
  async function stakersTotal(r) {
    const el = $("#stAll"); if (!el) return;
    try {
      const logs = await rpc("eth_getLogs", [{ address: C.staking, topics: [T_QUEUED], fromBlock: "0x18a0000", toBlock: "latest" }]);
      const [h, u] = earnedSoFar(logs, r, BigInt(Math.floor(Date.now() / 1000)));
      el.innerHTML = `${fmt(units(h, 18))} <span>HYPE</span><br>${fmt(units(u, 6))} <span>USDC</span>`;
    } catch { el.textContent = "—"; }
  }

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
        <div><dt>Total to stakers</dt><dd id="stAll">…</dd><small>since the start, claimed or not</small></div>
        <div><dt>Being paid now</dt><dd>${fmt(wH)} <span>HYPE</span><br>${fmt(wU)} <span>USDC</span></dd><small>per week, to all stakers</small></div>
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
    stakersTotal({ [NATIVE]: r[1], [USDC]: r[2] });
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
    window.UI.show(`<h3>${window.VLIST?.inUsdc(v) ? `${esc(t1.sym)} / ${esc(t0.sym)}` : `${esc(t0.sym)} / ${esc(t1.sym)}`}${wide(v)} · ${v.cl ? "Stop-Loss / Take-Profit" : window.VLIST.autoOk(v) ? "Income, Auto-buy &amp; Stop-Loss" : "Stop-Loss & Income"}</h3>
      <div class="v7tools" id="v7tools"><p class="muted small">Reading…</p></div>`);
    mount(v, t0, t1, reload).catch(() => { $("#v7tools").innerHTML = `<p class="muted">The Elysium RPC is busy; try again in a moment.</p>`; });
  }

  window.V7 = { tools, mount, stake, open, cached, earnedSoFar };
})();
