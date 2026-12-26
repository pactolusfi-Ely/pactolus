// Which address signs for a box? Worked out from the public keys that Kinetiq publishes, before anything is approved.
// Keys: config/shards/testnet-99801.json (epoch 0) of github.com/kinetiq-research/elysium-lib, commit 3ee8362, read on 2026-12-26.
// The sum: src/libraries/hyperevm/AgentDerivation.sol there (MIT). TESTNET only: another epoch or network has other keys.
import { encodePacked, keccak256, numberToHex, recoverAddress } from "viem";

const N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141n;
const AGENT_TAG = keccak256("0x656c797369756d2d6167656e742f7631"), SHARD_TAG = keccak256("0x656c797369756d2d73686172642f7631");   // "elysium-agent/v1", "elysium-shard/v1"
export const KEYS = [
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

/** The group of keys an account belongs to. */
export const shardOf = (account) => Number(BigInt(keccak256(encodePacked(["bytes32", "address"], [SHARD_TAG, account]))) >> 240n) % KEYS.length;

/** The agent of `box` for `account`, agent number 0: the parent key plus a hash of who it is for. */
export async function officialAgent(box, account) {
  const shard = shardOf(account), key = KEYS[shard], x = BigInt(`0x${key.slice(2)}`), odd = key.startsWith("03");
  const t = BigInt(keccak256(encodePacked(["bytes32", "bytes", "uint256", "uint16", "address", "address", "uint32", "uint8"],
    [AGENT_TAG, `0x${key}`, 99801n, shard, box, account, 0, 0]))) % N;
  // A signature with r = s = x that recovers to parent + t*G. Recovery wants the lower s; the other one flips the parity.
  const low = x <= N / 2n, hex = (n) => numberToHex(n, { size: 32 });
  return (await recoverAddress({ hash: hex(N - (t * x) % N), signature: { r: hex(x), s: hex(low ? x : N - x), yParity: (low ? odd : !odd) ? 1 : 0 } })).toLowerCase();
}
