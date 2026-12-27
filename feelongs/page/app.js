const $ = (id) => document.getElementById(id);
let last = null, sure = 0, busy = false, ask = null, typed = false;

async function send(name, body = {}) {
  const r = await fetch(`/api/${name}`, { method: "POST", headers: { "content-type": "application/json", "x-feelongs": "1" }, body: JSON.stringify(body) }), a = await r.json();
  if (!r.ok) throw new Error(a.error);
  return a;
}
// First click: the risk. Second click, with the same number: it is used.
async function setLeverage() {
  const n = Number($("lev").value), sureOf = ask?.leverage === n ? n : undefined;
  busy = true; draw();
  try { const a = await send("leverage", { leverage: n, confirm: sureOf }); ask = a.done ? null : a; if (a.done) typed = false; $("risk").textContent = a.done ? `${a.leverage}x is set.` : a.text; }
  catch (e) { ask = null; $("risk").textContent = e.message; }
  busy = false; await load();
}
async function press(name) {
  busy = true; draw();
  try { await send(name); } catch (e) { alert(`That did not work: ${e.message}`); }
  busy = false; await load();
}

function draw() {
  const p = last?.page, closing = last?.closeAsked || p?.closing;
  if (p) {
    for (const el of document.querySelectorAll("[data-is]")) el.textContent = p[el.dataset.is] ?? "-";
    $("mode").textContent = p.mode === "dry" ? " · dry run, pretend trades" : " · test orders";
    $("bar").value = p.progress;
    $("profit").className = p.profitSign > 0 ? "up" : p.profitSign < 0 ? "down" : "";
    $("liq").textContent = p.liquidation === "none" ? "no such price" : p.liquidation ? `${p.liquidation} (${p.liquidationFall} lower)` : "-";
    $("approx").hidden = p.mode !== "dry";
    if (!typed) $("lev").value = p.leverage;
    $("lev").max = p.maxLeverage ?? 5;
    const open = p.size !== "0" || p.waiting || closing;
    $("lev").disabled = open; $("set").disabled = busy || open || !p.maxLeverage;
    $("set").textContent = ask ? `Yes, use ${ask.leverage}x` : "Set"; $("set").className = ask ? "danger" : "";
    if (open) { ask = null; typed = false; $("risk").textContent = "Leverage can only be changed while no long is open. Close it first."; }
    else if ($("risk").textContent.startsWith("Leverage can only")) $("risk").textContent = "";
    if (!p.pretend) { $("kind").textContent = "Only vault fees that arrived on Hyperliquid count here."; $("fees-label").textContent = "Arrived so far"; }
    $("rules").hidden = !p.rules; if (p.rules) { for (const k of ["take", "brake", "dip", "trend"]) $(k).textContent = p.rules[k] ?? "off"; }
    $("pace").textContent = !p.pretend ? (p.notCredited ? `${p.notCredited} more is handed over but not on the account yet.` : "Fees need at least $5 for a trip from Elysium and take a while.") : `Pretend income: ${p.deposit} deposited at an assumed ${p.yearly} a year${p.speed > 1 ? `, sped up ${p.speed.toLocaleString("en")} times` : ""}. This is no promise.`;
    $("trades").replaceChildren(...(p.trades.length ? p.trades : [null]).map((t) => {
      const li = document.createElement("li");
      li.textContent = t ? `${new Date(t.time).toLocaleString()}: ${({ buy: "bought", close: "sold", take: "target reached, sold", brake: "safety brake, sold", dip: "bought low", trend: "trend down, sold", liquidated: "liquidated" })[t.kind]} ${t.size} ${p.market} at ${t.price} (${t.dollars})` : "None yet.";
      return li;
    }));
  }
  const old = last?.time && Date.now() - last.time > 60000, bad = p?.liquidated || p?.halted || p?.problem || (old ? "The bot is not running or has no connection. These numbers are old." : "");
  $("alert").hidden = !bad; $("alert").textContent = bad || "";
  $("note").textContent = closing ? `Closing. ${p?.note ?? ""}` : last?.paused ? `Paused: nothing is bought. ${p?.note ?? ""}` : p?.note ?? "Starting.";
  $("pause").textContent = last?.paused || p?.halted ? "Resume" : "Pause";
  $("pause").disabled = busy || !p || closing;
  $("close").textContent = closing ? "Closing" : sure > Date.now() ? "Yes, sell all of it now" : "Close the long";
  $("close").disabled = busy || !p || closing || p.size === "0";
}

async function load() {
  try { const r = await fetch("/api/status"); if (!r.ok) throw new Error(); last = await r.json(); draw(); }
  catch { $("alert").hidden = false; $("alert").textContent = "The bot is not running. Start it again in the terminal."; $("pause").disabled = $("close").disabled = true; }
}

$("pause").addEventListener("click", () => press(last?.paused || last?.page?.halted ? "resume" : "pause"));
$("close").addEventListener("click", () => { if (sure > Date.now()) { sure = 0; press("close"); } else { sure = Date.now() + 6000; draw(); setTimeout(draw, 6100); } });
$("lev").addEventListener("input", () => { typed = true; ask = null; $("risk").textContent = ""; draw(); });
$("set").addEventListener("click", setLeverage);
load(); setInterval(() => { if (!busy) load(); }, 2000);
