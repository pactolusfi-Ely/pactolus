// What the fee-funded long decides, without network or files. Tests: node --test rules.test.js
// All amounts are whole numbers (BigInt): dollars in millionths ("micro"), prices and sizes in hundred-millionths ("e8").

export const USD = 1_000_000n, E8 = 100_000_000n, YEAR_MS = 31_536_000_000n;
export const LEVERAGE = 1;                    // fixed. There is deliberately no setting for it
export const MARKETS = ["HYPE", "BTC"];
export const LIMITS = {
  minOrder: 10n * USD,                        // Hyperliquid's own minimum
  minAim: 10_200_000n,                        // what we aim for, so that a small price move does not make it too small
  feeBps: 5n,                                 // set aside for the trading fee; Hyperliquid's base rate is 4.5
  maxLong: 1_000n * USD,                      // no config can go above this
  maxSlippageBps: 500n, maxGapBps: 1_000n,
  maxSpeed: 10_000n, maxAccrueMs: 120_000n,   // pretend fees only grow while the bot runs: at most this much per look
  clockMs: 60_000,                            // the exchange's clock against ours
};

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

/** The smallest order: worth minAim even at the mark price or the best buyer's, whichever is lower. */
export function smallest(m) {
  const low = m.bid > 0n ? min(m.mark, m.bid) : m.mark, step = sizeStep(m.szDecimals);
  // never far below the mark: a book without real buyers would ask for a huge first order
  const at = max(low, (m.mark * 9_500n) / 10_000n);
  return ceilDiv(ceilDiv(LIMITS.minAim * 10_000_000_000n, at), step) * step;
}
export const costOf = (sz, limit) => withFee(worth(sz, limit, true));

/** What the next order would need, for the progress bar. */
export const needed = (m, cfg) => costOf(smallest(m), buyLimit(m.mark, cfg.slippageBps, m.szDecimals));

/** Buy, or why not. m: { mark, oracle, bid, ask, asks: [[px, sz]], szDecimals }. Never costs more than `unspent`, whatever fills. */
export function planBuy({ m, unspent, cost, cfg }) {
  const gap = gapBps(m.mark, m.oracle);
  if (gap > cfg.maxOracleGapBps) return { no: "gap", text: `The test market's price (${wire(m.mark)}) is ${pct(gap)} away from the real-world price it follows (${wire(m.oracle)}). The limit is ${pct(cfg.maxOracleGapBps)}, so nothing is bought.` };
  const limit = buyLimit(m.mark, cfg.slippageBps, m.szDecimals), step = sizeStep(m.szDecimals), least = smallest(m), need = costOf(least, limit);
  const room = cfg.maxLong - cost;
  if (room < need) return { no: "cap", need, text: `The long is at its limit of ${dollars(cfg.maxLong)}.` };
  if (unspent < need) return { no: "wait", need, text: `Waiting for fees: ${dollars(unspent)} of about ${dollars(need)}.` };
  const depth = m.asks.reduce((n, [px, sz]) => (px <= limit ? n + sz : n), 0n);
  if (depth < least) return { no: "thin", need, text: `Too few sellers within ${pct(cfg.slippageBps)} of the price.` };
  const budget = min(unspent, room);
  let sz = min((budget * 10_000_000_000n * 10_000n) / (limit * (10_000n + LIMITS.feeBps)), depth);
  sz -= sz % step;
  while (sz > 0n && costOf(sz, limit) > budget) sz -= step;
  if (sz < least) return { no: "wait", need, text: "Waiting for fees." };
  return { sz, limit, reserve: costOf(sz, limit), need };
}
export const pct = (bps) => `${wire(BigInt(bps), 2)}%`;

/** Sell what the ledger holds, but never more than the exchange shows: something else on the account is not ours to sell. */
export function planClose({ m, sz, held, cfg }) {
  const n = held > 0n ? min(sz, held) : 0n;
  if (n === 0n) return { no: "gone" };
  return { sz: n, limit: sellLimit(m.mark, cfg.closeSlippageBps, m.szDecimals) };
}

