// Shared pool maths + formatting for the Agora, pool page and positions (window.PM).
// depth.json (from the indexer) carries per pool: segments [tickStart, L] of tick-level liquidity and
// hours [bucket, minTick, maxTick, feesUsd] of the last 24h. Everything here is derived from those.
(() => {
  const LN = Math.log(1.0001);
  const THIN = 10_000; // under this much liquidity within ±10%, APR figures are noise (one LP, a few swaps)
  const sqrtAt = (t) => Math.exp(t * LN / 2);

  // ---------------------------------------------------------------- formatting
  const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  const usd = (v) => v == null || !isFinite(v) ? "—" : v === 0 ? "$0"
    : v >= 1e9 ? "$" + (v / 1e9).toFixed(2) + "B" : v >= 1e6 ? "$" + (v / 1e6).toFixed(2) + "M"
    : v >= 1e4 ? "$" + (v / 1e3).toFixed(1) + "k" : v >= 1e3 ? "$" + (v / 1e3).toFixed(2) + "k" : "$" + v.toFixed(v < 10 ? 2 : 0);
  const pct = (v) => v == null || !isFinite(v) ? "—" : v >= 100 ? (v * 100).toFixed(0).replace(/\B(?=(\d{3})+(?!\d))/g, ",") + "%" : (v * 100).toFixed(1) + "%";
  /** small numbers written out in full (0.0000004014, never 4.014e-7), keeping `sig` significant digits */
  const plain = (x, sig = 4) => {
    if (!isFinite(x) || x === 0) return "0";
    const d = Math.min(20, Math.max(0, sig - 1 - Math.floor(Math.log10(Math.abs(x)))));
    return x.toFixed(d).replace(/(\.\d*?)0+$/, "$1").replace(/\.$/, "");
  };
  const num = (x) => !isFinite(x) ? "—" : x === 0 ? "0" : x >= 1e9 ? x.toExponential(3) : x >= 1000 ? x.toLocaleString("en-US", { maximumFractionDigits: 0 })
    : x >= 1 ? x.toLocaleString("en-US", { maximumSignificantDigits: 5 }) : plain(x);
  const amt = (x) => !x ? "0" : x >= 1000 ? x.toLocaleString("en-US", { maximumFractionDigits: 2 }) : x >= 1 ? x.toLocaleString("en-US", { maximumFractionDigits: 4 }) : plain(x);
  const signed = (x) => (x > 0 ? "+" : x < 0 ? "−" : "") + Math.abs(x).toLocaleString("en-US", { maximumFractionDigits: 1 }) + "%";
  const feeLabel = (f) => (f & 0x800000) ? "dynamic fee" : (f / 10000).toLocaleString("en-US", { maximumFractionDigits: 2 }) + "%";
  const ago = (ts) => { const m = Math.round((Date.now() / 1000 - ts) / 60); return m < 1 ? "just now" : m < 120 ? m + " min ago" : m < 2880 ? Math.round(m / 60) + " h ago" : Math.round(m / 1440) + " days ago"; };
  /** class for a range bar's price marker near an edge, so its label stays inside the bar */
  const edge = (x) => (x < 12 ? " edge-l" : x > 88 ? " edge-r" : "");

  // ---------------------------------------------------------------- one pool
  function prep(p, hypeUsd) {
    const sp = Number(BigInt(p.sqrtPriceX96)) / 2 ** 96;
    const segs = p.segments.map(([t, L], i, a) => ({ s: sqrtAt(t), e: sqrtAt(i + 1 < a.length ? a[i + 1][0] : p.hi), L: Number(L) }));
    const u0 = p.t0.hype * hypeUsd / 10 ** p.t0.dec, u1 = p.t1.hype * hypeUsd / 10 ** p.t1.dec; // USD per raw unit
    const q = {
      ...p, sp, segs, u0, u1, L: Number(p.liquidity),
      price: sp * sp * 10 ** (p.t0.dec - p.t1.dec),            // token1 per token0, human units
      minX: Math.max(-0.99, (sqrtAt(p.lo) / sp) ** 2 - 1),     // scanned window as fraction of price
      maxX: (sqrtAt(p.hi) / sp) ** 2 - 1,
      pair: `${p.t0.sym}/${p.t1.sym}`,
    };
    q.down2 = between(q, -0.02, 0).usd;
    q.up2 = between(q, 0, 0.02).usd;
    q.depth2 = q.down2 + q.up2;
    q.band10 = between(q, -0.10, 0.10).usd;
    q.thin = q.band10 < THIN;
    const r = plan(q, 10_000, 0.05);
    q.apr = r.apr; q.timeIn5 = r.timeIn;
    return q;
  }

  /** Liquidity between price*(1+x0) and price*(1+x1): raw token amounts and USD. */
  function between(q, x0, x1) {
    const a = q.sp * Math.sqrt(1 + x0), b = q.sp * Math.sqrt(1 + x1);
    let a0 = 0, a1 = 0;
    for (const g of q.segs) {
      const lo = Math.max(a, g.s), hi = Math.min(b, g.e);
      if (lo >= hi || !g.L) continue;
      const up = Math.max(lo, q.sp), dn = Math.min(hi, q.sp);
      if (up < hi) a0 += g.L * (1 / up - 1 / hi);   // above price: held in token0
      if (lo < dn) a1 += g.L * (dn - lo);           // below price: held in token1
    }
    return { a0, a1, usd: a0 * q.u0 + a1 * q.u1 };
  }

  /** Fees the last 24h paid while price was inside ±w of today's price. Each ~1h bucket carries the tick
   *  range price moved through and its fees; fees count in proportion to that range's overlap with ours
   *  (a one-tick hour counts fully or not at all). Buckets from before ranges were recorded are scaled in.
   *  `got`: the part of them that `Lnew` more liquidity would have been paid, next to the liquidity each hour really had.
   *  Today's liquidity alone would make the estimate jump whenever somebody adds or removes some. */
  function feesInRange(q, w, dn = w, Lnew = 0) {
    const tL = q.tick + Math.log(1 - dn) / LN, tH = q.tick + Math.log(1 + w) / LN;
    let known = 0, inFees = 0, unknown = 0, hours = 0, inHours = 0, got = 0, f4 = 0, per = 0;
    for (const [, , , f, L] of q.hours || []) if (L > 0) { f4 += f; per += f / L; }
    const Lday = per > 0 ? f4 / per : q.L;                              // for hours whose liquidity was not kept
    for (const [, lo, hi, f, L] of q.hours || []) {
      if (lo == null) { unknown += f; continue; }
      const ov = hi === lo ? (lo >= tL && lo <= tH ? 1 : 0) : Math.max(0, Math.min(hi, tH) - Math.max(lo, tL)) / (hi - lo);
      known += f; inFees += f * ov; got += f * ov * Lnew / ((L > 0 ? L : Lday) + Lnew); hours++; inHours += ov;
    }
    if (known + unknown <= 0 || known < 0.5 * (known + unknown)) return { fees: q.fees24h, got: q.fees24h * Lnew / (Lday + Lnew), timeIn: null, rough: true };
    return { fees: inFees * (known + unknown) / known, got: got * (known + unknown) / known, timeIn: hours ? inHours / hours : null, rough: false };
  }

  /** A new position of `amount` USD over ±w around price, earning its liquidity share of the fees paid
   *  while price was inside that range. No APR for thin pools. `dn`: how far down it goes, when that is not ±w */
  function plan(q, amount, w, dn = w) {
    const sa = q.sp * Math.sqrt(1 - dn), sb = q.sp * Math.sqrt(1 + w);
    const per0 = 1 / q.sp - 1 / sb, per1 = q.sp - sa;                  // raw tokens per unit of L
    const perUsd = per0 * q.u0 + per1 * q.u1;
    if (!(perUsd > 0) || !(amount > 0)) return {};
    const Lnew = amount / perUsd;
    const share = Lnew / (q.L + Lnew);
    const fr = feesInRange(q, w, dn, Lnew);
    const day = fr.got;
    return { share, day: q.thin ? null : day, apr: q.thin ? null : day * 365 / amount, timeIn: fr.timeIn, rough: fr.rough,
      amt0: Lnew * per0 / 10 ** q.t0.dec, amt1: Lnew * per1 / 10 ** q.t1.dec };
  }

  // ---------------------------------------------------------------- data
  let depthP = null;
  /** depth.json, prepared once per page: { data, pools, byId(idOrPrefix), tokens: addr -> {sym, dec, usd} } */
  function loadDepth() {
    depthP ??= fetch(window.PACTOLUS?.depthUrl || "data/depth.json", { cache: "no-store" })
      .then((r) => { if (!r.ok) throw new Error("depth " + r.status); return r.json(); })
      .then((data) => {
        const pools = data.pools.map((p) => prep(p, data.hypeUsd));
        const tokens = { "0x0000000000000000000000000000000000000000": { sym: "HYPE", dec: 18, usd: data.hypeUsd } };
        for (const p of pools) for (const t of [p.t0, p.t1]) tokens[t.addr.toLowerCase()] = { sym: t.sym, dec: t.dec, usd: t.hype * data.hypeUsd };
        const byId = (id) => id && pools.find((p) => p.id === id || p.id.startsWith(id));
        return { data, pools, byId, tokens, cl: (data.cl || []).map((p) => prep(p, data.hypeUsd)) };   // cl: v3-style pools our vaults are in
      });
    return depthP;
  }
  const poolUrl = (id) => "https://dexscreener.com/elysium/" + id;

  window.PM = { LN, THIN, sqrtAt, esc, usd, pct, num, amt, plain, signed, feeLabel, ago, edge, prep, between, feesInRange, plan, loadDepth, poolUrl };
})();
