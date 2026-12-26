import test from "node:test"; import assert from "node:assert/strict";
import { request } from "node:http"; import { readFileSync } from "node:fs";
import { serve } from "../server.js";

test("only the page itself can press its buttons", async () => {
  const hits = [], server = await serve({ port: 0, status: () => ({ page: null }), actions: { close: () => hits.push("close"), pause: () => hits.push("pause"), resume: () => hits.push("resume"), leverage: (b) => { hits.push(b); return { text: "risk" }; } } });
  const port = server.address().port, me = `127.0.0.1:${port}`, good = { host: me, origin: `http://${me}`, "content-type": "application/json", "x-feelongs": "1" };
  const ask = (method, path, headers, body = "{}") => new Promise((ok, no) => { const r = request({ host: "127.0.0.1", port, method, path, headers }, (a) => { let t = ""; a.on("data", (c) => (t += c)).on("end", () => ok({ code: a.statusCode, headers: a.headers, text: t })); }); r.on("error", no); r.end(method === "POST" ? body : undefined); });
  try {
    assert.equal(server.address().address, "127.0.0.1");
    const without = (k) => { const h = { ...good }; delete h[k]; return h; };
    for (const h of [{ ...good, origin: "https://evil.example" }, { ...good, origin: "null" }, { ...good, origin: "http://127.0.0.1:1" }, { ...good, host: `evil.example:${port}`, origin: `http://evil.example:${port}` }, { ...good, "content-type": "text/plain" }, { ...good, "sec-fetch-site": "cross-site" }, { ...good, "sec-fetch-site": "same-site" }, without("origin"), without("x-feelongs"), without("content-type")])
      for (const b of ["close", "pause", "resume", "leverage"]) assert.equal((await ask("POST", `/api/${b}`, h)).code, 403);
    assert.equal((await ask("OPTIONS", "/api/close", { host: me, origin: "https://evil.example" })).code, 403);
    assert.equal((await ask("GET", "/api/close", { host: me })).code, 404);
    assert.equal((await ask("GET", "/api/status", { host: "evil.example" })).code, 403); assert.equal((await ask("GET", "/api/status", { host: me, origin: "https://evil.example" })).code, 403);
    assert.equal((await ask("GET", "/../cli.js", { host: me })).code, 404); assert.equal((await ask("GET", "/constructor", { host: me })).code, 404);
    assert.deepEqual(hits, []);
    const l = `localhost:${port}`; assert.equal((await ask("POST", "/api/pause", good)).code, 200); assert.equal((await ask("POST", "/api/close", { ...good, host: l, origin: `http://${l}` })).code, 200); assert.deepEqual(hits, ["pause", "close"]);
    hits.length = 0; assert.deepEqual(JSON.parse((await ask("POST", "/api/leverage", good, '{"leverage":3}')).text), { ok: true, text: "risk" }); assert.deepEqual(hits, [{ leverage: 3 }]);
    for (const bad of ["[]", "x", "null", `{"a":"${"x".repeat(300)}"}`]) assert.equal((await ask("POST", "/api/leverage", good, bad)).code, 500); assert.equal(hits.length, 1);
    const page = await ask("GET", "/", { host: me }); assert.equal(page.code, 200); assert.match(page.headers["content-security-policy"], /script-src 'self'.*frame-ancestors 'none'/); assert.equal(page.headers["access-control-allow-origin"], undefined);
  } finally { server.close(); }
});
test("the page says play money, has no inline script or style, and promises nothing", () => {
  const h = readFileSync(new URL("../page/index.html", import.meta.url), "utf8");
  assert.match(h, /Play money, Hyperliquid testnet/); assert.ok(!/<script(?![^>]*src=)|<style|\son\w+=|style=|https?:/i.test(h)); assert.match(h, /can lose money/);
  assert.ok(!/innerHTML|insertAdjacent|eval/.test(readFileSync(new URL("../page/app.js", import.meta.url), "utf8")));
});
