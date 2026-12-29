// Minimal chain layer: JSON-RPC reads, hand-rolled ABI encoding for the few calls we need,
// and EIP-6963 browser-extension wallet discovery. No dependencies.
(() => {
  const C = window.PACTOLUS;

  // The public Elysium node (Conduit) allows only a few calls per burst per visitor. So: every read goes
  // through Multicall3 (one eth_call for up to 120 reads), calls are queued one at a time, and anything the
  // node pushes back on is retried with backoff instead of reaching the user.
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const MULTICALL3 = "0xca11bde05977b3631167028862be2a173976ca11";
  const isRateLimit = (e) => /rate limit|too many|exceeded|busy|429|timeout|failed to fetch|network/i.test(String(e?.message || e));
  let rpcId = 0;
  // up to LANES requests at a time, first come first served; what does not fit waits its turn
  const LANES = 6, waiting = [];
  let busy = 0;
  const lane = () => (busy < LANES ? (busy++, Promise.resolve()) : new Promise((ok) => waiting.push(ok)));
  const leave = () => (waiting.length ? waiting.shift()() : busy--);

  // ---- two ways to the same chain. Reads start at the site's relay. When it has not answered after SLOW, or answers badly, the
  // same read also goes to the network's public address and the first good answer counts. Whoever was quick is asked first for
  // KEEP; after that one small question in the background finds out whether the relay is well again. Transactions never come here.
  const SLOW = 1200, KEEP = 90_000, TRIES = 6, SPARE_LANES = 3;
  const RELAY = { url: C.rpc, seen: 0, rest: 0, fails: 0 }, SPARE = C.rpcSpare && C.rpcSpare !== C.rpc ? { url: C.rpcSpare, seen: 0, rest: 0, fails: 0, chain: null, spare: true } : null;
  const NOTE = "pactolus.rpc", note = { get: () => { try { return Number(sessionStorage.getItem(NOTE)) || 0; } catch { return 0; } },
    set: (t) => { try { t ? sessionStorage.setItem(NOTE, t) : sessionStorage.removeItem(NOTE); } catch {} } };
  let spareUntil = SPARE && note.get() > Date.now() ? Math.min(note.get(), Date.now() + KEEP) : 0, asking = false, spareBusy = 0;
  const spareQueue = [];
  const prefer = (e) => { if (SPARE) note.set(spareUntil = e.spare ? Date.now() + KEEP : 0); };

  /** the newest block any answer came from. A read that starts now must not be answered from an older one. */
  let newest = 0, newestAt = 0, says = false;      // says: the answers name their block
  /** false: no block of this chain can be that far ahead (about 10 a second), so the answer is not trusted */
  function saw(e, block) {
    if (newest && block > newest + 20_000 + (Date.now() - newestAt) / 1000 * 40) return false;
    if (e) e.seen = Math.max(e.seen, block);
    if (block > newest) { newest = block; newestAt = Date.now(); }
    return true;
  }

  // `again`: not a real answer, worth another try there or elsewhere. Anything else the node says (a revert) is an answer.
  const again = (m, x) => Object.assign(new Error(m), { again: true }, x);
  const isNodeTrouble = /header not found|unknown block|block not found|internal error|not available|unavailable|temporar|upstream|gateway|missing trie/i;

  async function rawRpc(e, method, params, stop) {
    // a request the node never answers must not hold up the reads behind it
    // (plain text to the public address: the browser then sends the read at once instead of asking for permission before each one)
    const end = new AbortController(), t = setTimeout(() => end.abort(), 20_000), halt = () => end.abort();
    stop?.addEventListener("abort", halt);
    try {
      let r, d;
      try {
        r = await fetch(e.url, { method: "POST", headers: { "content-type": e.spare ? "text/plain" : "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: ++rpcId, method, params }),
          signal: end.signal, ...(e.spare ? { credentials: "omit", referrerPolicy: "no-referrer" } : {}) });
        if (r.status !== 429) d = await r.json();
      } catch (x) { throw again(end.signal.aborted ? `RPC ${method} stalled` : `no answer: ${x?.message || x}`, { stalled: end.signal.aborted }); }
      if (r.status === 429) throw again("rate limit (429)", { limit: true });
      if (!d || typeof d !== "object" || !(d.error || "result" in d)) throw again("not an answer");
      if (d.error) {   // keep the revert data: callers map custom-error selectors to plain words
        const data = typeof d.error.data === "string" ? d.error.data : d.error.data?.data, m = d.error.message || "RPC error", limit = !/revert|logs count|narrow/i.test(m) && isRateLimit(m);      // too many logs at once: the same question again does not help
        throw Object.assign(new Error(m + (data ? ` [${data}]` : "")), { code: d.error.code, data, limit, again: !data && !/revert/i.test(m) && (limit || !r.ok || isNodeTrouble.test(m)) });   // !r.ok: turned away (403, over a spend limit), not the chain's answer
      }
      if (!r.ok) throw again(`HTTP ${r.status}`);
      if (method === "eth_call" && !/^0x([0-9a-f]{2})*$/i.test(d.result)) throw again("not an answer");
      return d.result;
    } finally { clearTimeout(t); stop?.removeEventListener("abort", halt); }
  }

  /** ask one of the two once: the right chain, not behind `floor`, and a good answer */
  async function ask(e, method, params, floor, use, stop) {
    if (e.spare && spareBusy >= SPARE_LANES) await new Promise((ok) => spareQueue.push(ok)); else if (e.spare) spareBusy++;
    try {
      if (stop.aborted) throw again("not needed any more");
      const chain = e.spare ? (e.chain ||= rawRpc(e, "eth_chainId", []).catch((x) => { e.chain = null; throw x; })) : C.chainId;   // asked once, alongside
      if (e.spare) chain.catch(() => {});
      const right = async (x) => { if (Number(await chain) !== C.chainId) { e.off = true; throw again("another chain", { stalled: true }); } return x; };
      // answers that do not say their block: the node must have reached `floor` first
      if (!use && floor > e.seen && method !== "eth_getTransactionReceipt") {
        const b = Number(await right(await rawRpc(e, "eth_blockNumber", [], stop)));
        if (!(b > 0) || !saw(e, b)) throw again("not an answer");
        if (b < floor) throw again("behind", { behind: true });
      }
      const r = await right(await rawRpc(e, method, params, stop)), got = use ? use(r, floor, e) : r;
      e.fails = 0;
      return got;
    } finally { if (e.spare) spareQueue.length ? spareQueue.shift()() : spareBusy--; }
  }

  /** one read, from whichever of the two is first with a good answer */
  function read(method, params, use) {
    const floor = newest, spareFirst = SPARE && !SPARE.off && spareUntil > 0, first = spareFirst ? SPARE : RELAY, other = spareFirst ? RELAY : SPARE;
    if (spareFirst && Date.now() > spareUntil) checkRelay();
    return new Promise((ok, no) => {
      const stop = new AbortController(), from = Date.now();
      let open = 0, done = false, second = null;
      const end = (f, x) => { if (done) return; done = true; clearTimeout(timer); stop.abort(); f(x); };
      const helper = () => { if (!done && other && !other.off && !second) { second = true; run(other); } };
      async function run(e) {
        open++;
        for (let i = 0; !done; i++) {
          const pause = e.rest - Date.now();
          if (pause > 0) { if (e === first) helper(); await sleep(pause + Math.random() * 200); if (done) return; }
          try {
            const r = await ask(e, method, params, floor, use, stop.signal);
            if (!done && e !== first && first.rest < Date.now()) prefer(e);      // not when the other one only asked for a pause
            return end(ok, r);
          } catch (x) {
            if (done) return;
            if (!x.again) return end(no, x);                      // the chain's own answer, a revert for example
            if (x.limit && e.rest < Date.now()) e.rest = Date.now() + Math.min(16_000, 1000 * 2 ** e.fails++);
            if (e === first) helper();
            if (x.stalled || i >= TRIES || Date.now() - from > 30_000) break;
            if (!x.limit) await sleep(x.behind ? 300 : 500 * 2 ** i + Math.random() * 300);
          }
        }
        if (!--open) end(no, new Error("The Elysium network is busy right now. Wait a few seconds and try again."));
      }
      const timer = setTimeout(helper, SLOW);
      run(first);
    });
  }

  /** the time with the public address is over: is the relay quick again? Reads stay where they are until it says so itself. */
  function checkRelay() {
    spareUntil = Date.now() + KEEP;
    if (asking) return;
    asking = true;
    const stop = new AbortController(), t = setTimeout(() => stop.abort(), SLOW);
    rawRpc(RELAY, "eth_blockNumber", [], stop.signal).then((b) => { if (Number(b) > 0) { saw(RELAY, Number(b)); RELAY.rest = RELAY.fails = 0; prefer(RELAY); } }, () => prefer(SPARE))
      .finally(() => { clearTimeout(t); asking = false; });
  }

  /** one JSON-RPC call, queued behind the others */
  async function rpc(method, params, use) {
    await lane();
    try { return await read(method, params, use); } finally { leave(); }
  }

  // aggregate3((address target, bool allowFailure, bytes callData)[]) -> (bool success, bytes returnData)[]
  const w32 = (n) => BigInt(n).toString(16).padStart(64, "0");
  function encAggregate3(calls) {
    let off = 32 * calls.length, head = "", tail = "";
    for (const c of calls) {
      const d = c.data.replace(/^0x/, ""), len = d.length / 2;
      const t = c.to.replace(/^0x/, "").toLowerCase().padStart(64, "0") + w32(1) + w32(96) + w32(len) + d.padEnd(Math.ceil(len / 32) * 64, "0");
      head += w32(off); tail += t; off += t.length / 2;
    }
    return "0x82ad56cb" + w32(32) + w32(calls.length) + head + tail;
  }
  function decAggregate3(hex) {
    const h = hex.slice(2), W = (o) => parseInt(h.slice(o * 2, o * 2 + 64).slice(-12), 16); // offsets/lengths fit in 48 bits
    const base = W(0), n = W(base), out = [];
    if (!(n * 64 <= h.length)) throw new Error("not a list");
    for (let i = 0; i < n; i++) {
      const t = base + 32 + W(base + 32 + 32 * i);
      const ok = W(t) !== 0, bo = t + W(t + 32), len = W(bo);
      out.push(ok && len ? "0x" + h.slice((bo + 32) * 2, (bo + 32 + len) * 2) : null);
    }
    return out;
  }

  const BLOCK = { to: "0x0000000000000000000000000000000000000064", data: "0xa3b1b31d" };   // Elysium's own block number: every answer says how new it is
  /** calls: [{to, data}] -> results (hex, or null where that call reverted). One eth_call per 120 reads. */
  async function batchCall(calls, size = 120) {
    const chunks = Array.from({ length: Math.ceil(calls.length / size) }, (_, k) => calls.slice(k * size, (k + 1) * size));
    const got = await Promise.all(chunks.map((c) => rpc("eth_call", [{ to: MULTICALL3, data: encAggregate3([...c, BLOCK]) }, "latest"], (hex, floor, e) => {
      let r = null;
      try { r = decAggregate3(hex); } catch {}
      if (r?.length !== c.length + 1) throw again("not an answer");
      const block = Number(r.pop() || 0);                         // 0: this chain never says (a local fork)
      if (!block && says) throw again("not an answer");
      if (block) says = true;
      if (block && !saw(e, block)) throw again("not an answer");
      if (block && block < floor) throw again("behind", { behind: true });
      return r;
    })));
    return got.flat();
  }

  // ---- ABI helpers (static types only)
  const pad = (h) => h.replace(/^0x/, "").padStart(64, "0");
  const enc = {
    uint: (v) => pad(BigInt(v).toString(16)),
    addr: (a) => pad(a.toLowerCase()),
    bool: (b) => pad(b ? "1" : "0"),
  };
  const words = (hex) => (hex || "0x").slice(2).match(/.{64}/g) || [];
  const dec = {
    uint: (hex, i = 0) => BigInt("0x" + (words(hex)[i] || "0")),
    int: (hex, i = 0) => {
      const v = BigInt("0x" + (words(hex)[i] || "0"));
      return v >= 1n << 255n ? v - (1n << 256n) : v;
    },
    addr: (hex, i = 0) => "0x" + (words(hex)[i] || "").slice(24),
    bool: (hex, i = 0) => BigInt("0x" + (words(hex)[i] || "0")) !== 0n,
    string: (hex) => {
      try {
        const b = hex.slice(2);
        if (b.length === 64) return decodeURIComponent(b.replace(/(00)+$/, "").replace(/../g, "%$&"));
        const off = Number(BigInt("0x" + b.slice(0, 64))) * 2;
        const len = Number(BigInt("0x" + b.slice(off, off + 64))) * 2;
        return decodeURIComponent(b.slice(off + 64, off + 64 + len).replace(/../g, "%$&"));
      } catch { return "?"; }
    },
    addrArray: (hex) => {
      const w = words(hex);
      const n = Number(BigInt("0x" + (w[1] || "0")));
      return w.slice(2, 2 + n).map((x) => "0x" + x.slice(24));
    },
  };

  const SEL = {
    allVaults: "0x063effeb", currency0: "0x79f1232b", currency1: "0x10d737b8", fee: "0xddca3f43",
    tickSpacing: "0xd0c93a7c", hooks: "0xcd7033c4", lower: "0xb951486d", upper: "0x4bdf4a6d",
    getTotalAmounts: "0xc4a7761e", totalSupply: "0x18160ddd", sqrtPrice: "0xb83d2683",
    positionLiquidity: "0x7211dc36", maxTotalSupply: "0x2ab4d052", paused: "0x5c975abb",
    name: "0x06fdde03", symbol: "0x95d89b41", balanceOf: "0x70a08231", performanceFeeBps: "0xb9d4e879",
    refUpdatedAt: "0x3b0b3260", maxRefAge: "0x777a8e5b", pendingFees: "0x224438d1",
    allowance: "0xdd62ed3e", approve: "0x095ea7b3", deposit: "0xfad3cc4b", withdraw: "0xd331bef7",
    // our vaults on v3-style pools (kind "cl")
    pool: "0x16f0115b", params: "0xcff0ab96", withdrawCL: "0x1708deda",
    decimals: "0x313ce567",
    // v4 vaults + factory
    limitLower: "0x51e87af7", limitUpper: "0x0f35bcac", limitLiquidity: "0xde961d93", creator: "0x02d05d3f",
    official: "0x0b676d88", opened: "0x5ecc1bac", createdAt: "0x9095fc0f", WARMUP: "0x97ee18cf", createVault: "0xe60a778b", creatorShareBps: "0xb1a25c94",
    // V5 single-sided (launch) vaults + factory
    side: "0x8475c028", launcher: "0x16eebd1e", hookUsable: "0x0ef1c1a9", createLaunchVault: "0x65e40ecc",
    trailing: "0x35d5bb60",
    // V5.2 single-sided modes
    createLaunchVault52: "0xcdfe8624", mode: "0x295a5212", closed: "0x597e1fb5",
    buyLower: "0x3d29715f", buyUpper: "0x0649873f", buyLiquidity: "0x8de03655",
    // V6 two-sided (any-ratio deposits) + white-label
    pricer: "0xa6138ed9", createVaultFor: "0xb9a99cfc", partnerOf: "0xe32c25b8",
    // V7 (income mode, pool switch; module = delegatecall code)
    module: "0xb86d5298",
    // the new V9 contracts: locked() tells a vault of theirs, older ones do not have it
    locked: "0xcf309012", oneSidedFee: "0x04ddb62e", incomeOf: "0x9b03bea6",
  };

  // ---- EIP-6963 wallets
  const wallets = new Map();
  window.addEventListener("eip6963:announceProvider", (e) => {
    const { info, provider } = e.detail;
    wallets.set(info.uuid, { info, provider });
    document.dispatchEvent(new CustomEvent("pactolus:wallets"));
  });
  window.dispatchEvent(new Event("eip6963:requestProvider"));

  const W = { provider: null, address: null, name: null };

  const KEY = "pactolus.wallet";
  const store = { get: () => { try { return localStorage.getItem(KEY); } catch { return null; } },
    set: (v) => { try { v ? localStorage.setItem(KEY, v) : localStorage.removeItem(KEY); } catch {} } };

  const listening = new WeakSet();
  function adopt(w, address) {
    Object.assign(W, { provider: w.provider, address: address.toLowerCase(), name: w.info.name });
    // one listener per wallet, and only the wallet in use may change the page's account
    if (!listening.has(w.provider)) listening.add(w.provider) && w.provider.on?.("accountsChanged", (a) => {
      if (W.provider !== w.provider) return;
      W.address = a[0]?.toLowerCase() || null;
      if (!W.address) store.set(null);
      document.dispatchEvent(new CustomEvent("pactolus:account"));
    });
    document.dispatchEvent(new CustomEvent("pactolus:account"));
  }

  async function connect(uuid) {
    const w = wallets.get(uuid) || (window.ethereum && { info: { name: "Browser wallet", rdns: "injected" }, provider: window.ethereum });
    if (!w) throw new Error("No browser wallet found. Install one (Rabby, MetaMask…) and reload.");
    let [address] = await w.provider.request({ method: "eth_requestAccounts" });
    store.set(w.info.rdns || "injected");
    await ensureChain(w.provider);
    try { address = (await w.provider.request({ method: "eth_accounts" }))[0] || address; } catch {}   // it may have changed meanwhile
    if (!address) throw new Error("The wallet did not share an account.");
    adopt(w, address);
  }

  // ---- WalletConnect (phone wallets via QR / app link). The library loads only when it is used.
  const WC_INFO = { name: "WalletConnect", rdns: "walletconnect" };
  let wcLib = null, wcProv = null;
  function loadWC() {
    if (!wcLib) wcLib = new Promise((res, rej) => {
      const s = document.createElement("script");
      s.src = "js/vendor/walletconnect.js?v=2.26.2";
      s.onload = () => (window.WCKit ? res(window.WCKit) : rej(new Error("WalletConnect failed to load.")));
      s.onerror = () => { wcLib = null; rej(new Error("WalletConnect failed to load. Check your connection.")); };
      document.head.appendChild(s);
    });
    return wcLib;
  }
  async function wcProvider() {
    if (wcProv) return wcProv;
    const { EthereumProvider } = await loadWC();
    wcProv = await EthereumProvider.init({
      projectId: C.wcProjectId,
      showQrModal: false,
      optionalChains: [C.chainId],
      rpcMap: { [C.chainId]: C.rpc },
      metadata: {
        name: "Pactolus", description: "Uniswap v4 liquidity vaults on Elysium",
        url: location.origin, icons: [location.origin + "/assets/mark-256.png"],
      },
    });
    wcProv.on("disconnect", () => { if (W.provider === wcProv) disconnect(); });
    return wcProv;
  }
  /** Connect a phone wallet. onUri(uri) is called with the pairing link to show as a QR code / app link. */
  async function connectWC(onUri) {
    if (!C.wcProjectId) throw new Error("WalletConnect is not configured.");
    const p = await wcProvider();
    if (p.session) { try { await p.disconnect(); } catch {} }
    const h = (uri) => onUri(uri);
    p.on("display_uri", h);
    try { await p.connect({ optionalChains: [C.chainId], rpcMap: { [C.chainId]: C.rpc } }); }
    finally { p.removeListener?.("display_uri", h); }
    const address = p.accounts?.[0];
    if (!address) throw new Error("The wallet did not share an account.");
    store.set("walletconnect");
    try { await ensureChain(p); } catch {} // some phone wallets cannot switch here; sendTx checks again
    adopt({ info: WC_INFO, provider: p }, address);
  }
  async function cancelWC() { try { if (wcProv && !wcProv.session) await wcProv.disconnect(); } catch {} }

  /** Reconnect silently on page load to the wallet used last time (eth_accounts never prompts). */
  async function resume() {
    const rdns = store.get();
    if (!rdns || W.address) return;
    if (rdns === "walletconnect") {
      try { const p = await wcProvider(); if (p.session && p.accounts?.[0]) adopt({ info: WC_INFO, provider: p }, p.accounts[0]); else store.set(null); } catch {}
      return;
    }
    await new Promise((r) => setTimeout(r, 150)); // give extensions time to announce themselves
    const w = [...wallets.values()].find((x) => x.info.rdns === rdns) ||
      (rdns === "injected" && window.ethereum && { info: { name: "Browser wallet", rdns }, provider: window.ethereum });
    if (!w) return;
    try {
      const [address] = await w.provider.request({ method: "eth_accounts" });
      if (address) adopt(w, address);
    } catch {}
  }

  function disconnect() {
    if (wcProv && W.provider === wcProv && wcProv.session) wcProv.disconnect().catch(() => {});
    store.set(null);
    Object.assign(W, { provider: null, address: null, name: null });
    document.dispatchEvent(new CustomEvent("pactolus:account"));
  }

  // ---- the right network and the right account, asked from the wallet itself, never assumed
  const isWC = (p) => !!wcProv && p === wcProv;
  /** the wallet's current chain id. Browser wallets answer in hex, WalletConnect with a plain number. */
  async function readChain(p) {
    const id = await p.request({ method: "eth_chainId" });
    try { return Number(BigInt(id)); } catch { return NaN; }
  }
  const wrongChain = () => Object.assign(new Error(`Your wallet is on another network. Switch it to ${C.chainName} (chain ${C.chainId}) and try again. This step was not sent.`), { guard: "chain" });
  const wrongAccount = () => Object.assign(new Error("Your wallet's active account is not the one this was prepared for. Check the account shown on the page and start again. This step was not sent."), { guard: "account" });

  /** switch the wallet to Elysium if needed (adding it when unknown), then ask it again where it really is */
  async function ensureChain(provider = W.provider) {
    if (await readChain(provider) === C.chainId) return;
    try {
      await provider.request({ method: "wallet_switchEthereumChain", params: [{ chainId: C.chainHex }] });
    } catch (e) {
      if (e?.code !== 4902 && e?.data?.originalError?.code !== 4902) throw e;
      await provider.request({
        method: "wallet_addEthereumChain",
        params: [{
          chainId: C.chainHex, chainName: C.chainName, rpcUrls: [C.walletRpc || C.rpc], blockExplorerUrls: [C.explorer],
          nativeCurrency: { name: "HYPE", symbol: "HYPE", decimals: 18 },
        }],
      });
    }
    // some wallets confirm the switch a moment before it takes effect
    for (let i = 0; i < 8; i++) { if (await readChain(provider) === C.chainId) return; await sleep(250); }
    throw wrongChain();
  }

  /** the account the wallet would use now. A WalletConnect session lists its accounts per chain: it must be approved for Elysium. */
  async function readAccount(p) {
    if (isWC(p)) {
      const a = String(p.accounts?.[0] || "").toLowerCase();
      const ok = Object.values(p.session?.namespaces || {}).some((n) => (n.accounts || []).some((x) => x.toLowerCase() === `eip155:${C.chainId}:${a}`));
      return ok ? a : null;
    }
    return (await p.request({ method: "eth_accounts" }))?.[0]?.toLowerCase() || null;
  }

  /** Call right before anything the wallet is asked to send or sign: `me` is still the active account, on Elysium. */
  async function ready(provider, me) {
    if (!me || W.provider !== provider || W.address !== me || await readAccount(provider) !== me) throw wrongAccount();
    if (await readChain(provider) !== C.chainId) throw wrongChain();
    if (W.provider !== provider || W.address !== me) throw wrongAccount();       // changed while we were asking
  }

  /** while deposits are paused, no page can send a vault deposit, a new vault or a new stop-loss order, whatever button started it */
  const PAUSED_CALLS = new Set([SEL.deposit, SEL.createVault, SEL.createVaultFor, SEL.createLaunchVault, SEL.createLaunchVault52].filter(Boolean));
  const EXIT_PLACE = "0x2a3a5718", EXIT_PLACE_V9 = "0x74616c4d", EXIT_PLACE_CL = "0x8560b11e", AUTO_OPEN = "0x2868801d", ANY_OPEN = "0xd07b33c1";
  function checkPaused(to, data) {
    const sel = String(data || "").slice(0, 10).toLowerCase();
    if (C.v9on) {   // V9: deposits only into our own V9 vaults (app.js fills the list), never anywhere else; orders only for V9
      const own = C.openVaults?.has(String(to).toLowerCase());
      if (PAUSED_CALLS.has(sel) && !(sel === SEL.deposit && own)) throw new Error("This vault takes no deposits. Nothing was sent.");
      if (sel === EXIT_PLACE) throw new Error("This vault takes no new orders. Nothing was sent.");
    }
    if (!C.depositsPaused) return;
    if (sel === EXIT_PLACE_V9 || sel === EXIT_PLACE_CL) throw new Error("New stop-loss / take-profit orders are paused.");
    if ((sel === AUTO_OPEN || sel === ANY_OPEN) && C.autoSets?.some((s) => [s.autoBuy, s.any].includes(String(to).toLowerCase()))) throw new Error("New Auto-buys are paused.");
    if (PAUSED_CALLS.has(sel)) throw new Error("Deposits paused.");
    if (sel === EXIT_PLACE && C.exits && String(to).toLowerCase() === C.exits.toLowerCase()) throw new Error("New stop-loss / take-profit orders are paused.");
  }

  /** Send one transaction and wait for it. `from`: the account it was prepared for. Flows with several steps pass the one
   *  they started with, so a change of account half-way stops them. */
  async function sendTx(tx) {
    const { to, data, value = 0n, from, gas } = tx, provider = W.provider, me = (from || W.address || "").toLowerCase();
    checkPaused(to, data);
    if (C.kyber && String(to).toLowerCase() === C.kyber.router.toLowerCase() && !window.KYBER?.isChecked(tx)) throw new Error("This swap was not checked. Nothing was sent.");
    if (!provider) throw new Error("Connect a wallet first.");
    if (W.address !== me) throw wrongAccount();
    await ensureChain(provider);
    await ready(provider, me);
    const hash = await provider.request({
      method: "eth_sendTransaction",
      params: [{ from: me, to, data, value: "0x" + BigInt(value).toString(16), chainId: C.chainHex, ...(gas && { gas: "0x" + BigInt(gas).toString(16) }) }],   // wallets refuse a chain id that isn't theirs
    });
    const deadline = Date.now() + 180_000;
    for (let i = 0; Date.now() < deadline; i++) {
      await sleep(i < 5 ? 1200 : 2500);
      let rc = null;
      try { rc = await provider.request({ method: "eth_getTransactionReceipt", params: [hash] }); } catch {}
      if (!rc && i % 3 === 2) try { rc = await rpc("eth_getTransactionReceipt", [hash]); } catch {}      // the wallet may have moved to another network
      if (rc) {
        if (Number(rc.blockNumber) > 0) saw(null, Number(rc.blockNumber));                                // what is read from here on includes this transaction
        if (rc.status !== "0x1") throw new Error("Transaction reverted.");
        return hash;
      }
    }
    throw new Error("Timed out waiting for the transaction.");
  }

  window.ETH = { rpc, batchCall, enc, dec, SEL, wallets, W, connect, connectWC, cancelWC, loadWC, resume, disconnect, sendTx };
})();
