// Positions page: the summary line and the two lists (vault deposits, Uniswap positions).
(() => {
  const PM = window.PM, $ = (id) => document.getElementById(id);
  const state = { nft: null, vaults: null };
  function summary() {
    const el = $("sum"), nft = state.nft || [], vs = state.vaults || [];
    const live = nft.filter((p) => p.L > 0n);
    if (!live.length && !vs.length) { el.hidden = true; return; }
    const total = nft.reduce((a, p) => a + (p.value || 0), 0) + vs.reduce((a, v) => a + (v.value || 0), 0);
    const fees = nft.reduce((a, p) => a + (p.feeValue || 0), 0) + vs.reduce((a, v) => a + (v.feeValue || 0), 0);
    const inR = live.filter((p) => p.inRange).length + vs.filter((v) => v.inRange).length;
    el.innerHTML = [["Total value", PM.usd(total)], ["In vaults", PM.usd(vs.reduce((a, v) => a + (v.value || 0), 0))], ["In pools", PM.usd(nft.reduce((a, p) => a + (p.value || 0), 0))], ["Fees earned", fees > 0 && fees < 0.01 ? "$" + PM.plain(fees, 2) : PM.usd(fees)], ["In range", `${inR} of ${live.length + vs.length}`]]
      .map(([k, v]) => `<div><dt>${k}</dt><dd>${v}</dd></div>`).join("");
    el.hidden = false;
  }
  window.POSITIONS.mountVaults($("vaultPos"), {
    onState: (list) => { state.vaults = list; $("vaultSec").hidden = !(list && list.length); summary(); },
  });
  window.POSITIONS.mount($("list"), {
    signedOut: `<article class="vault empty-cta"><h3>Connect a wallet</h3><p class="sub">to see your vault deposits and the liquidity you hold on Uniswap v4.</p>
      <div class="acts"><button type="button" class="btn gold" data-ui="wallets">Connect wallet</button><a class="btn" href="/pools">Browse pools</a></div></article>`,
    empty: `<article class="vault empty-cta"><h3>No Uniswap positions yet</h3><p class="sub">Pick a pool, choose a range and add liquidity. It takes about a minute.</p>
      <div class="acts"><a class="btn gold" href="/pools">Browse pools</a><a class="btn" href="/app">Or use a vault</a></div></article>`,
    onState: (list) => { state.nft = list; $("nftHead").hidden = !list; summary(); },
  });
})();
