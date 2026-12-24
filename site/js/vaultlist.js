// Which vaults the site shows, for the app and the positions page (window.VLIST).
// Anybody can open vaults in our factories, so a list can hold thousands that are not ours. The site never asks for a whole
// list (`allVaults()` stops answering once it is too long): it reads it in pages and keeps only
//   - official vaults of the current factory (with V9: also of the further ones in config.js, `v9.more`), and
//   - vaults the connected wallet has shares in, wherever they are, so that a way out is always offered.
(() => {
  const C = window.PACTOLUS, { batchCall, rpc, enc, dec, W } = window.ETH;
  const S = { count: "0xa7c6a100", at: "0x8c64ea4a", all: "0x063effeb", official: "0x0b676d88", balance: "0x70a08231",
    ordersOf: "0xfaae3a6c", orders: "0xa85c38ef", triggered: "0xdfffcbdb" };
  const T_OFFICIAL = "0x602f2bd3d4accc0599d0fac860f8ebbd5f3e244cb5f93ead955b22dec0ce8b3e";   // OfficialSet(vault, on): only the factory's owner can cause it
  const PAGE = 500, FROM_BLOCK = "0x13c9000";
  const low = (a) => a.toLowerCase(), busy = () => new Error("The Elysium network is busy right now. Try again in a moment.");

  // V9: every current factory has its own stop-loss contract; `tag` is the exchange's name, for the further ones
  const EXITS = C.v9on ? [...new Map([C.exits, ...C.v9more.map((m) => m.exits)].map((a) => [low(a), a])).values()] : [];
  const extra = new Map((C.v9more || []).map((m) => [low(m.factory), { exits: m.exits, tag: m.name, kind: m.kind, vaults: m.vaults }]));
  const current = [C.factory, C.factoryV5, ...(C.moreFactories || []), C.communityFactory, C.nestFactory].filter(Boolean);
  const F = [...current.map((addr) => ({ addr, old: false, ...extra.get(low(addr)) })), ...(C.legacyFactories || []).map((addr) => ({ addr, old: true }))]
    .map((f) => ({ ...f, list: [], checked: 0, count: 0, fixed: false }));
  let events = new Set();   // the V9 factories whose official vaults are known from their events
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
    const ask = todo.flatMap(([f, v]) => [...(f.old || events.has(f) ? [] : [{ f, v, to: f.addr, data: S.official + enc.addr(v) }]), ...(me ? [{ f, v, mine: true, to: v, data: S.balance + enc.addr(me) }] : [])]);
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
      return [...official.values()].includes(f);
    } catch { return false; }       // then the pages find them
  }

  /** V9: every vault a current factory's owner ever named official, from the events alone. Whether one still is, the caller asks on-chain. */
  async function named() {
    const at = F.filter((f) => !f.old).map((f) => f.addr);
    const logs = await rpc("eth_getLogs", [{ address: at.length > 1 ? at : at[0], topics: [T_OFFICIAL], fromBlock: FROM_BLOCK, toBlock: "latest" }]);
    return [...new Map(logs.map((l) => { const e = entry("0x" + l.topics[1].slice(26).toLowerCase(), l.address); return [e?.addr, e]; })).values()].filter(Boolean);
  }
  /** the current factory that names this address official now, asked directly: finds a new vault at once, also when a node's events are behind. Null: none does */
  async function find(addr) {
    const at = F.filter((f) => !f.old), r = await batchCall(at.map((f) => ({ to: f.addr, data: S.official + enc.addr(addr) })));
    const f = at.find((x, i) => r[i] && dec.bool(r[i]));
    if (!f && r.some((x) => !x)) throw busy();
    return f ? of(f, low(addr), true) : null;
  }
  /** what the site knows about a vault of a current factory, before asking the chain (null: not one of our factories).
   *  hidden: official, but config.js does not release it yet. It then shows only at its own address and to wallets with shares in it. */
  function entry(addr, factory, official = true) {
    const f = F.find((x) => !x.old && low(x.addr) === low(factory || ""));
    return f ? of(f, low(addr), official) : null;
  }
  const of = (f, addr, official) => ({ addr, factory: f.addr, old: f.old, official, exits: f.exits || C.exits, tag: f.tag || "", kind: f.kind || "", hidden: official && !!f.vaults && !f.vaults.includes(addr) });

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
    const v9 = C.v9on ? F.filter((f) => !f.old) : [], known = await Promise.all(v9.map(fromEvents));
    events = new Set(v9.filter((f, i) => known[i]));
    if (me !== who) return null;
    const open = () => F.filter((f) => unfinished(f) && !(!me && events.has(f)));   // no wallet: the events were enough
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
    return [...m].map(([addr, f]) => of(f, addr, official.has(addr)));
  };

  const w = (hex, i) => BigInt("0x" + ((hex || "0x").slice(2 + 64 * i, 66 + 64 * i) || "0"));
  /** the wallet's open stop-loss / take-profit orders, in the current contract and in the earlier ones */
  async function orders(me) {
    const X = [...(C.v9on ? EXITS : [C.exits]), ...(C.oldExits || [])].filter(Boolean);
    if (!me || !X.length) return [];
    const ids = (await batchCall(X.map((to) => ({ to, data: S.ordersOf + enc.addr(me) })))).flatMap((r, k) =>
      (r ? Array.from({ length: Number(w(r, 1)) }, (_, i) => ({ exits: X[k], id: w(r, 2 + i) })) : []));
    const r = await batchCall(ids.flatMap((o) => [{ to: o.exits, data: S.orders + enc.uint(o.id) }, { to: o.exits, data: S.triggered + enc.uint(o.id) }]));
    return ids.map((o, i) => {
      const x = r[2 * i], v9 = EXITS.includes(o.exits);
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
      const logs = (await rpc("eth_getLogs", [{ address: EXITS.length > 1 ? EXITS : C.exits, topics: [T_FIRED, null, "0x" + enc.addr(me)], fromBlock: FROM_BLOCK, toBlock: "latest" }])).slice(-5).reverse();
      const o = await batchCall(logs.map((l) => ({ to: l.address, data: S.orders + enc.uint(BigInt(l.topics[1])) })));
      const at = await Promise.all(logs.map(async (l) => Number(l.blockTimestamp || (await rpc("eth_getBlockByNumber", [l.blockNumber, false])).timestamp)));
      return logs.map((l, i) => ({ vault: o[i] ? "0x" + o[i].slice(2 + 64 + 24, 2 + 128).toLowerCase() : "", at: at[i], stop: w(l.data, 0) === 1n, a0: w(l.data, 1), a1: w(l.data, 2) }))
        .filter((x) => Date.now() / 1000 - x.at < 30 * 86400);
    } catch { return []; }
  }

  /** a V9 vault whose first token is USDC (USDC / WHYPE): its prices are shown the usual way round, in USDC */
  const USDC = "0xb47c4c8f73f009cc0c0d3f92b388d13e293f0b65";
  const inUsdc = (v) => !!v.v9 && low(v.c0) === USDC && low(v.c1) !== USDC;

  window.VLIST = { read, wanted, entry, named, find, orders, sales, inUsdc, settled: () => scan || Promise.resolve(), scanning: () => !!scan };
})();
