// Pactolus site config. FACTORY stays null until the vault factory is deployed;
// the Vaults section then shows the planned vaults as "opening soon".
window.PACTOLUS = {
  chainId: 99901,
  chainHex: "0x1863d",
  chainName: "Elysium",
  // Reads go through the site's own /rpc relay, which adds the Conduit API key on the server (never in the browser).
  // Local previews have no relay, so they use the public node. Wallets are given the public node to add Elysium.
  rpc: /^(localhost|127\.0\.0\.1)$/.test(location.hostname) ? "https://rpc.elysium.kinetiq.xyz" : location.origin + "/rpc",
  walletRpc: "https://rpc.elysium.kinetiq.xyz",
  explorer: "https://elysium.kinetiq.xyz",
  // WalletConnect (Reown) project id: public by design, restricted to pactolus.fun in the Reown dashboard
  wcProjectId: "3991830909071d3127ea93359b67006e",
  factory: "0xFFD65A99DA2e2bf198FcDf19E01f0a433C66588c",            // v6: v4 + any-ratio deposits + partner vaults
  factoryVersion: 6,                                                // 6 = open factory with createVaultFor (white-label)
  moreFactories: ["0x404cDED4099020B772Be60C1353daBf40a3eFB38"],    // v4: its vaults stay listed and fully usable
  legacyFactories: [],
  factoryV5: "0x81eB20914796f83deFAf3970402a89AeF88e8413",          // single-sided (launch) vaults
  launchModes: true,                                                // true once factoryV5 is a V5.2 factory (4 modes)
  // Pactolus fee on the swapped half when you add liquidity with one token (Uniswap router PAY_PORTION)
  swapFeeBps: 15,
  swapFeeRecipient: "0x4e431A0b9be857419C26bD6fFFC9966b9cB7a639",
  poolsUrl: "data/pools.json",
  keeperUrl: "data/keeper.json",
};
// White-label page (/embed): partner, name, token, accent come from the URL, validated here.
if (/\/embed(\.html)?$/.test(location.pathname)) {
  const q = new URLSearchParams(location.search), A = /^0x[0-9a-fA-F]{40}$/;
  const name = (q.get("name") || "").replace(/[^\p{L}\p{N} .$_-]/gu, "").slice(0, 32);
  const accent = /^#[0-9a-fA-F]{6}$/.test(q.get("accent") || "") ? q.get("accent") : null;
  window.PACTOLUS.embed = {
    partner: A.test(q.get("partner") || "") ? q.get("partner").toLowerCase() : null,
    token: A.test(q.get("token") || "") ? q.get("token").toLowerCase() : null,
    name, accent,
  };
}
// Local testing only (localhost): ?rpc=http://127.0.0.1:8546&factory=0x…&v=4&legacy=0x…,0x… points the page at a fork.
if (/^(localhost|127\.0\.0\.1)$/.test(location.hostname)) {
  const q = new URLSearchParams(location.search), P = window.PACTOLUS;
  if (q.get("rpc")) P.rpc = P.walletRpc = q.get("rpc");
  if (q.get("factory")) P.factory = q.get("factory");
  if (q.has("more")) P.moreFactories = q.get("more").split(",").filter(Boolean);
  if (q.get("v")) P.factoryVersion = Number(q.get("v"));
  if (q.has("legacy")) P.legacyFactories = q.get("legacy").split(",").filter(Boolean);
  if (q.get("v5")) P.factoryV5 = q.get("v5");
  if (q.get("modes")) P.launchModes = q.get("modes") === "1";
}
