// Pactolus site config
window.PACTOLUS = {
  // ---------------------------------------------------------------- V9: our vaults
  // All three addresses are needed. If one is missing (null) or not an address, the site shows no vaults and takes no deposits.
  v9: {
    factory: "0x37CC8642cD80d6a35b98A985A4D98600CB3058BC",        // PactolusFactoryV9     "0x…"
    exits: "0x2fbBcDDfd811911Dc48586f8A2aFC6dd650a71BE",          // PactolusExitsV9       "0x…"   stop-loss / take-profit for V9 vaults
    feeRouter: "0x3aAefef8Ea5C0128Ea3802C417453A4A894BBdd8",      // PactolusFeeRouterV3   "0x…"   where the vaults' performance fee goes
    // vaults of `factory` that are not in the list any more. They open at their own address and for wallets that hold shares in them
    hide: ["0x8278a6d5A9D759Bf8d81AFC36aE52cEee329F917"],         // HYPE/KNTQ
    // Our vaults on other exchanges, one line each: the name is the tag on the vault, `exits` the stop-loss contract that
    // belongs to that factory. Only official vaults are listed. Read only with V9 on; a line with a missing or mistyped
    // part is left out.
    //   kind: "cl"   v3-style pools (Ramses): PactolusFactoryCL, PactolusExitsCL. Without it: v4-style pools, PactolusFactoryV9.
    //   vaults: [ ]  the released vaults. One that is not in it is shown nowhere, but it opens at its own address
    //                (/app#v/0x…) and for wallets that hold shares in it: that is how the first deposit is made before
    //                everybody else comes. To release a vault, put its address in. Without `vaults` every official one shows.
    //   { name: "Nest", factory: "0x…", exits: "0x…", vaults: ["0x…"] },      the name "Nest" also brings its texts (pool hook, paused)
    more: [
      { name: "Ramses", kind: "cl", factory: "0x6E77Ba3468718e71609Aa8385A7DeeEB770a0011", exits: "0x62f058236F070F920125937e1A78246a8515EeCd", vaults: [] },
      { name: "Nest", factory: "0xBd89ad6011c4073223A4C609Cc63d98a4F4BC28e", exits: "0x5a72bFAC73D383F22F05f262039494D4bbC9E6Bf", vaults: [] },
    ],
  },
  // ---------------------------------------------------------------- the new contracts: their addresses go here, and only here
  // While feeRouter or a line's factory or exits is empty, that part is not there and nothing on the site changes.
  // The vaults in `v9` stay as they are next to them: withdraw, income, orders and Auto-buy go on.
  //   vaults:  the released ones, as in `v9.more`. `replaces`: the vault in `v9` it takes over from. That one then takes no new
  //            deposits on the site, shows only to wallets that hold something in it, and tells them how to move.
  // Auto-buy for the new vaults needs a line of its own in `autoBuys`, with the new factories. After a change raise config.js?v= on every page.
  next: {
    feeRouter: "0xCe611B01FE8c6d6dAbe177A9270Ad87D95cbF654",                                                 // PactolusFeeRouterV3
    lines: [
      { name: "", factory: "0x0BD65Ee841FB1e30756634d7E941eA7A80c6A0A5", exits: "0xF140DA41231fa37cb4d43e972BF27E6F7F1bBCF2", vaults: [                // Uniswap v4: PactolusFactoryV9, PactolusExitsV9
        { vault: "0x394Dbcb7e6325768351847589C162BC8c918EA92", replaces: "0x22eBB2199CDE4d79E775639ECb2c503Db00a3b65" },     // HYPE/USDC
        { vault: "0xb038B7bA841F29a9Ed8BCa816321050d556A2eA3", replaces: "0x8278a6d5A9D759Bf8d81AFC36aE52cEee329F917" },     // HYPE/KNTQ
      ] },
      { name: "Nest", factory: "0xdF069d0df7ad0909c450DdFc7cD76C9eE503C775", exits: "0xF140DA41231fa37cb4d43e972BF27E6F7F1bBCF2", vaults: [            // PactolusFactoryNestV9, PactolusExitsV9 (may be the same as above)
        { vault: "0x572b370FF12461fcFC172c4096a4A170E0cD45Df", replaces: "0xe6a857E308032bf056bDF4BB05F91b9a56A92bfF" },     // HYPE/USDC
        { vault: "0x7c377f927cC312A99CF5e1ee8966971fC12cEc74" },                                                             // HYPE/KNTQ, -16% / +20%
      ] },
    ],
  },
  // THE SWITCH: true = no vault deposits, no new vaults, no new stop-loss / take-profit orders, and the notice shows.
  // After a change raise config.js?v= on every page. Without the addresses in `v9` above it is true, whatever is written here.
  // Withdrawals, cancels, staking and swap never depend on it.
  depositsPaused: false,
  chainId: 99901,
  chainHex: "0x1863d",
  chainName: "Elysium",
  // Reads go through the site's own /rpc relay, which adds the Conduit API key on the server (never in the browser).
  // Local previews have no relay, so they use the public node. Wallets are given the public node to add Elysium.
  rpc: /^(localhost|127\.0\.0\.1)$/.test(location.hostname) ? "https://rpc.elysium.kinetiq.xyz" : location.origin + "/rpc",
  // The public node again, asked only when the relay is slow or down (reads only, see eth.js). null on localhost: it is the first one there.
  rpcSpare: /^(localhost|127\.0\.0\.1)$/.test(location.hostname) ? null : "https://rpc.elysium.kinetiq.xyz",
  walletRpc: "https://rpc.elysium.kinetiq.xyz",
  explorer: "https://elysium.kinetiq.xyz",
  // WalletConnect (Reown) project id: public by design, restricted to pactolus.fun in the Reown dashboard
  wcProjectId: "3991830909071d3127ea93359b67006e",
  // Set from `v9` further down. The vaults from before V9 are not here any more: checked on chain on 2026-12-24, nobody holds
  // anything in them but the locked first 1,000 share units.
  factory: null,
  factoryVersion: 9,
  moreFactories: [],
  // permissionless community vaults on Montra pools; null: not offered (UI hides it)
  communityFactory: null,
  montraHook: "0x6b1216a40b65c83e9c9e18a562c446697b8cf8ec",
  nestFactory: null,
  whype: "0xba876237b0f021a6c6d852d6c26e107997cc5e81",            // pools outside Uniswap v4 use wrapped HYPE
  // Factories whose vaults are withdraw only: each is read for every wallet, so only list one while somebody has something in it
  legacyFactories: [],
  factoryV5: null,                                                  // single-sided (launch) vaults: retired for now
  launchModes: true,                                                // true once factoryV5 is a V5.2 factory (4 modes)
  exits: null,                                                      // stop-loss / take-profit: set from `v9` further down
  // Auto-buy: the fees of parked vault shares buy HYPE, KNTQ or PCTLS. One set of contracts per line, each for the vaults of the
  // factories it was deployed for:
  //   autoBuy    PactolusAutoBuy or PactolusAutoBuyV2. null = this line is not offered, and no page says a word about it.
  //   any        the PactolusAutoBuyAny that works through this very autoBuy: for any token whose contract address is pasted. null = not offered.
  //   factories  whose vaults it accepts, from `v9` above. A factory can be in one line only.
  // To switch a line on: put in its addresses, and raise config.js?v= on every page. Take no line out that has positions: their owners
  // could not get at them here.
  autoBuys: [
    { autoBuy: "0x08C75f673f890F92EE446160F57Bf58e3c71C60F", any: "0x239fa01291cc18eA89820FA53163eda4bEf97102", factories: ["0x37CC8642cD80d6a35b98A985A4D98600CB3058BC"] },
    // Ramses and Nest (PactolusAutoBuyV2 and a PactolusAutoBuyAny of its own)
    { autoBuy: "0xEC92Ad63835F768775124a8833E6FA0ADB918531", any: "0xD3487A81c3C8e2dc05594627df8A699A1D064475", factories: ["0x6E77Ba3468718e71609Aa8385A7DeeEB770a0011", "0xBd89ad6011c4073223A4C609Cc63d98a4F4BC28e"] },
    // the new vaults (PactolusAutoBuyV2 and a PactolusAutoBuyAny of its own). factories: those of `next` it was deployed for
    { autoBuy: "0x7fc63289A0ef3596e62f7b094dC88ACCC2708d08", any: "0xCa51032Aa5205f72A65d3a77f0781eD64da5062C", factories: ["0x0BD65Ee841FB1e30756634d7E941eA7A80c6A0A5", "0xdF069d0df7ad0909c450DdFc7cD76C9eE503C775"] },
  ],
  // PCTLS staking (null: the UI hides it)
  staking: "0xcFBAC9C54005E0A9d548FD5a5F4bBB717c9FAC40",
  // Pactolus Range Orders (PactolusRangeOrders, HYPE / USDC 0.3% hookless pool); null = orders.html shows "Opening soon"
  rangeOrders: "0x084a1ae4fd0ce89778dd52da4e9881539824ecc7",
  // "Follow the price" for new Range Orders. false = not offered, and the texts say so (data-follow in the pages). Orders that
  // already have it are shown and closed as before. To offer it: true, and raise config.js?v= on every page.
  ordersFollow: false,
  // Pactolus fee on the swapped half when you add liquidity with one token (Uniswap router PAY_PORTION)
  swapFeeBps: 15,
  swapFeeRecipient: "0x4e431A0b9be857419C26bD6fFFC9966b9cB7a639",
  // KyberSwap aggregator, quoted next to the Troy Router; the better one wins. null = off.
  // base: our relay (adds the API key server-side), router: the only address Kyber transactions may go to,
  // feeBps: our fee on Kyber swaps (Kyber takes it off amountOut, so the comparison with Troy is like for like).
  kyber: { base: "/api/kyber", router: "0x6131B5fae19EA4f9D964eAc0408E4408b66337b5", feeBps: 15 },
  // Auto long (js/long.js): a preview on Elysium's testnet, test money only. On the live site it is only there with the direct link
  // /app?long=1#long. Without it there is no menu entry, #long opens the normal page, and none of its other files are loaded.
  longPreview: /^(localhost|127\.0\.0\.1)$/.test(location.hostname) || (/^\/app(\.html)?$/.test(location.pathname) && new URLSearchParams(location.search).get("long") === "1"),
  poolsUrl: "data/pools.json",
  keeperUrl: "data/keeper.json",
};
// asked for before the other scripts are even read: the vault list starts from this file
if (/^\/($|app|embed|index)/.test(location.pathname)) window.PACTOLUS.stats = fetch("data/stats.json", { cache: "no-store" }).then((r) => { if (!r.ok) throw new Error("stats " + r.status); return r.json(); });
window.PACTOLUS.stats?.catch(() => {});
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
  if (q.get("exits")) P.exits = q.get("exits");
  if (q.get("staking")) P.staking = q.get("staking");
  if (q.get("ro")) P.rangeOrders = q.get("ro");
  // ?autobuy=autoBuy,any;autoBuy,any: the addresses of the lines in autoBuys, in their order. An empty one switches its line off. Factories may follow: autoBuy,any,factory,…
  if (q.has("autobuy")) q.get("autobuy").split(";").forEach((x, i) => { const [a, any, ...f] = x.split(","); if (P.autoBuys[i]) Object.assign(P.autoBuys[i], { autoBuy: a, any }, f.length && { factories: f }); });
  if (q.has("long")) P.longPreview = q.get("long") !== "0";          // ?long=0: as on the live site
  if (q.has("follow")) P.ordersFollow = q.get("follow") === "1";
  if (q.get("cf")) P.communityFactory = q.get("cf");
  if (q.get("nf")) P.nestFactory = q.get("nf");
  if (q.get("v9")) [P.v9.factory, P.v9.exits, P.v9.feeRouter] = q.get("v9").split(",");   // ?v9=factory,exits,feeRouter
  if (q.has("v9more")) P.v9.more = q.get("v9more").split(";").map((x) => x.split(",")).map(([name, factory, exits, kind, ...vaults]) => ({ name, factory, exits, kind, ...(vaults.length && { vaults: vaults.filter(Boolean) }) }));   // ?v9more=Nest,factory,exits;Ramses,factory,exits,cl,vault,…
  if (q.has("next")) {   // ?next=feeRouter;name,factory,exits,vault,replaces,vault,replaces;name,…   (an empty name: Uniswap v4)
    const [feeRouter, ...lines] = q.get("next").split(";");
    P.next = { feeRouter, lines: lines.map((x) => x.split(",")).map(([name, factory, exits, ...v]) => ({ name, factory, exits, vaults: v.flatMap((a, i) => (i % 2 ? [] : [{ vault: a, replaces: v[i + 1] }])) })) };
  }
  if (q.has("paused")) P.depositsPaused = q.get("paused") !== "0";
}
// The HTML is written for orders without "Follow the price"
if (window.PACTOLUS.ordersFollow) document.querySelectorAll("[data-follow]").forEach((el) => { el.hidden = el.dataset.follow !== "on"; });
// What follows from `v9`. Everything else on the site reads the results.
{
  const P = window.PACTOLUS, isAddr = (a) => /^0x[0-9a-fA-F]{40}$/.test(a || "") && !/^0x0{40}$/.test(a);
  P.v9on = [P.v9.factory, P.v9.exits, P.v9.feeRouter].every(isAddr);
  P.oldExits = [];
  P.hide = new Set((P.v9.hide || []).map((a) => a.toLowerCase()));
  P.v9more = []; P.shown = [];
  P.nextOn = false; P.moves = new Map();                             // moves: a vault that has been replaced -> the new one
  if (P.v9on) {
    // everything else that is listed: withdraw only
    P.legacyFactories = [...new Set([P.factory, P.nestFactory, P.communityFactory, P.factoryV5, ...P.moreFactories, ...P.legacyFactories].filter(Boolean))];
    P.oldExits = [P.exits].filter(Boolean);
    const low = (a) => a.toLowerCase(), taken = new Set([P.v9.factory, ...P.legacyFactories].map(low));
    for (const m of P.v9.more || []) {
      const name = String(m?.name || "").replace(/[^\p{L}\p{N} .-]/gu, "").trim().slice(0, 20);
      if (!name || !isAddr(m.factory) || !isAddr(m.exits) || taken.has(low(m.factory))) { console.warn("config.js: left out an entry of v9.more", m); continue; }
      taken.add(low(m.factory));
      P.v9more.push({ name, factory: m.factory, exits: m.exits, kind: m.kind === "cl" ? "cl" : "", vaults: Array.isArray(m.vaults) ? m.vaults.filter(isAddr).map(low) : null });
    }
    if (isAddr(P.next?.feeRouter)) for (const m of P.next.lines || []) {
      if (!isAddr(m.factory) || !isAddr(m.exits)) continue;            // not deployed yet
      if (taken.has(low(m.factory))) { console.warn("config.js: left out an entry of next", m); continue; }
      const vaults = (m.vaults || []).filter((x) => isAddr(x.vault));
      taken.add(low(m.factory)); P.nextOn = true;
      P.v9more.push({ name: m.name, factory: m.factory, exits: m.exits, kind: "", vaults: vaults.map((x) => low(x.vault)), next: true });
      for (const x of vaults) if (isAddr(x.replaces)) P.moves.set(low(x.replaces), low(x.vault));
    }
    P.shown = P.v9more.filter((m) => m.name && !(m.next && P.v9more.some((o) => !o.next && o.name === m.name && (!o.vaults || o.vaults.length))) && (!m.vaults || m.vaults.length));   // exchanges with something to show: only they change texts
    Object.assign(P, { factory: P.v9.factory, factoryVersion: 9, exits: P.v9.exits, moreFactories: P.v9more.map((m) => m.factory), communityFactory: null, nestFactory: null, factoryV5: null });
  } else P.depositsPaused = true;
  // autoSets: the lines of autoBuys that are offered, all addresses in small letters. An address or a factory that is there twice counts once
  P.autoSets = [];
  if (P.v9on) {
    const low = (a) => a.toLowerCase(), ours = new Set([P.factory, ...P.moreFactories].map(low)), used = new Set();
    const once = (a) => isAddr(a) && !used.has(low(a)) && !!used.add(low(a));
    for (const s of P.autoBuys || []) {
      if (!s?.autoBuy) continue;                                       // not deployed yet
      const factories = (s.factories || []).filter(isAddr).map(low).filter((f) => ours.has(f) && !used.has(f));
      if (!factories.length || !once(s.autoBuy)) { console.warn("config.js: left out an entry of autoBuys", s); continue; }
      factories.forEach((f) => used.add(f));
      const any = once(s.any) ? low(s.any) : null;
      if (s.any && !any) console.warn("config.js: left out the `any` of an entry of autoBuys", s);
      P.autoSets.push({ autoBuy: low(s.autoBuy), any, factories });
    }
  }
  const autoFor = (m) => P.autoSets.some((s) => s.factories.includes(m.factory.toLowerCase()));
  P.autoOn = P.shown.filter(autoFor).map((m) => m.name);               // exchanges besides Uniswap v4 whose vaults can take part in Auto-buy
  P.autoOff = P.shown.filter((m) => !autoFor(m)).map((m) => m.name);   // and those that cannot
  // The HTML is written without Auto-buy
  if (P.autoSets.length) {
    const any = P.autoSets.some((s) => s.any);
    document.querySelectorAll("[data-autobuy]").forEach((el) => { el.hidden = el.dataset.autobuy === "off"; });
    document.querySelectorAll("[data-autobuy-any]").forEach((el) => { el.hidden = (el.dataset.autobuyAny === "off") === any; });
    // their addresses, one row each
    document.querySelectorAll("[data-autobuy-rows]").forEach((row) => row.before(...P.autoSets.flatMap((s) => {
      const v4 = s.factories.includes(P.factory.toLowerCase()), on = P.v9more.filter((m) => s.factories.includes(m.factory.toLowerCase())).map((m) => m.name || "Uniswap v4").join(" and ");
      const fresh = P.v9more.some((m) => m.next && s.factories.includes(m.factory.toLowerCase())) ? "new " : "";
      const conf = P.autoBuys.find((x) => x?.autoBuy && x.autoBuy.toLowerCase() === s.autoBuy);
      return [[v4 ? "PactolusAutoBuy (Pactolus Auto-buy)" : `PactolusAutoBuyV2 (Pactolus Auto-buy for ${fresh}vaults on ${on})`, conf.autoBuy], s.any && [`PactolusAutoBuyAny (Auto-buy for any token${v4 ? "" : `, for ${fresh}vaults on ${on}`})`, conf.any]].filter(Boolean);
    }).map(([t, a]) => {
      const tr = document.createElement("tr"), th = document.createElement("th"), td = document.createElement("td"), code = document.createElement("code");
      th.textContent = t; code.textContent = a; td.append(code); tr.append(th, td); return tr;
    })));
    if (location.hash === "#autobuy") document.getElementById("autobuy")?.scrollIntoView();   // a link to the section: it was hidden until now
  }
  // about Auto-buy for the vaults on one exchange: data-auto-on where they can take part, data-auto-off where they cannot
  document.querySelectorAll("[data-auto-on]").forEach((el) => { el.hidden = !P.autoOn.includes(el.dataset.autoOn); });
  document.querySelectorAll("[data-auto-off]").forEach((el) => { el.hidden = !P.autoOff.includes(el.dataset.autoOff); });
  // "Uniswap v4" in a text about the vaults that can: <span data-auto-venues="or">Uniswap v4</span> -> "Uniswap v4, Ramses or Nest"
  document.querySelectorAll("[data-auto-venues]").forEach((el) => {
    const n = [el.textContent, ...P.autoOn], last = n.pop();
    if (n.length) el.textContent = `${n.join(", ")} ${el.dataset.autoVenues} ${last}`;
  });
  // The HTML is written for open deposits, so nothing flashes; data-deposits: "open", or "stopped" while they are paused
  document.querySelectorAll("[data-deposits]").forEach((el) => { el.hidden = el.dataset.deposits !== (P.depositsPaused ? "stopped" : "open"); });
  if (P.v9on) {
    document.querySelectorAll("[data-v9-addr]").forEach((el) => { el.textContent = P.v9[el.dataset.v9Addr]; });
    // "Uniswap v4" in a text about all our vaults: <span data-venues="or">Uniswap v4</span> -> "Uniswap v4 or Ramses"
    document.querySelectorAll("[data-venues]").forEach((el) => {
      const n = [el.textContent, ...P.shown.map((m) => m.name)], last = n.pop();
      if (n.length) el.textContent = el.dataset.venues === "list" ? `, ${n.join(", ").replace(/^\s*and /, "")} and ${last}` : `${n.join(", ")} ${el.dataset.venues} ${last}`;
    });
    document.querySelectorAll("[data-on]").forEach((el) => { el.hidden = !P.shown.some((m) => m.name === el.dataset.on); });   // about one exchange only
    document.querySelectorAll("[data-off]").forEach((el) => { el.hidden = P.shown.some((m) => m.name === el.dataset.off); });      // true only without that exchange
    document.querySelectorAll("[data-next]").forEach((el) => { el.hidden = !P.nextOn; });      // about the new contracts only
    const fresh = P.v9more.filter((m) => m.next).flatMap((m) => [["PactolusFactory" + (m.name || "") + "V9", `new vaults on ${m.name || "Uniswap v4"}`, m.factory], ["PactolusExitsV9", "Stop-Loss / Take-Profit for them", m.exits]]);
    if (P.nextOn) fresh.push(["PactolusFeeRouterV3", "fee address of the new vaults", P.next.feeRouter]);
    document.querySelectorAll("[data-v9-more]").forEach((row) => row.before(...P.shown.filter((m) => !m.next).flatMap((m) => [[`PactolusFactory${m.kind === "cl" ? "CL" : ""}`, `current vaults on ${m.name}`, m.factory], [`PactolusExits${m.kind === "cl" ? "CL" : "V9"}`, `Stop-Loss / Take-Profit for them`, m.exits]]).concat(fresh).map(([t, what, a]) => {
      const tr = document.createElement("tr"), th = document.createElement("th"), td = document.createElement("td"), code = document.createElement("code");
      th.textContent = `${t} (${what})`; code.textContent = a; td.append(code); tr.append(th, td); return tr;
    })));
  }
}
