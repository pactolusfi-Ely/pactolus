// Auto-buy for any token (PactolusAutoBuyAny): what the page finds out about a contract address somebody pasted. window.ANYTOKEN.
// Everything a token says about itself (name, symbol, decimals) was written by a stranger: cut short and cleaned here, escaped wherever it is shown.
(() => {
  const C = window.PACTOLUS, { batchCall, rpc, enc, dec } = window.ETH;
  const NATIVE = "0x0000000000000000000000000000000000000000", PM = "0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1", VIEW = "0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE", low = (a) => a.toLowerCase();
  const W = (hex, i) => BigInt("0x" + ((hex || "0x").slice(2 + 64 * i, 66 + 64 * i) || "0"));
  const T_INIT = "0xdd466e674ea557f56295e2d0218a125ea4b4f0f6f3307b95f85e6110838d6438";      // PoolManager.Initialize
  const TRY = 50_000_000_000_000_000n;           // 0.05 HYPE: what a test buys for
  const MOST = 3000;                             // MAX_COST_BPS of the contract

  // Known tokens, by address (as in swap.js): anybody can give a token the same name
  const KNOWN = { [NATIVE]: "HYPE", "0xba876237b0f021a6c6d852d6c26e107997cc5e81": "WHYPE", "0xb47c4c8f73f009cc0c0d3f92b388d13e293f0b65": "USDC", "0xdcf07e937fc04ac32ca58d5c580753497451e4c0": "PCTLS",
    "0xe45a355d9e9cad2ad85f2d03e3ee3102a036acf0": "KNTQ", "0x597e37295e8ee74d55969def5007dd5afb3a6b2a": "TROY", "0x063f7cc5339f92a5fd7baf3d22233044fda1f327": "MONTRA", "0x248888d396a546a69a188f3deb476964e581e9d0": "kHYPE",
    "0x1de6dc5e51967671bbc85244a5ce29aef141b7d9": "HERMES", "0xbf9bbdcca34ff3edf640ced2d78cc1b02b2382a9": "EQTR", "0x7559191f12413d122493fe43de6d0b4544c6579f": "EQTSLA", "0x437c847644ff22cbcf0ea56896aa25504aad93b4": "wSPYx" };
  const HOOKS = { "0x6b1216a40b65c83e9c9e18a562c446697b8cf8ec": "Montra", "0x2378c8f9c005c3f46545779e6219f37a4f9220c0": "Hermes" };      // extra code of a pool that we know

  // letters of other alphabets, and digits, that look like Latin ones
  const ALIKE = Object.fromEntries([..."АAВBЕEКKМMНHОOРPСCТTУYХXІIЅSЈJԚQԜWΑAΒBΕEΖZΗHΙIΚKΜMΝNΟOΡPΤTΥYΧX0O5S"].reduce((a, c, i, s) => (i % 2 ? a : [...a, [c, s[i + 1]]]), []));
  const plain = (x) => [...String(x || "").normalize("NFKD").replace(/[^\p{L}\p{N}]/gu, "").toUpperCase()].map((c) => ALIKE[c] || c).join("");
  const NAMES = new Map(Object.values(KNOWN).map((s) => [plain(s), s]));

  /** a string from a token: the first bytes of it, without control, invisible and direction characters, `n` letters at most */
  function text(hex, n) {
    try {
      let b = (hex || "0x").slice(2);
      if (b.length !== 64) { const off = Number(W(hex, 0)) * 2, len = Number(BigInt("0x" + b.slice(off, off + 64))) * 2; b = b.slice(off + 64, off + 64 + Math.min(len, 400)); }
      const s = new TextDecoder().decode(new Uint8Array((b.match(/../g) || []).map((x) => parseInt(x, 16)))).replace(/[\p{C}\p{M}\uFFFD\u115F\u1160\u2800\u3164\uFFA0]/gu, "").replace(/\s+/g, " ").trim(), a = [...s];
      return a.length > n ? a.slice(0, n - 1).join("") + "…" : s;
    } catch { return ""; }
  }

  const META = {};
  /** { addr, sym, name, dec, copy } of these tokens, or null for one that does not answer like a token. Each asked on its own: a hostile one must not spoil the others */
  async function meta(addrs) {
    return Promise.all(addrs.map(low).map(async (a) => {
      if (META[a]) return META[a];
      const [s, n, d, t] = await batchCall([{ to: a, data: "0x95d89b41" }, { to: a, data: "0x06fdde03" }, { to: a, data: "0x313ce567" }, { to: a, data: "0x18160ddd" }]);
      if (!d || d.length !== 66 || !t || t.length !== 66 || W(d, 0) > 36n) return null;
      const sym = text(s, 14) || "no name", name = text(n, 32), like = KNOWN[a] ? "" : [text(s, 60), ...text(s, 60).split(/[^\p{L}\p{N}]+/u)].map((x) => NAMES.get(plain(x))).find((x) => x) || NAMES.get(plain(text(n, 60))) || "";
      return (META[a] = { addr: a, sym, name, dec: Number(W(d, 0)), copy: like });
    }));
  }

  /** the address in what was pasted: alone, or as part of a link. Null when there is none */
  const parse = (s) => String(s || "").match(/(?<![0-9a-z])0x[0-9a-f]{40}(?![0-9a-z])/i)?.[0].toLowerCase() || null;

  const keyWords = (k) => enc.addr(k.c0) + enc.addr(k.c1) + enc.uint(k.fee) + enc.uint(k.tick) + enc.addr(k.hooks);
  const readKey = (hex, i = 0) => ({ c0: dec.addr(hex, i), c1: dec.addr(hex, i + 1), fee: Number(W(hex, i + 2)), tick: Number(W(hex, i + 3)), hooks: dec.addr(hex, i + 4) });
  /** the contract's own answer for these pools (`any`: the PactolusAutoBuyAny that is asked): { problem: "0x…" or "", sqrt, depth } */
  const check = async (keys, any) => (await batchCall(keys.map((k) => ({ to: any, data: "0x0fe623aa" + keyWords(k) })))).map((r) => {
    if (!r) throw new Error("The network is busy. Try again in a moment.");
    const p = r.slice(2, 10); return { problem: /^0+$/.test(p) ? "" : "0x" + p, sqrt: W(r, 1), depth: W(r, 2) };
  });

  // The test: a small purchase and the sale of all of it, inside one eth_call, by a wallet nobody knows. Nothing is sent and nothing changes.
  // The same code and the same costs as in the bot's test before every purchase (testPool in keeper/tokencheck.js, contracts/src/PactolusTokenProbe.sol);
  // keeper/anytokenpage.test.js compares the two.
  const PROBE = "0x608080604052806114fe8038038091610018828561036c565b833981010360e081126103495781516001600160a01b03811691908290036103495760208301516001600160a01b03811691908290036103495760a090603f190112610349576040519260a084016001600160401b0381118582101761034d576040526100876040820161038f565b84526100956060820161038f565b926020850193845260808201519162ffffff83168303610349576040860192835260a0810151908160020b82036103495760c06100d991606089019384520161038f565b608087019081526040516110e18082016001600160401b0381118382101761034d57829161041d833903905ff0918215610361576040516334f59aa960e21b81526004810194909452602484019590955295516001600160a01b039081166044840152945185166064830152915162ffffff166084820152915160020b60a48301529251821660c4820152915f91839160e49183913491165af1908115610361575f91610241575b5060405161023d8161022f602082019460208652805160408401526020810151606084015260408101516080840152606081015160a0840152608081015160c084015260018060a01b0360a08201511660e084015260018060a01b0360c08201511661010084015260018060a01b0360e08201511661012084015261012061021a610100830151610140808701526101808601906103f8565b910151838203603f19016101608501526103f8565b03601f19810183528261036c565b5190f35b90503d805f833e610252818361036c565b810190602081830312610349578051906001600160401b038211610349570161014081830312610349576040519161014083016001600160401b0381118482101761034d5760405281518352602082015160208401526040820151604084015260608201516060840152608082015160808401526102d260a0830161038f565b60a08401526102e360c0830161038f565b60c08401526102f460e0830161038f565b60e08401526101008201516001600160401b03811161034957816103199184016103a3565b6101008401526101208201516001600160401b0381116103495761033d92016103a3565b6101208201525f610181565b5f80fd5b634e487b7160e01b5f52604160045260245ffd5b6040513d5f823e3d90fd5b601f909101601f19168101906001600160401b0382119082101761034d57604052565b51906001600160a01b038216820361034957565b81601f82011215610349578051906001600160401b03821161034d57604051926103d7601f8401601f19166020018561036c565b8284526020838301011161034957815f9260208093018386015e8301015290565b805180835260209291819084018484015e5f828201840152601f01601f191601019056fe608080604052346015576110c7908161001a8239f35b5f80fdfe6080604052600436101561001a575b3615610018575f80fd5b005b5f3560e01c806391dd7346146101c75763d3d66aa40361000e5760e03660031901126101af576004356001600160a01b03811681036101af576024356001600160a01b03811681036101af5760a03660431901126101af5760405160a0810181811067ffffffffffffffff8211176101b3576040526044356001600160a01b03811681036101af5781526064356001600160a01b03811681036101af57602082015260843562ffffff811681036101af57604082015260a4358060020b81036101af57606082015260c435916001600160a01b03831683036101af576101ab936101089360808401526108f1565b6040519182916020835280516020840152602081015160408401526040810151606084015260608101516080840152608081015160a084015260018060a01b0360a08201511660c084015260018060a01b0360c08201511660e084015260018060a01b0360e08201511661010084015261012061019661010083015161014083870152610160860190610236565b910151838203601f1901610140850152610236565b0390f35b5f80fd5b634e487b7160e01b5f52604160045260245ffd5b346101af5760203660031901126101af5760043567ffffffffffffffff81116101af57366023820112156101af5780600401359067ffffffffffffffff82116101af5736602483830101116101af576101ab9160246102269201610319565b6040519182916020835260208301905b805180835260209291819084018484015e5f828201840152601f01601f1916010190565b90601f8019910116810190811067ffffffffffffffff8211176101b357604052565b1561028357565b60405162461bcd60e51b815260206004820152600f60248201526e1b9bdd1a1a5b99c8185c9c9a5d9959608a1b6044820152606490fd5b600160ff1b81146102ca575f0390565b634e487b7160e01b5f52601160045260245ffd5b156102e557565b60405162461bcd60e51b815260206004820152600c60248201526b1b9bdd1a1a5b99c81c185a5960a21b6044820152606490fd5b906060916040815f93810103126101af57600280546020830135926001600160a01b0390911691903580159181146107b5575b5f546001600160a01b031695610361856102ba565b96831561079a576401000276a4975b604051918383019280841067ffffffffffffffff8511176101b357604093845286815260208181019384526001600160a01b039b8c168286019081529451633cf3645360e21b81526001548d16600482015260028054808f16602484015260a081901c62ffffff16604484015260b81c900b60648201526003548d1660848201529151151560a4830152925160c4820152925190991660e48301526101206101048301525f61012483018190529198909189916101449183915af196871561075b575f97610766575b508660801d9182600f0b9588600f0b941561060357505050508361045d91136102de565b82546001600160a01b03166020610473846102ba565b91600460405180948193630476982d60e21b83525af180156105c5576105d4575b5082546004546001600160a01b039182169116813b156105d0578491606483926040519485938492630b0d9c0960e01b845288600485015260248401528a6001600160801b031660448401525af180156105c5579084916105ac575b5050602060018060a01b03600454166024604051809481936370a0823160e01b835260048301525afa9283156105a0579261056a575b506105436001600160801b039161053e84151561027c565b6102ba565b9260405193602085015216604083015260608201526060815261056760808261025a565b90565b9091506020813d602011610598575b816105866020938361025a565b810103126101af575190610543610526565b3d9150610579565b604051903d90823e3d90fd5b816105b69161025a565b6105c157825f6104f0565b8280fd5b6040513d86823e3d90fd5b8480fd5b6020813d6020116105fb575b816105ed6020938361025a565b810103126101af5751610494565b3d91506105e0565b929750939261061b9061053e5f6001949998136102de565b93036106d057509061062c91610d71565b925b81546001600160a01b0316803b156105c157828091606460405180948193630b0d9c0960e01b8352816004840152306024840152876001600160801b031660448401525af180156106c5579083916106ac575b50506001600160801b039060405194602086015216604084015281830152815261056760808261025a565b816106b69161025a565b6106c157815f610681565b5080fd5b6040513d85823e3d90fd5b9491908582106106e2575b505061062e565b5f546001600160a01b03169186038681116102ca57823b156101af57604051630b0d9c0960e01b81526001600160a01b039290921660048301523060248301526044820152905f908290606490829084905af1801561075b57610746575b806106db565b6107539192505f9061025a565b5f905f610740565b6040513d5f823e3d90fd5b9096506020813d602011610792575b816107826020938361025a565b810103126101af5751955f610439565b3d9150610775565b73fffd8963efd1fc6a506488495d951d5263988d2597610370565b926107c09083610d71565b926107cc84151561027c565b61034c565b519062ffffff821682036101af57565b91908260809103126101af5781516001600160a01b03811681036101af579160208101518060020b81036101af57916105676060610821604085016107d1565b93016107d1565b67ffffffffffffffff81116101b357601f01601f191660200190565b6020818303126101af5780519067ffffffffffffffff82116101af570181601f820112156101af5780519061087882610828565b92610886604051948561025a565b828452602083830101116101af57815f9260208093018386015e8301015290565b908160609103126101af578051916040602083015192015190565b3d156108ec573d906108d382610828565b916108e1604051938461025a565b82523d5f602084013e565b606090565b6040519291610140840167ffffffffffffffff8111858210176101b3576040525f845260208401905f8252604085015f81525f60608701525f608087015260a08601925f84525f60c08801525f60e088015261010087019560608752606061012089015287956040516101d380820182811067ffffffffffffffff8211176101b3578291610ebf833903905ff0801561075b57600480546001600160a01b039283166001600160a01b0319918216179091558351600180549184169183168217905560208086018051600280546040808b0180516060808e01805160b81b62ffffff60b81b1662ffffff60a01b60a094851b16988e166001600160d01b0319909716969096179790971794909417855560809c8d01805160038054918e16918d169190911790555f80549d8d169d909b168d17909a55825197880198895295518a16918701919091525162ffffff16908501529051900b968201969096529151909216818501529283529091610a6860c08261025a565b519020604051633205590760e21b8152600481018290526001600160a01b039095169590946080816024818a5afa90811561075b575f91610d4f575b506001600160a01b031690525f610afc60035a044760405190846020830152604082015260408152610ad760608261025a565b836040519586809581946348c8949160e01b8352602060048401526024830190610236565b0393f15f9181610d33575b50610b3257505050505050610b1a6108c2565b90610200825111610b29575290565b61020082525290565b610b4e9192949650602080829a9995979a5183010191016108a7565b90945292905252604051633205590760e21b815260048101829052608081602481865afa90811561075b575f91610d11575b506001600160a01b031660c085015260015b60038110610c2e575b506101208401515115801590610c22575b610c1e57608090602460405180948193633205590760e21b835260048301525afa90811561075b575f91610bec575b506001600160a01b031660e0830152565b610c0e915060803d608011610c17575b610c06818361025a565b8101906107e1565b5050505f610bdb565b503d610bfc565b5050565b50608084015115610bac565b5f80546001600160a01b031690610c655a60011c604089015160405190866020830152604082015260408152610ad760608261025a565b0393f15f9181610ced575b50610cb15750600190610c816108c2565b828214610c90575b5001610b92565b610200815111610ca7575b6101208701525f610c89565b6102008152610c9b565b610cc59150602080825183010191016108a7565b5060808601526060850152604051610cde60208261025a565b5f81526101208501525f610b9b565b610d0a9192503d805f833e610d02818361025a565b810190610844565b905f610c70565b610d2a915060803d608011610c1757610c06818361025a565b5050505f610b80565b610d489192503d805f833e610d02818361025a565b905f610b07565b610d68915060803d608011610c1757610c06818361025a565b5050505f610aa4565b5f8054909291906001600160a01b0316803b156101af57604051632961046560e21b81526001600160a01b0383166004820152905f908290602490829084905af1801561075b57610ea9575b5060045483546001600160a01b0391821692911690823b156105d05760405163167aec3160e31b81526001600160a01b03918216600482015291166024820152604481019290925282908290606490829084905af18015610e9e57908291610e86575b508054604051630476982d60e21b81529160209183916004918391906001600160a01b03165af19182156105a05791610e57575090565b90506020813d602011610e7e575b81610e726020938361025a565b810103126101af575190565b3d9150610e65565b81610e909161025a565b610e9b57805f610e20565b80fd5b6040513d84823e3d90fd5b610eb69193505f9061025a565b5f915f610dbd56fe608080604052346015576101b9908161001a8239f35b5f80fdfe6080806040526004361015610012575f80fd5b5f3560e01c63b3d7618814610025575f80fd5b3461014257606036600319011261014257600435906001600160a01b0382168203610142576024356001600160a01b0381169290839003610142575f92838360208295019263a9059cbb60e01b84526024820152604435604482015260448152610090606482610161565b51925af13d1561015a573d67ffffffffffffffff811161014657604051906100c2601f8201601f191660200183610161565b81523d5f602083013e5b8161010a575b50156100da57005b60405162461bcd60e51b81526020600482015260086024820152673a3930b739b332b960c11b6044820152606490fd5b805180159250821561011f575b50505f6100d2565b819250906020918101031261014257602001518015158103610142575f80610117565b5f80fd5b634e487b7160e01b5f52604160045260245ffd5b60606100cc565b90601f8019910116810190811067ffffffffffffffff8211176101465760405256fea26469706673582212204f9b3f68dcc94f71a5f263e7075f7f0e9979e1cbbfc642129c9eea3b95f86f0d64736f6c634300081c0033a2646970667358221220eea98505668f78d16caad00347251ffa35a6111d86a92f0e5704cf4d81ebd36964736f6c634300081c0033";
  /** Who tests: an ordinary address, another one each time, that has some HYPE and has sent a few transactions (both only for this one question).
   *  So a token finds nothing that tells the test from a purchase. As stranger() in keeper/tokencheck.js */
  function stranger() {
    const n = (bytes) => BigInt("0x" + [...crypto.getRandomValues(new Uint8Array(bytes))].map((x) => x.toString(16).padStart(2, "0")).join("")), hex = (x) => "0x" + x.toString(16);
    const from = "0x" + n(20).toString(16).padStart(40, "0");
    return { from, state: { [from]: { balance: hex(TRY + 200_000_000_000_000_000n + n(8) % 5_000_000_000_000_000_000n), nonce: hex(1n + n(2) % 400n) } } };
  }
  /** { buys, sells, buyBps, sellBps, got } now; got: what the test bought, in the token's smallest unit. Fails when the network gives no answer */
  async function test(k) {
    let r = "";
    const who = stranger(), gasPrice = "0x" + (BigInt(await rpc("eth_gasPrice", [])) * 12n / 10n).toString(16);
    try { r = await rpc("eth_call", [{ from: who.from, gasPrice, data: PROBE + enc.addr(PM) + enc.addr(VIEW) + keyWords(k), value: "0x" + TRY.toString(16), gas: "0xb71b00" }, "latest", who.state]); }
    catch (e) { if (!(e?.code === 3 || /revert|out of gas|invalid opcode/i.test(String(e?.message || e)))) throw e; }      // refused by the token: that is an answer
    const [hypeIn, , got, , back, before] = [1, 2, 3, 4, 5, 6].map((i) => W(r, i)), p = (Number(before) / 2 ** 96) ** 2;      // word 0: where the struct starts
    const bps = (has, worth) => Math.min(10_000, Math.max(0, Math.round((1 - has / worth) * 10_000)));
    const buys = got > 0n, sellBps = buys ? bps(Number(back), Number(got) / p) : 10_000, sells = back > 0n && sellBps < 9000;      // almost nothing back is no sale
    return { buys, sells, buyBps: buys ? bps(Number(got), Number(hypeIn) * p) : 10_000, sellBps: sells ? sellBps : 10_000, got };
  }
  /** Why Auto-buy does not buy it now: "buy", "sell" (the test fails), "buycost", "sellcost" (above the limit), or "". The bot's rules: refusal() in keeper/anyrules.js */
  const refusal = (t) => (!t.buys ? "buy" : !t.sells ? "sell" : t.buyBps + 100 > MOST ? "buycost" : t.sellBps + 100 > MOST ? "sellcost" : "");

  const READS = 800;      // pools in one request
  /** the PoolManager's events of these pools being opened, oldest first */
  async function found(addr) {
    const get = (from, to) => rpc("eth_getLogs", [{ address: PM, fromBlock: "0x" + from.toString(16), toBlock: to === "latest" ? to : "0x" + to.toString(16), topics: [T_INIT, null, "0x" + enc.addr(NATIVE), "0x" + enc.addr(addr)] }]);
    // a node gives 10,000 at once at most: then in halves
    const much = (e) => /logs count|narrow|10,?000|too (many|large)/i.test(String(e?.message || e)), half = async (from, to) => {
      try { return await get(from, to); } catch (e) { if (!much(e) || to <= from) throw e; const mid = Math.floor((from + to) / 2); return [...await half(from, mid), ...await half(mid + 1, to)]; }
    };
    try { return await get(0, "latest"); } catch (e) { if (!much(e)) throw e; }
    return half(0, Number(await rpc("eth_blockNumber", [])));
  }
  /** Every pool of HYPE and this token on Uniswap v4, however many there are: { n, live: those with liquidity at their price, [{ key, out, depth }] in the order they were opened }.
   *  out: what a test purchase should bring by the pool's price and liquidity; depth: HYPE that moves the price by 2% */
  async function pools(addr) {
    const logs = await found(addr);
    const keys = logs.map((l) => ({ c0: NATIVE, c1: addr, fee: Number(W(l.data, 0)), tick: Number(W(l.data, 1)), hooks: dec.addr(l.data, 2), id: l.topics[1] }));
    const ask = async (sel, list) => {
      const r = await batchCall(list.map((k) => ({ to: VIEW, data: sel + k.id.slice(2) })), READS);
      if (r.some((x) => !x)) throw new Error("The network is busy. Try again in a moment.");
      return r;
    };
    const liqs = (await ask("0xfa6793d5", keys)).map((x) => Number(W(x, 0))), filled = keys.map((key, i) => ({ key, liq: liqs[i] })).filter((x) => x.liq > 0);      // getLiquidity(id): most junk is empty
    const s = await ask("0xc815641c", filled.map((x) => x.key));                                       // getSlot0(id)
    const live = filled.map(({ key, liq }, i) => {
      const p = Number(W(s[i], 0)) / 2 ** 96, x = Number(TRY), fee = Number(W(s[i], 3)) / 1e6;
      return { key, out: p ? (1 - fee) * liq * p * (1 - liq / (liq + x * p)) : 0, depth: p ? liq / p * 0.010153 : 0 };
    }).filter((x) => x.depth > 0);
    return { n: keys.length, live };
  }

  const stop = (text) => Object.assign(new Error(text), { stop: true });
  const WHY = { "0xc9f1b7f0": "This token cannot be pasted here: Auto-buy has a swap of its own for it.", "0xc2da61d1": "This token has no pool with HYPE on Uniswap v4, so Auto-buy cannot buy it.",
    "0x2eb6a853": "Its pool is too small. Even a small buy would move the price a lot.", "0xd7e2c766": "One unit of this token is worth too much to be shared out between wallets.", "0xe8664ff8": "Pasted tokens are switched off at the moment." };

  /** All about a pasted token, or an error with `stop` and a plain reason. { token, key, pools, depth, hook, test, cost } */
  async function look(addr, me, any) {
    if (addr === low(me || "")) throw stop("This is your own wallet, not a token.");
    if (KNOWN[addr] === "USDC") throw stop("USDC cannot be picked here. HYPE, KNTQ, PCTLS or another token can.");
    if (KNOWN[addr] === "WHYPE") throw stop("WHYPE is wrapped HYPE. Pick HYPE instead.");
    if (/^0x(ef0100.{40})?$/i.test(await rpc("eth_getCode", [addr, "latest"]))) throw stop("This is a wallet or an unused address, not a token.");      // 0xef0100…: a wallet with a smart account behind it
    const [token] = await meta([addr]);
    if (!token) throw stop("This contract is not a token. Copy the token's contract address again.");
    const { n, live } = await pools(addr);
    if (!n) throw stop(WHY["0xc2da61d1"]);
    // Which of them? Anybody can open a pool of any token, at any price: one with a silly price can look deep. So the ones that should give the most
    // tokens, the deepest and the oldest ones are asked and tested, and what the test really got decides.
    const lists = [[...live].sort((a, b) => b.out - a.out), [...live].sort((a, b) => b.depth - a.depth), live.filter((x) => x.depth > 1e17)].map((l) => l.slice(0, 12)), some = [...new Set(lists.flat())];
    if (!some.length) throw stop(WHY["0x2eb6a853"]);
    (await check(some.map((x) => x.key), any)).forEach((c, i) => Object.assign(some[i], { problem: c.problem, sqrt: c.sqrt, depth: Number(c.depth) }));
    const good = [...new Set(lists.flatMap((l) => l.filter((x) => !x.problem).slice(0, 3)))];
    if (!good.length) throw stop(WHY[some.find((x) => x.problem !== "0x2eb6a853")?.problem || some[0].problem] || "Auto-buy cannot use this token's pool.");
    await Promise.all(good.map(async (x) => { x.test = await test(x.key); }));
    // one that passes; then the one that gives the most tokens, and the deeper one where that is about the same
    const rank = (x) => (refusal(x.test) ? (x.test.buys ? 1 : 0) + (x.test.sells ? 1 : 0) : 3);
    const top = Math.max(...good.map(rank)), can = good.filter((x) => rank(x) === top), most = Math.max(...can.map((x) => Number(x.test.got)));
    const best = can.filter((x) => Number(x.test.got) >= most * 0.99).sort((a, b) => b.depth - a.depth)[0], t = best.test, no = refusal(t);
    const hook = best.key.hooks === NATIVE ? null : { addr: best.key.hooks, name: HOOKS[best.key.hooks] || "" };
    const out = { token, key: best.key, pools: n, tested: good.length, depth: BigInt(Math.round(best.depth)), hook, test: t, cost: Math.min(MOST, t.buyBps + 100), at: Date.now() }, pc = (bps) => (bps / 100).toFixed(1);
    if (no) throw Object.assign(stop({ buy: "Our test buy failed, so Auto-buy could not buy this token either.",
      sell: "Our test could buy this token but not sell it again. That is how many scam tokens work, so it cannot be picked here.",
      buycost: `A buy of this token loses ${pc(t.buyBps)}% to fees and tax. Auto-buy allows 29% at most.`,
      sellcost: `A sale of this token loses ${pc(t.sellBps)}% to fees and tax. Auto-buy allows 29% at most.` }[no]), { found: out });
    return out;
  }

  const HEALTH = {};
  /** is the token of a running position still fine? { problem, test }, the test at most every five minutes. Null: no answer */
  async function health(k, id, any) {
    const at = any + id, h = HEALTH[at];
    if (h && Date.now() - h.at < 300_000) return h;
    try { const [c] = await check([k], any); return (HEALTH[at] = { problem: c.problem, test: c.sqrt ? await test(k) : { buys: false, sells: false }, at: Date.now() }); } catch { return null; }
  }

  window.ANYTOKEN = { parse, look, meta, META, health, refusal, test, found, keyWords, readKey, MOST, PROBE };
})();
