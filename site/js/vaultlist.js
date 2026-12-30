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
   *  hidden: official, but config.js does not release it yet, or it has been replaced by a new one (`to`). It then shows only at its own
   *  address and to wallets with shares in it. */
  function entry(addr, factory, official = true) {
    const f = F.find((x) => !x.old && low(x.addr) === low(factory || ""));
    return f ? of(f, low(addr), official) : null;
  }
  const of = (f, addr, official) => ({ addr, factory: f.addr, old: f.old, official, exits: f.exits || C.exits, tag: f.tag || "", kind: f.kind || "", hidden: official && ((!!f.vaults && !f.vaults.includes(addr)) || C.moves.has(addr) || C.hide.has(addr)), to: C.moves.get(addr) || "" });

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

  /** the wallet's Auto-buy positions: its vault shares lie in a box of their own there. `shares`: what the box holds now.
   *  Closed ones only with `all` (something may be left in their box). Fails when the chain gives no answer.
   *  `any`: one that buys a pasted token (PactolusAutoBuyAny). Its own box owns a position in PactolusAutoBuy, and the shares lie there.
   *  `set`: its line in C.autoSets, `at`: the contract that takes its calls.
   *  `key` names a position on the page: every contract counts its own from 0 */
  const autos = async (me, all) => (!me ? [] : (await Promise.all(C.autoSets.flatMap((s) => [autosOne(s, me, all), autosAny(s, me, all)]))).flat());
  const boxShares = async (list) => {
    const b = await batchCall(list.map((p) => ({ to: p.vault, data: S.balance + enc.addr(p.parkedBox) })));
    if (b.some((y) => !y)) throw busy();
    list.forEach((p, i) => { p.shares = dec.uint(b[i]); });
  };
  async function autosAny(set, me, all) {
    if (!set.any) return [];
    const ask = async (to, sel, args) => { const r = await batchCall(args.map((x) => ({ to, data: sel + x }))); if (r.some((y) => !y)) throw busy(); return r; };
    const [r] = await ask(set.any, "0xf867d46b", [enc.addr(me)]), ids = Array.from({ length: Number(w(r, 1)) }, (_, i) => w(r, 2 + i));
    if (!ids.length) return [];
    const x = await ask(set.any, "0x99fbab88", ids.map((id) => enc.uint(id)));                              // positions(id)
    const list = ids.map((id, i) => ({ auto: true, any: true, set, at: set.any, key: set.any + ":" + id, id, open: w(x[i], 1) === 1n, cost: Number(w(x[i], 2)), vault: dec.addr(x[i], 3), box: dec.addr(x[i], 4), parkedId: w(x[i], 5), pool: "0x" + enc.uint(w(x[i], 6)), shares: 0n }))
      .filter((p) => all || p.open);
    if (!list.length) return [];
    const [y, k] = await Promise.all([ask(set.autoBuy, "0x99fbab88", list.map((p) => enc.uint(p.parkedId))), ask(set.any, "0xb5217bb4", list.map((p) => p.pool.slice(2)))]);      // positions(parkedId), pools(pool)
    list.forEach((p, i) => { p.seen = Number(w(y[i], 1)); p.parkedBox = dec.addr(y[i], 5); p.value = w(y[i], 6); p.keep = !w(x[ids.indexOf(p.id)], 6); p.raw = k[i]; p.target = dec.addr(k[i], 1); });   // target: 0x0 when it keeps HYPE
    await boxShares(list.filter((p) => p.open));
    return list;
  }
  async function autosOne(set, me, all) {
    const [r] = await batchCall([{ to: set.autoBuy, data: "0xf867d46b" + enc.addr(me) }]);                        // positionsOf(owner)
    if (!r) throw busy();
    const ids = Array.from({ length: Number(w(r, 1)) }, (_, i) => w(r, 2 + i));
    if (!ids.length) return [];
    const x = await batchCall(ids.map((id) => ({ to: set.autoBuy, data: "0x99fbab88" + enc.uint(id) })));         // positions(id)
    if (x.some((y) => !y)) throw busy();
    const list = ids.map((id, i) => ({ auto: true, set, at: set.autoBuy, key: set.autoBuy + ":" + id, id, value: w(x[i], 6), seen: Number(w(x[i], 1)), open: w(x[i], 2) === 1n, vault: dec.addr(x[i], 3), target: dec.addr(x[i], 4), box: dec.addr(x[i], 5), parkedBox: dec.addr(x[i], 5), shares: 0n }))
      .filter((p) => all || p.open), live = list.filter((p) => p.open);
    await boxShares(live);
    return list;
  }
  const T_DELIVERED = "0xeef17a3eb15c05e5f3b8c726623163db9649c94d2af845715bf6317ad0832f0e";   // Delivered(id, token, amount)
  /** what Auto-buy has sent to the wallet so far for these positions of one set: { id: Map(token -> raw amount) } */
  async function delivered(set, ids) {
    if (!ids.length) return {};
    const logs = await rpc("eth_getLogs", [{ address: set.autoBuy, topics: [T_DELIVERED, ids.map((id) => "0x" + enc.uint(id))], fromBlock: FROM_BLOCK, toBlock: "latest" }]), out = {};
    for (const l of logs) { const m = (out[BigInt(l.topics[1])] ||= new Map()), t = "0x" + l.topics[2].slice(26).toLowerCase(); m.set(t, (m.get(t) || 0n) + w(l.data, 0)); }
    return out;
  }

  const T_ROUTE = "0x86f951b76fce4985d4ef53478d03b46f25584532bc8810ab3b7484bc02442318";      // RouteSet(token, id, key, maxHype, maxFee, stepBps)
  const routeList = {};
  /** every token this Auto-buy ever had a swap for, removed ones too */
  const routed = (set) => (routeList[set.autoBuy] ||= rpc("eth_getLogs", [{ address: set.autoBuy, topics: [T_ROUTE], fromBlock: FROM_BLOCK, toBlock: "latest" }]).then((l) => [...new Set(l.map((x) => "0x" + x.topics[1].slice(26).toLowerCase()))]).catch((e) => { routeList[set.autoBuy] = null; throw e; }));

  const T_ANY = { opened: "0xcbe9b32da6a5ed9c215275030b3cea71c16c8002d43d05bded60e381ae273fdb", chosen: "0x0cbb1e069ecc9925a6d01584644f1b9469a4c6c62669e16c8ad3c152a6b07bea",
    bought: "0xc366b97e86774d8ac053419955fe808ee3325a3868e6703803b749757b3390c5", taken: "0x572bf2700ef5fb00bfe54da8c7e1d1aecd9045c4b4773d6e072399679ad54bdc" };
  /** the same for positions that buy pasted tokens: { id: { got: Map(token -> raw amount), pools: Set(every pool it ever had), tokens: Set(every token it bought) } } */
  async function anyStory(set, ids) {
    if (!ids.length) return {};
    const logs = await rpc("eth_getLogs", [{ address: set.any, topics: [Object.values(T_ANY), ids.map((id) => "0x" + enc.uint(id))], fromBlock: FROM_BLOCK, toBlock: "latest" }]), out = {};
    for (const l of logs) {
      const o = (out[BigInt(l.topics[1])] ||= { got: new Map(), pools: new Set(), tokens: new Set() }), t = "0x" + (l.topics[2] || "").slice(26).toLowerCase(), add = (a, n) => o.got.set(a, (o.got.get(a) || 0n) + n);
      if (l.topics[0] === T_ANY.opened) o.pools.add(l.topics[3]);
      else if (l.topics[0] === T_ANY.chosen) o.pools.add(l.topics[2]);
      else if (l.topics[0] === T_ANY.bought) { o.tokens.add(t); add(t, w(l.data, 1)); }
      else if (!BigInt(l.topics[2])) add(t, w(l.data, 0));          // HYPE that went to the wallet as it is
    }
    return out;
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

  /** how far a vault's range goes up and down from its middle, in words: ±16% for a narrow one, −39% / +65% for a wide one, where the two sides
   *  differ. Tells two vaults of the same pair apart; "" for a single-sided one */
  const reachTxt = (v) => {
    if (v.launch || v.single || !(v.upper > v.lower)) return "";
    const f = Math.pow(1.0001, (v.upper - v.lower) / 2), up = Math.round((f - 1) * 100), dn = Math.round((1 - 1 / f) * 100);
    return up - dn > 5 ? `−${dn}% / +${up}%` : `±${up}%`;
  };

  /** the Auto-buy contracts for this vault (a line of C.autoSets), or null: each accepts the vaults of its own factories only, never those of older ones */
  const autoSet = (v) => (C.v9on && v.v9 && C.autoSets.find((s) => s.factories.includes(low(v.entry?.factory || "")))) || null;
  const autoOk = (v) => !!autoSet(v);

  window.VLIST = { read, wanted, entry, named, find, orders, autos, delivered, anyStory, routed, sales, inUsdc, reachTxt, autoSet, autoOk, settled: () => scan || Promise.resolve(), scanning: () => !!scan };
})();
