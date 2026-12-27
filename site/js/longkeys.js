// Auto long, creating a box (testnet preview): the sums behind it, without a page and without the network. Tests: tests/site/longnew.test.mjs.
//  - which address signs a box's orders: from the public keys Kinetiq publishes, exactly like feelongs/keys.js, worked out here in the browser
//  - whether the signed answers to the box's own questions say the same, like agent() in feelongs/elysium.js
//  - the contract creation, and whether the code on the chain is the one that was asked for
//  - Hyperliquid's own ApproveAgent message, for the testnet only
// Everything here is public data, so the curve sums need not hide how long they take. Nothing here ever sees a private key.
(() => {
  // ---------------------------------------------------------------- keccak256, on hex text
  const M64 = (1n << 64n) - 1n, RC = [], ROT = [[0, 36, 3, 41, 18], [1, 44, 10, 45, 2], [62, 6, 43, 15, 61], [28, 55, 25, 21, 56], [27, 20, 39, 8, 14]];
  for (let r = 0, x = 1; r < 24; r++) { let c = 0n; for (let j = 0; j < 7; j++) { if (x & 1) c |= 1n << BigInt((1 << j) - 1); x = x & 128 ? ((x << 1) ^ 0x171) & 255 : x << 1; } RC.push(c); }
  const rol = (v, n) => (n ? ((v << BigInt(n)) | (v >> BigInt(64 - n))) & M64 : v);
  function permute(a) {                       // a[x + 5 y]
    for (const rc of RC) {
      const c = [0, 1, 2, 3, 4].map((x) => a[x] ^ a[x + 5] ^ a[x + 10] ^ a[x + 15] ^ a[x + 20]);
      for (let x = 0; x < 5; x++) { const d = c[(x + 4) % 5] ^ rol(c[(x + 1) % 5], 1); for (let y = 0; y < 25; y += 5) a[x + y] ^= d; }
      const b = [];
      for (let x = 0; x < 5; x++) for (let y = 0; y < 5; y++) b[y + 5 * ((2 * x + 3 * y) % 5)] = rol(a[x + 5 * y], ROT[x][y]);
      for (let y = 0; y < 25; y += 5) for (let x = 0; x < 5; x++) a[x + y] = b[x + y] ^ (~b[((x + 1) % 5) + y] & M64 & b[((x + 2) % 5) + y]);
      a[0] ^= rc;
    }
  }
  const bare = (h) => { const x = String(h).replace(/^0x/, "").toLowerCase(); if (!/^([0-9a-f]{2})*$/.test(x)) throw new Error("not hex"); return x; };
  function keccak(hex) {
    const m = bare(hex).match(/../g)?.map((x) => parseInt(x, 16)) || [], a = Array(25).fill(0n);
    m.push(1); while (m.length % 136) m.push(0); m[m.length - 1] |= 128;
    for (let i = 0; i < m.length; i += 136) { for (let l = 0; l < 17; l++) { let v = 0n; for (let k = 7; k >= 0; k--) v = (v << 8n) | BigInt(m[i + l * 8 + k]); a[l] ^= v; } permute(a); }
    let out = ""; for (let l = 0; l < 4; l++) for (let k = 0n; k < 8n; k++) out += ((a[l] >> (8n * k)) & 255n).toString(16).padStart(2, "0");
    return "0x" + out;
  }
  const text = (s) => [...new TextEncoder().encode(s)].map((x) => x.toString(16).padStart(2, "0")).join("");

  // ---------------------------------------------------------------- secp256k1
  const P = 2n ** 256n - 2n ** 32n - 977n, N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141n;
  const G = [0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798n, 0x483ADA7726A3C4655DA4FBFC0E1108A8FD17B448A68554199C47D08FFB10D4B8n];
  const mod = (a, m) => { const r = a % m; return r < 0n ? r + m : r; };
  function inverse(a, m) { let [x, y, u, v] = [mod(a, m), m, 1n, 0n]; if (!x) throw new Error("no inverse"); while (x > 1n) { const q = y / x; [x, y, u, v] = [y - q * x, x, v - q * u, u]; } return mod(u, m); }
  function power(b, e) { let r = 1n; for (b %= P; e; e >>= 1n, b = (b * b) % P) if (e & 1n) r = (r * b) % P; return r; }
  /** points are [x, y], null is the point at infinity */
  function add(a, b) {
    if (!a) return b; if (!b) return a;
    if (a[0] === b[0] && mod(a[1] + b[1], P) === 0n) return null;
    const l = a[0] === b[0] ? 3n * a[0] * a[0] * inverse(2n * a[1], P) : (b[1] - a[1]) * inverse(b[0] - a[0], P), x = mod(l * l - a[0] - b[0], P);
    return [x, mod(l * (a[0] - x) - a[1], P)];
  }
  function times(k, p) { let r = null; for (k = mod(k, N); k; k >>= 1n, p = add(p, p)) if (k & 1n) r = add(r, p); return r; }
  function lift(x, odd) {
    if (x <= 0n || x >= P) throw new Error("not a point");
    const y2 = mod(x * x * x + 7n, P), y = power(y2, (P + 1n) / 4n);
    if ((y * y) % P !== y2) throw new Error("not a point");
    return [x, (y & 1n) === (odd ? 1n : 0n) ? y : P - y];
  }
  const h64 = (v) => v.toString(16).padStart(64, "0"), addressOf = (p) => "0x" + keccak(h64(p[0]) + h64(p[1])).slice(26);
  /** who signed `hash`? signature: 65 bytes, v at the end as 0, 1, 27 or 28 */
  function signer(hash, signature) {
    const s = bare(signature); if (s.length !== 130) throw new Error("not a signature");
    const r = BigInt("0x" + s.slice(0, 64)), z = BigInt("0x" + s.slice(64, 128)), v = parseInt(s.slice(128), 16), odd = v >= 27 ? v - 27 : v;
    if (odd > 1 || !r || !z || r >= N || z >= N) throw new Error("not a signature");
    const i = inverse(r, N), q = add(times(z * i, lift(r, odd)), times(-BigInt(hash) * i, G));
    if (!q) throw new Error("not a signature");
    return addressOf(q);
  }

  // ---------------------------------------------------------------- the agent of a box
  const CHAIN = 99801n;
  // Kinetiq's published keys for Elysium's testnet, epoch 0: the same list as in feelongs/keys.js, where the source is named
  const KEYS = [
    "0213ab7821763e55152be2ed5a3f39810e390531e3f6b62b6a761850215eb15be9",
    "028ab39566b1a003c5b8274389eac524465fd4d9cc1cd8efaafde41a722f5d361e",
    "02626e6e1173bc30c9274dbf0ee4dcbb81f0b91521d8bc214e12c3f4a842ba0f87",
    "02a7231f1b36607fe832acbdaf948fa67256910bc41cec777bfd16f4273f5d2fae",
    "022b4b4ea632b64382bbcb20c53229ef04ccb4954641c5a154e0af95b6eb437f73",
    "038b0a9201cc40a1e1e252681c1a1a11602188b545af8cbf2da78f978df82f7963",
    "02531f1791f7a725b125ea68749132255212b8b9736bd30e0e7dd8c02ac507a258",
    "02df04b107ae113b0da50ad6086d0b200d611031ee5f715130e036ffb4bd46cc35",
    "030189b6ca7030534e570eb162076adac193d8be2b9287c78594518ecdce4232d8",
    "03597e6efb3149f5159b6852166cf96c4594e77afef6be86ab64be9d44b8bc359e",
    "02c87b493d3d3dbd8a12f5ba152411ea47fdc7739a477d5c4804820231da15a150",
    "0219e83ec08bf46f0b691e2d102ca66db2a294adbe2ac72434ad99c8342b7b1b0d",
    "022fd4d72c07261fce9a7446973f9d4cd46ff43b27602e520f7072d07ea8d05e7e",
    "02feda82662b87223b5a1f3d8631b792ff54c78371867e2c0cafb83547d3d00a2e",
    "0275ce1e56511cfbb523b0e1b13943fadc0e3a72221ed1a7187ded9fc14bd60376",
    "03c53cea3c87a4de26b16f743e3490ca6e9f807968caf8766cc9727184997a6b60",
    "0338e5ee1949c56635957b92aaac23a8abe106695058133a06d32aa96623e10f24",
    "03a262c59a3c26c6695cccbf6021f90dd3b6e1711e04e8b08c82f06662bd6f3326",
    "02fa76ab60684e71d1f7b89e15b952298a0c4a106c2e36763d8158150a1219249b",
    "035e0e437af0920a1e97774800d0a2f9928e3e0bd813d64c9b812b286c5128bbd1",
    "02dcba91cede3192031542162ad171e4f217fdd4703b95e8211b404e29d045a91f",
    "03845212e8e2580ebae38c1442c8ef9e6920655e578e23245335750eb89965d2a1",
    "02a6176ea005227782e1c76a0a5afb153c9edf9fd437466b408fbf73332bb05e7c",
    "02a11aebef1409f2370fb5e636faa6ca03005d3b8b52854c322c66508a4a52cb35",
    "03512eca191179894d8988363b393e10caeb3b2ffda3f752116e62277b4e3e11e0",
    "02292755a67348fe896b4e747ab3ef4cb3649d635b884a24c4705f21e683bc77ed",
    "0305d8dff259eb8bafc919d1f2dd81dd4b02f07ff25daf5cac0a03a3a758967d85",
    "02a146605f88aadae7b08b8c1f4680108a8663401de12b720e0e9f5dc5d50686f9",
    "0290c41aa9831927e624b30080557f168862e50898dda2d3d7e8854271ce3ac0c8",
    "03dc9961b127075a925db7c6e3b6bc8495cb473fa2205c9ded26b3ce30e9d4881e",
    "03336ffffbbf7058ad7022b7a2f3763a63e0612836c1f2937ab730556e76e41234",
    "03b1f74807a415571b7620ada99899f0ff4e21f86d40d301fcf72395aa017b2f7b",
  ];
  const AGENT_TAG = bare(keccak(text("elysium-agent/v1"))), SHARD_TAG = bare(keccak(text("elysium-shard/v1"))), ANSWER_TAG = "2a1368862e617d382322c79e0f7c94968164f35d2de33208a35cc4480aa17a4e";
  const uint = (v, bytes) => BigInt(v).toString(16).padStart(bytes * 2, "0");
  const shardOf = (account) => Number(BigInt(keccak(SHARD_TAG + bare(account))) >> 240n) % KEYS.length;
  /** the published key of the account's group, plus a hash of who it is for */
  function officialAgent(box, account) {
    const shard = shardOf(account), key = KEYS[shard], t = BigInt(keccak(AGENT_TAG + key + uint(CHAIN, 32) + uint(shard, 2) + bare(box) + bare(account) + uint(0, 4) + uint(0, 1)));
    return addressOf(add(lift(BigInt("0x" + key.slice(2)), key.startsWith("03")), times(t, G)));
  }

  const TOPIC = { Asked: "0x273d22cbf20e19f0ceee8ab7cb44cb613ce62c6030135b83f4bf8511ed0791e7", Answer: "0xbd3a3b10ea99a0c3e08f0ff38560d15abab4f623e1f0709913653602fbbbfc27" };
  const ASKS = 3, ASK_WAIT = 60;
  const answerHash = (box, intent, status, height, filled) => keccak(ANSWER_TAG + uint(CHAIN, 32) + bare(box) + bare(intent) + uint(status, 1) + uint(height, 8) + uint(filled, 16));
  /** Anybody can send a box a false answer. So: three questions, an answer to each, a minute for a false one to show up beside a true one, one signer
   *  only, and that one must be the address the published keys give. now: the chain's own time in seconds.
   *  -> { state: "ask" | "wait" | "alarm" | "ok", asked, answered, left (seconds), agent }. The address is only there with "ok". */
  function agentOf(box, account, logs, now) {
    const mine = logs.filter((l) => String(l.address).toLowerCase() === box.toLowerCase()), asked = mine.filter((l) => l.topics[0] === TOPIC.Asked), ids = new Set(asked.map((l) => l.data.toLowerCase())), answered = new Set(), who = new Set();
    for (const l of mine) {
      const id = String(l.topics[1]).toLowerCase(); if (l.topics[0] !== TOPIC.Answer || !ids.has(id)) continue;
      answered.add(id);
      try {
        const w = bare(l.data).match(/.{64}/g), at = Number(BigInt("0x" + w[3])) / 32; if (Number(BigInt("0x" + w[at])) !== 65) throw new Error("length");
        who.add(signer(answerHash(box, id, BigInt("0x" + w[0]), BigInt("0x" + w[1]), BigInt("0x" + w[2])), w.slice(at + 1).join("").slice(0, 130)));
      } catch { who.add("nobody"); }
    }
    const out = { asked: asked.length, answered: answered.size, left: 0, agent: null };
    if (who.size > 1) return { ...out, state: "alarm" };
    const want = officialAgent(box, account);
    if (who.size && !who.has(want)) return { ...out, state: "alarm" };
    if (answered.size < ASKS) return { ...out, state: "ask" };
    const left = Number(asked.at(-1).blockTimestamp ?? NaN) + ASK_WAIT - now;
    return left > 0 || !Number.isFinite(left) ? { ...out, state: "wait", left: Number.isFinite(left) ? left : ASK_WAIT } : { ...out, state: "ok", agent: want };
  }

  // ---------------------------------------------------------------- the contract
  const isAddr = (a) => /^0x[0-9a-fA-F]{40}$/.test(a || "");
  /** constructor(address owner, address account, address bot, uint32 asset, uint8 szDecimals, uint8 maxLeverage, uint256 allowance) */
  function creation(art, { owner, account, bot, asset, szDecimals, maxLeverage, allowance }) {
    if (![owner, account, bot].every(isAddr) || BigInt(owner) === 0n || BigInt(account) === 0n) throw new Error("an address is missing");
    if (!Number.isInteger(asset) || asset < 0 || asset >= 2 ** 32 || !Number.isInteger(szDecimals) || szDecimals < 0 || szDecimals > 6 || !Number.isInteger(maxLeverage) || maxLeverage < 3 || maxLeverage > 255 || typeof allowance !== "bigint" || allowance < 0n || allowance >= 2n ** 256n) throw new Error("a number is out of range");
    return art.creation + [owner, account, bot, asset, szDecimals, maxLeverage, allowance].map((v) => h64(BigInt(v))).join("");
  }
  /** Is this code the one in `art`, with these values in it? should: name -> value -> what is wrong, [] when nothing is */
  function compare(code, art, should) {
    let c = bare(code); const run = bare(art.runtime), wrong = [];
    if (c.length !== run.length) return ["code"];
    for (const [name, places] of Object.entries(art.immutables)) for (const at of places) {
      if (BigInt("0x" + c.slice(at * 2, at * 2 + 64)) !== should[name] && !wrong.includes(name)) wrong.push(name);
      c = c.slice(0, at * 2) + "0".repeat(64) + c.slice(at * 2 + 64);
    }
    return c === run ? wrong : ["code"];
  }
  /** a LongBox. want: { owner, account, asset, szDecimals, maxLeverage } */
  const inspect = (code, art, want) => compare(code, art, { owner: BigInt(want.owner), account: BigInt(want.account), asset: BigInt(want.asset), toE8: 10n ** BigInt(2 + want.szDecimals), maxLeverage: BigInt(want.maxLeverage) });

  // ---------------------------------------------------------------- Hyperliquid's ApproveAgent, for its testnet. The wallet signs it, nothing is paid.
  const TYPE = "HyperliquidTransaction:ApproveAgent", FIELDS = [["hyperliquidChain", "string"], ["agentAddress", "address"], ["agentName", "string"], ["nonce", "uint64"]].map(([name, type]) => ({ name, type }));
  const DOMAIN = [["name", "string"], ["version", "string"], ["chainId", "uint256"], ["verifyingContract", "address"]].map(([name, type]) => ({ name, type }));
  /** the name says which box it is for. A second approval with the same name would replace the first one. */
  const agentName = (coin, box) => `long-${coin.toLowerCase()}-${box.slice(-4).toLowerCase()}`;
  function approval(agent, name, nonce) {
    if (!isAddr(agent) || !/^[a-z0-9-]{1,16}$/.test(name) || !Number.isSafeInteger(nonce) || nonce <= 0) throw new Error("not an approval");
    const message = { hyperliquidChain: "Testnet", agentAddress: agent.toLowerCase(), agentName: name, nonce };
    return { action: { type: "approveAgent", ...message, signatureChainId: "0x" + CHAIN.toString(16) },
      typed: { domain: { name: "HyperliquidSignTransaction", version: "1", chainId: Number(CHAIN), verifyingContract: "0x" + "0".repeat(40) }, types: { EIP712Domain: DOMAIN, [TYPE]: FIELDS }, primaryType: TYPE, message } };
  }
  function typedHash({ domain, types, primaryType, message }) {
    const struct = (name, v) => { const type = `${name}(${types[name].map((f) => `${f.type} ${f.name}`).join(",")})`; return bare(keccak(bare(keccak(text(type))) + types[name].map((f) => (f.type === "string" ? bare(keccak(text(v[f.name]))) : h64(BigInt(v[f.name])))).join(""))); };
    return keccak("1901" + struct("EIP712Domain", domain) + struct(primaryType, message));
  }
  function splitSignature(sig) { const s = bare(sig); if (s.length !== 130) throw new Error("not a signature"); const v = parseInt(s.slice(128), 16); return { r: "0x" + s.slice(0, 64), s: "0x" + s.slice(64, 128), v: v < 27 ? v + 27 : v }; }

  window.LONGKEYS = { KEYS, TOPIC, ASKS, ASK_WAIT, keccak, signer, shardOf, officialAgent, agentOf, creation, compare, inspect, agentName, approval, typedHash, splitSignature };
})();
