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
  factory: "0x1032d872335c5dB0b213366e4932B652E4Cd8A15",            // v3 (anchor-bounded keeper)
  legacyFactories: ["0x06e04Ad789BA9597C6Fa26d992Eebd43d505221e"],  // v1: shown withdraw-only to holders
  // Pactolus fee on the swapped half when you add liquidity with one token (Uniswap router PAY_PORTION)
  swapFeeBps: 15,
  swapFeeRecipient: "0x4e431A0b9be857419C26bD6fFFC9966b9cB7a639",
  poolsUrl: "data/pools.json",
  keeperUrl: "data/keeper.json",
};
