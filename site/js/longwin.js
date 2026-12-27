// Auto long, "Compound my wins" (testnet preview): a home account (feelongs/contracts/src/HomeAccount.sol) sends realised profit of the long back into
// vault shares. This card shows where that money is, and lets the owner switch it on and off. js/long.js fetches this file only while the preview is on.
// The home account is one contract at the same address on two chains: on HyperEVM's testnet (998) it takes the profit out of Hyperliquid and sends it,
// on Elysium's testnet (99801) it puts it into the vault. Every number is read from there. What cannot be read is called that, never guessed.
(() => {
  const SEL = { owner: "0x8da5cb5b", bot: "0x10814c37", stopped: "0x75f12b21", least: "0x043458ec", kept: "0xacc3e84f", pulled: "0xef8b7151", sent: "0xc2bfccc0", pulledAt: "0x266f0a0d", profit: "0x66d16cc3", invested: "0xcafb2202", feeBox: "0x6990d225",
    balance: "0x70a08231", stop: "0xc15a483f", setLeast: "0xe9a2d612", time: "0x0f28c97d", block: "0x42cbb15c" };
  const TOPIC = { Sent: "0x233093300525c6ff5b81826dc17bf171773b9153d519576d21ee1e2989c1011f", Invested: "0xb99956c8203b7677de254bac7df707c62197037d108739a8702bb91ee3e492c9", Transfer: "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef" };
  const USDC = { hyper: "0x2b3370ee501b4a559b57d449569354196457d8ab", elysium: "0x7d29d8047b905000459c0e80c34a26ceedcb47b2" };       // the two constants in HomeAccount.sol
  const LOST_AFTER = 3600;                  // seconds, HomeAccount.LOST_AFTER: a withdrawal that has not come by then never will
  const w32 = (v) => BigInt(v).toString(16).padStart(64, "0"), words = (hex) => (String(hex || "0x").slice(2).match(/.{64}/g) || []).map((x) => BigInt("0x" + x));

  /** what a read gave: null when it failed */
  const one = (r, signed) => { const w = r?.ok ? words(r.data) : []; return w.length ? (signed ? BigInt.asIntN(256, w[0]) : w[0]) : null; };
  /** the profit of what HyperEVM answered, or the contract's own reason for not knowing it */
  function profitOf(r) {
    const amount = one(r, true); if (amount !== null) return { amount, why: "" };
    return { amount: null, why: { "0x6514669a": "The road for the fees is not on HyperEVM yet.", "0xe0ad0ccd": "The account holds a position the home account does not know.", "0x8bc66396": "HyperEVM could not read Hyperliquid." }[String(r?.data || "").slice(0, 10)] || "" };
  }
  /** Asked from Hyperliquid and not there yet. Like pull() in the contract: what came and what left again, against what was asked for. */
  function coming({ pulled, sent, held, pulledAt, now }) {
    if ([pulled, sent, held, pulledAt, now].some((x) => x === null)) return null;
    const missing = pulled - sent - held; return missing <= 0n ? { amount: 0n, lost: false } : { amount: missing, lost: now >= pulledAt + BigInt(LOST_AFTER) };
  }
  /** Sent from HyperEVM and not there on Elysium. sent: Sent events of the last blocks; came: every USDC transfer to the home account on Elysium, with times.
   *  Each trip arrives as one transfer of the same amount. Only transfers after `since` can belong to these trips. */
  function between(sent, came, since) {
    const there = came.filter((l) => Number(l.blockTimestamp) >= since).map((l) => words(l.data)[0]); let open = 0n;
    for (const l of sent) { const amount = words(l.data)[0], i = there.indexOf(amount); if (i < 0) open += amount; else there.splice(i, 1); }
    return open;
  }
  /** which chains need a transaction, in this order. Off: first where the money leaves, so nothing new sets out. On: first where it arrives. null: unknown */
  function plan(on, stopped) {
    if (stopped.hyper === null || stopped.elysium === null) return null;
    return (on ? ["elysium", "hyper"] : ["hyper", "elysium"]).filter((c) => stopped[c] === on);
  }
  const stateOf = ({ hyper, elysium }) => (hyper === null || elysium === null ? null : hyper && elysium ? "off" : hyper || elysium ? "half" : "on");
  const encodeStop = (yes) => SEL.stop + w32(yes ? 1 : 0);
  function encodeLeast(dollars) { if (typeof dollars !== "bigint" || dollars <= 0n || dollars >= 2n ** 64n) throw new Error("a number is out of range"); return SEL.setLeast + w32(dollars); }
  const pure = { SEL, TOPIC, USDC, LOST_AFTER, one, profitOf, coming, between, plan, stateOf, encodeStop, encodeLeast };

  window.LONGWIN = Object.assign((kit) => {
    const { L, K, E, UI, S, esc, $, view, MULTICALL, isAddr, ask, HYPER, ELYSIUM, money, short, boxLink, when, put, row, run, transact, signerNow, plain, mayWrite } = kit;
    const NONE = "0x" + "0".repeat(40), UNREAD = "Could not read";
    /** dollars of a win: these are small on the testnet, so four places under a dollar. Cut, not rounded */
    const usd = (n) => { const a = n < 0n ? -n : n; return a > 0n && a < 1_000_000n ? (a < 100n ? "under $0.0001" : `$${L.wire(a / 100n, 4)}`) : money(a); };
    let art = null; const artifact = async () => (art ??= await fetch("js/longhome.json?v=1").then((r) => { if (!r.ok) throw new Error("longhome.json"); return r.json(); }));
    const quiet = (p) => Promise.resolve(p).catch(() => null);

    // ---------------------------------------------------------------- reading
    const known = new Map();               // account -> true once both chains have shown the code of a home account
    async function isHome(b) {
      if (known.has(b.account)) return known.get(b.account);
      const codes = await Promise.all([ask("eth_getCode", [b.account, "latest"]), ask("eth_getCode", [b.account, "latest"], HYPER)]), file = await artifact();
      // the road is worked out inside the contract, so its value is taken from the code itself and must be the same on both chains
      const at = 2 + file.immutables.road[0] * 2, roads = codes.map((c) => c.slice(at, at + 64)), same = roads[0] === roads[1] && /^0{24}[0-9a-f]{40}$/.test(roads[0]);
      const yes = same && codes.every((c) => !K.compare(c, file, { owner: BigInt(b.owner), road: BigInt("0x" + roads[0]) }).length);
      known.set(b.account, yes); return yes;
    }
    async function many(home, names, net) {
      const usdc = net === HYPER ? USDC.hyper : USDC.elysium, calls = names.map((n) => (n === "balance" ? { to: usdc, data: SEL.balance + w32(home) } : n === "time" || n === "block" ? { to: MULTICALL, data: SEL[n] } : { to: home, data: SEL[n] }));
      const got = L.decodeMany(await ask("eth_call", [{ to: MULTICALL, data: L.encodeMany(calls) }, "latest"], net), names.length);
      return Object.fromEntries(names.map((n, i) => [n, got[i]]));
    }
    const RARE = 60_000; let hyper = { home: null, at: 0, got: null };
    /** HyperEVM's side, at most once a minute: its public node soon refuses to answer whoever asks more. null: no answer */
    async function atHyperEvm(h) {
      if (hyper.home === h && hyper.got && Date.now() - hyper.at < RARE) return hyper.got;
      const hy = await quiet(many(h, ["stopped", "least", "kept", "pulled", "sent", "pulledAt", "profit", "bot", "balance", "time", "block"], HYPER)); if (!hy) return null;
      // it looks back 1000 blocks at most, about a quarter of an hour. A trip took 73 seconds when it was measured
      const block = one(hy.block), gone = block === null ? null : await quiet(ask("eth_getLogs", [{ address: h, fromBlock: "0x" + (block > 900n ? block - 900n : 0n).toString(16), toBlock: "0x" + block.toString(16), topics: [TOPIC.Sent] }], HYPER));
      hyper = { home: h, at: Date.now(), got: { ...hy, gone, at: Date.now() } }; return hyper.got;
    }
    /** -> { kind: "wallet" | "unknown" | "other" | "home", … }. A read that failed is null, and one chain that does not answer leaves the other's numbers */
    async function look(b) {
      if (b.account === b.owner) return { kind: "wallet" };
      const yes = await quiet(isHome(b)); if (yes === null) return { kind: "unknown" }; if (!yes) return { kind: "other" };
      const h = b.account, topic = "0x" + w32(h);
      const [el, hy, puts, came] = await Promise.all([quiet(many(h, ["stopped", "invested", "feeBox", "bot", "balance"], ELYSIUM)), quiet(atHyperEvm(h)),
        quiet(ask("eth_getLogs", [{ address: h, fromBlock: "0x0", toBlock: "latest", topics: [TOPIC.Invested] }])), quiet(ask("eth_getLogs", [{ address: USDC.elysium, fromBlock: "0x0", toBlock: "latest", topics: [TOPIC.Transfer, null, topic] }]))]);
      const flag = (r) => { const v = one(r); return v === null ? null : v !== 0n; }, d = { kind: "home", home: h, stopped: { hyper: flag(hy?.stopped), elysium: flag(el?.stopped) }, least: one(hy?.least), kept: one(hy?.kept), profit: profitOf(hy?.profit), invested: one(el?.invested),
        feeBox: one(el?.feeBox), bots: [one(el?.bot), one(hy?.bot)], atElysium: one(el?.balance), atHyper: one(hy?.balance), puts: Array.isArray(puts) ? puts : null };
      d.coming = coming({ pulled: one(hy?.pulled), sent: one(hy?.sent), held: d.atHyper, pulledAt: one(hy?.pulledAt), now: one(hy?.time) });
      const gone = hy?.gone; d.seen = hy?.at ?? null;
      d.between = Array.isArray(gone) && Array.isArray(came) && one(hy?.time) !== null ? between(gone, came, Number(one(hy.time)) - 1800) : null;
      return d;
    }

    // ---------------------------------------------------------------- the card
    const FACTS = `<ul class="lg-facts"><li>Only wins that are realised go back. A gain on paper does not count. A win needs take profit, another sale, or closing the long.</li>
      <li>Losses, trading fees and funding are made good first, and the Vault fees that came in stay for the long.</li>
      <li>On the testnet, Vault fees cannot reach a new home account: the bridge there only pays accounts that also exist on the real Hyperliquid, and money sent to others is gone. So the full circle does not run by itself here.</li>
      <li>Vault shares can lose value too.</li></ul>`;
    const draft = { least: "" };
    function onWay(w) {
      const parts = [["asked from Hyperliquid, not there yet", w.coming === null ? null : w.coming.lost ? 0n : w.coming.amount], ["on HyperEVM", w.atHyper], ["between the two networks", w.between], ["on Elysium, before the vault", w.atElysium]];
      const bad = parts.filter(([, v]) => v === null).map(([n]) => n), sum = parts.reduce((n, [, v]) => n + (v ?? 0n), 0n), some = parts.filter(([, v]) => v).map(([n, v]) => `${usd(v)} ${n}`);
      const small = [...some, ...(bad.length ? [`Could not read: ${bad.join("; ")}`] : []), ...(w.coming?.lost ? [`${usd(w.coming.amount)} was asked for and did not come. The next time asks for it again`] : []), ...(!bad.length && !some.length ? ["Nothing. Trips between the networks are only seen for about 15 minutes"] : [])];
      return row("On its way", bad.length ? (sum ? `${usd(sum)} or more` : UNREAD) : usd(sum), small.join(". "), bad.length ? "lg-warn" : "");
    }
    function draw(D) {
      const el = $("#lgWin"), w = D.win, b = D.box;
      if (!w || w.kind === "unknown") return put(el, `<p class="wait-line lg-off"><b>Could not read</b> whether this box trades on a home account. The page tries again by itself.</p>`);
      if (w.kind === "wallet") return put(el, `<p class="lg-intro">This box trades on an ordinary wallet's account, where only that wallet can take money out, with a signature each time. So wins cannot go back into the vault by themselves: that needs a home account, a small contract that is the Hyperliquid account, and it has to be chosen before the first long because a box can never change its account.</p>`);
      if (w.kind === "other") return put(el, `<p class="lg-intro">This box trades on an account that is neither its owner's wallet nor a home account this page knows. So nothing can be shown or switched here.</p>`);
      const st = stateOf(w.stopped), may = mayWrite(), left = (on) => plan(on, w.stopped) || [], name = { hyper: "HyperEVM", elysium: "Elysium" }, p = w.profit.amount, nobot = w.bots.some((x) => x === 0n);
      const html = `<p class="lg-intro">Wins from the long can go back into the vault as shares of yours. There they take part in the Vault fees, and those fees go into the long again.</p>
        <dl class="lg-tiles">
        ${row("Realised wins waiting", p === null ? UNREAD : p > 0n ? usd(p) : "None", p === null ? w.profit.why || "HyperEVM does not answer" : p > 0n ? `On Hyperliquid. ${w.least === null ? "" : p < w.least ? `Goes on from ${usd(w.least)}` : "Ready for the next time the bot looks, if it is not needed as margin"}` : p < 0n ? `${usd(p)} has to be made good first, from losses and costs` : "Nothing was won beyond the money that came in", p === null ? "lg-warn" : "")}
        ${onWay(w)}
        ${row("Became vault shares", w.invested === null ? UNREAD : usd(w.invested), w.puts === null ? "Could not read how often" : w.puts.length ? `In all so far, ${w.puts.length === 1 ? "once" : `${w.puts.length} times`}, last on ${when(Number(w.puts.at(-1).blockTimestamp) * 1000)}` : "Not once so far", w.invested === null ? "lg-warn" : "")}
        ${row("Compounding", st === null ? UNREAD : { on: "On", off: "Off", half: "Half off" }[st], st === null ? `No answer from ${["hyper", "elysium"].filter((c) => w.stopped[c] === null).map((c) => name[c]).join(" and ")}` : st === "on" ? (nobot ? "But no bot is set, so nothing moves by itself" : "It moves only while your bot runs") : st === "off" ? "On both networks" : w.stopped.hyper ? "Nothing leaves Hyperliquid, but what is on Elysium still goes into the vault" : "Wins still leave Hyperliquid, and wait on Elysium before the vault", st === "on" ? "" : "lg-warn")}
        </dl>
        ${w.feeBox === 0n ? `<p class="wait-line lg-off"><b>No fee box is set,</b> so wins wait on Elysium and do not become shares.</p>` : ""}
        <p class="lg-fine">Home account ${boxLink(w.home)}, at the same address on both networks. ${w.seen ? `HyperEVM's side was read at ${new Date(w.seen).toLocaleTimeString("en-GB")}, about once a minute.` : ""}${w.feeBox ? ` The shares lie in your fee box ${boxLink("0x" + w.feeBox.toString(16).padStart(40, "0"))}.` : ""}${w.kept ? ` ${usd(w.kept)} in the account is noted as your own money and does not count as a win.` : ""}${b.rules.target ? "" : " Take profit is off in this box."}</p>
        <div class="vault-grid lg-two-cards"><article class="vault"><div class="pair"><h3>On or off</h3><span class="badge ${st === "on" ? "in" : "out"}">${st === null ? UNREAD : { on: "On", off: "Off", half: "Half off" }[st]}</span></div>
          <p class="sub">Off is only off when both networks are stopped, so it takes one transaction on HyperEVM's testnet and one on Elysium's. Then no win leaves Hyperliquid and none goes into the vault.</p>
          <p class="sub">Money already on its way is not lost and not called back. It stops at your home account on the next network and waits there until you switch on again, or take it out with your wallet in a terminal. Shares you have stay yours.</p>
          <div class="lg-act">${st === null || !may ? "" : `${left(false).length ? `<button type="button" class="btn" data-win="off"${S.busy ? " disabled" : ""}>${st === "half" ? `Switch off on ${name[left(false)[0]]} too` : "Switch off…"}</button>` : ""}${left(true).length ? `<button type="button" class="btn" data-win="on"${S.busy ? " disabled" : ""}>${st === "half" ? `Switch on again on ${name[left(true)[0]]}` : "Switch on…"}</button>` : ""}`}<span class="lg-why">${may ? (st === null ? "Both networks have to answer first." : "") : "Only the owner of the box can change it."}</span></div><p class="lg-say" data-say="win" role="status"></p></article>
        <article class="vault"><div class="pair"><h3>Smallest amount</h3></div><p class="sub">Wins wait on Hyperliquid until they reach it. Now: <b>${w.least === null ? UNREAD : usd(w.least)}</b>. The bot carries nothing under $0.50 between the networks or into the vault, so a smaller win would wait on HyperEVM.</p>
          ${may ? `<div class="lg-fields"><label>New smallest amount<span><input type="text" inputmode="decimal" autocomplete="off" maxlength="12" data-win-least value="${esc(draft.least)}"><i>$</i></span></label></div>` : ""}
          <div class="lg-act">${may ? `<button type="button" class="btn" data-win="least">Save it</button>` : ""}<span class="lg-why" data-win-why>${may ? "" : "Only the owner of the box can change it."}</span></div><p class="lg-say" data-say="least" role="status"></p></article></div>${FACTS}`;
      const said = [...el.querySelectorAll("[data-say]")].map((x) => [x.dataset.say, x.innerHTML]), typing = document.activeElement?.matches?.("[data-win-least]") ? document.activeElement.selectionStart : null;
      if (put(el, html)) { for (const [k, v] of said) { const x = $(`[data-say="${k}"]`, el); if (x) x.innerHTML = v; } if (typing !== null) { const i = $("[data-win-least]", el); i?.focus({ preventScroll: true }); i?.setSelectionRange(typing, typing); } }
      leastState(D);
    }
    function leastRead(D) {
      const t = draft.least.trim(), v = L.dollarsIn(t);
      return !t ? { why: "" } : v === null ? { why: "Enter dollars, at most two places after the point." } : v === 0n ? { why: "It has to be more than 0." } : v === D.win.least ? { why: "That is the amount now." } : { v };
    }
    function leastState(D) { const b = $('[data-win="least"]', view); if (!b) return; const r = leastRead(D); b.disabled = !r.v || S.busy; $("[data-win-why]", view).textContent = r.why || "One transaction on HyperEVM's testnet."; }

    // ---------------------------------------------------------------- sending: only to the owner's own home account
    function mine() {
      const D = kit.look(), { me } = signerNow();
      if (!mayWrite() || D.win?.kind !== "home" || D.box.owner !== me || !known.get(D.win.home)) throw plain("Only the owner of the box can do that.");
      return D.win;
    }
    async function flip(on, say) {
      const w = mine(), todo = plan(on, w.stopped); if (!todo) throw plain("Both networks have to answer first. Nothing was sent.");
      let hash = null;
      for (const [i, c] of todo.entries()) {
        const net = c === "hyper" ? HYPER : ELYSIUM, head = todo.length > 1 ? `Step ${i + 1} of ${todo.length}, ${net.name}: ` : "";
        try { hash = (await transact({ to: w.home, data: encodeStop(!on), net }, (t, html) => say(head + t, html))).hash; hyper.at = 0; }
        catch (e) { if (i) throw plain(`Only ${todo[0] === "hyper" ? "HyperEVM" : "Elysium"} was changed. The step on ${net.name} is still missing: ${e?.code === 4001 ? "you cancelled it in the wallet" : e?.plain ? e.message : "it did not go through"}`); throw e; }
        if (c === "hyper") hash = null;       // the explorer of this page only knows Elysium
      }
      return hash;
    }
    function confirm(on, D) {
      const w = D.win, todo = plan(on, w.stopped); if (!todo?.length) return;
      const nets = todo.map((c) => (c === "hyper" ? "HyperEVM's testnet" : "Elysium's testnet"));
      const body = UI.show(`<h3>Switch compounding ${on ? "on" : "off"}?</h3><p class="sub">Two testnets, test money</p>
        <dl class="lg-sum">${nets.map((n, i) => `<div><dt>${nets.length > 1 ? `Transaction ${i + 1}` : "Transaction"}</dt><dd>${n}</dd></div>`).join("")}<div><dt>Home account</dt><dd>${short(w.home)}</dd></div></dl>
        <p>${on ? "Realised wins may leave Hyperliquid again and become vault shares, when your bot runs. Shares can lose value." : "No new win leaves Hyperliquid, and nothing goes into the vault. Money already on its way waits in your home account."}</p>
        <p>${nets.length > 1 ? "It is only done after both. Your wallet changes the network in between and needs a little test HYPE on each." : "Your wallet needs a little test HYPE there."}</p>
        <div class="acts-col"><button type="button" class="btn gold" data-yes>${on ? "Switch on" : "Switch off"}</button><button type="button" class="btn ghost" data-ui="close">Not now</button></div>`);
      $("[data-yes]", body).addEventListener("click", () => { UI.close(); run("win", (say) => flip(on, say), on ? "Compounding is on, on both networks." : "Compounding is off, on both networks."); });
    }
    view.addEventListener("input", (e) => { if (e.target.matches("[data-win-least]")) { draft.least = e.target.value; leastState(kit.look()); } });
    view.addEventListener("click", (e) => {
      const a = e.target.closest("[data-win]")?.dataset.win, D = kit.look(); if (!a || S.busy || !mayWrite() || D.win?.kind !== "home") return;
      if (a !== "least") return confirm(a === "on", D);
      const { v } = leastRead(D); if (v) run("least", async (say) => { await transact({ to: mine().home, data: encodeLeast(v), net: HYPER }, say); hyper.at = 0; draft.least = ""; }, "Saved in your home account on HyperEVM's testnet.");
    });
    document.addEventListener("pactolus:account", () => { draft.least = ""; });
    return { look, draw };
  }, pure);
})();
