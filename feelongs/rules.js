// What the fee-funded position decides, long or short, without network or files. "buy" is the order that opens or adds, in both directions.
// For a short that is a sale on the exchange, and `raw` is its margin plus what it was sold for. Tests: node --test rules.test.js
// All amounts are whole numbers (BigInt): dollars in millionths ("micro"), prices and sizes in hundred-millionths ("e8").

export const USD = 1_000_000n, E8 = 100_000_000n, YEAR_MS = 31_536_000_000n;
export const DEFAULT_LEVERAGE = 1;
export const MARKETS = ["HYPE", "BTC", "ETH"];
export const LIMITS = {
  minOrder: 10n * USD,                        // Hyperliquid's own minimum
  minAim: 10_200_000n,                        // what we aim for, so that a small price move does not make it too small
  feeBps: 5n,                                 // set aside for the trading fee; Hyperliquid's base rate is 4.5
  maxLong: 1_000n * USD,                      // fees in one long; no config can go above this
  maxLeverage: 5,                             // ours, on every market; the exchange's own limit counts too when it is lower
  maxSlippageBps: 500n, maxGapBps: 1_000n,
  maxSpeed: 10_000n, maxAccrueMs: 120_000n,   // pretend fees only grow while the bot runs: at most this much per look
  clockMs: 60_000,                            // the exchange's clock against ours
};

/** The bot's own sales, each by a rule the owner switched on in the contract. */
export const RULES = ["take", "brake", "trend"];

const ten = (n) => 10n ** BigInt(n);
export const ceilDiv = (a, b) => (a + b - 1n) / b;
export const min = (a, b) => (a < b ? a : b), max = (a, b) => (a > b ? a : b);

/** "12.5" -> 12500000n for 6 places. Refuses anything it cannot keep exactly, unless `up`: then the last place is rounded up. */
export function parseAmount(text, places, { signed = false, up = false } = {}) {
  const m = /^(-?)(\d{1,18})(?:\.(\d{1,30}))?$/.exec(String(text));
  if (!m || (m[1] && !signed)) throw new Error(`not an amount: ${String(text).slice(0, 40)}`);
  const frac = (m[3] ?? "").replace(/0+$/, ""), over = frac.length > places;
  if (over && !up) throw new Error(`too many decimals: ${text}`);
  let n = BigInt(m[2] + frac.slice(0, places).padEnd(places, "0"));
  if (over && !m[1]) n += 1n;                 // up means towards more, so a negative one is just cut
  return m[1] ? -n : n;
}
export const e8 = (text, o) => parseAmount(text, 8, o), usd = (text, o) => parseAmount(text, 6, o);

/** The way Hyperliquid wants numbers: no zeros at the end. */
export function wire(n, places = 8) {
  const neg = n < 0n, s = (neg ? -n : n).toString().padStart(places + 1, "0"), frac = s.slice(-places).replace(/0+$/, "");
  return `${neg ? "-" : ""}${s.slice(0, -places)}${frac ? `.${frac}` : ""}`;
}
/** Dollars for people: two decimals, cut and not rounded. Less than a cent shows four. */
export function dollars(n) { const a = n < 0n ? -n : n; if (a >= 100n && a < 10_000n) return `${n < 0n ? "-" : ""}$0.${(a / 100n).toString().padStart(4, "0")}`; return `${n < 0n ? "-" : ""}$${a / USD}.${((a % USD) / 10_000n).toString().padStart(2, "0")}`; }

/** Worth of size x price in micro dollars. */
export const worth = (sz, px, up = false) => (up ? ceilDiv(sz * px, 10_000_000_000n) : (sz * px) / 10_000_000_000n);
export const withFee = (micro) => micro + ceilDiv(micro * LIMITS.feeBps, 10_000n);

/** Hyperliquid's tick rule for perps: whole numbers always, else at most 5 digits that count and 6 - szDecimals decimals. */
export function roundPrice(px, szDecimals, up) {
  if (px <= 0n) throw new Error("no price");
  const digits = px.toString().length;        // of px * 1e8
  const step = min(E8, max(ten(Math.max(0, digits - 5)), ten(8 - (6 - szDecimals))));
  const down = px - (px % step);
  const out = up && down !== px ? down + step : down;
  if (out <= 0n) throw new Error("price too small");
  return out;
}
export const sizeStep = (szDecimals) => ten(8 - szDecimals);

