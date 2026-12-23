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

  async function rawRpc(method, params) {
    // a request the node never answers must not hold up the reads behind it
    const r = await fetch(C.rpc, {
      method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: ++rpcId, method, params }),
      signal: AbortSignal.timeout ? AbortSignal.timeout(20_000) : undefined,
    }).catch((e) => { throw e?.name === "TimeoutError" ? new Error(`RPC ${method} stalled`) : e; });
    if (r.status === 429) throw new Error("rate limit (429)");
    const d = await r.json();
    if (d.error) {   // keep the revert data: callers map custom-error selectors to plain words
      const data = typeof d.error.data === "string" ? d.error.data : d.error.data?.data;
      throw Object.assign(new Error((d.error.message || "RPC error") + (data ? ` [${data}]` : "")), { code: d.error.code, data });
    }
    return d.result;
  }

  /** one JSON-RPC call, queued behind the others, retried on rate limits (up to ~20 s) */
  async function rpc(method, params) {
    await lane();
    try {
      for (let i = 0; ; i++) {
        try { return await rawRpc(method, params); }
        catch (e) {
          if (!isRateLimit(e) || i >= 6) throw isRateLimit(e) ? new Error("The Elysium network is busy right now. Wait a few seconds and try again.") : e;
          await sleep(500 * 2 ** i + Math.random() * 300);
        }
      }
    } finally { leave(); }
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
    for (let i = 0; i < n; i++) {
      const t = base + 32 + W(base + 32 + 32 * i);
      const ok = W(t) !== 0, bo = t + W(t + 32), len = W(bo);
      out.push(ok && len ? "0x" + h.slice((bo + 32) * 2, (bo + 32 + len) * 2) : null);
    }
    return out;
  }

  /** calls: [{to, data}] -> results (hex, or null where that call reverted). One eth_call per 120 reads. */
  async function batchCall(calls, size = 120) {
    const chunks = Array.from({ length: Math.ceil(calls.length / size) }, (_, k) => calls.slice(k * size, (k + 1) * size));
    const got = await Promise.all(chunks.map((c) => rpc("eth_call", [{ to: MULTICALL3, data: encAggregate3(c) }, "latest"])));
    return got.flatMap(decAggregate3);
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
  const EXIT_PLACE = "0x2a3a5718", EXIT_PLACE_V9 = "0x74616c4d";
  function checkPaused(to, data) {
    const sel = String(data || "").slice(0, 10).toLowerCase();
    if (C.v9on) {   // V9: deposits only into our own V9 vaults (app.js fills the list), never anywhere else; orders only for V9
      const own = C.openVaults?.has(String(to).toLowerCase());
      if (PAUSED_CALLS.has(sel) && !(sel === SEL.deposit && own)) throw new Error("This vault takes no deposits. Nothing was sent.");
      if (sel === EXIT_PLACE) throw new Error("This vault takes no new orders. Nothing was sent.");
    }
    if (!C.depositsPaused) return;
    if (sel === EXIT_PLACE_V9) throw new Error("New stop-loss / take-profit orders are paused.");
    if (PAUSED_CALLS.has(sel)) throw new Error("Deposits paused.");
    if (sel === EXIT_PLACE && C.exits && String(to).toLowerCase() === C.exits.toLowerCase()) throw new Error("New stop-loss / take-profit orders are paused.");
  }

  /** Send one transaction and wait for it. `from`: the account it was prepared for. Flows with several steps pass the one
   *  they started with, so a change of account half-way stops them. */
  async function sendTx(tx) {
    const { to, data, value = 0n, from } = tx, provider = W.provider, me = (from || W.address || "").toLowerCase();
    checkPaused(to, data);
    if (C.kyber && String(to).toLowerCase() === C.kyber.router.toLowerCase() && !window.KYBER?.isChecked(tx)) throw new Error("This swap was not checked. Nothing was sent.");
    if (!provider) throw new Error("Connect a wallet first.");
    if (W.address !== me) throw wrongAccount();
    await ensureChain(provider);
    await ready(provider, me);
    const hash = await provider.request({
      method: "eth_sendTransaction",
      params: [{ from: me, to, data, value: "0x" + BigInt(value).toString(16), chainId: C.chainHex }],   // wallets refuse a chain id that isn't theirs
    });
    const deadline = Date.now() + 180_000;
    for (let i = 0; Date.now() < deadline; i++) {
      await sleep(i < 5 ? 1200 : 2500);
      let rc = null;
      try { rc = await provider.request({ method: "eth_getTransactionReceipt", params: [hash] }); } catch {}
      if (!rc && i % 3 === 2) try { rc = await rpc("eth_getTransactionReceipt", [hash]); } catch {}      // the wallet may have moved to another network
      if (rc) {
        if (rc.status !== "0x1") throw new Error("Transaction reverted.");
        return hash;
      }
    }
    throw new Error("Timed out waiting for the transaction.");
  }

  window.ETH = { rpc, batchCall, enc, dec, SEL, wallets, W, connect, connectWC, cancelWC, loadWC, resume, disconnect, sendTx };
})();
