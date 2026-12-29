// Shared header wallet button + dialog helpers for every page (window.UI).
// Reconnects silently to the last wallet, so moving between pages keeps you connected.
(() => {
  const C = window.PACTOLUS, E = window.ETH, esc = window.PM.esc;
  const $ = (id) => document.getElementById(id);
  const dlg = $("dlg");

  const show = (html) => { $("dlgBody").innerHTML = html; if (!dlg.open) dlg.showModal(); return $("dlgBody"); };
  const close = () => dlg.open && dlg.close();
  const short = (a) => a.slice(0, 6) + "…" + a.slice(-4);
  const txLink = (h) => `<a href="${C.explorer}/tx/${h}" target="_blank" rel="noopener">${h.slice(0, 10)}…</a>`;

  const V9_ERRORS = [
    [/NoFreshPrice|0xec35c292|OneKeyForBoth|0xe1b22495|StaleReference|0x84a3d11a/i, "Deposits are waiting for a fresh price. Try again in a few minutes. Withdrawals work as usual."],
    [/NoOutsidePrice|0x2cf063c2/i, "This vault does not take deposits yet: we have no price for it from outside its own pool. Withdrawals work as usual."],
    [/VaultBusy|0xf8820d59|0x0f2e5b6c/i, "The vault is busy right now. Try again in a moment."],
    [/OracleDisagrees|0x34b0b712/i, "The outside price feeds do not confirm the pool's price right now. Try again in a few minutes. Withdrawals work as usual."],
    [/CheckDisagrees|0xae70ae1b|PriceDeviation|0x94e8dec3/i, "The pool's price does not match the rest of the market right now. Try again in a few minutes. Withdrawals work as usual."],
    [/CapExceeded|0xa4875a49/i, "That is more than the vault's deposit cap leaves room for. Deposit less."],
    [/IsPaused|0x1309a563/i, "We have paused deposits into this vault. Withdrawals work as usual."],
    [/ImbalanceTooLarge|0xd688a1df/i, "That is more of one token than the vault takes right now. Deposit less, or bring both tokens."],
    [/ZeroShares|0x9811e0c7/i, "This amount is too small."],
    [/Slippage|0x7dd37f70|PriceMoved|0x38aa5c15/i, "The price moved while you were confirming. Nothing was taken. Try again."],
  ];
  function friendly(e) {
    const m = e?.message || String(e);
    if (/user rejected|denied|4001/i.test(m)) return "Cancelled in the wallet.";
    if (/insufficient funds/i.test(m)) return "Not enough HYPE for this amount plus gas.";
    // V9 vaults name their reason; the data is only there when the node passes it on
    if (C.v9on) for (const [k, text] of V9_ERRORS) if (k.test(m)) return text;
    if (/StaleReference|stale/i.test(m)) return "The vault's reference price is refreshing. Try again in a minute.";
    if (/PriceDeviation/i.test(m)) return "Pool price is moving fast right now. Try again shortly.";
    if (/CapExceeded/i.test(m)) return "This deposit would exceed the vault's cap.";
    if (/ImbalanceTooLarge|0xd688a1df/i.test(m)) return "That's more than about 20% of the vault in one token. Deposit less, or in two steps.";
    if (/revert/i.test(m)) return "The transaction was refused on-chain, most likely because the price moved. Reopen this and try again.";
    return m.length > 180 ? m.slice(0, 180) + "…" : m;
  }

  const isMobile = () => /Android|iPhone|iPad|iPod/i.test(navigator.userAgent) || (navigator.maxTouchPoints > 1 && /Mac/.test(navigator.platform));

  const here = () => location.host + location.pathname + location.search;
  // Shown when no extension is visible: point to WalletConnect, a wallet app's own browser, or the extension's site access.
  function noWallet() {
    return isMobile()
      ? `<p class="muted">Or open Pactolus inside your wallet app's browser:</p>
         <a class="btn ghost" href="https://metamask.app.link/dapp/${esc(here())}">Open in MetaMask app</a>`
      : `<p class="muted">No wallet extension found in this browser. Use WalletConnect with your phone, or install <a href="https://rabby.io" target="_blank" rel="noopener">Rabby</a> / <a href="https://metamask.io" target="_blank" rel="noopener">MetaMask</a>. If one is installed, allow it on this site (extension icon → site access) and <a href="#" id="wReload">reload</a>.</p>`;
  }

  const WC_ICON = `<svg viewBox="0 0 24 24" width="24" height="24" aria-hidden="true"><rect width="24" height="24" rx="6" fill="#3b99fc"/><path fill="#fff" d="M7.3 9.4c2.6-2.5 6.8-2.5 9.4 0l.3.3a.3.3 0 0 1 0 .5l-1.1 1a.2.2 0 0 1-.2 0l-.4-.4a4.7 4.7 0 0 0-6.5 0l-.5.4a.2.2 0 0 1-.2 0l-1-1a.3.3 0 0 1 0-.5l.2-.3Zm11.6 2.1 1 .9c.1.2.1.4 0 .5l-4.3 4.2a.4.4 0 0 1-.5 0l-3-3a.1.1 0 0 0-.2 0l-3 3a.4.4 0 0 1-.5 0L4.1 13a.3.3 0 0 1 0-.5l1-1a.4.4 0 0 1 .4 0l3 3h.2l3-3a.4.4 0 0 1 .5 0l3 3h.2l3-3a.4.4 0 0 1 .5 0Z"/></svg>`;

  function openWallets(then, retried) {
    if (!retried) window.dispatchEvent(new Event("eip6963:requestProvider"));
    const list = [...E.wallets.values()];
    // wallets can announce a moment after the page loads: wait briefly once before deciding
    if (!list.length && !window.ethereum && !retried) { show(`<h3>Connect a wallet</h3><p class="sub">Looking for wallets…</p>`); return setTimeout(() => openWallets(then, true), 600); }
    const ext = list.length ? list.map((w) => `<button type="button" class="btn" data-w="${w.info.uuid}"><img src="${esc(w.info.icon)}" alt="">${esc(w.info.name)}</button>`).join("")
      : window.ethereum ? `<button type="button" class="btn" data-w="">Browser wallet</button>` : "";
    const wc = C.wcProjectId ? `<button type="button" class="btn" id="wcBtn">${WC_ICON}WalletConnect${isMobile() ? "" : " (phone wallet)"}</button>` : "";
    const body = show(`<h3>Connect a wallet</h3><p class="sub">Wallets on Elysium (chain ${C.chainId}).</p>
      <div class="walletlist">${ext}${wc}${ext ? "" : noWallet()}</div>
      <p class="err" id="wst"></p>`);
    body.querySelector("#wReload")?.addEventListener("click", (e) => { e.preventDefault(); location.reload(); });
    body.querySelector("#wcBtn")?.addEventListener("click", () => openWC(then));
    E.loadWC?.().catch(() => {}); // warm up so the QR appears quickly
    body.querySelectorAll("[data-w]").forEach((b) => b.addEventListener("click", async () => {
      try { await E.connect(b.dataset.w); close(); then?.(); } catch (e) { $("wst").textContent = friendly(e); }
    }));
  }

  // WalletConnect: QR code on desktop, wallet-app links on phones. MetaMask by its own scheme: its web link (metamask.app.link) goes
  // through a link service first, and the app can open without the request.
  function openWC(then) {
    let live = true;
    const body = show(`<h3>WalletConnect</h3><p class="sub">Preparing a secure link…</p><div id="wcArea" class="wc-area"></div><p class="err" id="wst"></p>`);
    const stop = () => { live = false; E.cancelWC(); };
    dlg.addEventListener("close", stop, { once: true });
    const onUri = (uri) => {
      if (!live) return;
      const u = encodeURIComponent(uri);
      const sub = body.querySelector(".sub");
      if (isMobile()) {
        sub.textContent = "Pick your wallet app, approve there, then come back to this page.";
        $("wcArea").innerHTML = `<div class="walletlist">
          <a class="btn" href="metamask://wc?uri=${u}">MetaMask</a>
          <a class="btn" href="https://rnbwapp.com/wc?uri=${u}">Rainbow</a>
          <a class="btn" href="https://link.trustwallet.com/wc?uri=${u}">Trust Wallet</a>
          <a class="btn" href="${esc(uri)}">Other wallet app</a>
          <button type="button" class="btn ghost" id="wcCopy">Copy link</button></div>
          <p class="muted small">The app opens but shows no request? Come back and <a href="#" id="wcAgain">get a new link</a>, since a wallet ignores one it has seen. Or <a href="https://metamask.app.link/dapp/${esc(here())}">open Pactolus inside MetaMask</a>.</p>`;
        $("wcAgain").addEventListener("click", async (e) => {
          e.preventDefault(); if (!live) return;
          live = false; dlg.removeEventListener("close", stop); sub.textContent = "Preparing a new link…"; $("wcArea").innerHTML = "";
          await E.cancelWC(); if (dlg.open && body.querySelector("#wcArea") && body.contains(sub)) openWC(then);
        });
      } else {
        sub.textContent = "Scan with your phone wallet (MetaMask, Rabby, Rainbow…), then approve there.";
        const q = window.WCKit.qrcode(0, "M"); q.addData(uri); q.make();
        $("wcArea").innerHTML = `<div class="wc-qr">${q.createSvgTag({ cellSize: 4, margin: 3, scalable: true })}</div>
          <button type="button" class="btn ghost" id="wcCopy">Copy link</button>`;
      }
      $("wcCopy")?.addEventListener("click", async (e) => { try { await navigator.clipboard.writeText(uri); e.target.textContent = "Copied"; } catch {} });
    };
    E.connectWC(onUri).then(() => {
      if (!live) return;
      dlg.removeEventListener("close", stop); close(); then?.();
    }).catch((e) => {
      if (!live) return;
      $("wst").textContent = /Elysium|chain|namespace|99901|unsupported/i.test(e?.message || "")
        ? "This wallet doesn't support Elysium over WalletConnect. Try MetaMask or Rabby." : friendly(e);
    });
  }

  function openAccount() {
    const body = show(`<h3>Your wallet</h3><p class="sub">${esc(E.W.name || "Browser wallet")} · Elysium</p>
      <p class="mono-addr">${esc(E.W.address)}</p>
      <div class="acts-col">
        <a class="btn gold" href="/app#mine">Your vaults</a>
        <a class="btn" href="${C.explorer}/address/${E.W.address}" target="_blank" rel="noopener">View on explorer</a>
        <button type="button" class="btn ghost" id="discBtn">Disconnect</button>
      </div>`);
    body.querySelector("#discBtn").addEventListener("click", () => { E.disconnect(); close(); });
  }

  /** run `fn` with a connected wallet, asking to connect first if needed */
  const withWallet = (fn) => (E.W.address ? fn() : openWallets(fn));

  const btn = $("walletBtn");
  btn?.addEventListener("click", () => (E.W.address ? openAccount() : openWallets()));
  // site pages have "Open app" instead of a wallet button: a connected wallet shows as a menu item (account / disconnect)
  const nav = document.querySelector(".top nav");
  document.addEventListener("pactolus:account", () => {
    if (btn || !nav) return;
    let a = nav.querySelector(".nav-acct");
    if (!E.W.address) { a?.remove(); return; }
    if (!a) {
      a = document.createElement("a"); a.href = "#"; a.className = "nav-acct"; a.title = "Your wallet: account and disconnect";
      a.addEventListener("click", (e) => { e.preventDefault(); openAccount(); });
      nav.append(a);
    }
    a.innerHTML = `<i class="acct-dot"></i>${short(E.W.address)}`;
  });
  document.addEventListener("pactolus:account", () => {
    if (!btn) return;
    btn.textContent = E.W.address ? short(E.W.address) : "Connect wallet";
    btn.classList.toggle("on", !!E.W.address);
  });
  document.querySelectorAll("[data-close]").forEach((b) => b.addEventListener("click", close));
  // buttons inside generated HTML (inline handlers are blocked by the site's content policy)
  document.addEventListener("click", (e) => {
    const b = e.target.closest?.("[data-ui]");
    if (b?.dataset.ui === "close") close(); else if (b?.dataset.ui === "wallets") openWallets();
  });

  // ---- Pactolus TVL bar above the header on every page (data/stats.json from the indexer, every ~3 min);
  // refreshed every minute and shortly after a deposit / withdrawal on this page
  async function statbar() {
    try {
      const r = await fetch("data/stats.json", { cache: "no-store" });
      if (!r.ok) return;
      const d = await r.json(), usd = window.PM.usd;
      let bar = document.querySelector(".statbar");
      if (!bar) { bar = document.createElement("div"); bar.className = "statbar"; document.body.prepend(bar); }
      bar.innerHTML = `<div class="statbar-in">
        <span class="sb-main"><i>Pactolus TVL</i><b>${usd(d.tvl)}</b></span>
        <a href="/app"><i>In vaults</i><b>${usd(d.vaults.tvl)}</b></a>
        <span><i>Direct positions</i><b>${usd(d.direct.tvl)}</b><small>${d.direct.positions}</small></span>
        <span class="sb-wide"><i>Elysium v4 volume 24h</i><b>${usd(d.uniswapV4.vol24h)}</b></span>
        <span class="sb-wide"><i>HYPE</i><b>$${(d.hypeUsd || 0).toFixed(2)}</b></span></div>`;
      // the same TVL pinned in the sticky header, so it stays on screen on every page and every width;
      // shown only while the bar above is hidden (phone app) or scrolled out of view
      const acts = document.querySelector(".top .top-acts");
      if (acts) {
        let pill = acts.querySelector(".tvl-pill");
        if (!pill) {
          pill = document.createElement("a"); pill.className = "tvl-pill"; pill.href = "/app#ranking";
          pill.title = "Pactolus TVL"; acts.prepend(pill);
          const top = document.querySelector(".top");
          new IntersectionObserver(([e]) => top.classList.toggle("sb-off", !e.isIntersecting)).observe(bar);
        }
        pill.innerHTML = `<i>TVL</i><b>${usd(d.tvl)}</b>`;
      }
    } catch {}
  }
  if (!window.PACTOLUS.embed) { statbar(); setInterval(statbar, 60_000); }
  document.addEventListener("pactolus:stats", () => { [20, 70, 200].forEach((s) => setTimeout(statbar, s * 1000)); });

  window.UI = { show, close, friendly, txLink, openWallets, withWallet, short };
  E.resume();
})();