/** Buying and selling prices we accept at worst. Rounded so that the slippage is never more than allowed. */
export const buyLimit = (mark, slipBps, d) => roundPrice((mark * (10_000n + slipBps)) / 10_000n, d, false);
export const sellLimit = (mark, slipBps, d) => roundPrice(ceilDiv(mark * (10_000n - slipBps), 10_000n), d, true);

export const gapBps = (mark, oracle) => (oracle > 0n ? ceilDiv((mark > oracle ? mark - oracle : oracle - mark) * 10_000n, oracle) : 1_000_000n);

/** The smallest order: worth minAim even at the mark price or the best buyer's, whichever is lower. sellAt: a short's limit, which the box counts with. */
export function smallest(m, sellAt) {
  const low = sellAt !== undefined ? min(m.mark, sellAt) : m.bid > 0n ? min(m.mark, m.bid) : m.mark, step = sizeStep(m.szDecimals);
  // never far below the mark: a book without real buyers would ask for a huge first order
  const at = max(low, (m.mark * 9_500n) / 10_000n);
  return ceilDiv(ceilDiv(LIMITS.minAim * 10_000_000_000n, at), step) * step;
}
const NONE = { size: 0n, raw: 0n };
/** The most fees an order can take. The exchange wants 1/leverage of the size at the MARK price as margin; what we pay above the
 *  mark comes on top in full, and so does the trading fee, which is charged on the whole size. If the long is already losing, the
 *  exchange may ask margin for all of it again, so that is set aside too. pos: { size, raw }, raw as in rawUsd below. */
export function costOf(sz, limit, mark = limit, lev = 1, pos = NONE) {
  const L = BigInt(lev), top = worth(sz, limit, true), at = worth(sz, mark), extra = max(top - at, 0n);
  const alone = ceilDiv(min(at, top), L) + extra;
  const whole = pos.size > 0n ? ceilDiv(worth(pos.size + sz, mark, true), L) - (pos.raw + worth(pos.size, mark)) + extra : 0n;
  return max(alone, whole) + ceilDiv(top * LIMITS.feeBps, 10_000n);
}

/** The same for a short: what it is sold for under the mark is missing from its margin. A better price than the mark takes a little more
 *  margin in the ledger, so the best buyer counts when that is higher. A rise has to be made up for, like a fall for a long. */
export function costOfShort(sz, limit, mark = limit, lev = 1, pos = NONE, bid = 0n) {
  const L = BigInt(lev), at = worth(sz, mark, true), extra = max(at - worth(sz, limit), 0n), top = max(at, worth(sz, max(limit, bid), true));
  const alone = ceilDiv(top, L) + extra;
  const whole = pos.size > 0n ? ceilDiv(worth(pos.size + sz, mark, true), L) - (pos.raw - worth(pos.size, mark, true)) + extra : 0n;
  return max(alone, whole) + ceilDiv(top * LIMITS.feeBps, 10_000n);
}

/** What the next order would need, for the progress bar. */
export function needed(m, cfg, lev = 1, pos = NONE, short = false) {
  if (!short) return costOf(smallest(m), buyLimit(m.mark, cfg.slippageBps, m.szDecimals), m.mark, lev, pos);
  const limit = sellLimit(m.mark, cfg.slippageBps, m.szDecimals); return costOfShort(smallest(m, limit), limit, m.mark, lev, pos, m.bid);
}

// ---- Leverage and liquidation ----
/** The highest leverage for a long worth `notional`: the exchange's tier for that size, and never more than ours. */
export const maxLeverage = (m, notional) => Math.min(LIMITS.maxLeverage, m.tiers.findLast((t) => notional >= t.from)?.max ?? 1);
export function checkLeverage(m, lev, notional = LIMITS.minAim) {
  if (!Number.isInteger(lev) || lev < 1) throw new Error("Leverage must be a whole number, 1 or more.");
  const most = maxLeverage(m, notional);
  if (lev > most) throw new Error(`${lev}x is too much: at most ${most}x is possible for ${m.coin}.`);
  return lev;
}

/** Price at which a long is liquidated. raw: its margin minus what it bought for, like the exchange's rawUsd (below zero = borrowed).
 *  Maintenance margin is half of the first margin at the tier's highest leverage, minus the tier's deduction:
 *  hyperliquid.gitbook.io/hyperliquid-docs/trading/liquidations and /trading/margin-tiers. 0n: nothing borrowed, no such price. */
