// The local page. It listens on this machine only, and only its own page may press its buttons.

import { createServer } from "node:http";
import { readFileSync } from "node:fs";

const file = (name, type) => ({ type, body: readFileSync(new URL(`./page/${name}`, import.meta.url)) });
const HEAD = {
  "content-security-policy": "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  "x-frame-options": "DENY", "x-content-type-options": "nosniff", "referrer-policy": "no-referrer", "cache-control": "no-store", "cross-origin-resource-policy": "same-origin",
};

/** Another website can make a browser send requests here. Host stops one that points its own name at this machine, Origin stops the rest. */
export function allowed(req, port) {
  const h = req.headers, hosts = [`127.0.0.1:${port}`, `localhost:${port}`];
  if (!hosts.includes(h.host)) return false;
  if (h["sec-fetch-site"] && !["same-origin", "none"].includes(h["sec-fetch-site"])) return false;
  if (req.method === "GET") return h.origin === undefined || h.origin === `http://${h.host}`;
  return h.origin === `http://${h.host}` && h["x-feelongs"] === "1" && h["content-type"] === "application/json";
}

async function bodyOf(req) {
  let text = ""; for await (const c of req) { text += c; if (text.length > 200) throw new Error("Too much text."); }
  const o = JSON.parse(text || "{}"); if (!o || typeof o !== "object" || Array.isArray(o)) throw new Error("Not understood."); return o;
}

/** actions: { close, pause, resume, leverage }, each gets what the page sent; status(): object */
export function serve({ port, status, actions }) {
  const files = { "/": file("index.html", "text/html; charset=utf-8"), "/app.js": file("app.js", "text/javascript; charset=utf-8"), "/style.css": file("style.css", "text/css; charset=utf-8") };
  const server = createServer(async (req, res) => {
    const send = (code, body, type = "application/json") => { res.writeHead(code, { ...HEAD, "content-type": type }); res.end(typeof body === "object" && !Buffer.isBuffer(body) ? JSON.stringify(body) : body); };
    try {
      if (!allowed(req, server.address().port)) { req.resume(); return send(403, { error: "Only this page may do that." }); }
      if (req.method === "GET") {
        if (Object.hasOwn(files, req.url)) return send(200, files[req.url].body, files[req.url].type);
        return req.url === "/api/status" ? send(200, status()) : send(404, { error: "Not here." });
      }
      const name = /^\/api\/(close|pause|resume|leverage)$/.exec(req.url)?.[1];
      if (req.method !== "POST" || !name) { req.resume(); return send(404, { error: "Not here." }); }
      send(200, { ok: true, ...(await actions[name](await bodyOf(req))) });
    } catch (e) { send(500, { error: String(e?.message ?? e).slice(0, 200) }); }
  });
  server.requestTimeout = 10_000;
  return new Promise((ok, no) => { server.once("error", no); server.listen(port, "127.0.0.1", () => ok(server)); });
}
