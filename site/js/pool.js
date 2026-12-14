// Pool page: one Uniswap v4 pool. Liquidity map + depth on the left, "Provide liquidity" on the right,
// your positions in this pool below. pool.html?id=<poolId or prefix>
(() => {
  const PM = window.PM, UI = window.UI;
  const { esc, usd, pct, num, signed, feeLabel, between, plan } = PM;
  const $ = (id) => document.getElementById(id);
  let cur = null, zoom = 10;

  // ---------------------------------------------------------------- chart
  let W = 1000, H = 340, BINS = [];
  const M = { l: 62, r: 12, t: 30, b: 58 };
  const niceStep = (max, n = 4) => { const raw = max / n, mag = 10 ** Math.floor(Math.log10(raw)), f = raw / mag; return (f <= 1 ? 1 : f <= 2 ? 2 : f <= 2.5 ? 2.5 : f <= 5 ? 5 : 10) * mag; };
  const width = () => Number($("w").value) / 100;

  function renderChart() {
    const q = cur, z = zoom / 100;
    W = Math.max(300, Math.round($("chart").clientWidth || 1000));
    H = W < 600 ? 290 : 340;
    const n = W < 600 ? 30 : zoom <= 5 ? 40 : 50;
    const pw = W - M.l - M.r, ph = H - M.t - M.b;
    const X = (x) => M.l + (x + z) / (2 * z) * pw;
    BINS = [];
    for (let i = 0; i < n; i++) {
      const x0 = -z + i * 2 * z / n, x1 = x0 + 2 * z / n;
      BINS.push({ x0, x1, ...between(q, Math.max(x0, -0.99), x1), scanned: x0 >= q.minX - 1e-9 && x1 <= q.maxX + 1e-9 });
    }
    const max = Math.max(...BINS.map((b) => b.usd), 1);
    const step = niceStep(max), top = Math.ceil(max / step) * step;
    const Y = (v) => M.t + ph - v / top * ph;
    const bw = pw / n;
    let s = `<svg viewBox="0 0 ${W} ${H}" role="img" aria-label="Liquidity by price for ${esc(q.pair)}">`;
    s += `<defs><pattern id="hatch" width="8" height="8" patternUnits="userSpaceOnUse" patternTransform="rotate(45)"><line x1="0" y1="0" x2="0" y2="8" class="hatch"/></pattern></defs>`;
    for (let v = 0; v <= top + 1e-9; v += step) {
      s += `<line class="grid" x1="${M.l}" x2="${W - M.r}" y1="${Y(v)}" y2="${Y(v)}"/><text class="ylab" x="${M.l - 8}" y="${Y(v) + 4}">${usd(v)}</text>`;
    }
    if (-z < q.minX) s += `<rect fill="url(#hatch)" x="${M.l}" y="${M.t}" width="${X(q.minX) - M.l}" height="${ph}"/>`;
    if (z > q.maxX) s += `<rect fill="url(#hatch)" x="${X(q.maxX)}" y="${M.t}" width="${W - M.r - X(q.maxX)}" height="${ph}"/>`;
    const w = width(), r0 = Math.max(-z, -w), r1 = Math.min(z, w);
    s += `<rect class="plan" x="${X(r0)}" y="${M.t}" width="${X(r1) - X(r0)}" height="${ph}"/>`;
    if (w <= z) s += `<line class="plan-edge" x1="${X(-w)}" x2="${X(-w)}" y1="${M.t}" y2="${M.t + ph}"/><line class="plan-edge" x1="${X(w)}" x2="${X(w)}" y1="${M.t}" y2="${M.t + ph}"/>`;
    s += `<text class="plan-t" x="${X(r1) - 6}" y="${M.t + 14}">your range</text>`;
    BINS.forEach((b, i) => {
      const h = Y(0) - Y(b.usd);
      if (h < 0.5) return;
      const x = M.l + i * bw + 1, wd = bw - 2, r = Math.min(3, wd / 2, h), y = Y(b.usd);
      s += `<path class="bar" data-i="${i}" d="M${x},${Y(0)}V${y + r}Q${x},${y} ${x + r},${y}H${x + wd - r}Q${x + wd},${y} ${x + wd},${y + r}V${Y(0)}Z"/>`;
    });
    s += `<line class="axis" x1="${M.l}" x2="${W - M.r}" y1="${Y(0)}" y2="${Y(0)}"/>`;
    for (const t of [-z, -z / 2, 0, z / 2, z]) s += `<text class="xlab" x="${X(t)}" y="${Y(0) + 20}" text-anchor="${t === -z ? "start" : t === z ? "end" : "middle"}">${t === 0 ? "price" : signed(t * 100)}</text>`;
    s += `<text class="side" x="${M.l}" y="${H - 8}" text-anchor="start">← held in ${esc(q.t1.sym)}</text><text class="side" x="${W - M.r}" y="${H - 8}" text-anchor="end">held in ${esc(q.t0.sym)} →</text>`;
    s += `<line class="now" x1="${X(0)}" x2="${X(0)}" y1="${M.t - 10}" y2="${Y(0)}"/><text class="now-t" x="${X(0)}" y="${M.t - 14}">1 ${esc(q.t0.sym)} = ${num(q.price)} ${esc(q.t1.sym)}</text>`;
    BINS.forEach((b, i) => { s += `<rect class="hit" data-i="${i}" x="${M.l + i * bw}" y="${M.t}" width="${bw}" height="${ph}"/>`; });
    $("chart").innerHTML = s + `</svg>`;
  }

  function showTip(e) {
    const t = e.target.closest(".hit"), tip = $("tip");
    document.querySelectorAll(".depth-chart .bar.hl").forEach((b) => b.classList.remove("hl"));
    if (!t) { tip.hidden = true; return; }
    const b = BINS[+t.dataset.i], q = cur;
    const side = b.a0 && b.a1 ? `${q.t1.sym} and ${q.t0.sym}` : b.a0 ? q.t0.sym : q.t1.sym;
    tip.innerHTML = `<b>${signed(b.x0 * 100)} to ${signed(b.x1 * 100)}</b>
      <span>${num(q.price * (1 + b.x0))} – ${num(q.price * (1 + b.x1))} ${esc(q.t1.sym)} per ${esc(q.t0.sym)}</span>
      ${b.scanned ? `<span class="v">${usd(b.usd)}</span><span>held in ${esc(side)}</span>` : `<span>outside the scanned window</span>`}`;
    tip.hidden = false;
    const fig = $("chart").getBoundingClientRect(), r = t.getBoundingClientRect();
    tip.style.left = Math.min(Math.max(r.left + r.width / 2 - fig.left, 90), fig.width - 90) + "px";
    tip.style.top = "8px";
    document.querySelector(`.depth-chart .bar[data-i="${t.dataset.i}"]`)?.classList.add("hl");
  }

  // ---------------------------------------------------------------- panels
  function renderHead() {
    const q = cur;
    document.title = `${q.pair} · Pactolus`;
    $("crumb").textContent = q.pair;
    $("pTitle").textContent = q.pair;
    $("pSub").innerHTML = `Uniswap v4 · ${feeLabel(q.fee)} pool${q.hooks ? ` · <span class="hook" title="${esc(q.hooks)}">hooked</span>` : ""} · 1 ${esc(q.t0.sym)} = ${num(q.price)} ${esc(q.t1.sym)}`;
    $("stats").innerHTML = [
      ["Volume 24h", usd(q.vol24h)], ["Fees 24h", usd(q.fees24h)], ["Depth ±2%", usd(q.depth2)],
      ["Est. APR ±5%", q.thin ? "thin" : pct(q.apr)],
    ].map(([k, v]) => `<div><dt>${k}</dt><dd>${v}</dd></div>`).join("");
  }

  function renderDepth() {
    const q = cur;
    const rows = [0.005, 0.01, 0.02, 0.05, 0.10, 0.25].map((d) => {
      const dn = -d >= q.minX ? usd(between(q, -d, 0).usd) : "—";
      const up = d <= q.maxX ? usd(between(q, 0, d).usd) : "—";
      return `<tr><th>±${(d * 100).toLocaleString("en-US")}%</th><td class="num">${dn}</td><td class="num">${up}</td></tr>`;
    }).join("");
    $("depthTable").innerHTML = `<tr><th></th><th class="num">Below price<br><small>in ${esc(q.t1.sym)}</small></th><th class="num">Above price<br><small>in ${esc(q.t0.sym)}</small></th></tr>${rows}`;
  }

  function renderPlan() {
    const q = cur, amount = Math.max(0, Number($("amt").value) || 0), w = width();
    $("wLabel").textContent = `±${(w * 100).toFixed(0)}%`;
    document.querySelectorAll(".wpick button").forEach((b) => b.classList.toggle("on", +b.dataset.w === w * 100));
    const lo = q.price * (1 - w), hi = q.price * (1 + w);
    $("wPrices").textContent = `${num(lo)} – ${num(hi)} ${q.t1.sym} per ${q.t0.sym}`;
    const r = plan(q, amount, w);
    $("pApr").textContent = q.thin ? "too thin" : pct(r.apr);
    $("pDay").textContent = q.thin ? "—" : usd(r.day);
    $("pIn").textContent = r.timeIn == null ? "—" : pct(r.timeIn);
    $("pShare").textContent = pct(r.share);
    const notes = [];
    if (q.hooks) notes.push(["warn", "This pool runs a custom hook, which can change fees or block liquidity. Adding is only offered for hookless pools."]);
    if (q.thin) notes.push(["warn", "Under $10k of liquidity within ±10%: a few trades or one LP dominate this pool, so no APR is shown."]);
    if (r.share > 0.25) notes.push(["warn", `You would be ${pct(r.share)} of the liquidity at this price; fees this concentrated rarely last.`]);
    if (r.timeIn != null && r.timeIn < 0.5) notes.push(["warn", `Price spent only ${pct(r.timeIn)} of the last 24h inside this range. A wider range stays in longer.`]);
    if (r.rough) notes.push(["", "Price history for this pool is still being collected, so this assumes every fee of the last 24h was earned in range."]);
    notes.push(["", "Estimates repeat the last 24h. They leave out losses from price moves (impermanent loss); outside your range the position earns nothing."]);
    $("pNotes").innerHTML = notes.map(([c, t]) => `<li class="${c}">${esc(t)}</li>`).join("");
    const b = $("addBtn");
    b.disabled = !!q.hooks || !(amount > 0);
    b.textContent = q.hooks ? "Hooked pool: not offered" : `Add liquidity · ${usd(amount)}`;
  }

  // ---------------------------------------------------------------- wiring
  document.querySelectorAll(".zoom[data-zoom] button").forEach((b) => b.addEventListener("click", () => {
    zoom = Number(b.dataset.z);
    document.querySelectorAll(".zoom[data-zoom] button").forEach((x) => x.classList.toggle("on", x === b));
    renderChart();
  }));
  document.querySelectorAll(".wpick button").forEach((b) => b.addEventListener("click", () => { $("w").value = b.dataset.w; renderPlan(); renderChart(); }));
  $("amt").addEventListener("input", () => cur && renderPlan());
  $("w").addEventListener("input", () => { if (cur) { renderPlan(); renderChart(); } });
  $("addBtn").addEventListener("click", () => window.PROVIDE.open(cur, width(), Number($("amt").value) || 0));
  let rz; addEventListener("resize", () => { clearTimeout(rz); rz = setTimeout(() => cur && renderChart(), 150); });
  $("chart").addEventListener("pointermove", showTip);
  $("chart").addEventListener("pointerdown", showTip);
  $("chart").addEventListener("pointerleave", () => { $("tip").hidden = true; });

  async function load() {
    try {
      const D = await PM.loadDepth();
      const params = new URLSearchParams(location.search);
      const want = params.get("id") || location.hash.slice(1);
      cur = D.byId(want);
      if (!cur && !want) {
        cur = [...D.pools].sort((a, b) => b.fees24h - a.fees24h).find((p) => !p.hooks && !p.thin);
        if (cur) history.replaceState(null, "", PM.poolUrl(cur.id));
      }
      if (!cur) {
        $("main").innerHTML = `<section class="section"><h1>Pool not found</h1><p class="lede">There's no liquidity map for this pool right now. Only active Uniswap v4 pools are covered.</p><a class="btn gold" href="/pools">Browse pools</a></section>`;
        return;
      }
      $("updated").textContent = `Data from block ${D.data.block.toLocaleString("en-US")}, ${PM.ago(D.data.updated)}`;
      $("main").hidden = false;
      renderHead(); renderChart(); renderDepth(); renderPlan();
      window.POSITIONS.mount($("myPos"), {
        poolId: cur.id,
        signedOut: `<p class="muted">Connect a wallet to see your positions in this pool. <button type="button" class="btn sm" onclick="UI.openWallets()">Connect wallet</button></p>`,
        empty: `<p class="muted">You have no position in this pool yet. Use the panel above to add one.</p>`,
      });
    } catch (e) {
      $("main").hidden = false;
      $("main").innerHTML = `<section class="section"><p class="muted">Pool data isn't available right now. Try again in a few minutes.</p></section>`;
    }
  }
  load();
})();