/** Pretend income since the last look. The remainder is carried along, so nothing is lost by looking often. */
export function accrue({ carry }, { deposit, aprBps, speed }, ms) {
  const dt = min(max(BigInt(Math.trunc(ms)), 0n), LIMITS.maxAccrueMs), den = 10_000n * YEAR_MS, num = deposit * aprBps * speed * dt + carry;
  return { add: num / den, carry: num % den };
}

/** Adds the fills of one finished order to the books. */
export function book(s, kind, fills) {
  const o = { ...s, sold: 0n };
  for (const f of fills) {
    if (kind === "buy") {
      const value = worth(f.sz, f.px, true);
      o.size += f.sz; o.cost += value; o.buyFees += f.fee; o.spent += value + f.fee;
    } else {
      if (f.sz > o.size) throw new Error("sold more than the ledger holds");
      const part = f.sz === o.size ? o.cost : (o.cost * f.sz) / o.size, feePart = f.sz === o.size ? o.buyFees : (o.buyFees * f.sz) / o.size;
      const value = worth(f.sz, f.px);
      o.size -= f.sz; o.cost -= part; o.buyFees -= feePart; o.sold += value;
      o.realised += value - f.fee - part - feePart;
    }
  }
  return o;
}

/** Strict: a word we do not know, "leverage" for one, is an error and not ignored. */
export function readConfig(raw) {
  const known = ["exchange", "market", "slippageBps", "closeSlippageBps", "maxOracleGapBps", "maxLongUsd", "tickSeconds", "users"];
  for (const k of Object.keys(raw)) if (!known.includes(k)) throw new Error(k.toLowerCase().includes("leverage") ? "Leverage is fixed at 1x and cannot be set." : `config: unknown setting ${k}`);
  const whole = (k, lo, hi) => { const v = raw[k]; if (!Number.isInteger(v) || v < lo || v > hi) throw new Error(`config: ${k} must be a whole number from ${lo} to ${hi}`); return v; };
  if (!MARKETS.includes(raw.market)) throw new Error(`config: market must be ${MARKETS.join(" or ")}`);
  const maxLong = usd(raw.maxLongUsd);
  if (maxLong > LIMITS.maxLong) throw new Error(`config: maxLongUsd can be at most ${dollars(LIMITS.maxLong)}`);
  if (!Array.isArray(raw.users) || !raw.users.length) throw new Error("config: no users");
  const users = raw.users.map((u) => {
    for (const k of Object.keys(u)) if (!["id", "address", "depositUsd", "assumedYearlyPct"].includes(k)) throw new Error(`config: unknown user setting ${k}`);
    if (!/^[a-z0-9_-]{1,32}$/.test(u.id)) throw new Error("config: a user id is made of a-z, 0-9, - and _");
    if (u.address && !/^0x[0-9a-fA-F]{40}$/.test(u.address)) throw new Error("config: address must be 0x and 40 characters");
    return { id: u.id, address: (u.address ?? "").toLowerCase(), deposit: usd(u.depositUsd), aprBps: parseAmount(u.assumedYearlyPct, 2) };
  });
  if (new Set(users.map((u) => u.id)).size !== users.length) throw new Error("config: two users with one id");
  return {
    exchange: raw.exchange, market: raw.market, maxLong, users,
    slippageBps: BigInt(whole("slippageBps", 1, Number(LIMITS.maxSlippageBps))), closeSlippageBps: BigInt(whole("closeSlippageBps", 1, Number(LIMITS.maxSlippageBps))),
    maxOracleGapBps: BigInt(whole("maxOracleGapBps", 1, Number(LIMITS.maxGapBps))), tickMs: whole("tickSeconds", 2, 3600) * 1000,
  };
}
