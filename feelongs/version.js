// First of all, before anything else runs: is this Node new enough for the shared bot? Its long test ran on this version and on the newest ones.
export const LEAST = [20, 18];
export const tooOld = (v) => { const [a, b] = String(v).replace(/^v/, "").split(".").map(Number); return !(a > LEAST[0] || (a === LEAST[0] && b >= LEAST[1])); };
export const sentence = (v) => `This bot needs Node ${LEAST.join(".")} or newer. This is Node ${String(v).replace(/^v/, "")}. Nothing was started.`;
if (tooOld(process.versions.node)) { console.error(sentence(process.versions.node)); process.exit(3); }   // 3: starting it again would not help
