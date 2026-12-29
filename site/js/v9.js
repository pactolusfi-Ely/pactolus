// V9 vaults: is a vault taking deposits right now, what does a deposit get, and how much of one token fits (window.V9).
// The vault decides; this only tells people beforehand, in plain words. Withdrawals never depend on anything here.
(() => {
  const { batchCall, enc, dec } = window.ETH;
  const S = { oracle: "0x7dc0d1d0", ref: "0x29bbfb30", anchor: "0xf13a5921", recentLow: "0x57773324", recentHigh: "0x04d5d0a2", used: "0x98f3da8c", usedAt: "0x7640fa32",
    maxDev: "0x3ee7a701", feeTo: "0x46904840" };
  const PASSES = "0x4bd65495", MARKS = "0x1b1a1e24", MULTICALL3 = "0xca11bde05977b3631167028862be2a173976ca11", NOW = "0x0f28c97d";
  const FIELDS = Object.keys(S), CLOCK = { to: MULTICALL3, data: NOW }, Q96 = 1n << 96n, E18 = 10n ** 18n;

  /** v.nine: a V9 vault's prices. `x`: its raw answers by name (S), `now`: the chain's clock, or null */
  function take(v, x, now) {
    if (FIELDS.some((f) => !x[f])) { v.nine = null; return; }
    v.nine = { now: now || Math.floor(Date.now() / 1000), readAt: Date.now(), oracle: dec.addr(x.oracle), feeTo: dec.addr(x.feeTo), ...Object.fromEntries(["ref", "anchor", "recentLow", "recentHigh", "used"].map((f) => [f, dec.uint(x[f])])),
      usedAt: Number(dec.uint(x.usedAt)), maxDev: Number(dec.uint(x.maxDev)), mark: 0n, passes: null, why: "" };
    if (x.passes) { v.nine.passes = dec.bool(x.passes); v.nine.why = "0x" + x.passes.slice(66, 74); }
    if (x.mark) v.nine.mark = dec.uint(x.mark);
  }
  /** what each vault's price check says about the pool's price just read (kept in v.raw as well).
   *  `more`: calls of the caller that go along; their answers come back */
  async function check(vaults, more = []) {
    const ok = vaults.filter((v) => v.nine);
    if (!ok.length && !more.length) return [];
    const c = await batchCall([...ok.flatMap((v) => [{ to: v.nine.oracle, data: PASSES + enc.addr(v.addr) + enc.uint(v.sqrtP) }, { to: v.nine.oracle, data: MARKS + enc.addr(v.addr) }]), ...more]);
    ok.forEach((v, i) => { v.raw.passes = c[2 * i]; v.raw.mark = c[2 * i + 1]; take(v, v.raw, v.nine.now); });
    return c.slice(2 * ok.length);
  }
  // what differs between the vaults on the new contracts (v.next) and the earlier ones
  const locked = (v) => (v.next ? 1_000_000n : 1000n);                 // starter shares that stay behind for good
  const dustPart = (v) => (v.next ? 400n : 10_000n);                   // a token up to this part of the vault does not count for its mix
  const clock = (n) => n.now + Math.floor((Date.now() - n.readAt) / 1000);

  // ------------------------------------------------------------------ is it taking deposits?
  const OUT = " Withdrawals work as usual.";
  const STATES = {
    paused: ["Deposits paused", "Paused", "We have paused deposits into this vault." + OUT],
    closed: ["Not open yet", "Not open yet", "This vault does not take deposits yet." + OUT],
    full: ["Vault is full", "Full", "This vault has reached its deposit cap. There is room again when somebody withdraws or the cap is raised." + OUT],
    noprice: ["Waiting for a price", "Deposits waiting", "Deposits are waiting for a fresh price. They open again by themselves as soon as one arrives." + OUT],
    moving: ["Waiting for the price", "Deposits waiting", "The pool's price does not match the rest of the market right now. Deposits wait until it does." + OUT],
    unnamed: ["Not open yet", "Not open yet", "This vault does not take deposits yet: we have no price for it from outside its own pool." + OUT],
    unconfirmed: ["Waiting for the price", "Deposits waiting", "The outside price feeds do not confirm the pool's price right now. Deposits wait until they do." + OUT],
  };
  /** null = deposits are open; else { key, button, badge, text } */
  function closed(v) {
    const n = v.nine, say = (key) => ({ key, button: STATES[key][0], badge: STATES[key][1], text: STATES[key][2] });
    if (v.paused) return say("paused");
    if (v.cap === 0n) return say("closed");
    if (v.supply + v.cap / 1000n >= v.cap) return say("full");
    if (!n) return say("noprice");
    if (clock(n) > v.refAt + v.refAge) return say("noprice");
    if (n.passes === false) return say({ "0xae70ae1b": "moving", "0x34b0b712": "unconfirmed", "0x2cf063c2": "unnamed" }[n.why] || "noprice");   // CheckDisagrees, OracleDisagrees, NoOutsidePrice; else NoFreshPrice
    if (!within(n.ref, v.sqrtP, n.maxDev)) return say("moving");
    return null;
  }
  function within(a, b, bps) {
    if (!a) return false;
    let r = b * Q96 / a;
    if (r > 2n * Q96) return false;
    r = r * r / Q96;
    const d = Q96 * BigInt(bps) / 10_000n;
    return r <= Q96 + d && r >= Q96 - d;
  }

  // ------------------------------------------------------------------ what a deposit gets: PactolusMathV9.sharesFor, step by step
  // q.next: as the new contracts do it. The part in the vault's mix counts as supply for the day's room, and the fee is the vault's own
  const min = (...x) => x.reduce((a, b) => (b < a ? b : a)), max = (...x) => x.reduce((a, b) => (b > a ? b : a));
  const up = (a, b, c) => (a * b + c - 1n) / c;
  const in1 = (a, p) => a * p / Q96 * p / Q96;
  const LIMIT = 2000n * 10n ** 14n;                    // one-sided shares per day: 20% of the supply
  function sharesFor(q) {
    const v0 = in1(q.t0, q.low), dust = (v0 + q.t1) / q.dust;
    const s0 = v0 <= dust ? null : q.a0 * q.supply / q.t0, s1 = q.t1 <= dust ? null : q.a1 * q.supply / q.t1;
    const balanced = s0 == null ? s1 ?? 0n : s1 == null ? s0 : min(s0, s1);
    const val = (p) => (in1(q.a0, p) + q.a1) * q.supply / (up(up(q.t0, p, Q96), p, Q96) + q.t1 + 1n);
    const market = min(val(q.low), val(q.high)), all = min(market, val(q.wideLow), val(q.wideHigh));
    const refill = q.elapsed >= 86400n ? LIMIT : LIMIT * q.elapsed / 86400n;
    const used = q.used > refill ? q.used - refill : 0n;
    if (all <= balanced) return { shares: all, extra: 0n, market, used };
    let extra = all - balanced, paid = all;
    const room = (LIMIT - used) * (q.next ? q.supply + balanced : q.supply) / E18, short = extra > room;   // short: part of the money would get no shares
    if (short) { extra = room; paid = balanced + extra; }
    if (paid < market * 9900n / 10_000n) return all / 50n < q.supply ? { refused: true, market, used, extra, short } : { shares: all * 10_000n / 14_000n, extra: 0n, market, used, short, takeover: true };
    return { shares: paid - up(extra, q.fee, 10_000n), extra, market, used, short };
  }
  /** the deposit (a0, a1) into v at the prices last read. Only for vaults that hold deposits (supply > locked(v)).
   *  The second key's price: on the new contracts it stands with the slow prices, before that with the market ones */
  function quote(v, a0, a1) {
    const n = v.nine, mark = n.mark > 0n ? [n.mark] : [], two = [n.ref, v.sqrtP, ...(v.next ? [] : mark)], slow = [n.anchor, ...(v.next ? mark : [])];
    return sharesFor({ a0, a1, t0: v.total0, t1: v.total1, supply: v.supply, low: min(...two), high: max(...two), wideLow: min(n.recentLow, ...slow), wideHigh: max(n.recentHigh, ...slow),
      next: v.next, dust: dustPart(v), fee: v.next ? BigInt(v.oneFee) : 30n,
      used: n.used, elapsed: BigInt(Math.max(0, clock(n) - n.usedAt)) });
  }
  /** the most of token i alone the vault takes now, in raw units: daily allowance, recent price moves and cap */
  function mostOf(v, i) {
    const room = v.cap > v.supply ? v.cap - v.supply : 0n;
    const fits = (a) => { const q = quote(v, i ? 0n : a, i ? a : 0n); return !q.refused && !q.takeover && q.shares <= room; };
    let lo = 0n, hi = i ? v.total1 + in1(v.total0, v.sqrtP) : v.total0 + v.total1 * Q96 / v.sqrtP * Q96 / v.sqrtP;
    for (let k = 0; k < 80 && hi - lo > hi / 10_000n + 1n; k++) { const m = (lo + hi) / 2n; if (fits(m)) lo = m; else hi = m; }
    return lo;
  }
  /** token i alone is refused in any amount: after a big price move, until the vault's slow prices have followed.
   *  `most`: mostOf(v, i), if known. Not the case when only today's room is used up (short). */
  function moved(v, i, most = mostOf(v, i)) {
    const all = in1(v.total0, v.sqrtP) + v.total1, a = (i ? all : all * Q96 / v.sqrtP * Q96 / v.sqrtP) / 100_000n + 1n, q = quote(v, i ? 0n : a, i ? a : 0n);
    return most <= a && !!q.refused && !q.short;
  }
  /** part of today's allowance for one-sided deposits that is left, 0 to 1 */
  const allowanceLeft = (v) => 1 - Number(quote(v, 0n, 0n).used) / Number(LIMIT);

  window.V9 = { S, CLOCK, take, check, closed, quote, mostOf, moved, allowanceLeft, sharesFor, locked, dustPart };
})();
