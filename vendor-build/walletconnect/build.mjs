// Builds site/js/vendor/walletconnect.js from the pinned packages. Usage: npm ci --ignore-scripts && node build.mjs [--check]
import { build } from "esbuild";
import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const here = (p) => fileURLToPath(new URL(p, import.meta.url));
const ver = (n) => JSON.parse(readFileSync(here(`node_modules/${n}/package.json`))).version;
const out = here("../../site/js/vendor/walletconnect.js");

// AppKit is WalletConnect's own pop-up. The site draws its own dialog (showQrModal: false), so it stays out of the bundle.
const noAppKit = { name: "no-appkit", setup(b) {
  b.onResolve({ filter: /^@reown\/appkit(\/|$)/ }, (a) => ({ path: a.path, namespace: "no-appkit" }));
  b.onLoad({ filter: /.*/, namespace: "no-appkit" }, () => ({ contents: `export const createAppKit = () => { throw new Error("AppKit is not part of this bundle"); };` }));
} };

const r = await build({
  entryPoints: [here("entry.js")], absWorkingDir: here("."), bundle: true, minify: true, format: "iife", platform: "browser",
  target: "es2020", charset: "utf8", legalComments: "none", write: false, metafile: true, logLevel: "warning",
  define: { "process.env.NODE_ENV": '"production"', global: "globalThis" }, plugins: [noAppKit],
  banner: { js: `/*! WalletConnect EthereumProvider ${ver("@walletconnect/ethereum-provider")} (Apache-2.0, github.com/WalletConnect/walletconnect-monorepo) + qrcode-generator ${ver("qrcode-generator")} (MIT, Kazuhiko Arase); includes viem, ox, noble-curves, noble-hashes, noble-ciphers and scure-base (MIT) and others. Built for Pactolus by vendor-build/walletconnect; loaded only when WalletConnect is chosen. */` },
});
const code = r.outputFiles[0].contents, sha256 = createHash("sha256").update(code).digest("hex");
const pkgs = new Map();
for (const f of Object.keys(r.metafile.inputs)) {
  const m = f.match(/^(.*node_modules\/((?:@[^/]+\/)?[^/]+))\//);
  if (m) pkgs.set(m[1], `${m[2]}@${JSON.parse(readFileSync(here(m[1] + "/package.json"))).version}`);
}
console.log(`packages in the bundle (${pkgs.size}): ${[...new Set(pkgs.values())].sort().join(", ")}`);
console.log(`${code.length} bytes, sha256 ${sha256}`);
if (process.argv.includes("--check")) {
  const same = createHash("sha256").update(readFileSync(out)).digest("hex") === sha256;
  console.log(same ? "OK: matches site/js/vendor/walletconnect.js" : "DIFFERENT from site/js/vendor/walletconnect.js");
  process.exit(same ? 0 : 1);
}
writeFileSync(out, code);
