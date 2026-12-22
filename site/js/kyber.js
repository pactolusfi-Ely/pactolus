// KyberSwap: read the call its API built, before a wallet is asked to approve or sign anything.
// The router is MetaAggregationRouterV2. On Elysium its code is byte for byte the verified build on Ink
// (chain 57073), apart from the wrapped-HYPE address, so this layout comes from that verified source:
//   swap((address callTarget, address approveTarget, bytes targetData, Desc desc, bytes clientData))
//   swapSimpleMode(address caller, Desc desc, bytes executorData, bytes clientData)
//   Desc = (address srcToken, address dstToken, address[] srcReceivers, uint256[] srcAmounts, address[] feeReceivers,
//           uint256[] feeAmounts, address dstReceiver, uint256 amount, uint256 minReturnAmount, uint256 flags, bytes permit)
// The router enforces minReturnAmount on what dstReceiver gets after our fee, whatever the route inside does. So with
// these fields right, a bad route can only fail. Anything that isn't recognised is refused.
(() => {
  const NATIVE = "0x0000000000000000000000000000000000000000";
  const KNATIVE = "0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee";
  const SWAP = "e21fd0e9", SIMPLE = "8af033fb";
  const F_SIMPLE = 0x20n, F_FEE_ON_OUT = 0x40n, F_FEE_IN_BPS = 0x80n;
  const F_API = 0x200n;                                  // Kyber's API always sets it; the router doesn't read it
  const lc = (x) => String(x || "").toLowerCase();
  const checked = new WeakSet();

  const WORDS = {
    router: "it goes to a different contract", form: "it can't be read", token: "the tokens are different", amount: "the amount is different",
    recipient: "it pays out to another address", minimum: "its minimum is lower than the one shown", fee: "the fee is different",
    value: "it asks for a different amount of HYPE", permit: "it carries an extra permission", flags: "it uses an unknown option",
  };
  function refuse(field) {
    throw Object.assign(new Error(`KyberSwap's answer doesn't match your swap: ${WORDS[field]}. Nothing was sent.`), { refused: field });
  }

  /** ABI reader over the arguments. `base` is the start of the enclosing tuple, `i` the word in it. */
  function reader(hex) {
    const size = hex.length / 2;
    const word = (at) => { if (at < 0 || at + 32 > size) refuse("form"); return BigInt("0x" + hex.slice(at * 2, at * 2 + 64)); };
    const small = (at) => { const v = word(at); if (v > BigInt(size)) refuse("form"); return Number(v); };   // offsets and lengths
    const addrAt = (at) => { const v = word(at); if (v >> 160n) refuse("form"); return "0x" + v.toString(16).padStart(40, "0"); };
    const list = (base, i, read) => {
      const at = base + small(base + 32 * i), n = small(at);
      if (n > 64) refuse("form");
      return Array.from({ length: n }, (_, k) => read(at + 32 + 32 * k));
    };
    return {
      uint: (base, i) => word(base + 32 * i), addr: (base, i) => addrAt(base + 32 * i),
      tuple: (base, i) => base + small(base + 32 * i),
      addrs: (base, i) => list(base, i, addrAt), uints: (base, i) => list(base, i, word),
      bytesLen: (base, i) => { const at = base + small(base + 32 * i), n = small(at); if (at + 32 + n > size) refuse("form"); return n; },
    };
  }

  /** the fields that decide what a swap can do, or a refusal */
  function decode(data) {
    if (typeof data !== "string" || !/^0x[0-9a-fA-F]{8,}$/.test(data) || data.length % 2) refuse("form");
    const sel = lc(data.slice(2, 10)), r = reader(data.slice(10));
    let at, simple;
    if (sel === SWAP) {
      const e = r.tuple(0, 0);
      r.addr(e, 0); r.addr(e, 1); if (!r.bytesLen(e, 2)) refuse("form"); at = r.tuple(e, 3); r.bytesLen(e, 4); simple = false;
    } else if (sel === SIMPLE) {
      r.addr(0, 0); at = r.tuple(0, 1); if (!r.bytesLen(0, 2)) refuse("form"); r.bytesLen(0, 3); simple = true;
    } else refuse("form");
    const d = { tokenIn: r.addr(at, 0), tokenOut: r.addr(at, 1), payTo: r.addrs(at, 2), payAmounts: r.uints(at, 3), feeTo: r.addrs(at, 4),
      feeAmounts: r.uints(at, 5), recipient: r.addr(at, 6), amount: r.uint(at, 7), minimum: r.uint(at, 8), flags: r.uint(at, 9), permit: r.bytesLen(at, 10) };
    d.simple = simple || (d.flags & F_SIMPLE) !== 0n;
    return d;
  }

  /** Check a /route/build answer against the swap the user asked for; returns the transaction to send, frozen.
   *  want: { router, tokenIn, tokenOut (0x0 = HYPE), wrapped, amountIn, minOut, account, feeBps, feeTo } */
  function check(built, want) {
    const kAddr = (a) => (lc(a) === NATIVE ? KNATIVE : lc(a));
    const src = kAddr(want.tokenIn), dst = kAddr(want.tokenOut), native = src === KNATIVE, value = native ? want.amountIn : 0n;
    if (!built || lc(built.routerAddress) !== lc(want.router)) refuse("router");
    const d = decode(built.data);
    if (d.tokenIn !== src || d.tokenOut !== dst) refuse("token");
    if (d.amount !== want.amountIn) refuse("amount");
    if (d.recipient !== lc(want.account)) refuse("recipient");
    // Kyber rounds its own quote down by up to 2 units of the smallest denomination before taking the slippage off.
    // Allow that and no more: at most 3 units, and never more than 0.01%.
    const tiny = want.minOut / 10_000n, slack = tiny < 3n ? tiny : 3n;
    if (want.minOut <= 0n || d.minimum <= 0n || d.minimum + slack < want.minOut) refuse("minimum");
    // what is pulled from the wallet up front: exactly the amount (simple mode pays the pools itself, HYPE comes as value)
    if (d.payTo.length !== d.payAmounts.length) refuse("form");
    const pulled = d.payAmounts.reduce((a, b) => a + b, 0n);
    if (native ? d.payTo.length : d.simple ? d.payTo.length && pulled !== want.amountIn : pulled !== want.amountIn) refuse("amount");
    if (native && d.simple) refuse("form");
    // our fee, taken from the output in basis points; wrapping and unwrapping HYPE is free
    const wrap = [src, dst].includes(KNATIVE) && [src, dst].includes(lc(want.wrapped));
    let known = F_API | F_SIMPLE;
    if (d.feeTo.length || d.feeAmounts.length || (want.feeBps > 0 && !wrap)) {
      if (d.feeTo.length !== 1 || d.feeAmounts.length !== 1 || !(want.feeBps > 0) || d.feeTo[0] !== lc(want.feeTo) || d.feeAmounts[0] !== BigInt(want.feeBps)
        || (d.flags & (F_FEE_ON_OUT | F_FEE_IN_BPS)) !== (F_FEE_ON_OUT | F_FEE_IN_BPS)) refuse("fee");
      known |= F_FEE_ON_OUT | F_FEE_IN_BPS;
    }
    if (d.flags & ~known) refuse("flags");
    if (d.permit) refuse("permit");
    if (!/^\d+$/.test(String(built.transactionValue)) || BigInt(built.transactionValue) !== value) refuse("value");
    const tx = Object.freeze({ to: want.router, data: built.data, value, from: lc(want.account) });
    checked.add(tx);
    return tx;
  }

  window.KYBER = { check, decode, isChecked: (tx) => checked.has(tx) };
})();