export function liquidationPrice(sz, raw, tiers) {
  if (sz <= 0n || raw >= 0n) return 0n;
  let cut = 0n, found = 0n;
  for (const [i, t] of tiers.entries()) {
    const max2 = BigInt(2 * t.max);
    if (i) cut += (t.from * (BigInt(2 * tiers[i - 1].max) - max2)) / (max2 * BigInt(2 * tiers[i - 1].max));
    const owed = -raw - cut; if (owed <= 0n) continue;
    const p = ceilDiv(owed * 10_000_000_000n * max2, sz * (max2 - 1n)), value = worth(sz, p);
    if (value >= t.from && (i + 1 === tiers.length || value < tiers[i + 1].from)) found = p;
  }
  return found;
}
/** The same for a short. raw: its margin plus what it was sold for. There is such a price at 1x too, above the mark, at a little less than twice
 *  the price it was sold at. 0n: no short. */
export function shortLiquidationPrice(sz, raw, tiers) {
  if (sz <= 0n) return 0n;
  let cut = 0n;
  for (const [i, t] of tiers.entries()) {
    const max2 = BigInt(2 * t.max);
    if (i) cut += (t.from * (BigInt(2 * tiers[i - 1].max) - max2)) / (max2 * BigInt(2 * tiers[i - 1].max));
    const p = max((raw + cut) * 10_000_000_000n * max2, 0n) / (sz * (max2 + 1n)), value = worth(sz, p);
    if (i + 1 === tiers.length || value < tiers[i + 1].from) return max(p, 1n);   // the lowest one: a rising price meets it first
  }
}
export function maintenance(notional, tiers) {
  let cut = 0n, out = 0n;
  for (const [i, t] of tiers.entries()) {
    const a = BigInt(2 * t.max); if (i) { const b = BigInt(2 * tiers[i - 1].max); cut += (t.from * (b - a)) / (a * b); }
    if (notional >= t.from) out = notional / a - cut;
  }
  return out;
}
export const fallBps = (mark, liq) => (liq >= mark ? 0n : ((mark - liq) * 10_000n) / mark);
export const riseBps = (mark, liq) => (liq <= mark ? 0n : ((liq - mark) * 10_000n) / mark);
/** Before a position is opened: where would it be liquidated, opened now? The trading fee comes out of the margin. */
export function risk(m, lev, short = false) {
  if (short) {
    const sz = smallest(m, m.mark), n = worth(sz, m.mark), price = shortLiquidationPrice(sz, n / BigInt(lev) + n - ceilDiv(n * LIMITS.feeBps, 10_000n), m.tiers), rise = riseBps(m.mark, price);
    return { leverage: lev, price, rise, text: `${m.coin} short at ${lev}x: if the price rises about ${wire(rise / 10n, 1)}% (from ${wire(m.mark)} to about ${wire(roundPrice(price, m.szDecimals, false))}), the exchange closes the short by force. A price can rise without a ceiling. All fees in the short can be lost.` };
  }
  const sz = smallest(m), n = worth(sz, m.mark, true), price = liquidationPrice(sz, n / BigInt(lev) - n - ceilDiv(n * LIMITS.feeBps, 10_000n), m.tiers), fall = fallBps(m.mark, price);
  const shown = wire(roundPrice(price, m.szDecimals, true)), by = wire(fall / 10n, 1);
  return { leverage: lev, price, fall, text: `${m.coin} at ${lev}x: if the price falls about ${by}% (from ${wire(m.mark)} to about ${shown}), the exchange closes the long by force. All fees in the long can be lost.` };
}

/** Buy, or why not. m: { mark, oracle, bid, ask, asks: [[px, sz]], szDecimals }. Never costs more than `unspent`, whatever fills.
 *  atMost: never pay more than this, whatever the slippage allows. most: dollars of orders the contract still allows, if there is one. margin: the fees already in the long. The limit in the config is on these, not on the size: they are what can be lost. */
