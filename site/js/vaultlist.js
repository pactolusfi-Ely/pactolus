// Which vaults the site shows, for the app and the positions page (window.VLIST).
// Anybody can open vaults in our factories, so a list can hold thousands that are not ours. The site never asks for a whole
// list (`allVaults()` stops answering once it is too long): it reads it in pages and keeps only
//   - official vaults of the current factory, and
//   - vaults the connected wallet has shares in, wherever they are, so that a way out is always offered.
(() => {
  const C = window.PACTOLUS, { batchCall, rpc, enc, dec, W } = window.ETH;
  const S = { count: "0xa7c6a100", at: "0x8c64ea4a", all: "0x063effeb", official: "0x0b676d88", balance: "0x70a08231",
    ordersOf: "0xfaae3a6c", orders: "0xa85c38ef", triggered: "0xdfffcbdb" };
  const T_OFFICIAL = "0x602f2bd3d4accc0599d0fac860f8ebbd5f3e244cb5f93ead955b22dec0ce8b3e";   // OfficialSet(vault, on): only the factory's owner can cause it
  const PAGE = 500, FROM_BLOCK = "0x13c9000";
  const low = (a) => a.toLowerCase(), busy = () => new Error("The Elysium network is busy right now. Try again in a moment.");

  const current = [C.factory, C.factoryV5, ...(C.moreFactories || []), C.communityFactory, C.nestFactory].filter(Boolean);
  const F = [...current.map((addr) => ({ addr, old: false })), ...(C.legacyFactories || []).map((addr) => ({ addr, old: true }))]
    .map((f) => ({ ...f, list: [], checked: 0, count: 0, fixed: false }));
  let events = false;   // the current factory's official vaults are known from its events
  let who = null, held = new Map(), official = new Map();   // vault -> its factory entry

  /** the next page of a factory: the vaults' addresses, then which are official and which `me` holds shares in */
  async function page(fs, me) {
    const parts = fs.map((f) => {
      if (f.checked === f.list.length && f.list.length < f.count) f.want = Math.min(PAGE, f.count - f.list.length); else f.want = 0;
      return f;
    });
    const r = await batchCall(parts.flatMap((f) => Array.from({ length: f.want }, (_, i) => ({ to: f.addr, data: S.at + enc.uint(f.list.length + i) }))), PAGE);
    if (me !== who) return;
    let k = 0;
    for (const f of parts) for (let i = 0; i < f.want; i++) { const x = r[k++]; if (!x) throw busy(); f.list.push(dec.addr(x)); }
    const todo = parts.flatMap((f) => f.list.slice(f.checked, f.checked + PAGE).map((v) => [f, v]));
    const ask = todo.flatMap(([f, v]) => [...(f.old || (events && f === F[0]) ? [] : [{ f, v, to: f.addr, data: S.official + enc.addr(v) }]), ...(me ? [{ f, v, mine: true, to: v, data: S.balance + enc.addr(me) }] : [])]);
    const q = await batchCall(ask, PAGE);
    if (me !== who) return;
    ask.forEach(({ f, v, mine }, i) => { if (q[i] && dec.uint(q[i]) > 0n) (mine ? held : official).set(low(v), f); });
    for (const f of parts) f.checked = Math.min(f.list.length, f.checked + PAGE);
  }
  const unfinished = (f) => f.checked < f.list.length || f.list.length < f.count;

  /** V9: the official vaults straight from the factory's own events, however many others there are.
   *  The events only point at them: each one is asked on-chain whether it is official now. */
  async function fromEvents(f) {
    try {
      const logs = await rpc("eth_getLogs", [{ address: f.addr, topics: [T_OFFICIAL], fromBlock: FROM_BLOCK, toBlock: "latest" }]);
      const all = [...new Set(logs.map((l) => "0x" + l.topics[1].slice(26).toLowerCase()))];
      const r = await batchCall(all.map((v) => ({ to: f.addr, data: S.official + enc.addr(v) })));
      all.forEach((v, i) => { if (r[i] && dec.bool(r[i])) official.set(v, f); else if (r[i]) official.delete(v); });
      return official.size > 0;
    } catch { return false; }       // then the pages find them
  }

  /** V9: every vault the factory's owner ever named official, from the events alone. Whether one still is, the caller asks on-chain. */
  async function named() {
    const logs = await rpc("eth_getLogs", [{ address: C.factory, topics: [T_OFFICIAL], fromBlock: FROM_BLOCK, toBlock: "latest" }]);
    return [...new Set(logs.map((l) => "0x" + l.topics[1].slice(26).toLowerCase()))];
  }

  let scan = null, line = Promise.resolve();
  /** -> [{ addr, factory, old }]. Comes back after the first page; `onMore` is called when a later page adds a vault. */
  const read = (me, onMore) => { const p = line.then(() => readNow(me, onMore)); line = p.catch(() => {}); return p; };   // one at a time
  async function readNow(me, onMore) {
    me = me ? low(me) : null;
    if (me !== who) { who = me; held = new Map(); for (const f of F) f.checked = 0; }   // another wallet: look at every vault again
    const r = await batchCall(F.map((f) => ({ to: f.addr, data: S.count })));
    if (me !== who) return null;
    if (!r[0]) { const [x] = await batchCall([{ to: F[0].addr, data: S.count }]); if (!x) throw busy(); r[0] = x; }
    const noCount = F.filter((f, i) => { if (r[i]) f.count = Number(dec.uint(r[i])); return !r[i] && !f.fixed; });
    if (noCount.length) {   // V1 and V3 cannot count; only we could open vaults there, so their lists are short and final
      const l = await batchCall(noCount.map((f) => ({ to: f.addr, data: S.all })));
      noCount.forEach((f, i) => { if (l[i]) { f.list = dec.addrArray(l[i]); f.count = f.list.length; f.fixed = true; } });
    }
    events = !!C.v9on && await fromEvents(F[0]);
    if (me !== who) return null;
    const open = () => F.filter((f) => unfinished(f) && !(events && !me && f === F[0]));   // no wallet: the events were enough
    if (open().length && !scan) await page(open(), me);
    if (me !== who) return null;
    if (open().length && !scan) {
      scan = (async () => {
        for (let bad = 0; open().length && me === who;) {
          const had = held.size + official.size;
          try { await page(open(), me); bad = 0; } catch { if (++bad > 5) return; await new Promise((ok) => setTimeout(ok, 2000 * bad)); }
          if (me === who && held.size + official.size > had) onMore?.();
        }
      })().finally(() => { scan = null; if (me !== who) onMore?.(); });
    }
    return wanted();
  }
  const wanted = (extra = []) => {
    const m = new Map([...official, ...held]);
    for (const v of extra) if (!m.has(low(v))) { const f = F.find((x) => x.list.some((y) => low(y) === low(v))); if (f) m.set(low(v), f); }
    return [...m].map(([addr, f]) => ({ addr, factory: f.addr, old: f.old, official: official.has(addr) }));
  };

  const w = (hex, i) => BigInt("0x" + ((hex || "0x").slice(2 + 64 * i, 66 + 64 * i) || "0"));
  /** the wallet's open stop-loss / take-profit orders, in the current contract and in the earlier ones */
  async function orders(me) {
    const X = [C.exits, ...(C.oldExits || [])].filter(Boolean);
    if (!me || !X.length) return [];
    const ids = (await batchCall(X.map((to) => ({ to, data: S.ordersOf + enc.addr(me) })))).flatMap((r, k) =>
      (r ? Array.from({ length: Number(w(r, 1)) }, (_, i) => ({ exits: X[k], id: w(r, 2 + i) })) : []));
    const r = await batchCall(ids.flatMap((o) => [{ to: o.exits, data: S.orders + enc.uint(o.id) }, { to: o.exits, data: S.triggered + enc.uint(o.id) }]));
    return ids.map((o, i) => {
      const x = r[2 * i], v9 = C.v9on && o.exits === C.exits;
      return !x ? null : { ...o, v9, vault: "0x" + x.slice(2 + 64 + 24, 2 + 128).toLowerCase(), shares: w(x, 2), lo: w(x, 3), hi: w(x, 4), to1: w(x, 5) === 1n, cost: Number(w(x, 6)),
        armedAt: Number(w(x, 7)), trig: Number(w(r[2 * i + 1], 0)),
        ...(v9 ? { delay: Number(w(x, 8)), minLo: w(x, 9), minHi: w(x, 10), side: Number(w(x, 12)), confirmedAt: Number(w(x, 13)) } : {}) };
    }).filter((o) => o && o.shares > 0n);
  }

  const T_FIRED = "0x9ce3c3f767d514acd99b9f0ea540265dc891e2ae4b9b728ef262aaa8b572d0f9";   // Fired(id, owner, lower, amount0, amount1)
  /** V9: the wallet's stop-loss / take-profit sales of the last 30 days, newest first. Nice to know, so a busy node just means none. */
  async function sales(me) {
    if (!C.v9on || !me) return [];
    try {
      const logs = (await rpc("eth_getLogs", [{ address: C.exits, topics: [T_FIRED, null, "0x" + enc.addr(me)], fromBlock: FROM_BLOCK, toBlock: "latest" }])).slice(-5).reverse();
      const o = await batchCall(logs.map((l) => ({ to: C.exits, data: S.orders + enc.uint(BigInt(l.topics[1])) })));
      const at = await Promise.all(logs.map(async (l) => Number(l.blockTimestamp || (await rpc("eth_getBlockByNumber", [l.blockNumber, false])).timestamp)));
      return logs.map((l, i) => ({ vault: o[i] ? "0x" + o[i].slice(2 + 64 + 24, 2 + 128).toLowerCase() : "", at: at[i], stop: w(l.data, 0) === 1n, a0: w(l.data, 1), a1: w(l.data, 2) }))
        .filter((x) => Date.now() / 1000 - x.at < 30 * 86400);
    } catch { return []; }
  }

  window.VLIST = { read, wanted, named, orders, sales, settled: () => scan || Promise.resolve(), scanning: () => !!scan };
})();
