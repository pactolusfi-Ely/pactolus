const $ = (id) => document.getElementById(id);
let last = null, sure = 0, busy = false;

async function press(name) {
  busy = true; draw();
  try {
    const r = await fetch(`/api/${name}`, { method: "POST", headers: { "content-type": "application/json", "x-feelongs": "1" }, body: "{}" });
    if (!r.ok) throw new Error((await r.json()).error);
  } catch (e) { alert(`That did not work: ${e.message}`); }
  busy = false; await load();
}

function draw() {
  const p = last?.page, closing = last?.closeAsked || p?.closing;
  if (p) {
    for (const el of document.querySelectorAll("[data-is]")) el.textContent = p[el.dataset.is] ?? "-";
    $("mode").textContent = p.mode === "dry" ? " · dry run, pretend trades" : " · test orders";
    $("bar").value = p.progress;
    $("profit").className = p.profitSign > 0 ? "up" : p.profitSign < 0 ? "down" : "";
    $("pace").textContent = `Pretend income: ${p.deposit} deposited at an assumed ${p.yearly} a year${p.speed > 1 ? `, sped up ${p.speed.toLocaleString("en")} times` : ""}. This is no promise.`;
    $("trades").replaceChildren(...(p.trades.length ? p.trades : [null]).map((t) => {
      const li = document.createElement("li");
      li.textContent = t ? `${new Date(t.time).toLocaleString()}: ${t.kind === "buy" ? "bought" : "sold"} ${t.size} ${p.market} at ${t.price} (${t.dollars})` : "None yet.";
      return li;
    }));
  }
  const old = last?.time && Date.now() - last.time > 60000, bad = p?.halted || p?.problem || (old ? "The bot is not running or has no connection. These numbers are old." : "");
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
load(); setInterval(() => { if (!busy) load(); }, 2000);