export function planBuy({ m, unspent, margin, cfg, leverage = 1, pos = NONE, most, atMost }) {
  const gap = gapBps(m.mark, m.oracle);
  if (gap > cfg.maxOracleGapBps) return { no: "gap", text: `The test market's price (${wire(m.mark)}) is ${pct(gap)} away from the real-world price it follows (${wire(m.oracle)}). The limit is ${pct(cfg.maxOracleGapBps)}, so nothing is bought.` };
  const usual = buyLimit(m.mark, cfg.slippageBps, m.szDecimals), limit = atMost === undefined ? usual : min(usual, roundPrice(atMost, m.szDecimals, false)), step = sizeStep(m.szDecimals), least = smallest(m), cost = (sz) => costOf(sz, limit, m.mark, leverage, pos), need = cost(least);
  const allowed = (sz) => maxLeverage(m, worth(pos.size + sz, limit, true)) >= leverage && (most === undefined || worth(sz, limit, true) <= most);
  if (most !== undefined && worth(least, limit, true) > most) return { no: "allowance", need, text: `The contract allows only ${dollars(most)} more of orders. You can raise it there: setAllowance.` };
  if (!allowed(least)) return { no: "leverage", need, text: `${leverage}x is not possible for a ${m.coin} long of this size. The most is ${maxLeverage(m, worth(pos.size + least, limit, true))}x.` };
  const room = cfg.maxLong - margin;
  if (room < need) return { no: "cap", need, text: `The long is at its limit of ${dollars(cfg.maxLong)} of fees.` };
  if (unspent < need) return { no: "wait", need, text: `Waiting for fees: ${dollars(unspent)} of about ${dollars(need)}.` };
  const depth = m.asks.reduce((n, [px, sz]) => (px <= limit ? n + sz : n), 0n);
  if (depth < least) return { no: "thin", need, text: `Too few sellers within ${pct(cfg.slippageBps)} of the price.` };
  const budget = min(unspent, room);
  let lo = least / step, hi = depth / step;                    // in steps: `least` fits, find the largest that still does
  while (lo < hi) { const mid = (lo + hi + 1n) / 2n, sz = mid * step; if (cost(sz) <= budget && allowed(sz)) lo = mid; else hi = mid - 1n; }
  const sz = lo * step;
  return { sz, limit, reserve: cost(sz), need };
}
export const pct = (bps) => `${wire(BigInt(bps), 2)}%`;

/** The same for a short: sells at `limit` or better. atLeast: never for less than this. The box counts an order at the mark price or the limit, the
 *  higher one, and at the price it sees then: 1% is left for that. */
export function planShort({ m, unspent, margin, cfg, leverage = 1, pos = NONE, most, atLeast }) {
  const gap = gapBps(m.mark, m.oracle);
  if (gap > cfg.maxOracleGapBps) return { no: "gap", text: `The test market's price (${wire(m.mark)}) is ${pct(gap)} away from the real-world price it follows (${wire(m.oracle)}). The limit is ${pct(cfg.maxOracleGapBps)}, so nothing is sold short.` };
  const usual = sellLimit(m.mark, cfg.slippageBps, m.szDecimals), limit = atLeast === undefined ? usual : max(usual, roundPrice(atLeast, m.szDecimals, true)), top = max(m.mark, limit), step = sizeStep(m.szDecimals), least = smallest(m, limit), cost = (sz) => costOfShort(sz, limit, m.mark, leverage, pos, m.bid), need = cost(least);
  const counts = (sz) => ceilDiv(worth(sz, top, true) * 101n, 100n), allowed = (sz) => maxLeverage(m, worth(pos.size + sz, max(top, m.bid), true)) >= leverage && (most === undefined || counts(sz) <= most);
  if (most !== undefined && counts(least) > most) return { no: "allowance", need, text: `The contract allows only ${dollars(most)} more of orders. You can raise it there: setAllowance.` };
  if (!allowed(least)) return { no: "leverage", need, text: `${leverage}x is not possible for a ${m.coin} short of this size. The most is ${maxLeverage(m, worth(pos.size + least, max(top, m.bid), true))}x.` };
  const room = cfg.maxLong - margin;
  if (room < need) return { no: "cap", need, text: `The short is at its limit of ${dollars(cfg.maxLong)} of fees.` };
  if (unspent < need) return { no: "wait", need, text: `Waiting for fees: ${dollars(unspent)} of about ${dollars(need)}.` };
  const depth = m.bids.reduce((n, [px, sz]) => (px >= limit ? n + sz : n), 0n);
  if (depth < least) return { no: "thin", need, text: `Too few buyers within ${pct(cfg.slippageBps)} of the price.` };
  const budget = min(unspent, room);
  let lo = least / step, hi = depth / step;
  while (lo < hi) { const mid = (lo + hi + 1n) / 2n, sz = mid * step; if (cost(sz) <= budget && allowed(sz)) lo = mid; else hi = mid - 1n; }
  return { sz: lo * step, limit, reserve: cost(lo * step), need };
}

