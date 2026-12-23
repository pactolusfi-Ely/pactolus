// Home page only: TVL, the vault list, and the price river (all from the indexer's data files + the vault itself).
(() => {
  const { usd, esc, loadDepth } = window.PM, { batchCall, dec, SEL } = window.ETH;
  const $ = (id) => document.getElementById(id);
  const json = async (u) => { const r = await fetch(u, { cache: "no-store" }); if (!r.ok) throw new Error(u); return r.json(); };
  const stats = window.PACTOLUS.stats || json("data/stats.json");
  // the indexer writes these files every few minutes; if they stop moving, say from when the figures are
  const old = (ts) => Date.now() / 1000 - ts > 3600;
  const when = (ts) => { const d = new Date(ts * 1000), t = d.toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit" });
    return d.toDateString() === new Date().toDateString() ? t : `${d.toLocaleDateString("en-GB", { day: "numeric", month: "short" })}, ${t}`; };

  stats.then((d) => {
    if (old(d.updated)) $("aprAt").textContent = ` These are from ${when(d.updated)}.`;
    if (!(d.tvl > 0)) return;
    $("tvl").textContent = usd(d.tvl);
    if (old(d.updated)) $("tvlAt").textContent = ` (figures from ${when(d.updated)})`;
    $("tvlLine").hidden = false;
  }).catch(() => {});

  // sentences built around a live figure (filled by app.js from pools.json) stay hidden until it is there and current
  document.querySelectorAll("[data-live]").forEach((el) => {
    const show = () => stats.then((d) => { el.hidden = old(d.updated) || [...el.querySelectorAll("[data-k]")].some((b) => !/[1-9]/.test(b.textContent)); }).catch(() => {});
    new MutationObserver(show).observe(el, { childList: true, subtree: true });
    show();
  });

  // ---- vault list (written by app.js): the home page keeps the ones that hold deposits, the dApp lists them all
  let listed;
  const vaultsRead = new Promise((ok) => { listed = ok; });
  const list = $("vaultMini");
  new MutationObserver(() => {
    const rows = [...list.querySelectorAll(".mini-row")], held = rows.filter((r) => /[1-9]/.test(r.children[2].textContent));
    if (!rows.length) return;
    rows.forEach((r, i) => { r.hidden = held.length && !window.PACTOLUS.shown.length ? !held.includes(r) : i > 3; });   // with V9 on several exchanges a new one shows from the start
    rows.forEach((r) => {   // the column already says "Deposits"; say what period each rate covers
      r.children[2].textContent = r.children[2].textContent.replace(" deposited", "");
      const a = r.children[3], real = / 7d$/.test(a.textContent), rate = a.textContent.replace(/ 7d$/, "");
      if (/\d/.test(rate)) a.innerHTML = `${esc(rate)}<small>${real ? "earned, 7 days" : "estimate, 24 h"}</small>`;
      if (r.children[4].textContent === "→") r.children[4].textContent = "";
    });
    $("allVaults").textContent = rows.length === 1 && window.PACTOLUS.v9on ? "See the vault" : `See all ${rows.length} vaults`;
    listed();
  }).observe(list, { childList: true });

  // app.js keeps retrying a busy node for minutes: say so instead of leaving "Loading…" up
  const slow = () => { if (/^(Loading|Reading) /.test(list.textContent.trim()))
    list.innerHTML = `<p class="note">The Elysium network is slow to answer. The vaults will appear here as soon as it does.</p>`; };
  setTimeout(() => { slow(); new MutationObserver(slow).observe(list, { childList: true }); }, 12_000);

  // ---- the river: each hour's lowest and highest HYPE / USDC price are the two banks
  const HYPE = "0x0000000000000000000000000000000000000000";
  let R = null;
  async function load() {
    const depth = await loadDepth();
    const pool = depth.pools.filter((p) => p.t0.addr === HYPE && p.t1.sym === "USDC" && !p.hooks).sort((a, b) => b.fees24h - a.fees24h)[0];
    const at = (t) => 1.0001 ** t * 10 ** (pool.t0.dec - pool.t1.dec);
    const hrs = pool.hours.filter((h) => h[1] != null).map((h) => [h[0], at(h[1]), at(h[2])]);
    if (hrs.length < 4) throw new Error("no history");
    R = { hrs, now: at(pool.tick), updated: depth.data.updated, range: null };
    draw();
    if (old(R.updated)) return;      // an old price against today's range would mislead
    try {   // the largest HYPE / USDC vault's range, from the vault itself; after the list, so it never delays it
      await vaultsRead;
      const C = window.PACTOLUS, own = C.v9on ? C.listed || [] : null;
      const v = (await stats).vaults.list.filter((x) => x.symbol === "pHYPE-USDC" && x.tvl > 0 && (!own || own.includes(x.vault.toLowerCase()))).sort((a, b) => b.tvl - a.tvl)[0];
      if (!v) return;
      const r = await batchCall([{ to: v.vault, data: SEL.lower }, { to: v.vault, data: SEL.upper }]);
      if (!r[0] || !r[1]) return;
      R.range = [at(Number(dec.int(r[0]))), at(Number(dec.int(r[1])))];
      draw();
    } catch {}
  }

  const curve = (p) => p.map(([x, y], i) => {   // horizontal-tangent curve through every point
    if (!i) return `${x.toFixed(1)} ${y.toFixed(1)}`;
    const [a, b] = p[i - 1], m = ((a + x) / 2).toFixed(1);
    return `C${m} ${b.toFixed(1)} ${m} ${y.toFixed(1)} ${x.toFixed(1)} ${y.toFixed(1)}`;
  }).join("");
  const money = (n) => "$" + n.toFixed(2);

  function draw() {
    const el = $("river"), W = el.clientWidth, H = el.clientHeight;
    if (!R || !W) return;
    const small = W < 600, X = W * (small ? .66 : .78), top = 34, bot = H - 34;
    const lo24 = Math.min(...R.hrs.map((h) => h[1])), hi24 = Math.max(...R.hrs.map((h) => h[2]));
    const lo = Math.min(lo24, R.now, ...(R.range || [])), hi = Math.max(hi24, R.now, ...(R.range || []));
    const y = (p) => bot - (p - lo) / (hi - lo) * (bot - top);
    const h0 = R.hrs[0][0], h1 = R.hrs[R.hrs.length - 1][0], x0 = small ? 38 : 48, x = (h) => x0 + (h - h0) / (h1 - h0) * (X - x0);
    const mid = R.hrs.map(([h, a, b]) => { const u = y(b), d = y(a), g = Math.max(0, 7 - (d - u)) / 2; return [x(h), u - g, d + g]; });
    const line = (f) => curve(mid.map(([px, u, d]) => [px, u + (d - u) * f]));
    const off = (k, s) => curve(mid.map(([px, u, d]) => [px, s < 0 ? u - k : d + k]));
    const bed = `M${line(0)}L${curve(mid.map(([px, , d]) => [px, d]).reverse())}Z`;
    const step = (hi - lo) > 8 ? 4 : (hi - lo) > 4 ? 2 : 1, ticks = [];
    for (let t = Math.ceil(lo / step) * step; t <= hi; t += step) ticks.push(t);
    const yn = y(R.now), key = (yy, s) => {     // meander strip along a bank of the vault's range
      let d = `M${X} ${yy}H${W}`;
      const n = Math.round((W - X) / 20), u = (W - X) / n;
      for (let i = 0; i < n; i++) d += `M${X + i * u + 2} ${yy}v${11 * s}h14v${-7.5 * s}h-8v${3.8 * s}h4`;
      return `<path class="key" d="${d}"/>`;
    };
    let s = `<svg viewBox="0 0 ${W} ${H}" role="img" aria-label="HYPE price over 24 hours, between ${money(lo24)} and ${money(hi24)}, latest ${money(R.now)}.${R.range ? ` The vault's range is ${money(R.range[0])} to ${money(R.range[1])}.` : ""}">`;
    s += ticks.map((t) => `<path class="grid" d="M${x0} ${y(t)}H${X}"/>`).join("");
    s += [5, 11, 19].map((k, i) => [-1, 1].map((q) => `<path class="map" style="opacity:${.55 - i * .17}" d="M${off(k, q)}"/>`).join("")).join("");
    s += `<path class="bed" d="${bed}"/>${[.2, .4, .6, .8].map((f) => `<path class="flow" d="M${line(f)}"/>`).join("")}<path class="bank" d="M${line(0)}M${line(1)}"/>`;
    s += ticks.map((t) => `<text class="dim" x="0" y="${y(t) + 5}">$${t}</text>`).join("");
    if (R.range) {
      const a = y(R.range[1]), b = y(R.range[0]);
      s += `<path class="rng" d="${Array.from({ length: Math.max(0, Math.floor((b - a - 40) / 9)) }, (_, i) => `M${X} ${a + 22 + i * 9}H${W}`).join("")}"/>${key(a, 1)}${key(b, -1)}
        <text class="blue" x="${W}" y="${a - 10}" text-anchor="end">${small ? "" : "Vault range now, up to "}${money(R.range[1])}</text>
        <text class="blue" x="${W}" y="${b + 22}" text-anchor="end">${small ? "" : "down to "}${money(R.range[0])}</text>`;
    }
    const last = mid[mid.length - 1][0];
    s += `<path class="lead" d="M${last} ${yn}H${last + 16}"/><circle class="now" cx="${last}" cy="${yn}" r="7"/><text class="big" x="${last + 22}" y="${yn + 8}">${money(R.now)}</text>`;
    s += `<text class="dim" x="${x0}" y="${H - 2}">24 hours ${old(R.updated) ? "before" : "ago"}</text><text class="dim" x="${X}" y="${H - 2}" text-anchor="end">${old(R.updated) ? when(R.updated) : "now"}</text></svg>`;
    el.innerHTML = s;
    $("riverCap").textContent = `HYPE / USDC pool, lowest to highest price each hour, updated ${when(R.updated)}.` + (R.range ? " In blue: the range our HYPE / USDC vault is working in now." : "");
  }
  load().catch(() => { if (!R) $("river").innerHTML = `<p class="note">The price history is not available right now.</p>`; });
  new IntersectionObserver(([e]) => $("river").classList.toggle("on", e.isIntersecting)).observe($("river"));   // water moves only while on screen
  let w = 0;
  new ResizeObserver(([e]) => { if (Math.abs(e.contentRect.width - w) > 1) { w = e.contentRect.width; draw(); } }).observe($("river"));

  // ---- copy the token address
  document.querySelectorAll("[data-copy]").forEach((b) => b.addEventListener("click", async () => {
    const t = b.querySelector(".ca-tag");
    try { await navigator.clipboard.writeText(b.dataset.copy); t.textContent = "Copied"; } catch { t.textContent = "Select it"; }
    setTimeout(() => (t.textContent = "Copy"), 1600);
  }));
})();
