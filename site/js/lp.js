// Direct liquidity through Uniswap's own v4 contracts on Elysium. Pactolus deploys nothing here:
// positions are minted by the Uniswap v4 PositionManager (an NFT the user owns), and ERC-20 tokens
// move through Uniswap's Permit2. This file only builds calldata, does the range maths and decodes reads.
// Works in the browser (window.LP) and in Node (module.exports) for the fork tests.
(function (root) {
  const POSM = "0x1d1c51b9d07fd27d36412a2b66cc23d19eb3e518";       // Uniswap v4 Positions NFT (UNI-V4-POSM)
  const PERMIT2 = "0x000000000022d473030f116ddee9f6b43ac78ba3";
  const STATE_VIEW = "0x27ed73ae0652fdcf71d6793412a7525f32be9dfe";
  const NATIVE = "0x0000000000000000000000000000000000000000";
  const ROUTER = "0xa13f7611115752deb2b13813bdde16a5073e4b45";     // Uniswap Universal Router (routes most v4 swaps on Elysium)
  const A = { DECREASE: 0x01, MINT: 0x02, SWAP_EXACT_IN: 0x07, SETTLE_ALL: 0x0c, SETTLE_PAIR: 0x0d, TAKE: 0x0e, TAKE_ALL: 0x0f,
    TAKE_PAIR: 0x11, SWEEP: 0x14 }; // v4-periphery Actions
  const UR = { SWEEP: 0x04, PAY_PORTION: 0x06, V4_SWAP: 0x10 };   // Universal Router commands
  const ROUTER_SELF = "0x0000000000000000000000000000000000000002"; // ActionConstants.ADDRESS_THIS: the router keeps it
  const SEL = {
    modifyLiquidities: "0xdd46508f", getPoolAndPositionInfo: "0x7ba03aad", getPositionLiquidity: "0x1efeed33",
    ownerOf: "0x6352211e", p2approve: "0x87517c45", p2allowance: "0x927da105",
    erc20approve: "0x095ea7b3", erc20allowance: "0xdd62ed3e", balanceOf: "0x70a08231",
    getSlot0: "0xc815641c", sv_getPositionInfo: "0xdacf1d2f", getFeeGrowthInside: "0x53e9c1fb",
  };
  const TRANSFER_TOPIC = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef";
  const MAX160 = (1n << 160n) - 1n, MAX256 = (1n << 256n) - 1n, Q128 = 1n << 128n;
  const MIN_TICK = -887272, MAX_TICK = 887272;
  // hookData on Pactolus mints: hookless pools ignore it; the indexer looks for it to count Pactolus TVL
  const PACTOLUS_TAG = "0x706163746f6c7573"; // "pactolus"

  // ---------------------------------------------------------------- keccak256 (for pool ids)
  const RC = [0x1n, 0x8082n, 0x800000000000808an, 0x8000000080008000n, 0x808bn, 0x80000001n, 0x8000000080008081n,
    0x8000000000008009n, 0x8an, 0x88n, 0x80008009n, 0x8000000an, 0x8000808bn, 0x800000000000008bn, 0x8000000000008089n,
    0x8000000000008003n, 0x8000000000008002n, 0x8000000000000080n, 0x800an, 0x800000008000000an, 0x8000000080008081n,
    0x8000000000008080n, 0x80000001n, 0x8000000080008008n];
  const ROT = [1, 3, 6, 10, 15, 21, 28, 36, 45, 55, 2, 14, 27, 41, 56, 8, 25, 43, 62, 18, 39, 61, 20, 44];
  const PI = [10, 7, 11, 17, 18, 3, 5, 16, 8, 21, 24, 4, 15, 23, 19, 13, 12, 2, 20, 14, 22, 9, 6, 1];
  const M64 = (1n << 64n) - 1n;
  const rotl = (x, n) => ((x << BigInt(n)) | (x >> BigInt(64 - n))) & M64;
  function keccakF(s) {
    const bc = new Array(5);
    for (let r = 0; r < 24; r++) {
      for (let i = 0; i < 5; i++) bc[i] = s[i] ^ s[i + 5] ^ s[i + 10] ^ s[i + 15] ^ s[i + 20];
      for (let i = 0; i < 5; i++) { const t = bc[(i + 4) % 5] ^ rotl(bc[(i + 1) % 5], 1); for (let j = 0; j < 25; j += 5) s[j + i] ^= t; }
      let t = s[1];
      for (let i = 0; i < 24; i++) { const j = PI[i], b = s[j]; s[j] = rotl(t, ROT[i]); t = b; }
      for (let j = 0; j < 25; j += 5) {
        for (let i = 0; i < 5; i++) bc[i] = s[j + i];
        for (let i = 0; i < 5; i++) s[j + i] ^= (~bc[(i + 1) % 5] & M64) & bc[(i + 2) % 5];
      }
      s[0] ^= RC[r];
    }
  }
  function keccak256(hex) {
    const h = hex.replace(/^0x/, "");
    const msg = new Uint8Array(h.length / 2);
    for (let i = 0; i < msg.length; i++) msg[i] = parseInt(h.substr(i * 2, 2), 16);
    const rate = 136, len = Math.ceil((msg.length + 1) / rate) * rate;
    const p = new Uint8Array(len); p.set(msg); p[msg.length] ^= 0x01; p[len - 1] ^= 0x80;
    const s = new Array(25).fill(0n);
    for (let o = 0; o < len; o += rate) {
      for (let i = 0; i < rate / 8; i++) {
        let v = 0n;
        for (let b = 7; b >= 0; b--) v = (v << 8n) | BigInt(p[o + i * 8 + b]);
        s[i] ^= v;
      }
      keccakF(s);
    }
    let out = "0x";
    for (let i = 0; i < 4; i++) for (let b = 0; b < 8; b++) out += ((s[i] >> BigInt(8 * b)) & 0xffn).toString(16).padStart(2, "0");
    return out;
  }

  // ---------------------------------------------------------------- ABI encoding (the types we need)
  const word = (v) => (BigInt(v) & MAX256).toString(16).padStart(64, "0");
  const isDyn = (t) => t === "bytes" || t.endsWith("[]");
  const tupleTypes = (t) => t.slice(6, -1).split(",");
  function encOne(t, v) {
    if (t.startsWith("tuple(")) return tupleTypes(t).map((x, i) => encOne(x, v[i])).join("");
    if (t === "address") return word(BigInt(v));
    if (t === "bool") return word(v ? 1 : 0);
    if (t === "bytes32") return v.replace(/^0x/, "").padEnd(64, "0");
    if (/^u?int\d*$/.test(t)) return word(BigInt(v));
    throw new Error("static type " + t);
  }
  function encDyn(t, v) {
    if (t === "bytes") {
      const h = v.replace(/^0x/, "");
      return word(h.length / 2) + h.padEnd(Math.ceil(h.length / 64) * 64, "0");
    }
    const inner = t.slice(0, -2);
    return word(v.length) + encode(v.map(() => inner), v);
  }
  const headSize = (t) => (t.startsWith("tuple(") ? tupleTypes(t).length * 32 : 32);
  /** abi.encode(values) for the listed types -> hex without 0x */
  function encode(types, values) {
    let off = types.reduce((n, t) => n + (isDyn(t) ? 32 : headSize(t)), 0);
    let head = "", tail = "";
    types.forEach((t, i) => {
      if (isDyn(t)) { const d = encDyn(t, values[i]); head += word(off); tail += d; off += d.length / 2; }
      else head += encOne(t, values[i]);
    });
    return head + tail;
  }
  const KEY_T = "tuple(address,address,uint24,int24,address)";
  const keyArr = (k) => [k.currency0, k.currency1, k.fee, k.tickSpacing, k.hooks || NATIVE];
  const poolId = (k) => keccak256(encode([KEY_T], [keyArr(k)]));

  // ---------------------------------------------------------------- decoding
  const words = (hex) => (hex || "0x").slice(2).match(/.{64}/g) || [];
  const W = (hex, i) => BigInt("0x" + (words(hex)[i] || "0"));
  const signed = (v, bits) => { const m = 1n << BigInt(bits); v &= m - 1n; return v >= m >> 1n ? v - m : v; };
  const addrOf = (v) => "0x" + v.toString(16).padStart(40, "0");

  // ---------------------------------------------------------------- range maths (floats in raw token units)
  const sqrtAtTick = (t) => Math.pow(1.0001, t / 2);
  const tickAtPrice = (p) => Math.log(p) / Math.log(1.0001);
  /** ticks for ±w around the current tick, snapped outward to the spacing */
  function rangeTicks(tick, w, ts) {
    let lo = Math.floor((tick + tickAtPrice(1 - w)) / ts) * ts;
    let hi = Math.ceil((tick + tickAtPrice(1 + w)) / ts) * ts;
    lo = Math.max(lo, Math.ceil(MIN_TICK / ts) * ts);
    hi = Math.min(hi, Math.floor(MAX_TICK / ts) * ts);
    if (hi <= lo) hi = lo + ts;
    return [lo, hi];
  }
  /** raw token amounts for liquidity L at sqrt price sp in [sa, sb] */
  function amountsFor(L, sp, sa, sb) {
    if (sp <= sa) return [L * (sb - sa) / (sa * sb), 0];
    if (sp >= sb) return [0, L * (sb - sa)];
    return [L * (sb - sp) / (sp * sb), L * (sp - sa)];
  }
  /** largest liquidity that fits raw amounts a0, a1 */
  function liquidityFor(a0, a1, sp, sa, sb) {
    if (sp <= sa) return a0 * sa * sb / (sb - sa);
    if (sp >= sb) return a1 / (sb - sa);
    return Math.min(a0 * sp * sb / (sb - sp), a1 / (sp - sa));
  }
  const toRaw = (x, dec) => {
    const [i, f = ""] = String(x).split(".");
    return BigInt(i || "0") * 10n ** BigInt(dec) + BigInt((f + "0".repeat(dec)).slice(0, dec) || "0");
  };

  // ---------------------------------------------------------------- transactions
  /** Mint a new position. amount0Max/amount1Max are what the user entered (raw); liquidity is sized just
   *  under them so price can drift ~0.5% before the PositionManager refuses (the slippage guard). */
  function mintTx({ key, tickLower, tickUpper, sqrtPriceX96, amount0Max, amount1Max, owner, deadline }) {
    const sp = Number(sqrtPriceX96) / 2 ** 96, sa = sqrtAtTick(tickLower), sb = sqrtAtTick(tickUpper);
    const Lf = liquidityFor(Number(amount0Max) * 0.995, Number(amount1Max) * 0.995, sp, sa, sb);
    const liquidity = BigInt(Math.floor(Lf));
    if (liquidity <= 0n) throw new Error("Amounts too small for this range.");
    const native = key.currency0.toLowerCase() === NATIVE;
    const actions = [A.MINT, A.SETTLE_PAIR].concat(native ? [A.SWEEP] : []);
    const params = [
      "0x" + encode([KEY_T, "int24", "int24", "uint256", "uint128", "uint128", "address", "bytes"],
        [keyArr(key), tickLower, tickUpper, liquidity, amount0Max, amount1Max, owner, PACTOLUS_TAG]),
      "0x" + encode(["address", "address"], [key.currency0, key.currency1]),
    ];
    if (native) params.push("0x" + encode(["address", "address"], [NATIVE, owner])); // refund unused HYPE
    return { to: POSM, value: native ? amount0Max : 0n, liquidity, data: modify(actions, params, deadline) };
  }

  /** Remove `liquidity` (0 = just collect fees) and send both tokens plus fees to `to`. */
  function decreaseTx({ tokenId, liquidity, amount0Min = 0n, amount1Min = 0n, key, to, deadline }) {
    const params = [
      "0x" + encode(["uint256", "uint256", "uint128", "uint128", "bytes"], [tokenId, liquidity, amount0Min, amount1Min, "0x"]),
      "0x" + encode(["address", "address", "address"], [key.currency0, key.currency1, to]),
    ];
    return { to: POSM, value: 0n, data: modify([A.DECREASE, A.TAKE_PAIR], params, deadline) };
  }

  function modify(actions, params, deadline) {
    const acts = "0x" + actions.map((a) => a.toString(16).padStart(2, "0")).join("");
    const unlockData = "0x" + encode(["bytes", "bytes[]"], [acts, params]);
    return SEL.modifyLiquidities + encode(["bytes", "uint256"], [unlockData, deadline]);
  }

  /** Exact-input swap in one v4 pool through Uniswap's Universal Router: V4_SWAP with
   *  SWAP_EXACT_IN (single-hop path) -> SETTLE_ALL -> TAKE_ALL, the same layout Uniswap's own app sends
   *  on Elysium. Native HYPE in is paid with msg.value; an ERC-20 in is pulled through Permit2. */
  /** With feeBps > 0 the output first lands in the router, PAY_PORTION sends feeBps of it to feeRecipient and
   *  SWEEP sends the rest to `to` (at least amountOutMin minus the fee), all in one transaction: the way
   *  Uniswap's own interface charges its fee. */
  function swapTx({ key, zeroForOne, amountIn, amountOutMin, deadline, to, feeBps = 0, feeRecipient }) {
    const cin = zeroForOne ? key.currency0 : key.currency1, cout = zeroForOne ? key.currency1 : key.currency0;
    // ExactInputParams { Currency currencyIn; PathKey[] path; uint256[] minHopPriceX36; uint128 amountIn; uint128 amountOutMinimum }
    // PathKey { Currency intermediateCurrency; uint24 fee; int24 tickSpacing; IHooks hooks; bytes hookData }
    const pathKey = word(BigInt(cout)) + word(key.fee) + word(BigInt(key.tickSpacing)) + word(BigInt(key.hooks || NATIVE)) + word(0xa0) + word(0);
    const path = word(1) + word(0x20) + pathKey;                       // PathKey[] with one element
    const minHop = word(1) + word(0);                                  // no per-hop price floor (amountOutMinimum guards it)
    const struct = word(BigInt(cin)) + word(0xa0) + word(0xa0 + path.length / 2) + word(amountIn) + word(amountOutMin) + path + minHop;
    const p0 = "0x" + word(0x20) + struct;
    const p1 = "0x" + encode(["address", "uint256"], [cin, amountIn]);          // SETTLE_ALL(currencyIn, max)
    const fee = feeBps > 0 && feeRecipient;
    const p2 = fee
      ? "0x" + encode(["address", "address", "uint256"], [cout, ROUTER_SELF, 0])  // TAKE(currencyOut, router, everything)
      : "0x" + encode(["address", "uint256"], [cout, amountOutMin]);             // TAKE_ALL(currencyOut, min) -> sender
    const acts = "0x" + [A.SWAP_EXACT_IN, A.SETTLE_ALL, fee ? A.TAKE : A.TAKE_ALL].map((a) => a.toString(16).padStart(2, "0")).join("");
    const swapIn = "0x" + encode(["bytes", "bytes[]"], [acts, [p0, p1, p2]]);
    const cmds = [UR.V4_SWAP], inputs = [swapIn];
    if (fee) {
      cmds.push(UR.PAY_PORTION, UR.SWEEP);
      inputs.push("0x" + encode(["address", "address", "uint256"], [cout, feeRecipient, feeBps]));
      inputs.push("0x" + encode(["address", "address", "uint256"], [cout, to, amountOutMin * BigInt(10_000 - feeBps) / 10_000n]));
    }
    const commands = "0x" + cmds.map((c) => c.toString(16).padStart(2, "0")).join("");
    const data = "0x3593564c" + encode(["bytes", "bytes[]", "uint256"], [commands, inputs, deadline]);
    return { to: ROUTER, value: cin.toLowerCase() === NATIVE ? amountIn : 0n, data };
  }

  /** How much of a one-sided balance to swap so what's left plus what comes back fits the range ratio.
   *  have: raw amount of the token held; side 0 = holding token0. x0, x1: raw tokens per unit of liquidity at
   *  the current price; p: raw token1 per raw token0; fee: pool fee in millionths. Ignores price impact
   *  (small swaps); anything that doesn't fit is refunded or stays in the wallet. */
  function zapSplit(have, side, x0, x1, p, fee) {
    const f = 1 - fee / 1e6, h = Number(have);
    if (x0 === 0) return side === 0 ? h : 0;          // range is all token1
    if (x1 === 0) return side === 1 ? h : 0;          // range is all token0
    const r = x1 / x0;                                // token1 needed per token0
    return side === 0 ? h * r / (r + p * f) : h / (1 + r * f / p);
  }

  const erc20ApproveTx = (token, spender, amount = MAX256) => ({ to: token, value: 0n, data: SEL.erc20approve + encode(["address", "uint256"], [spender, amount]) });
  const permit2ApproveTx = (token, expiration, amount = MAX160, spender = POSM) => ({ to: PERMIT2, value: 0n, data: SEL.p2approve + encode(["address", "address", "uint160", "uint48"], [token, spender, amount, expiration]) });

  // ---------------------------------------------------------------- reads (calls go through `call(to, data)`)
  const callData = {
    slot0: (id) => [STATE_VIEW, SEL.getSlot0 + id.slice(2)],
    balance: (token, who) => [token, SEL.balanceOf + encode(["address"], [who])],
    erc20Allowance: (token, who) => [token, SEL.erc20allowance + encode(["address", "address"], [who, PERMIT2])],
    p2Allowance: (token, who, spender = POSM) => [PERMIT2, SEL.p2allowance + encode(["address", "address", "address"], [who, token, spender])],
    owner: (id) => [POSM, SEL.ownerOf + encode(["uint256"], [id])],
    position: (id) => [POSM, SEL.getPoolAndPositionInfo + encode(["uint256"], [id])],
    liquidity: (id) => [POSM, SEL.getPositionLiquidity + encode(["uint256"], [id])],
    svPosition: (pid, lo, hi, id) => [STATE_VIEW, SEL.sv_getPositionInfo + encode(["bytes32", "address", "int24", "int24", "bytes32"], [pid, POSM, lo, hi, "0x" + word(id)])],
    feeInside: (pid, lo, hi) => [STATE_VIEW, SEL.getFeeGrowthInside + encode(["bytes32", "int24", "int24"], [pid, lo, hi])],
  };
  const dec = {
    slot0: (h) => ({ sqrtPriceX96: W(h, 0), tick: Number(signed(W(h, 1), 24)) }),
    uint: (h, i = 0) => W(h, i),
    p2Allowance: (h) => ({ amount: W(h, 0), expiration: Number(W(h, 1)) }),
    owner: (h) => addrOf(W(h, 0)),
    /** (PoolKey, PositionInfo): info packs poolId(200) | tickUpper(24) | tickLower(24) | hasSubscriber(8) */
    position: (h) => {
      const info = W(h, 5);
      return {
        key: { currency0: addrOf(W(h, 0)), currency1: addrOf(W(h, 1)), fee: Number(W(h, 2)), tickSpacing: Number(signed(W(h, 3), 24)), hooks: addrOf(W(h, 4)) },
        tickLower: Number(signed(info >> 8n, 24)), tickUpper: Number(signed(info >> 32n, 24)),
      };
    },
    /** uncollected fees from StateView position info + fee growth inside */
    fees: (posHex, insideHex) => {
      const L = W(posHex, 0), l0 = W(posHex, 1), l1 = W(posHex, 2), g0 = W(insideHex, 0), g1 = W(insideHex, 1);
      return [((g0 - l0) & MAX256) * L / Q128, ((g1 - l1) & MAX256) * L / Q128];
    },
  };
  const transferLogsFilter = (owner) => ({ address: POSM, topics: [TRANSFER_TOPIC, null, "0x" + word(BigInt(owner))], fromBlock: "0x0", toBlock: "latest" });

  const LP = { POSM, PERMIT2, STATE_VIEW, NATIVE, ROUTER, swapTx, zapSplit, keccak256, encode, poolId, rangeTicks, amountsFor, liquidityFor, sqrtAtTick, toRaw,
    mintTx, decreaseTx, erc20ApproveTx, permit2ApproveTx, callData, dec, transferLogsFilter, MAX160 };
  root.LP = LP;
  if (typeof module !== "undefined") module.exports = LP;
})(typeof window !== "undefined" ? window : globalThis);