/** Sell what the ledger holds, but never more than the exchange shows: something else on the account is not ours to sell. */
export function planClose({ m, sz, held, cfg, short = false }) {
  const n = held > 0n ? min(sz, held) : 0n;
  if (n === 0n) return { no: "gone" };
  return { sz: n, limit: (short ? buyLimit : sellLimit)(m.mark, cfg.closeSlippageBps, m.szDecimals) };
}

/** Pretend income since the last look. The remainder is carried along, so nothing is lost by looking often. */
export function accrue({ carry }, { deposit, aprBps, speed }, ms) {
  const dt = min(max(BigInt(Math.trunc(ms)), 0n), LIMITS.maxAccrueMs), den = 10_000n * YEAR_MS, num = deposit * aprBps * speed * dt + carry;
  return { add: num / den, carry: num % den };
}

/** Adds the fills of one finished order to the books. "take", "brake" and "trend" are the bot's own sales by the owner's rules: what the sold part
 *  was paid with is unspent again and buys the next piece, so the fees stay in the long. Only what is above it counts as profit. Its
 *  share of funding and of both trading fees comes off first, a loss is missing from the unspent fees (s.hole), and a later profit
 *  fills that hole first, like HomeAccount.sol does it. "backstop": the exchange's liquidator took the long over, and with it all of
 *  its margin, whatever price the fill shows. s.margin: fees in the long; s.cost: what the long was bought for. A short's ledger
 *  (side "short") has there what it was sold for, and gains when buying back costs less. `sold`: dollars of the orders that close. */
export function book(s, kind, fills) {
  const o = { ...s, sold: 0n }, short = s.side === "short", gained = (value, part) => (short ? part - value : value - part);
  for (const f of fills) {
    if (kind === "buy") {
      const value = worth(f.sz, f.px, !short);
      const margin = ceilDiv(value, BigInt(s.leverage));
      o.size += f.sz; o.cost += value; o.margin += margin; o.buyFees += f.fee; o.spent += margin + f.fee;
    } else {
      if (f.sz > o.size) throw new Error(short ? "bought back more than the ledger holds" : "sold more than the ledger holds");
      const share = (x) => (f.sz === o.size ? x : (x * f.sz) / o.size);
      const part = share(o.cost), feePart = share(o.buyFees), marginPart = share(o.margin), value = worth(f.sz, f.px, short);
      if (kind === "backstop") { o.funding -= share(o.funding); o.realised -= marginPart + feePart; }   // funding was paid out of the margin
      else { o.sold += value; o.realised += gained(value, part) - f.fee - feePart; }
      if (RULES.includes(kind)) {
        const funding = share(o.funding), net = gained(value, part) - f.fee - feePart - funding, hole = o.hole ?? 0n; o.funding -= funding; o.realised -= funding;
        const back = net < 0n ? max(net, -(marginPart + feePart)) : min(net, hole);
        o.hole = hole - back; o.spent -= marginPart + feePart + back;
      }
      o.size -= f.sz; o.cost -= part; o.margin -= marginPart; o.buyFees -= feePart;
    }
  }
  return o;
}

/** Several coins, each with its own box and its own part of the fees. The owner chooses the parts; there is no usual one. */
function readBasket(list) {
  if (!Array.isArray(list) || list.length < 2) throw new Error("config: a basket has two coins or more");
  const out = list.map((b) => {
    for (const k of Object.keys(b)) if (!["market", "box", "percent"].includes(k)) throw new Error(`config: unknown basket setting ${k}`);
    if (!MARKETS.includes(b.market)) throw new Error(`config: a basket's market must be one of ${MARKETS.join(", ")}`);
    if (!Number.isInteger(b.percent) || b.percent < 1) throw new Error("config: percent must be a whole number, 1 or more");
    if (b.box && !/^0x[0-9a-fA-F]{40}$/.test(b.box)) throw new Error("config: box must be 0x and 40 characters");
    return { market: b.market, box: (b.box ?? "").toLowerCase(), percent: b.percent };
  }), boxes = out.map((b) => b.box).filter(Boolean);
  if (new Set(out.map((b) => b.market)).size !== out.length || new Set(boxes).size !== boxes.length) throw new Error("config: every coin of a basket once, each with its own box");
  if (out.reduce((n, b) => n + b.percent, 0) !== 100) throw new Error("config: the basket's percent must be 100 together");
  return out;
}

