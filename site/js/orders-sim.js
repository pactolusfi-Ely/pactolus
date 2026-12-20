// Range Orders explainer chart (orders.html). Pure illustration: made-up price paths, no chain reads, no wallet.
// The fill follows Uniswap v4 range math: inside the band [a, b] the converted share is (√b − √p) / (√b − √a) for a
// Buy Order band below the price, and (√p − √a) / (√b − √a) for a Sell Order band above it.
// It shows how an order fills and at what average price. It deliberately shows no fee figure: what an order earns
// depends on trading volume, which a made-up path can't tell you.
(() => {
  const $ = (s) => document.querySelector(s);
  const svg = $("#dipSvg");
  if (!svg) return;
  const N = 240, X0 = 56, X1 = 740, Y0 = 18, Y1 = 262;
  const S = { side: "buy", path: "through", dist: 5, width: 5, lock: true, t: 1000, playing: 0 };

  // a deterministic wiggle, so the same settings always draw the same path
  const noise = (i) => 0.9 * Math.sin(i * 0.37) + 0.55 * Math.sin(i * 0.91 + 1.3) + 0.35 * Math.sin(i * 2.3 + 0.4);
  const ease = (x) => (x <= 0 ? 0 : x >= 1 ? 1 : x * x * (3 - 2 * x));

  /** price path in % from the start (positive = up), N points */
  function makePath() {
    const sgn = S.side === "buy" ? -1 : 1, far = S.dist + S.width;   // band edge furthest from the price
    const out = [];
    for (let i = 0; i < N; i++) {
      const u = i / (N - 1);
      let m;
      if (S.path === "through") m = (far + 3) * ease((u - 0.08) / 0.62);
      else if (S.path === "back") m = (far + 3) * (u < 0.5 ? ease((u - 0.05) / 0.4) : 1 - 1.25 * ease((u - 0.55) / 0.4));
      else m = (S.dist - 2.2) * Math.sin(Math.min(1, u * 1.15) * Math.PI * 0.95) * 0.95;
      out.push(sgn * m + noise(i) * (S.path === "miss" ? 0.5 : 0.7) * Math.min(1, u * 6));
    }
    out[0] = 0;
    return out;
  }

  const band = () => (S.side === "buy" ? [-(S.dist + S.width), -S.dist] : [S.dist, S.dist + S.width]);
  const P = (pct) => 100 * (1 + pct / 100);
  function fillAt(pct) {
    const [lo, hi] = band(), a = Math.sqrt(P(lo)), b = Math.sqrt(P(hi)), p = Math.sqrt(P(pct));
    if (S.side === "buy") return pct >= hi ? 0 : pct <= lo ? 1 : (b - p) / (b - a);
    return pct <= lo ? 0 : pct >= hi ? 1 : (p - a) / (b - a);
  }

  /** walk the path up to step k: fill now and the average price of what's filled */
  function simulate(path, k) {
    let fill = 0, locked = false, lockAt = -1;
    for (let i = 0; i <= k; i++) {
      if (locked) break;
      const f = fillAt(path[i]);
      fill = f;
      if (S.lock && f >= 1) { locked = true; lockAt = i; }
    }
    const [lo, hi] = band();
    // the price where the filled part ends: inverse of the fill formula
    const a = Math.sqrt(P(lo)), b = Math.sqrt(P(hi));
    const pEnd = S.side === "buy" ? (b - fill * (b - a)) ** 2 : (a + fill * (b - a)) ** 2;
    const avg = fill > 0 ? (S.side === "buy" ? b * Math.sqrt(pEnd) : a * Math.sqrt(pEnd)) : null;   // √(edge · end): exact for a v4 range
    return { fill, avg, locked, lockAt };
  }

  function draw() {
    const path = makePath(), k = Math.round(S.t / 1000 * (N - 1)), [lo, hi] = band();
    const lowV = Math.min(...path, lo) - 2, highV = Math.max(...path, hi) + 2;
    const x = (i) => X0 + i / (N - 1) * (X1 - X0), y = (v) => Y1 - (v - lowV) / (highV - lowV) * (Y1 - Y0);
    const r = simulate(path, k), tp = S.side === "tp" ? " tp" : "";
    const pts = (from, to) => path.slice(from, to + 1).map((v, j) => `${x(from + j).toFixed(1)},${y(v).toFixed(1)}`).join(" ");
    // segments of the walked path that sat inside the band (where trades swapped against the order)
    let segs = "", cur = [];
    const stop = r.locked ? r.lockAt : k;
    for (let i = 0; i <= stop; i++) {
      const inside = path[i] >= lo && path[i] <= hi;
      if (inside) cur.push(`${x(i).toFixed(1)},${y(path[i]).toFixed(1)}`);
      if ((!inside || i === stop) && cur.length) { if (cur.length > 1) segs += `<polyline class="fillseg${tp}" points="${cur.join(" ")}"/>`; cur = []; }
    }
    const ticks = [];
    for (let v = Math.ceil(lowV / 5) * 5; v <= highV; v += 5) ticks.push(v);
    svg.innerHTML = `${ticks.map((v) => `<line class="grid" x1="${X0}" x2="${X1}" y1="${y(v).toFixed(1)}" y2="${y(v).toFixed(1)}"/><text x="${X0 - 8}" y="${(y(v) + 4).toFixed(1)}" text-anchor="end">${v > 0 ? "+" : v < 0 ? "−" : ""}${Math.abs(v)}%</text>`).join("")}
      <rect class="band${tp}" x="${X0}" width="${X1 - X0}" y="${y(hi).toFixed(1)}" height="${(y(lo) - y(hi)).toFixed(1)}"/>
      <text class="lbl" x="${X1 - 6}" y="${(y(S.side === "buy" ? lo : hi) + (S.side === "buy" ? -6 : 14)).toFixed(1)}" text-anchor="end">${S.side === "buy" ? "your Buy Order band (USDC waiting)" : "your Sell Order band (HYPE waiting)"}</text>
      <line class="start" x1="${X0}" x2="${X1}" y1="${y(0).toFixed(1)}" y2="${y(0).toFixed(1)}"/>
      <text class="lbl" x="${X0 + 6}" y="${(y(0) + (S.side === "buy" ? -6 : 14)).toFixed(1)}">price today</text>
      <polyline class="path-ghost" points="${pts(0, N - 1)}"/>
      <polyline class="path" points="${pts(0, k)}"/>
      ${segs}
      ${r.locked && r.lockAt <= k ? `<text class="lbl" x="${Math.min(X1 - 90, x(r.lockAt) + 6).toFixed(1)}" y="${(y(path[r.lockAt]) + (S.side === "buy" ? 16 : -8)).toFixed(1)}">filled · settled</text>` : ""}
      <circle class="dot" cx="${x(k).toFixed(1)}" cy="${y(path[k]).toFixed(1)}" r="5"/>`;
    const from = S.side === "buy" ? "USDC" : "HYPE", to = S.side === "buy" ? "HYPE" : "USDC";
    $("#dipFill").textContent = `${Math.round(r.fill * 100)}%`;
    $("#dipFillSub").textContent = r.fill <= 0 ? `all still ${from}: the price hasn't reached the band` : r.fill >= 1
      ? `all ${from} is now ${to}${r.locked ? ", settled out of the pool" : ""}` : `of your ${from} is now ${to}`;
    const rel = r.avg != null ? (r.avg / 100 - 1) * 100 : null;
    $("#dipAvg").textContent = rel == null ? "—" : `${rel >= 0 ? "+" : "−"}${Math.abs(rel).toFixed(1)}%`;
    $("#dipAvgSub").textContent = rel == null ? "nothing filled yet" : `vs today's price, on the filled part (${S.side === "buy" ? "bought" : "sold"} gradually across the band)`;
    $("#dipT").value = S.t;
  }

  const group = (id, attr, set) => $(id).addEventListener("click", (e) => {
    const b = e.target.closest(`[${attr}]`); if (!b) return;
    $(id).querySelectorAll(`[${attr}]`).forEach((x) => x.classList.toggle("on", x === b));
    set(b.getAttribute(attr)); draw();
  });
  group("#dipPath", "data-path", (v) => { S.path = v; });
  // the band follows the order form (orders.js fires ro:form with side / dist / width)
  document.addEventListener("ro:form", (e) => {
    const d = e.detail || {};
    S.side = d.side === "sell" ? "tp" : "buy";
    if (d.dist > 0) S.dist = d.dist;
    if (d.width > 0) S.width = d.width;
    draw();
  });
  $("#dipT").addEventListener("input", (e) => { S.t = +e.target.value; stop(); draw(); });
  const stop = () => { if (S.playing) cancelAnimationFrame(S.playing); S.playing = 0; $("#dipPlay").textContent = "Play"; };
  $("#dipPlay").addEventListener("click", () => {
    if (S.playing) return stop();
    if (S.t >= 1000) S.t = 0;
    const t0 = performance.now() - S.t / 1000 * 5000;
    $("#dipPlay").textContent = "Pause";
    const step = (now) => {
      S.t = Math.min(1000, (now - t0) / 5000 * 1000); draw();
      if (S.t < 1000) S.playing = requestAnimationFrame(step); else stop();
    };
    S.playing = requestAnimationFrame(step);
  });
  draw();
})();
