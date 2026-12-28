// "Buy now" of Auto-buy, without the page: when it is offered, and at which of its three steps somebody is. window.BUYNOW, used by v7.js.
//   1. The position buys HYPE for a while (setTarget). The bot turns the fees into HYPE and the contract sends it to the owner.
//   2. The owner buys the token with that HYPE, on the market, in a swap of his own.
//   3. The position buys the token again (setTarget).
// Where somebody stands is read from the contract's events, so a reload or another browser loses nothing. Only two things are kept
// in the browser: that the change to HYPE belongs to this, and the purchase of step 2.
// Tests: node --test tests/site/buynow.test.mjs
(() => {
  const NATIVE = "0x0000000000000000000000000000000000000000", low = (a) => String(a || "").toLowerCase();
  // The bot's own rules (RULE and GAS in its autobuyrules.js) and those of the contract
  const RULE = { minRound: 0.03e18, minFees: 0.005e18, costPct: 5, agree: 2, maxRefAge: 7_200, near: 0.95 };
  const GAS = { pokes: 210_000, claim: 530_000, measured: 540_000, hop: 430_000 };
  const LATE = 300, MORE = 180, SWAP_ENDS = 420;      // seconds: the bot takes long; no more HYPE to wait for; a swap that was asked for can no longer go through (its deadline is 300)
  const T = { opened: "0xbff9b0a1144660ad8a319b82d38f382ec45d912586f412ab0725aa9467f1267e", target: "0xad104bc81d8cd88af830f56122399b3378d2be9db91ccc92a52c28187ee919a6",
    delivered: "0xeef17a3eb15c05e5f3b8c726623163db9649c94d2af845715bf6317ad0832f0e", transfer: "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef" };
  const word = (hex, i) => BigInt("0x" + ((hex || "0x").slice(2 + 64 * i, 66 + 64 * i) || "0")), addrOf = (x) => "0x" + String(x).slice(-40).toLowerCase();

  /** a route as routes(token) gives it, or null when there is none */
  const route = (hex) => (hex && word(hex, 7) ? { key: { c0: addrOf(hex.slice(2, 66)), c1: addrOf(hex.slice(66, 130)), fee: Number(word(hex, 2)), tick: Number(BigInt.asIntN(256, word(hex, 3))), hooks: addrOf(hex.slice(258, 322)) },
    step: Number(word(hex, 6)), agree: Number(word(hex, 8)), ref: word(hex, 11), refAt: Number(word(hex, 12)) } : null);
  const per = (sqrt) => (Number(sqrt) / 2 ** 96) ** 2;      // token for one HYPE, smallest units
  /** how much more HYPE the token costs in the pool than at the slow price: 0.2 is 20% more */
  const gap = (r, pool) => per(r.ref) / per(pool) - 1;
  /** the pool is near enough to the slow price for a swap, as the bot sees it */
  const near = (r, pool) => Math.abs(per(pool) / per(r.ref) - 1) * 10_000 <= 2 * r.step * RULE.near;
  const ready = (r, pool, now) => !!r && pool > 0n && r.agree >= RULE.agree && near(r, pool) && now - r.refAt <= RULE.maxRefAge - 120;
  /** [[token, raw]] in smallest units of HYPE, at the pools' prices. Null when one is not known */
  function inHype(list, pools) {
    let s = 0;
    for (const [t, x] of list) { if (!x) continue; if (low(t) === NATIVE) s += Number(x); else if (pools[low(t)] > 0n) s += Number(x) / per(pools[low(t)]); else return null; }
    return s;
  }

  /** Is the button of any use now? { ok, worth, gap } or { ok: false }.
   *  p: { any, target, due: [[token, raw]] or null, box: [[token, raw]] }, tokens: those of the vault; routes, pools: by token; measured: a vault without income mode */
  function offer({ p, tokens, routes, pools, now, gasPrice, measured, bot }) {
    const no = { ok: false }, target = low(p.target);
    if (p.any || target === NATIVE || !bot || !p.due || !gasPrice || !now) return no;
    const r = routes[target], pool = pools[target];
    if (!r || !(pool > 0n) || near(r, pool)) return no;                                              // it is not the price of this token that holds things up
    if (!tokens.every((t) => low(t) === NATIVE || low(t) === target || ready(routes[low(t)], pools[low(t)], now))) return no;      // the bot could not get HYPE for the fees either
    if (tokens.some((t) => low(t) === target)) return no;                                            // its own fees would not come as HYPE
    const fees = inHype(p.due, pools), cash = inHype(p.box.filter(([t]) => [NATIVE, ...tokens].map(low).includes(low(t))), pools);
    if (fees == null || cash == null) return no;
    const worth = (fees >= RULE.minFees ? fees : 0) + cash, gas = GAS.pokes + GAS.claim + GAS.hop + (measured ? GAS.measured : 0);
    if (worth < RULE.minRound || gas * Number(gasPrice) * 100 > worth * RULE.costPct) return no;
    return { ok: true, worth, gap: gap(r, pool) };
  }

  /** What the events of one position say about its time on HYPE: null when it is not on HYPE or always was, else
   *  { back: the token before it, start: "block:index", block, at, arrived, lastAt: the time of the newest delivery }.
   *  Only what came after the change counts: the contract sends HYPE for this position in Delivered events, nothing else is looked at */
  function span(logs, id) {
    const n = (l) => [Number(l.blockNumber), Number(l.logIndex)], mine = logs.filter((l) => !l.removed && BigInt(l.topics[1]) === BigInt(id)).sort((x, y) => n(x)[0] - n(y)[0] || n(x)[1] - n(y)[1]);
    let target = null, s = null;
    for (const l of mine) {
      const t = l.topics[0] === T.opened ? addrOf("0x" + l.data.slice(2, 66)) : l.topics[0] === T.target ? addrOf(l.topics[2]) : null;
      if (t) {
        if (t !== NATIVE) s = null; else if (target && target !== NATIVE) s = { back: target, start: n(l).join(":"), block: n(l)[0], at: Number(l.blockTimestamp || 0), arrived: 0n, lastAt: 0 };
        target = t;
      } else if (s && l.topics[0] === T.delivered && addrOf(l.topics[2]) === NATIVE) { s.arrived += word(l.data, 0); s.lastAt = Number(l.blockTimestamp || 0); }
    }
    return s;
  }

  /** Which step. s: from span(), rest: HYPE still to come (fees and box) or null, note: what the browser kept, now: seconds.
   *  "wait" (late: it takes long) | "buy" | "unsure": the wallet was asked for the purchase and we don't know the outcome yet | "back" */
  function step({ s, rest, note, now }) {
    const mine = note?.start === s.start ? note : {};
    if (mine.bought) return { step: "back" };
    if (mine.asked) return now - mine.asked.at <= SWAP_ENDS ? { step: "unsure", left: SWAP_ENDS - (now - mine.asked.at) } : s.arrived ? { step: "buy" } : { step: "wait" };
    if (s.arrived && ((rest != null && rest < RULE.minFees) || (s.lastAt && now - s.lastAt >= MORE))) return { step: "buy" };
    return { step: "wait", late: now - s.at >= LATE };
  }

  /** How much of the HYPE that arrived may be spent: never more than that, and enough stays for the network fee of the purchase and of the change back */
  function spend(arrived, balance, gasPrice) {
    const fees = 6_000_000n * BigInt(gasPrice), keep = fees > 2_000_000_000_000_000n ? fees : 2_000_000_000_000_000n, most = balance > keep ? balance - keep : 0n;
    return { amount: arrived < most ? arrived : most, keep, less: arrived > most };
  }

  // what the browser keeps, for each position and wallet: { start, asked: { at, block, amount }, bought: { hash, amount } }, { begun: seconds, back: token } before
  // the change to HYPE is on the chain, { chosen: 1 } when somebody picked HYPE for good. No storage: the events still show the way back
  const KEY = "pactolus.buynow", all = () => { try { return JSON.parse(localStorage.getItem(KEY)) || {}; } catch { return {}; } };
  const name = (p, me) => `${low(p.key)}@${low(me)}`;
  const get = (p, me) => { const x = all()[name(p, me)]; return x && typeof x === "object" ? x : null; };
  /** false when it could not be kept */
  const set = (p, me, x) => { try { const a = all(); if (x) a[name(p, me)] = x; else delete a[name(p, me)]; localStorage.setItem(KEY, JSON.stringify(a)); return true; } catch { return false; } };

  /** what the browser kept, seen against the chain: "flow" (it belongs to this), "hint" (on HYPE, and we can't tell why), "" (picked for good, or long ago).
   *  A change that reached the chain after the page was closed gets its start here */
  function kind(p, me, s, now) {
    const x = get(p, me);
    if (x?.begun) { set(p, me, { start: s.start }); return "flow"; }
    if (x?.start === s.start) return "flow";
    return x?.chosen || now - s.at > 14 * 86_400 ? "" : "hint";
  }

  /** the purchase among the token's transfers to the wallet: a transaction it sent itself, paying exactly this amount. txs: by hash */
  const landed = (txs, { amount }, me) => txs.find((t) => t && low(t.from) === low(me) && BigInt(t.value) === BigInt(amount))?.hash || null;

  window.BUYNOW = { T, RULE, SWAP_ENDS, route, gap, near, ready, inHype, offer, span, step, spend, get, set, kind, landed };
})();