/** Strict: a word we do not know is an error and not ignored. */
export function readConfig(raw) {
  const known = ["exchange", "market", "slippageBps", "closeSlippageBps", "maxOracleGapBps", "maxFeesInLongUsd", "maxLongUsd", "tickSeconds", "users"];
  for (const k of Object.keys(raw)) if (!known.includes(k)) throw new Error(k.toLowerCase().includes("leverage") ? "Leverage is not set in the config. Use: node cli.js leverage 3" : `config: unknown setting ${k}`);
  const whole = (k, lo, hi) => { const v = raw[k]; if (!Number.isInteger(v) || v < lo || v > hi) throw new Error(`config: ${k} must be a whole number from ${lo} to ${hi}`); return v; };
  if (!MARKETS.includes(raw.market)) throw new Error(`config: market must be one of ${MARKETS.join(", ")}`);
  if (raw.maxFeesInLongUsd !== undefined && raw.maxLongUsd !== undefined) throw new Error("config: maxLongUsd is the old name of maxFeesInLongUsd, use one");
  const maxLong = usd(raw.maxFeesInLongUsd ?? raw.maxLongUsd);
  if (maxLong > LIMITS.maxLong) throw new Error(`config: maxFeesInLongUsd can be at most ${dollars(LIMITS.maxLong)}`);
  if (!Array.isArray(raw.users) || !raw.users.length) throw new Error("config: no users");
  const users = raw.users.map((u) => {
    for (const k of Object.keys(u)) if (!["id", "address", "home", "box", "feeBox", "basket", "depositUsd", "assumedYearlyPct"].includes(k)) throw new Error(`config: unknown user setting ${k}`);
    if (!/^[a-z0-9_-]{1,32}$/.test(u.id)) throw new Error("config: a user id is made of a-z, 0-9, - and _");
    if (u.address && !/^0x[0-9a-fA-F]{40}$/.test(u.address)) throw new Error("config: address must be 0x and 40 characters");
    if (u.home && !/^0x[0-9a-fA-F]{40}$/.test(u.home)) throw new Error("config: home must be 0x and 40 characters");
    if (u.home && !u.address) throw new Error("config: home needs address too, the wallet that owns it");
    if (u.box && !/^0x[0-9a-fA-F]{40}$/.test(u.box)) throw new Error("config: box must be 0x and 40 characters");
    if (u.feeBox && !/^0x[0-9a-fA-F]{40}$/.test(u.feeBox)) throw new Error("config: feeBox must be 0x and 40 characters");
    if (u.basket !== undefined && u.box) throw new Error("config: use box or basket, not both");
    const owner = (u.address ?? "").toLowerCase(), home = (u.home ?? "").toLowerCase();
    // address: the Hyperliquid account that trades. With a HomeAccount that is the contract, and the wallet only owns it.
    return { id: u.id, owner, home, address: home || owner, box: (u.box ?? "").toLowerCase(), feeBox: (u.feeBox ?? "").toLowerCase(), basket: u.basket === undefined ? null : readBasket(u.basket), deposit: usd(u.depositUsd), aprBps: parseAmount(u.assumedYearlyPct, 2) };
  });
  if (new Set(users.map((u) => u.id)).size !== users.length) throw new Error("config: two users with one id");
  return {
    exchange: raw.exchange, market: raw.market, maxLong, users,
    slippageBps: BigInt(whole("slippageBps", 1, Number(LIMITS.maxSlippageBps))), closeSlippageBps: BigInt(whole("closeSlippageBps", 1, Number(LIMITS.maxSlippageBps))),
    maxOracleGapBps: BigInt(whole("maxOracleGapBps", 1, Number(LIMITS.maxGapBps))), tickMs: whole("tickSeconds", 2, 3600) * 1000,
  };
}
