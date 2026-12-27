// Auto long, "Create your own" (testnet preview): the checklist from an empty wallet to a box that can trade, inside /app#long.
// js/long.js fetches this file and js/longkeys.js (the sums) only while the preview is on. Every step reads the chain or Hyperliquid's testnet to
// see whether it is done, so a reload in the middle loses nothing. All transactions go through transact() in long.js: chain 99801 only.
window.LONGNEW = (kit) => {
  const { L, K, E, UI, S, esc, $, view, MULTICALL, isAddr, need, w32, ask, info, post, creatorOf, money, when, ago, short, txLink, boxLink, put, refresh, draw, run, send, transact, signerNow, toTestnet, plain } = kit;
  const EXCHANGE = "https://api.hyperliquid-testnet.xyz/exchange";                       // testnet, and the message itself says Testnet
  const LINKS = { hype: "https://elysium.kinetiq.xyz/testnet-faucet", usdc: "https://app.hyperliquid-testnet.xyz/drip", rule: "https://hyperliquid.gitbook.io/hyperliquid-docs/onboarding/testnet-faucet", api: "https://app.hyperliquid-testnet.xyz/API" };
  const out = (url, text) => `<a href="${url}" target="_blank" rel="noopener noreferrer">${text}</a>`;
  const ONE_ORDER = 10_200_000n;       // the smallest order of LongBox and Hyperliquid, in millionths of a dollar
  const hype = (wei) => { const s = L.wire(wei / 10n ** 12n, 6); return wei > 0n && s === "0" ? "under 0.000001" : s; };

  // what this browser remembers: the coin somebody is setting up, and a creation that is still on its way. Never anything secret
  const NOTE = "pactolus.longnew", all = () => { try { return JSON.parse(localStorage.getItem(NOTE)) || {}; } catch { return {}; } };
  const note = (me) => { const n = all()[me]; return n && L.COINS.includes(n.coin) ? n : null; };
  const keep = (me, n) => { const a = all(); if (n) a[me] = n; else delete a[me]; try { localStorage.setItem(NOTE, JSON.stringify(a)); } catch {} };
  const draft = { allowance: "", bot: "", newBot: "" };
  let art = null; const artifact = async () => (art ??= await fetch("js/longbox.json?v=1").then((r) => { if (!r.ok) throw plain("A part of this page did not load. Nothing was sent. Load the page again."); return r.json(); }));

  // ---------------------------------------------------------------- reading where somebody stands
  /** a creation that was sent earlier -> { state: "wait" | "failed" | "lost" | "wrong" | "made", box, wrong } */
  async function creationOf(me, p) {
    if (!/^0x[0-9a-f]{64}$/i.test(p.tx || "")) return null;
    const rc = await ask("eth_getTransactionReceipt", [p.tx]);
    if (!rc) return Date.now() - p.at > 600_000 && !await ask("eth_getTransactionByHash", [p.tx]) ? { state: "lost" } : { state: "wait" };
    if (rc.status !== "0x1") return { state: "failed" };
    const box = String(rc.contractAddress || "").toLowerCase(), want = p.want || {};
    if (!isAddr(box)) return { state: "wrong", wrong: ["address"] };
    const [code, [b]] = await Promise.all([ask("eth_getCode", [box, "latest"]), kit.readBoxes([box])]), wrong = K.inspect(code, await artifact(), { ...want, owner: me, account: me });
    if (!b || b.owner !== me || b.account !== me || b.asset !== want.asset || b.maxLeverage !== want.maxLeverage) wrong.push("settings");
    // bot and allowance can be changed later by the owner, so they are only compared while the box is new
    if (b && !b.buys && (b.bot !== String(want.bot).toLowerCase() || String(b.allowance) !== want.allowance)) wrong.push("bot or allowance");
    return wrong.length ? { state: "wrong", box, wrong } : { state: "made", box };
  }
  const checked = new Map();             // box -> "" or what is wrong with its code
  async function codeOf(b, u) {
    if (!checked.has(b.address)) checked.set(b.address, K.inspect(await ask("eth_getCode", [b.address, "latest"]), await artifact(), { owner: b.owner, account: b.account, asset: b.asset, szDecimals: u.szDecimals, maxLeverage: b.maxLeverage }).join(", "));
    return checked.get(b.address);
  }
  async function signerAnswers(b) {
    const [logs, block] = await Promise.all([ask("eth_getLogs", [{ address: b.address, fromBlock: "0x0", toBlock: "latest", topics: [[K.TOPIC.Asked, K.TOPIC.Answer]] }]), ask("eth_getBlockByNumber", ["latest", false])]);
    if (!Array.isArray(logs)) throw Object.assign(new Error("Not an answer."), { offline: kit.RPC });
    return { ...K.agentOf(b.address, b.account, logs, Number(block.timestamp)), last: Number(logs.filter((l) => l.topics[0] === K.TOPIC.Asked).at(-1)?.blockTimestamp ?? 0), now: Number(block.timestamp) };
  }
  /** Hyperliquid's list of who may trade on this account */
  async function approvals(me) { const list = await info({ type: "extraAgents", user: me }); if (!Array.isArray(list)) throw new Error("Hyperliquid's testnet did not say who may trade on your account."); return list.filter((x) => isAddr(x?.address) && Number(x.validUntil) > Date.now()); }

  /** for look() in long.js: d is what it found, ctx Hyperliquid's market data */
  async function lookSetup(d, ctx) {
    const me = d.me, b = d.box, n = note(me);
    if (n?.tx) {
      const c = await creationOf(me, n);
      if (c?.state === "made") { keep(me, { coin: n.coin }); kit.saved.set({ ...kit.saved.get(), [me]: c.box }); S.pick[n.coin] = c.box; if (!d.boxes.some((x) => x.address === c.box)) { kit.forget(); setTimeout(refresh, 50); } }
      else if (c?.state === "failed" || c?.state === "lost") keep(me, { coin: n.coin, ended: c.state, was: n.tx });
      else if (c) return { me, creation: c, tx: n.tx, coin: n.coin };
    }
    if (b && (b.account !== me || b.old)) return null;            // a home account cannot be set up here
    const calls = [{ to: MULTICALL, data: "0x4d2301cc" + w32(me) }, ...(b ? [{ to: MULTICALL, data: "0x4d2301cc" + w32(b.bot) }, { to: b.address, data: "0x7e80f544" }] : [])];
    const [many, role, acct, agents] = await Promise.all([ask("eth_call", [{ to: MULTICALL, data: L.encodeMany(calls) }, "latest"]), info({ type: "userRole", user: me }), info({ type: "clearinghouseState", user: me }), approvals(me)]);
    const [has, botHas, cost] = L.decodeMany(many, calls.length).map((x) => (x.ok ? need(x.data, 1)[0] : 0n));
    const s = { me, has, botHas, cost, exists: role?.role === "user", role: role?.role, free: L.units(acct?.withdrawable ?? "0", 6), agents, ended: n?.ended, was: n?.was };
    if (!b) return s;
    s.code = await codeOf(b, ctx[0].universe[b.asset]); s.mine = await creatorOf(b.address) === me;
    const should = K.officialAgent(b.address, b.account); s.approved = agents.find((x) => x.address.toLowerCase() === should) || null;
    s.signer = s.approved ? null : await signerAnswers(b);
    s.alive = Math.max(b.signals?.at || 0, b.lastDeadline ? b.lastDeadline - 15_000 : 0);
    return s;
  }

  // ---------------------------------------------------------------- the checklist
  const say = (k) => `<p class="lg-say" data-say="${k}" role="status"></p>`;
  /** what is still needed for network fees: creating is about 4.7 million gas, a question to the box about its cost twice */
  const needs = (b, s) => (!b ? 1_000_000_000_000_000n : s.approved || s.signer?.state === "ok" ? 0n : 100_000_000_000_000n + 6n * s.cost);

  function steps(D, s) {
    const b = D.box, coin = D.coin, c = coin && esc(coin), fee = needs(b, s), rich = s.has > 0n && s.has >= fee, funded = s.exists && (s.free >= ONE_ORDER || !!D.pos || !!s.alive), sound = b && s.mine && !s.code, list = [];
    const step = (id, title, done, text, body = "", mark) => list.push({ id, title, done, text, body, mark });
    step("gas", "Test HYPE for network fees", rich, `You have ${hype(s.has)} test HYPE on Elysium's testnet.${fee ? ` The steps left on this page need about ${hype(fee)}.` : ""}${rich ? "" : ` You get some at ${out(LINKS.hype, "Elysium's own faucet page")}. It has no value.`}`);
    step("usdc", "Test USDC on Hyperliquid", funded, !s.exists ? `This wallet has no account on Hyperliquid's testnet yet. It starts to exist with the first test USDC. ${out(LINKS.usdc, "Hyperliquid's testnet faucet")} gives some, but ${out(LINKS.rule, "only to a wallet that has deposited on the real Hyperliquid before")}. Otherwise somebody who has test USDC there has to send you some.`
      : `${money(s.free)} is free in your account there. The smallest order is about $10 at 1x.${funded ? "" : ` More comes from ${out(LINKS.usdc, "Hyperliquid's testnet faucet")}, ${out(LINKS.rule, "for wallets that have deposited on the real one")}. It has to be in the perps balance.`}`);
    const pend = s.creation;
    step("box", b ? `Your ${c} box` : "Create your box", !!sound, b ? (sound ? `Box ${boxLink(b.address)} is yours. Its code on the chain is the code of this page, made for your wallet and ${c}.`
      : !s.mine ? "Another wallet made this box and named you as its owner. Do not use it." : "The code of this box is not the code this page knows. It can still work, but finish it in the terminal.") : "A small contract on Elysium's testnet that holds your rules. Only your wallet can change it.", b ? "" : formOf(D, s));
    const g = s.signer, ready = sound && !s.approved;
    step("ask", "Ask the box who signs its orders", !!s.approved || g?.state === "ok", s.approved || g?.state === "ok" ? "Answered, and the answers fit the keys that Kinetiq, the team behind Elysium, has published." : "The box asks three times. Anybody can send it a false answer, so this page compares every answer with Kinetiq's published keys.", ready && g.state !== "ok" ? askBody(b, g, rich) : "");
    step("agent", "Let the box trade on your account", !!s.approved, s.approved ? `Approved on Hyperliquid's testnet under the name ${esc(s.approved.name)}, until ${new Date(Number(s.approved.validUntil)).toLocaleDateString("en-GB", { day: "numeric", month: "long", year: "numeric" })}. After that you approve it again. End it earlier on ${out(LINKS.api, "Hyperliquid's own page")}.`
      : "You sign one message for Hyperliquid's testnet. It costs nothing.", ready && g.state === "ok" ? agentBody(s, b, g) : "");
    step("lev", "Leverage, if you want it", b?.leverage > 1 || !!D.pos, b ? `Your box is set to ${b.leverage}x.${b.leverage > 1 ? "" : " A new box starts there. You can choose another below, once the step before is done."}` : "A new box starts at 1x, where nothing is borrowed. You can choose another once the box is there.", "", "Optional");
    const none = !b || BigInt(b.bot) === 0n;
    step("bot", "A bot that runs", !!b && !none && !!s.alive, !b ? "<b>The box does nothing until a bot runs.</b> We do not run one for others. Today you need your own, on a computer with a terminal." : none ? "<b>Your box does nothing: it has no bot.</b> We do not run one for others. Today you need your own, on a computer with a terminal."
      : `Bot ${boxLink(b.bot)} has ${hype(s.botHas)} test HYPE for its network fees. ${s.alive ? `Last sign of life: ${ago(s.alive)}.` : "<b>No sign of life so far.</b> The box does nothing until this bot runs."}`, b ? botBody(b, none) : "");
    if (pend) for (const x of list) if (x.id !== "box") x.body = "";
    return list;
  }
  const coins = (D) => `<fieldset class="ab-pick lg-coins"><legend>Coin. It cannot be changed later</legend>${L.COINS.map((x) => `<label><input type="radio" name="lgCoin" value="${x}"${x === D.coin ? " checked" : ""}><span><b>${x}</b><small>${D.usable.some((y) => y.coin === x) ? "Has a box" : "No box yet"}</small></span></label>`).join("")}</fieldset>`;
  function formOf(D, s) {
    return `${s.ended ? `<p class="wait-line lg-off">${s.ended === "failed" ? "The last try failed on the network, and no box was made." : "The last try never reached the network, and no box was made."} ${txLink(s.was, "Look at it")}</p>` : ""}${coins(D)}
      <div class="lg-fields"><label>Orders the bot may send in all<span><input type="text" inputmode="decimal" autocomplete="off" maxlength="12" data-new="allowance" value="${esc(draft.allowance)}"><i>$</i></span></label>
      <label>Address of the bot, if you have one<span><input type="text" autocomplete="off" spellcheck="false" maxlength="42" data-new="bot" value="${esc(draft.bot)}"></span></label></div>
      <p class="lg-fine">The dollars count the size of all orders together, not the fees: $1 of fees at 5x is a $5 order. When they are used up, the bot can buy no more. The bot can buy within them and sell by your rules, but not withdraw. Leave its address empty if you have none, and set it later.</p>
      <p class="lg-fine"><b>A shared bot,</b> one that serves many people, spends any free USDC in your Hyperliquid testnet account, up to the dollars above. Not only Vault fees.</p>
      <p class="lg-fine">A box made here cannot compound its wins. That needs a home account, chosen before the first long, and this page cannot make one.</p>
      <div class="lg-act"><button type="button" class="btn gold" data-new-act="create">Create the box…</button><span class="lg-why" data-new-why></span></div>${say("create")}`;
  }
  /** what stands in the form -> { args } or { why } */
  function formRead(D, me = E.W.address) {
    const q = L.dollarsIn(draft.allowance), t = draft.bot.trim();
    if (!D?.coin || D.box) return { why: "Pick a coin." };
    if (!draft.allowance.trim()) return { why: "Enter the dollars of orders." };
    if (q === null) return { why: "Enter the dollars as a number." };
    if (q < ONE_ORDER) return { why: "One order is a little over $10. Less than $10.20 would buy nothing." };
    if (t && (!isAddr(t) || BigInt(t) === 0n)) return { why: "The bot's address starts with 0x and has 42 characters." };
    if (t.toLowerCase() === me) return { why: "That is your own wallet. A bot needs its own key, never yours." };
    return { args: { owner: me, account: me, bot: t ? t.toLowerCase() : "0x" + "0".repeat(40), asset: D.m.asset, szDecimals: D.m.szDecimals, maxLeverage: D.m.tiers[0].max, allowance: q } };
  }
  function askBody(b, g, rich) {
    if (g.state === "alarm") return `<p class="wait-line lg-off"><b>Do not approve anything.</b> At least one answer does not fit the published keys, so somebody sent a false one. The safe way on is another box, made in the terminal.</p>`;
    const left = K.ASKS - g.answered, open = g.asked - g.answered, soon = open > 0 && g.now - g.last < 30;
    if (g.state === "wait") return `<p class="lg-why">${g.answered} answers, all from the right key. Now one minute of waiting, so that a false answer has time to show up. This page goes on by itself.</p>`;
    return `<div class="lg-act"><button type="button" class="btn gold" data-new-act="ask"${rich && !soon ? "" : " disabled"}>Ask, ${g.answered + 1} of ${K.ASKS}</button><span class="lg-why">${soon ? "Waiting for the answer. It takes a few seconds." : `${g.answered} of ${K.ASKS} answered${open > 0 ? `, ${open} without an answer so far` : ""}. ${left === 1 ? "One more transaction" : `${left} more transactions`} from your wallet.`}</span></div>${say("ask")}`;
  }
  const full = (s) => s.agents.filter((x) => x.name).length >= 3;
  function agentBody(s, b, g) {
    return `<p class="lg-fine">It signs with <span class="lg-mono lg-long">${g.agent}</span></p>${!s.exists ? `<p class="lg-why">First your account on Hyperliquid's testnet has to exist.</p>` : full(s) ? `<p class="wait-line lg-off">Hyperliquid takes three named approvals for an account, and yours has ${s.agents.filter((x) => x.name).length}. It will probably refuse another. You can remove one on ${out(LINKS.api, "its own page")}.</p>` : ""}
      <div class="lg-act"><button type="button" class="btn gold" data-new-act="approve"${s.exists ? "" : " disabled"}>Approve…</button><span class="lg-why">You see first what it may do.</span></div>${say("approve")}`;
  }
  function botBody(b, none) {
    return `<details class="lg-more"${none ? " open" : ""}><summary>${none ? "Set the bot's address" : "Change the bot"}</summary><div class="lg-fields"><label>Address of the bot<span><input type="text" autocomplete="off" spellcheck="false" maxlength="42" data-new="newBot" value="${esc(draft.newBot)}"></span></label></div>
      <div class="lg-act"><button type="button" class="btn" data-new-act="bot">Set the bot</button><span class="lg-why" data-new-why2></span></div>
      <p class="lg-fine"><b>A shared bot,</b> one that serves many people, spends any free USDC in your Hyperliquid testnet account, up to ${money(b.allowance)}, what is left of your box's allowance. Not only Vault fees.</p>
      <p class="lg-fine">Your own bot needs its own key and about 0.02 test HYPE for network fees. How to start it is in the README of the code, folder feelongs. Your Vault fees also need that program for the way to Hyperliquid.</p></details>${say("bot")}`;
  }
  function botRead(D) {
    const t = draft.newBot.trim().toLowerCase();
    return !t ? { why: "" } : !isAddr(t) || BigInt(t) === 0n ? { why: "An address starts with 0x and has 42 characters." } : t === E.W.address ? { why: "That is your own wallet. A bot needs its own key, never yours." } : t === D.box.bot ? { why: "This bot is already set." } : { bot: t };
  }

  function drawNew(D) {
    const sec = $("#lgNewSec"), el = $("#lgNew"), s = D?.setup, b = D?.box, mine = D?.tab === "mine";
    // shown while something is missing: no box for this coin, or a box that cannot trade yet
    sec.hidden = !mine || !s || (!!b && !s.creation && !!s.approved && s.alive > 0 && BigInt(b.bot) !== 0n);
    if (sec.hidden) return;
    put($("#lgH0"), b ? `Finish your ${esc(b.coin)} box` : "Create your own auto long");
    if (!el.firstChild?.dataset?.intro) {
      el.innerHTML = `<div data-intro="1"></div><ol class="lg-check"></ol><div data-foot="1"></div>`; el.drawn = null;
    }
    const [intro, ol, foot] = el.children;
    put(intro, `<p class="lg-intro">Every person has their own box. Here you create it and connect it to your own Hyperliquid testnet account, with this wallet. Use a wallet that only holds test money.</p>
      <p class="wait-line"><b>What you cannot do here yet:</b> run the bot. The box does nothing until one runs, and we do not run one for others. That part still needs a computer with a terminal.</p>`);
    if (s.creation) {
      const c = s.creation;
      put(ol, `<li class="now"><i>3</i><div><h3>Your ${esc(s.coin)} box</h3>${c.state === "wait" ? `<p>It was sent and is not in a block yet. Do not send it again. This page keeps looking, also after a reload. ${txLink(s.tx, "See it")}</p>`
        : `<p class="wait-line lg-off"><b>Do not use this box.</b> What stands on the chain is not what you asked for (${esc(c.wrong.join(", "))}). ${txLink(s.tx, "Transaction")}</p><div class="lg-act"><button type="button" class="btn" data-new-act="forget">Put it aside and start again</button></div>`}${say("create")}</div></li>`);
      return put(foot, "");
    }
    const list = steps(D, s), now = list.find((x) => !x.done && x.body)?.id ?? list.find((x) => !x.done && !x.mark)?.id;
    if (ol.children.length !== list.length) { ol.innerHTML = list.map((x, i) => `<li data-step="${x.id}"><i>${i + 1}</i><div><h3></h3><p></p><div></div></div></li>`).join(""); ol.drawn = null; }
    for (const x of list) {              // each part on its own, so that nothing somebody is typing is lost when a balance changes
      const li = $(`[data-step="${x.id}"]`, ol), [h, p, body] = li.lastElementChild.children;
      li.className = x.done ? "done" : x.id === now ? "now" : "";
      put(h, `${x.title} <span class="badge ${x.done ? "in" : "soon"}">${x.done ? "Done" : x.mark || "To do"}</span>`); put(p, x.text);
      const said = $(".lg-say", body)?.innerHTML, k = $(".lg-say", body)?.dataset.say;
      if (put(body, x.body) && said && $(".lg-say", body)?.dataset.say === k) $(".lg-say", body).innerHTML = said;
    }
    put(foot, `${kit.left() ? `<p class="lg-fine">${kit.left()} ${kit.left() === 1 ? "box names" : "boxes name"} you as the owner but came from another wallet. The page leaves them out.</p>` : ""}${b ? "" : `<form class="lg-paste" data-form="paste"><label for="lgPaste">You have a box, and it is not found? Paste its address.</label><div><input id="lgPaste" type="text" autocomplete="off" spellcheck="false" maxlength="42"><button type="submit" class="btn">Look it up</button></div><p class="lg-say" role="status"></p></form>
      <p class="lg-fine">Want to see one at work first? <button type="button" class="btn sm" data-tab="example">Show the example</button></p>`}`);
    formState(D);
  }
  function formState(D) {
    const btn = $('[data-new-act="create"]', view), bot = $('[data-new-act="bot"]', view);
    if (btn) { const f = formRead(D); btn.disabled = !f.args || S.busy; $("[data-new-why]", view).textContent = f.why || ""; }
    if (bot) { const f = botRead(D); bot.disabled = !f.bot || S.busy; $("[data-new-why2]", view).textContent = f.why || ""; }
    for (const x of ["ask", "approve"]) { const t = $(`[data-new-act="${x}"]`, view); if (t && S.busy) t.disabled = true; else if (t && x === "approve") t.disabled = !D.setup.exists; }
  }

  // ---------------------------------------------------------------- doing it
  const testLine = `<p class="sub">Elysium testnet, test money</p>`, rows = (list) => `<dl class="lg-sum">${list.map(([a, b]) => `<div><dt>${a}</dt><dd>${b}</dd></div>`).join("")}</dl>`;
  function confirmCreate(D) {
    const { args: a } = formRead(D), coin = D.coin; if (!a) return;
    const none = BigInt(a.bot) === 0n, body = UI.show(`<h3>Create your ${esc(coin)} box?</h3>${testLine}
      ${rows([["Owner, and the account it trades on", short(a.owner)], ["Coin", esc(coin)], ["Orders the bot may send in all", money(a.allowance)], ["Bot", none ? "None yet" : short(a.bot)], ["Leverage", "1x to start"]])}
      <p>Coin and account can never be changed. Your wallet shows this as a contract creation without a recipient. ${none ? "Without a bot the box does nothing." : "The box does nothing until this bot runs."}</p>
      <div class="acts-col"><button type="button" class="btn gold" data-yes>Create the box</button><button type="button" class="btn ghost" data-ui="close">Not now</button></div>`);
    $("[data-yes]", body).addEventListener("click", () => { UI.close(); run("create", (out) => create(a, coin, out), "The box is there, and its code is what you asked for."); });
  }
  async function create(a, coin, out) {
    const { me } = signerNow(), old = note(me);
    if (me !== a.owner) throw plain("The account in your wallet changed. Nothing was sent. Start again.");
    if (old?.tx) throw plain("A box is already on its way. Wait for it first.");
    const code = await artifact(), want = { ...a, allowance: String(a.allowance) };
    const { hash, rc } = await transact({ data: K.creation(code, a),
      // the simulation gives the finished code: look at it before anybody signs
      check: (made) => { if (K.inspect(made, code, a).length) throw plain("The try-out gave another contract than the one you asked for. Nothing was sent."); },
      sent: (tx) => keep(me, { coin, tx, at: Date.now(), want }) }, out).catch((e) => { if (/failed on the network/.test(e.message)) keep(me, { coin, ended: "failed", was: e.hash }); throw e; });
    out("Comparing the code on the chain…");
    const c = await creationOf(me, note(me) || { tx: hash, want });
    if (c?.state !== "made" || c.box !== String(rc.contractAddress).toLowerCase()) throw Object.assign(plain("The box on the chain could not be confirmed as what you asked for. Do not use it before this page says so."), { hash });
    keep(me, { coin }); kit.saved.set({ ...kit.saved.get(), [me]: c.box }); S.pick[coin] = c.box; S.coin = coin; draft.allowance = draft.bot = ""; kit.forget();
    return hash;
  }

  async function askBox(out) {
    const b = kit.look()?.box, cost = need(await ask("eth_call", [{ to: b.address, data: "0x7e80f544" }, "latest"]), 1)[0];
    return send("ask", [], out, cost * 2n);           // the price may move until it is in a block; what is left stays with Elysium's own contract
  }

  function confirmApprove(D) {
    const b = D.box, s = D.setup, agent = s.signer?.agent; if (!agent) return;
    const name = K.agentName(b.coin, b.address), body = UI.show(`<h3>Let this box trade?</h3><p class="sub">Hyperliquid testnet, test money</p>
      ${rows([["Signs the orders", `<span class="lg-mono lg-long">${agent}</span>`], ["For your box", short(b.address)], ["Name on Hyperliquid", esc(name)], ["Bot of the box", BigInt(b.bot) === 0n ? "None yet" : short(b.bot)], ["Orders it may still send", money(b.allowance)]])}
      <p><b>It may</b> open and close trades and set the leverage on your whole Hyperliquid testnet account, for any coin. All money there can be lost that way.</p>
      <p><b>It may not</b> withdraw your money or send it to anybody.</p>
      <p>Your box only gives it orders for ${esc(b.coin)}, by your rules. The key itself is held by Kinetiq, not by us and not by you, so you also trust them. The approval runs out after some months.</p>
      <div class="acts-col"><button type="button" class="btn gold" data-yes>Sign the approval</button><button type="button" class="btn ghost" data-ui="close">Not now</button></div>`);
    $("[data-yes]", body).addEventListener("click", () => { UI.close(); run("approve", (out) => approve(b, agent, name, out), "Approved on Hyperliquid's testnet."); });
  }
  async function approve(b, agent, name, out) {
    const { me, p, still } = signerNow();
    out("Checking the box and its answers once more…");
    // everything again and fresh, not from the last look
    checked.delete(b.address);
    const g = await signerAnswers(b), [now] = await kit.readBoxes([b.address]), bad = K.inspect(await ask("eth_getCode", [b.address, "latest"]), await artifact(), { owner: me, account: me, asset: b.asset, szDecimals: String(b.toE8).length - 3, maxLeverage: b.maxLeverage });
    if (g.state !== "ok" || g.agent !== agent || bad.length || now?.owner !== me || now.account !== me || now.bot !== b.bot || await creatorOf(b.address) !== me) throw plain("The box or its answers changed. Nothing was signed. Look at the steps again.");
    if ((await info({ type: "userRole", user: me }))?.role !== "user") throw plain("Your account on Hyperliquid's testnet does not exist yet. Nothing was signed.");
    out("Confirm in your wallet…");
    await toTestnet(p); await still();
    const nonce = Date.now(), { action, typed } = K.approval(agent, name, nonce);
    const sig = await p.request({ method: "eth_signTypedData_v4", params: [me, JSON.stringify(typed)] });
    let who = null; try { who = K.signer(K.typedHash(typed), sig); } catch {}
    if (who !== me) throw plain("The signature is not from your account, or not for this message. Nothing was sent to Hyperliquid.");
    out("Sending it to Hyperliquid's testnet…");
    let a; try { a = await post(EXCHANGE, { action, nonce, signature: K.splitSignature(sig) }, "application/json"); } catch { a = null; }
    if (a && a.status !== "ok") throw plain(`Hyperliquid did not take it: ${String(a.response ?? "no reason given").slice(0, 160)}`);
    // whatever it answered: only its own list counts
    for (let i = 0; i < 8; i++) { if ((await approvals(me).catch(() => [])).some((x) => x.address.toLowerCase() === agent)) return; await new Promise((r) => setTimeout(r, 1500)); }
    throw plain("Hyperliquid's testnet does not show the approval yet. Wait a minute before you try again.");
  }

  view.addEventListener("input", (e) => { const k = e.target.dataset.new; if (k) { draft[k] = e.target.value; formState(kit.look()); } });
  view.addEventListener("click", (e) => {
    const a = e.target.closest("[data-new-act]")?.dataset.newAct, D = kit.look();
    if (!a || S.busy || !D || D.me !== E.W.address) return;
    if (a === "create") confirmCreate(D);
    else if (a === "forget") { keep(D.me, null); refresh(); }
    else if (a === "ask") run("ask", askBox, "Asked. The answer comes in a few seconds.");
    else if (a === "approve") confirmApprove(D);
    else if (a === "bot") { const { bot } = botRead(D); if (bot) run("bot", (out) => send("setBot", [bot], out), "The box takes orders from this bot now.").then((ok) => { if (ok) { draft.newBot = ""; draw(); } }); }
  });
  // while an answer or the minute after it is due, look more often than every 20 seconds
  setInterval(() => { const g = kit.look()?.setup, w = g?.creation?.state === "wait" || g?.signer?.state === "wait" || (g?.signer && g.signer.asked > g.signer.answered); if (w && !document.hidden && !S.busy) refresh(); }, 6_000);
  document.addEventListener("pactolus:account", () => { draft.allowance = draft.bot = draft.newBot = ""; });
  return { look: lookSetup, draw: drawNew, coinOf: (me) => note(me)?.coin ?? null };
};
