#!/usr/bin/env python3
"""Pactolus indexer — rolling 24h pool stats for Uniswap v3 + v4-style pools on Elysium.

Stdlib only. Run every few minutes; it keeps state in STATE_DIR and writes
pools.json for the site. First run backfills the last 24h (a few minutes).

    python3 indexer.py --out ../site/data

How it stays dependable (details at each function):
  * everything read from tokens and pools is range-checked; one bad token or pool is skipped, never the run
  * prices: USDC = $1, HYPE from Hyperliquid, everything else from trusted pools with real two-sided depth
  * every file is written atomically, and only when the result is plausible; otherwise the last good one stays
  * each run has a time budget; work left over is picked up by the next run
"""
import argparse, copy, fcntl, gzip, hashlib, json, math, os, sys, time, unicodedata, urllib.error, urllib.request
from concurrent.futures import ThreadPoolExecutor

RPC = os.environ.get("PACTOLUS_RPC", "https://rpc.elysium.kinetiq.xyz")
HL_API = "https://api.hyperliquid.xyz/info"
BLOCKS_PER_SEC = 9.5
BUCKET = 34_200                       # ~1h of blocks
WINDOW = int(24 * 3600 * BLOCKS_PER_SEC)   # blocks read at most; how many of them are the last 24 hours is measured: day_start()
CHUNK = 10_000
CHUNK_WIDE = 2_000_000                # block span per query for our own contracts' (rare) events
MAX_POOLS_OUT = 400

V3_FACTORY = "0x1707327f626496a7b5b3872e7e4d2879df7d7a9f"
V3_FACTORY_BLOCK = 0x3e837
UNI_POOL_MANAGER = "0xe2e105d3f7209a9da11f83ccf3e7398a753823f1"
WHYPE = "0xba876237b0f021a6c6d852d6c26e107997cc5e81"
NATIVE = "0x0000000000000000000000000000000000000000"
USDC = "0xb47c4c8f73f009cc0c0d3f92b388d13e293f0b65"
KNTQ = "0xe45a355d9e9cad2ad85f2d03e3ee3102a036acf0"
MONTRA = "0x063f7cc5339f92a5fd7baf3d22233044fda1f327"

# Official tokens, by address: symbols are not unique.
OFFICIAL = {
    NATIVE: "HYPE", WHYPE: "WHYPE", USDC: "USDC", KNTQ: "KNTQ", MONTRA: "MONTRA",
    "0xdcf07e937fc04ac32ca58d5c580753497451e4c0": "PCTLS",
    "0x248888d396a546a69a188f3deb476964e581e9d0": "kHYPE",
    "0x1de6dc5e51967671bbc85244a5ce29aef141b7d9": "HERMES",
    "0xbf9bbdcca34ff3edf640ced2d78cc1b02b2382a9": "EQTR",
    "0x7559191f12413d122493fe43de6d0b4544c6579f": "EQTSLA",
    "0x437c847644ff22cbcf0ea56896aa25504aad93b4": "wSPYx",
}
REFERENCE = (NATIVE, WHYPE, USDC, KNTQ, MONTRA)   # only these may price another token (each one from those before it)

# Pools whose price may be trusted: no hook, a hook reviewed by Pactolus, or a genuine Nest hook (asked on chain).
MONTRA_HOOK = "0x6b1216a40b65c83e9c9e18a562c446697b8cf8ec"
NEST_FACTORY = "0xbd89ad6011c4073223a4c609cc63d98a4f4bc28e"
SEL_HOOK_USABLE = "0x15880d97"        # hookUsable(address hook, bytes32 poolId)
MAX_TRUST_FEE = 50_000                # 5%: above this a wrong price is not worth correcting for anyone
BAND = 0.10                           # real depth is counted within 10% of the price, both sides
MIN_DEPTH_OFFICIAL = 200.0            # USD on the thinner side for a pool to price an official token
MIN_DEPTH = 15.0                      # ... and any other token
MAX_JUMP = 0.30                       # a bigger move between two runs needs a second pool or HOLD_RUNS runs
HOLD_RUNS = 3
PRICE_KEEP = 3600                     # seconds a last known price survives without a usable pool

# Limits on what we accept and how long we work.
MAX_DEC = 36
CALL_GAS = 50_000_000                 # per eth_call of many reads (the node's own cap)
TOKEN_GAS = 5_000_000                 # per eth_call when one token is read alone
MAX_RESPONSE = 96 * 2 ** 20
RUN_BUDGET = 165                      # seconds for a normal run (the timer starts one every ~3 min)
BACKFILL_BUDGET = 840                 # after a long gap (the service is stopped at 900)
MAX_VOL_FLOOR, MAX_TURNOVER = 250_000.0, 1000   # 24h volume shown: at most this, or this many times real depth

T_V3_CREATED = "0x783cca1c0412dd0d695e784568c96da2e9c22ff989357a2e8b1d9b2b4e6b7118"
T_V3_SWAP = "0xc42079f94a6350d7e6235f29174924f928cc2ac818eb64fed8004e115fbcca67"
T_V4_SWAP = "0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f"
T_V4_INIT = "0xdd466e674ea557f56295e2d0218a125ea4b4f0f6f3307b95f85e6110838d6438"

# Known v4-style PoolManagers. Anything else emitting the v4 Swap event is labelled by address.
VENUES = {UNI_POOL_MANAGER: "Uniswap v4"}
Q96 = 2 ** 96


# ---------------------------------------------------------------- rpc
class RpcDown(Exception):
    """The node did not answer properly (outage, rate limit, time budget): says nothing about what we asked for."""


class CallFailed(Exception):
    """The node ran the call and it failed: asking again gives the same answer."""


class LogLimit(Exception):
    """Too many logs in the range: split it."""


_CLOCK = {"start": time.time(), "deadline": float("inf")}


def left():
    return _CLOCK["deadline"] - time.time()


def warn(msg):
    print(str(msg)[:300], file=sys.stderr, flush=True)


def _post(url, body, timeout=45):
    req = urllib.request.Request(url, json.dumps(body).encode(),
                                 {"content-type": "application/json", "user-agent": "pactolus-indexer"})
    with urllib.request.urlopen(req, timeout=max(2, min(timeout, left() + 2))) as r:
        raw = r.read(MAX_RESPONSE + 1)
    if len(raw) > MAX_RESPONSE:
        raise CallFailed("response too large")
    return json.loads(raw)


EXEC_ERRORS = ("revert", "out of gas", "gas required", "invalid opcode", "invalid jump", "stack", "execution",
               "evm timeout", "return data", "max code size")


def _raise_for(err):
    code = err.get("code") if isinstance(err, dict) else None
    msg = str(err.get("message") if isinstance(err, dict) else err).lower()
    if "logs" in msg and "limit" in msg:
        raise LogLimit(msg[:200])
    if code not in (-32017, -32005, 429) and (code == 3 or any(x in msg for x in EXEC_ERRORS)):
        raise CallFailed(msg[:200])
    raise RpcDown(f"{code} {msg[:200]}")


def rpc(method, params, retries=6):
    for i in range(retries):
        if left() <= 0:
            raise RpcDown("time budget used up")
        try:
            d = _post(RPC, {"jsonrpc": "2.0", "id": 1, "method": method, "params": params})
            if not isinstance(d, dict):
                raise RpcDown("unexpected answer")
            if d.get("error"):
                _raise_for(d["error"])
            return d["result"]
        except (CallFailed, LogLimit):
            raise
        except Exception as e:             # network trouble, rate limit, half an answer: worth another try
            wait = min(1.0 * 2 ** i, 15)
            if i == retries - 1 or wait >= left():
                raise RpcDown(f"{method}: {e}") from None
            time.sleep(wait)


def rpc_batch(calls, size=6, rounds=6, partial=False):
    """calls: list of (method, params) -> results in order, None for a call that ran and failed. Raises RpcDown if
    any of them stays unanswered (partial: only if all of them do; the unanswered ones are None too).
    The public Elysium node (Conduit) answers only ~7 calls per burst, so batches stay small and
    rate-limited items are retried with backoff."""
    out = [None] * len(calls)
    todo = list(range(len(calls)))
    for rnd in range(rounds):
        failed = []
        for s in range(0, len(todo), size):
            if left() <= 0:
                raise RpcDown("time budget used up")
            idx = todo[s:s + size]
            body = [{"jsonrpc": "2.0", "id": i, "method": calls[i][0], "params": calls[i][1]} for i in idx]
            try:
                res = _post(RPC, body)
                got = {r["id"]: r for r in res if isinstance(r, dict) and r.get("id") in idx}
            except Exception:
                got = {}
            for i in idx:
                r = got.get(i) or {}
                try:
                    if r.get("error"):
                        _raise_for(r["error"])
                    if r.get("result") is None:
                        raise RpcDown("no result")
                    out[i] = r["result"]
                except CallFailed:
                    pass
                except (RpcDown, LogLimit):
                    failed.append(i)
            time.sleep(0.15)
        if not failed:
            return out
        todo = failed
        time.sleep(max(0, min(1.5 * (rnd + 1), left())))
    if partial and len(todo) < len(calls):
        return out
    raise RpcDown(f"{len(todo)} of {len(calls)} requests unanswered")


MULTICALL3 = "0xca11bde05977b3631167028862be2a173976ca11"


def _enc_aggregate3(calls):
    """aggregate3((address,bool,bytes)[]) calldata, allowFailure=true for every call."""
    n = len(calls)
    head, tails, off = [], [], 32 * n
    for to, data in calls:
        b = bytes.fromhex(data[2:])
        t = (bytes(12) + bytes.fromhex(to[2:]) + (1).to_bytes(32, "big") + (96).to_bytes(32, "big")
             + len(b).to_bytes(32, "big") + b + bytes((32 - len(b) % 32) % 32))
        head.append(off.to_bytes(32, "big"))
        tails.append(t)
        off += len(t)
    body = (32).to_bytes(32, "big") + n.to_bytes(32, "big") + b"".join(head) + b"".join(tails)
    return "0x82ad56cb" + body.hex()


def _dec_aggregate3(hexdata):
    raw = bytes.fromhex(hexdata[2:])
    w = lambda o: int.from_bytes(raw[o:o + 32], "big")
    base = w(0)
    n = w(base)
    start = base + 32
    out = []
    for i in range(n):
        t = start + w(start + 32 * i)
        ok = w(t) != 0
        bo = t + w(t + 32)
        ln = w(bo)
        out.append("0x" + raw[bo + 32: bo + 32 + ln].hex() if ok else None)
    return out


def _aggregate(chunk, gas):
    try:
        res = rpc("eth_call", [{"to": MULTICALL3, "data": _enc_aggregate3(chunk), "gas": hex(gas)}, "latest"], retries=4)
    except RpcDown as e:
        # no answer to this call only, while the node is fine otherwise: the call is the problem
        if any(x in str(e) for x in ("429", "-32005", "-32017", "limit", "budget")):
            raise
        rpc("eth_blockNumber", [], retries=2)
        raise CallFailed(str(e)[:200]) from None
    try:
        got = [r if r and r != "0x" else None for r in _dec_aggregate3(res)]
    except Exception:
        raise RpcDown("unreadable multicall answer") from None
    if len(got) != len(chunk):
        raise RpcDown("incomplete multicall answer")
    return got


def multicall(calls, size=300, gas=CALL_GAS):
    """calls: [(to, data)] -> [hex result or None]. One eth_call per `size` reads (rate-limit friendly).
    Members of a batch share its gas, so a None is only believed once the read also failed with few others
    next to it: failed members are read again in smaller groups. Raises RpcDown (never a wrong
    None) when the node is the problem."""
    out = [None] * len(calls)
    work = [list(range(s, min(s + size, len(calls)))) for s in range(0, len(calls), size)]
    while work:
        idx = work.pop()
        try:
            got = _aggregate([calls[i] for i in idx], gas)
        except CallFailed:
            got = [None] * len(idx)
        bad = []
        for i, r in zip(idx, got):
            if r is None:
                bad.append(i)
            else:
                out[i] = r
        if not bad or len(idx) == 1:
            continue
        if len(bad) < len(idx) and len(bad) > 8:      # some progress: the rest again, together
            work.append(bad)
        else:                                         # few left, or nothing worked: halve
            m = (len(bad) + 1) // 2
            work += [g for g in (bad[:m], bad[m:]) if g]
    return out


def get_logs(flt, a, b):
    """getLogs over [a,b], splitting the range when the node's 10k-log cap is hit."""
    try:
        r = rpc("eth_getLogs", [dict(flt, fromBlock=hex(a), toBlock=hex(b))])
        if not isinstance(r, list):
            raise RpcDown("eth_getLogs: no list")
        return [l for l in r if not l.get("removed")]
    except (LogLimit, CallFailed):         # too many, or too heavy for one answer
        if a == b:                         # one block over the cap: it cannot be split, and must not stop us for good
            warn(f"block {a}: too many logs, skipped")
            return []
        m = (a + b) // 2
        return get_logs(flt, a, m) + get_logs(flt, m + 1, b)


def logs_range(flt, a, b, workers=4, chunk=CHUNK):
    ranges = [(s, min(s + chunk - 1, b)) for s in range(a, b + 1, chunk)]
    with ThreadPoolExecutor(workers) as ex:
        parts = list(ex.map(lambda r: get_logs(flt, *r), ranges))
    return [l for p in parts for l in p]


# ---------------------------------------------------------------- abi helpers
def word(data, i):
    return data[2 + 64 * i: 2 + 64 * (i + 1)]


def u(h):
    return int(h, 16)


def s(h, bits=256):
    v = int(h, 16)
    return v - (1 << 256) if v >= 1 << 255 else v


def addr(h):
    return "0x" + h[-40:].lower()


def call(to, data):
    return ("eth_call", [{"to": to, "data": data}, "latest"])


def clean_text(t, n):
    """Token text as shown on the site: one line, no control / direction / invisible characters or markup, at
    most n characters."""
    out, marks = [], 0
    for ch in unicodedata.normalize("NFC", t[:4 * n + 64]):
        cat = unicodedata.category(ch)
        if cat in ("Cc", "Zl", "Zp", "Zs"):
            ch = " "
        elif cat in ("Cf", "Cs", "Co") or ch in "<>\"`\\":
            continue
        marks = marks + 1 if cat in ("Mn", "Me") else 0
        if marks <= 2:
            out.append(ch)
    return " ".join("".join(out).split())[:n].strip()


def decode_string(res, n=48):
    if not res or res == "0x":
        return None
    try:
        raw = bytes.fromhex(res[2:])
        if len(raw) == 32:                       # bytes32 symbol (MKR-style)
            return clean_text(raw.rstrip(b"\0").decode(errors="ignore"), n) or None
        off = int.from_bytes(raw[:32], "big")
        if off + 32 > len(raw):
            return None
        ln = min(int.from_bytes(raw[off:off + 32], "big"), 4096)
        return clean_text(raw[off + 32: off + 32 + ln].decode(errors="ignore"), n) or None
    except Exception:
        return None


def decode_decimals(res):
    """decimals() as an int, or None when it is not a plain number from 0 to MAX_DEC."""
    if not res or len(res) != 66:
        return None
    d = u(res)
    return d if d <= MAX_DEC else None


# ---------------------------------------------------------------- state
EMPTY_STATE = {"tokens": {}, "v3pools": {}, "v4pools": {}, "buckets": {}, "last": None, "v3scan": V3_FACTORY_BLOCK - 1}


def load_state(path):
    """The saved state, or the copy from the run before if the file is damaged, or a fresh one."""
    st = None
    for p in (path, path + ".bak"):
        if not os.path.exists(p):
            continue
        try:
            with open(p) as f:
                st = json.load(f)
            if isinstance(st, dict) and all(isinstance(st.get(k), dict) for k in ("tokens", "v3pools", "v4pools", "buckets")):
                break
            raise ValueError("not a state file")
        except (OSError, ValueError) as e:
            warn(f"state {p} unreadable: {e}")
            st = None
    if st is None:
        return copy.deepcopy(EMPTY_STATE)
    for a, t in list(st["tokens"].items()):       # entries saved before tokens were checked
        try:
            ok = isinstance(t["dec"], int) and 0 <= t["dec"] <= MAX_DEC
            t["sym"], t["name"] = clean_text(t["sym"], 24), clean_text(t.get("name") or "", 48)
        except (KeyError, TypeError):
            ok = False
        if not ok or not t["sym"]:
            del st["tokens"][a]
    return st


def save_state(path, st):
    """Atomic, and the previous state stays next to it as .bak."""
    def keep():
        if os.path.exists(path):
            tmp = path + ".bak.tmp"
            if os.path.exists(tmp):
                os.remove(tmp)
            os.link(path, tmp)
            os.replace(tmp, path + ".bak")
    save_json(path, st, keep)


def save_json(path, obj, before=None):
    """Write next to the target, flush to disk, then swap it in: readers see the old file or the new one, never
    half of one. A number a browser cannot parse (NaN, Infinity) is refused, so the old file stays."""
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(obj, f, separators=(",", ":"), allow_nan=False)
        f.flush()
        os.fsync(f.fileno())
    if before:
        before()
    os.replace(tmp, path)


TOKEN_SELECTORS = ("0x95d89b41", "0x313ce567", "0x06fdde03")     # symbol, decimals, name
RETRY_AFTER = (600, 3600, 6 * 3600, 86400)                        # wait after the 1st, 2nd, ... unusable answer


def _token(res):
    sym, dec = decode_string(res[0], 24), decode_decimals(res[1])
    if sym is None or dec is None:
        return None                      # not a usable token: never guessed
    return {"sym": sym, "dec": dec, "name": decode_string(res[2], 48) or ""}


def ensure_tokens(st, addrs, budget=30):
    """Symbol, decimals and name of tokens we have not seen (`addrs`: most wanted first). Read in groups; what a group did not answer
    is read again one by one with little gas. A token with an unusable answer is asked again later and later (at
    most a day apart); when the node was the problem it is simply asked again next run."""
    now, end = time.time(), time.time() + budget
    bad = st.setdefault("tokwait", {})            # address -> [unusable answers, ask again at]
    if NATIVE in addrs:
        st["tokens"].setdefault(NATIVE, {"sym": "HYPE", "dec": 18, "name": "HYPE"})
    need = [a for a in dict.fromkeys(addrs) if a not in st["tokens"] and bad.get(a, (0, 0))[1] <= now]
    place = {a: -i for i, a in enumerate(need)}
    need = sorted(fair(need, place.get), key=lambda a: (a not in OFFICIAL, bad.get(a, (0, 0))[0]))

    ask = lambda group: [(a, sel) for a in group for sel in TOKEN_SELECTORS]

    def keep(a, res):
        t = _token(res)
        if t:
            st["tokens"][a] = t
            bad.pop(a, None)
        return bool(t)

    n = sum(1 for a in need if a in OFFICIAL)
    try:
        for group in [need[:n]] + [need[i:i + 60] for i in range(n, len(need), 60)]:
            if not group or time.time() > end:
                continue
            try:
                res = _aggregate(ask(group), CALL_GAS)
            except CallFailed:
                res = [None] * (3 * len(group))
            rest = [a for i, a in enumerate(group) if not keep(a, res[3 * i: 3 * i + 3])]
            for i in range(0, len(rest), 6):      # one call per token, so none can spoil another
                if time.time() > end:
                    break
                six = rest[i:i + 6]
                res = rpc_batch([("eth_call", [{"to": MULTICALL3, "data": _enc_aggregate3(ask([a])), "gas": hex(TOKEN_GAS)},
                                               "latest"]) for a in six], rounds=3, partial=True)
                for a, r in zip(six, res):
                    try:
                        good = keep(a, _dec_aggregate3(r)) if r else False
                    except (ValueError, IndexError):
                        good = False
                    if not good:
                        k = bad.get(a, (0, 0))[0] + 1
                        bad[a] = [k, int(now) + RETRY_AFTER[min(k, len(RETRY_AFTER)) - 1]]
    except RpcDown as e:
        warn(f"tokens: {e}; the rest next run")
    if len(bad) > 5000:                           # forget the ones due soonest
        for a in sorted(bad, key=lambda x: bad[x][1])[:len(bad) - 5000]:
            del bad[a]


# ---------------------------------------------------------------- sync
MAX_V3_POOLS = 3000            # v3 pools whose swaps are read (addresses go into the log filter)


def sync_v3_pools(st, tip):
    a = st["v3scan"] + 1
    if a > tip:
        return
    # pool creations are rare: one wide query (get_logs splits it only if the node's cap is hit)
    for l in get_logs({"address": V3_FACTORY, "topics": [T_V3_CREATED]}, a, tip):
        try:
            pool = addr(word(l["data"], 1))
            p = {"t0": addr(l["topics"][1]), "t1": addr(l["topics"][2]),
                 "fee": u(l["topics"][3]), "ts": s(word(l["data"], 0))}
        except (KeyError, IndexError, ValueError):
            continue
        if p["ts"] > 0:
            st["v3pools"][pool] = p
    st["v3scan"] = tip


def bucket_add(st, key, b, in0, in1, f0, f1, last):
    bk = st["buckets"].setdefault(key, {})
    k = str(b // BUCKET)
    v = bk.setdefault(k, [0, 0, 0, 0, 0, None, None, 0.0, 0.0])
    v[0] += in0; v[1] += in1; v[2] += f0; v[3] += f1; v[4] += 1
    if len(v) < 7:                       # buckets from before price ranges were recorded
        v += [None, None]
    t = last[3]                          # tick after this swap: the hour's price range for fee attribution
    v[5] = t if v[5] is None else min(v[5], t)
    v[6] = t if v[6] is None else max(v[6], t)
    if len(v) >= 9 and int(last[2]) > 0:     # what one unit of liquidity earned; an hour begun before this was kept stays without
        v[7] += f0 / int(last[2]); v[8] += f1 / int(last[2])
    cur = st.setdefault("live", {}).get(key)
    if cur is None or last[0] >= cur[0]:
        st["live"][key] = last


def decode_swap(l, v3pools):
    """A swap log -> (key, block, in0, in1, fee0, fee1, last), or None if it is not one of ours or malformed."""
    try:
        d, blk = l["data"], u(l["blockNumber"])
        if len(d) < 2 + 64 * (5 if l["topics"][0] == T_V3_SWAP else 6):
            return None
        a0, a1 = s(word(d, 0)), s(word(d, 1))
        if l["topics"][0] == T_V3_SWAP:
            pool = l["address"].lower()
            if pool not in v3pools:
                return None
            key, fee = "v3:" + pool, v3pools[pool]["fee"]
            in0, in1 = max(a0, 0), max(a1, 0)          # v3: positive = paid into pool
        else:
            key, fee = f"v4:{l['address'].lower()}:{l['topics'][1]}", u(word(d, 5))
            in0, in1 = max(-a0, 0), max(-a1, 0)        # v4: negative = user paid
        sqrtp, liq, tick = u(word(d, 2)), u(word(d, 3)), s(word(d, 4))
    except (KeyError, IndexError, ValueError, TypeError):
        return None
    if max(in0, in1) >= 1 << 128 or sqrtp >= 1 << 160 or liq >= 1 << 128 or abs(tick) > 887272 or fee > 10**6:
        return None
    return key, blk, in0, in1, in0 * fee // 10**6, in1 * fee // 10**6, [blk, str(sqrtp), str(liq), tick, fee]


def ingest(st, a, b):
    """Swaps of blocks a..b into the hourly buckets. Everything is fetched and decoded before anything is added,
    so a failure leaves the state as it was."""
    v3 = st["v3pools"]
    # --- v3 swaps, only from pools created by the Uniswap v3 factory
    pools = list(v3)
    if len(pools) > MAX_V3_POOLS:         # keep the ones that trade, then the newest
        pools = sorted(pools, key=lambda p: "v3:" + p in st["buckets"])[-MAX_V3_POOLS:]
    logs = []
    for i in range(0, len(pools), 1000):
        logs += logs_range({"address": pools[i:i + 1000], "topics": [T_V3_SWAP]}, a, b)
    # --- v4 swaps from the known PoolManagers (launchpad managers emit millions of swaps a day)
    logs += logs_range({"address": list(VENUES), "topics": [T_V4_SWAP]}, a, b, workers=6)
    for x in [decode_swap(l, v3) for l in logs]:
        if x:
            bucket_add(st, *x)


def catch_up(st, start, tip, budget, save):
    """Ingest start..tip in slices, so a long gap makes progress even if it does not fit into one run."""
    end, step, saved = time.time() + budget, 12 * CHUNK, time.time()
    while start <= tip and time.time() < end:
        b = min(start + step - 1, tip)
        ingest(st, start, b)
        st["last"] = b
        start = b + 1
        if start <= tip and time.time() - saved > 30:
            save()
            saved = time.time()


def check_reorg(st, tip):
    """The chain can replace recent blocks. Each run remembers the hash of the last block it counted; if that block
    is no longer on the chain, the hours since the last common block are counted again, and the totals kept per
    wallet are rebuilt from the vaults' own events."""
    def hash_at(n):
        b = rpc("eth_getBlockByNumber", [hex(n), False])
        return b.get("hash") if isinstance(b, dict) else None

    marks = st.setdefault("marks", [])               # [block, hash], oldest first
    good, lost = None, False
    for n, h in reversed(marks[-12:]):
        if n > tip:
            continue
        now = hash_at(n)
        if now is None:
            break                                    # the node does not know: no evidence either way
        if now == h:
            good = n
            break
        lost = True
    if lost:
        good = good if good is not None else tip - WINDOW
        k0 = (good + 1) // BUCKET
        warn(f"chain reorganised after block {good}: counting again from block {k0 * BUCKET}")
        for key in list(st["buckets"]):
            bk = {k: v for k, v in st["buckets"][key].items() if int(k) < k0}
            if bk:
                st["buckets"][key] = bk
            else:
                del st["buckets"][key]
                st.get("live", {}).pop(key, None)
        for v in st.get("live", {}).values():
            v[0] = min(v[0], k0 * BUCKET - 1)
        st["last"] = k0 * BUCKET - 1
        st["v3scan"] = min(st["v3scan"], good)
        if st.get("mint_scan_last"):
            st["mint_scan_last"] = min(st["mint_scan_last"], good)
        # rebuilt from events. vperf is not: it also restarts whenever a vault was emptied, which events alone miss
        for k in ("pos", "pos_last", "holders", "holders_last", "wfees", "wfees_last", "boxes", "boxes_at", "boxes_last"):
            st.pop(k, None)
        st["marks"] = [m for m in marks if m[0] <= good]


def mark_block(st, n):
    b = rpc("eth_getBlockByNumber", [hex(n), False])
    if isinstance(b, dict) and b.get("hash"):
        m = [x for x in st.get("marks", []) if x[0] < n] + [[n, b["hash"]]]
        # the last few runs, and older ones ever further apart
        st["marks"] = [x for i, x in enumerate(m) if i >= len(m) - 6 or x[0] // BUCKET != m[i + 1][0] // BUCKET][-12:]


def fair(items, score):
    """Order for work that may not fit into one run: by turns the next one by `score` (highest first) and the
    next one of a shuffle that changes every run. So the busy ones come early and everyone gets a turn."""
    turn = str(int(time.time()) // 180)
    a = sorted(items, key=score, reverse=True)
    b = sorted(items, key=lambda x: hashlib.sha256((turn + x).encode()).digest())
    return list(dict.fromkeys(x for pair in zip(a, b) for x in pair))


META_IDS = 400                 # pools per lookup


def resolve_v4_meta(st, keys, tip, budget=25):
    """Pair, fee, tick spacing and hook of pools seen for the first time, from their creation event."""
    end = time.time() + budget
    miss = st.setdefault("v4miss", {})              # key -> times looked up without finding its creation
    todo = [k for k in keys if not st["v4pools"].get(k) and miss.get(k, 0) < 5]
    todo = sorted(fair(todo, lambda k: sum(v[4] for v in st["buckets"].get(k, {}).values())), key=lambda k: miss.get(k, 0))
    need = {}
    for k in todo:
        _, pm, pid = k.split(":")
        need.setdefault(pm, []).append(pid)
    for pm, ids in need.items():
        for i in range(0, len(ids), META_IDS):
            batch = ids[i:i + META_IDS]
            if time.time() > end:
                warn(f"pool lookup: {len(ids) - i} left for the next run")
                return
            try:
                logs = get_logs({"address": pm, "topics": [T_V4_INIT, batch]}, 0, tip)
            except RpcDown as e:                    # these pools wait for the next run
                warn(f"pool lookup: {e}")
                return
            for l in logs:
                try:
                    d = l["data"]
                    m = {"t0": addr(l["topics"][2]), "t1": addr(l["topics"][3]),
                         "fee": u(word(d, 0)), "ts": s(word(d, 1)), "hooks": addr(word(d, 2))}
                except (KeyError, IndexError, ValueError):
                    continue
                if 0 < m["ts"] <= 32767:
                    st["v4pools"][f"v4:{pm}:{l['topics'][1]}"] = m
            for pid in batch:
                k = f"v4:{pm}:{pid}"
                if st["v4pools"].get(k):
                    miss.pop(k, None)
                else:                               # not found: a few more tries, then not again
                    miss[k] = miss.get(k, 0) + 1
                    st["v4pools"].setdefault(k, None)


def prune(st):
    """Forget what has not been seen for a day, so the state file cannot grow without end."""
    keys = st["buckets"]
    for name in ("v4miss", "rdepth"):
        st[name] = {k: v for k, v in st.get(name, {}).items() if k in keys}
    if len(st["v4pools"]) > 20_000:                 # looked up again if they ever trade
        st["v4pools"] = {k: v for k, v in st["v4pools"].items() if k in keys}
    if len(st["tokens"]) > 20_000:
        used = {t for k in keys for m in [st["v3pools"].get(k[3:]) if k.startswith("v3:") else st["v4pools"].get(k)]
                if m for t in (m["t0"], m["t1"])}
        st["tokens"] = {a: t for a, t in st["tokens"].items() if a in used or a in OFFICIAL}
    st["px"] = {a: v for a, v in st.get("px", {}).items() if time.time() - v[2] < 2 * PRICE_KEEP}


# ---------------------------------------------------------------- pricing / maths
def human_price(sqrtp, d0, d1):
    """token1 per token0 in human units."""
    return (sqrtp / Q96) ** 2 * 10 ** (d0 - d1)


def amounts_in_range(L, sqrtp, pa, pb):
    """raw token amounts held by liquidity L between sqrt prices pa<pb at current sqrtp (all Q96-free floats)."""
    sp = min(max(sqrtp, pa), pb)
    a0 = L * (pb - sp) / (sp * pb) if sp < pb else 0.0
    a1 = L * (sp - pa) if sp > pa else 0.0
    return a0, a1


# --- what is really in a pool: read from the chain now, not from its last swap event
STATE_VIEW = "0x27ed73ae0652fdcf71d6793412a7525f32be9dfe"
SEL_SLOT0, SEL_LIQ = "0xc815641c", "0xfa6793d5"            # getSlot0(bytes32), getLiquidity(bytes32)
SEL_BITMAP, SEL_TICKLIQ = "0x1c7ccb4c", "0xcaedab54"       # getTickBitmap(bytes32,int16), getTickLiquidity(bytes32,int24)
V3_SLOT0, V3_LIQ, V3_BITMAP, V3_TICKS = "0x3850c7bd", "0x1a686502", "0x5339c296", "0xf30dba93"
DEPTH_DOWN, DEPTH_UP = 0.5, 1.5   # scan price range: -50% .. +50%
MAX_WORDS = 64
MAX_TICKS = 1500                  # initialised ticks read per pool, nearest the price first
MAX_TICKS_RUN = 40_000            # ... and per run
MAX_READ = 2500                   # pools read per run
MAX_WORDS_RUN = 15_000            # tick bitmap words read per run (1 to 64 per pool)
GROUP = 250                       # pools read together
READ_SIZE = 500                   # reads per call to our own trusted view contracts


def _i(v, bits=256):
    return format(v % (1 << bits), "064x")


def _reader(key):
    """(contract, calldata prefix) builders for a pool's slot0, liquidity, bitmap word and tick."""
    if key.startswith("v3:"):
        a = key[3:]
        return (a, V3_SLOT0), (a, V3_LIQ), (lambda w: (a, V3_BITMAP + _i(w))), (lambda t: (a, V3_TICKS + _i(t)))
    pid = key.split(":")[2][2:]
    sv = STATE_VIEW
    return ((sv, SEL_SLOT0 + pid), (sv, SEL_LIQ + pid), (lambda w: (sv, SEL_BITMAP + pid + _i(w))),
            (lambda t: (sv, SEL_TICKLIQ + pid + _i(t))))


def read_ladders(st, pools, reserve=70):
    """{pool key: {sqrtp, tick, L, lo, hi, net}}: current price, active liquidity and the liquidity change at every
    initialised tick between lo and hi. Pools that cannot be read are left out.
    Read in groups until all are read or only `reserve` seconds of the run are left, so a slow node or a long list
    costs its tail, not the run. First the pools that held real money last time, then the ones never read, pairs
    of official tokens before others, then the rest by turns."""
    known = st.get("rdepth", {})                  # pool -> USD within 10% of the price when last read
    both = lambda p: p["meta"]["t0"] in OFFICIAL and p["meta"]["t1"] in OFFICIAL
    by = {p["key"]: p for p in pools}
    solid = sorted((k for k in by if known.get(k, 0) >= MIN_DEPTH), key=lambda k: -known[k])
    rest = sorted(fair([k for k in by if known.get(k, 0) < MIN_DEPTH], lambda k: by[k]["tot"][4]),
                  key=lambda k: (k in known, not both(by[k])))
    n = max(MAX_READ * 3 // 4, MAX_READ - len(rest))
    order = [by[k] for k in (solid[:n] + rest)[:MAX_READ]]
    out, room = {}, [MAX_WORDS_RUN, MAX_TICKS_RUN]
    for i in range(0, len(order), GROUP):
        if i and left() < reserve:
            warn(f"pools: time for {i} of {len(order)} this run")
            break
        try:
            out.update(_read_group(order[i:i + GROUP], room))
        except RpcDown as e:
            if not i:
                raise
            warn(f"pools: {i} of {len(order)} read: {e}")
            break
    return out


def _read_group(order, room):
    """read_ladders() for one group. room: [bitmap words, ticks] this run may still read."""
    rd = {p["key"]: _reader(p["key"]) for p in order}
    now = multicall([c for p in order for c in rd[p["key"]][:2]], READ_SIZE)
    plans = []
    for i, p in enumerate(order):
        s0, lq = now[2 * i], now[2 * i + 1]
        if not s0 or not lq:
            continue
        sqrtp, tick, L = u(word(s0, 0)), s(word(s0, 1)), u(word(lq, 0))
        ts = p["meta"]["ts"]
        if not 0 < sqrtp < 1 << 160 or abs(tick) > 887272 or not 0 < ts <= 32767:
            continue
        lo = tick + int(math.log(DEPTH_DOWN) / math.log(1.0001))
        hi = tick + int(math.log(DEPTH_UP) / math.log(1.0001))
        w_lo, w_hi = (lo // ts) >> 8, (hi // ts) >> 8
        if w_hi - w_lo + 1 > MAX_WORDS:                    # very fine tick spacing: narrow the window
            mid = (tick // ts) >> 8
            w_lo, w_hi = mid - MAX_WORDS // 2, mid + MAX_WORDS // 2 - 1
            lo, hi = w_lo * 256 * ts, (w_hi + 1) * 256 * ts - 1
        plans.append({"key": p["key"], "sqrtp": sqrtp, "tick": tick, "L": L, "ts": ts, "lo": lo, "hi": hi,
                      "words": list(range(w_lo, w_hi + 1)) if L > 0 else [], "net": {}})
    busy, skip = [], set()
    for pl in plans:                      # in the order above, as far as one run goes
        if len(pl["words"]) > room[0]:
            skip.add(pl["key"])
        elif pl["words"]:
            room[0] -= len(pl["words"])
            busy.append(pl)
    plans = [pl for pl in plans if pl["key"] not in skip]

    res = multicall([rd[pl["key"]][2](w) for pl in busy for w in pl["words"]], READ_SIZE)
    k, reads, failed = 0, [], set()
    for pl in busy:
        ticks = []
        for w in pl["words"]:
            r = res[k]; k += 1
            if r is None:
                failed.add(pl["key"])
                continue
            bm = u(word(r, 0))
            while bm:
                bit = (bm & -bm).bit_length() - 1
                bm &= bm - 1
                t = (w * 256 + bit) * pl["ts"]
                if pl["lo"] <= t <= pl["hi"]:
                    ticks.append(t)
        if len(ticks) > MAX_TICKS:                         # crowded pool: keep the part around the price
            ticks = sorted(ticks, key=lambda t: abs(t - pl["tick"]))[:MAX_TICKS]
            far = abs(ticks[-1] - pl["tick"])
            pl["lo"], pl["hi"] = max(pl["lo"], pl["tick"] - far), min(pl["hi"], pl["tick"] + far)
        if len(ticks) > room[1]:
            failed.add(pl["key"])
        if pl["key"] not in failed:
            room[1] -= len(ticks)
            reads += [(pl, t) for t in ticks]
    res = multicall([rd[pl["key"]][3](t) for pl, t in reads], READ_SIZE)
    for (pl, t), r in zip(reads, res):
        if r is None:
            failed.add(pl["key"])                          # one tick missing would bend the whole curve
        else:
            pl["net"][t] = s(word(r, 1))
    return {pl["key"]: pl for pl in plans if pl["key"] not in failed}


def segments(lad):
    """[tickStart, L] steps from lad.lo to lad.hi, rebuilt from the current tick outward."""
    net, cur = lad["net"], lad["tick"]
    # walk up from the current tick: crossing t upward adds net[t]
    up, L = [], lad["L"]
    for t in sorted(x for x in net if x > cur):
        L += net[t]
        up.append([t, max(L, 0)])
    # walk down: below an initialised tick t <= cur the liquidity is L - net[t]
    down, L = [], lad["L"]
    below = sorted((x for x in net if x <= cur), reverse=True)
    for i, t in enumerate(below):
        L -= net[t]
        down.append([below[i + 1] if i + 1 < len(below) else lad["lo"], max(L, 0)])
    start = below[0] if below else lad["lo"]
    segs = list(reversed(down)) + [[start, lad["L"]]] + up
    return [sg for j, sg in enumerate(segs) if j == 0 or sg[1] != segs[j - 1][1] or sg[0] != segs[j - 1][0]]


def side_amounts(lad, frac):
    """Raw amounts really on offer within `frac` of the price: (token0 above it, token1 below it)."""
    sp = lad["sqrtp"] / Q96
    top, bottom = sp * math.sqrt(1 + frac), sp * math.sqrt(1 - frac)
    segs = lad.get("segs") or lad.setdefault("segs", segments(lad))
    a0 = a1 = 0.0
    for i, (t, L) in enumerate(segs):
        end = segs[i + 1][0] if i + 1 < len(segs) else lad["hi"]
        if not L or end <= t:
            continue
        pa, pb = max(1.0001 ** (t / 2), bottom), min(1.0001 ** (end / 2), top)
        if pa < pb:
            x0, _ = amounts_in_range(L, sp, max(pa, sp), max(pb, sp)) if pb > sp else (0.0, 0.0)
            _, x1 = amounts_in_range(L, sp, min(pa, sp), min(pb, sp)) if pa < sp else (0.0, 0.0)
            a0 += x0; a1 += x1
    return a0, a1


def trusted_pools(pools, lads):
    """Keys of the pools whose price may be used for others: hookless (every v3 pool too), Montra's reviewed hook, or
    a hook Pactolus' Nest factory recognises as genuine and unchanged; and with a fee low enough that a wrong
    price would be traded away."""
    ok, ask = set(), []
    for p in pools:
        lad = lads.get(p["key"])
        if not lad:
            continue
        if "ok" in lad:                              # already answered this run
            ok |= {p["key"]} if lad["ok"] else set()
            continue
        lad["ok"] = False
        m, h = p["meta"], p["meta"].get("hooks") or NATIVE
        fee = m["fee"] if m["fee"] <= 10**6 else max(p["live"][4], 0)      # 0x800000: a dynamic fee, use the last one
        if fee > MAX_TRUST_FEE:
            continue
        if h in (NATIVE, MONTRA_HOOK):
            ok.add(p["key"])
        else:
            ask.append(p)
    res = multicall([(NEST_FACTORY, SEL_HOOK_USABLE + p["meta"]["hooks"][2:].rjust(64, "0") + p["id"][2:]) for p in ask])
    ok |= {p["key"] for p, r in zip(ask, res) if r and u(word(r, 0)) == 1}
    for k in ok:
        lads[k]["ok"] = True
    return ok


def quotes(token, pools, lads, price, hype_usd):
    """What each pool says `token` is worth: [(price in HYPE, USD on the thinner side, USD offered for it, pool)].
    Only pools against a token in `price` count. Both sides must hold real money near the price: what is offered
    for the token, and the token itself. Anyone may take either, so a wrong price costs whoever set it."""
    out = []
    for p in pools:
        m, lad = p["meta"], lads.get(p["key"])
        a, b = m["t0"], m["t1"]
        if not lad or lad["L"] <= 0 or a == b:
            continue
        other = b if a == token else a
        if other not in price or other == token:
            continue
        px = human_price(lad["sqrtp"], p["t0"]["dec"], p["t1"]["dec"])        # t1 per t0
        if not 0 < px < float("inf"):
            continue
        r0, r1 = side_amounts(lad, BAND)
        r0, r1 = r0 / 10 ** p["t0"]["dec"], r1 / 10 ** p["t1"]["dec"]
        value = price[b] * px if a == token else price[a] / px
        if not 1e-30 < value < 1e12:
            continue
        bid, ask = (r1 * price[b], r0 * value) if a == token else (r0 * price[a], r1 * value)
        out.append((value, min(bid, ask) * hype_usd, bid * hype_usd, p))
    return out


def middle(qs):
    """The price in the middle of all depth (weighted median): one pool alone only sets it with more real money
    in it than all others together."""
    qs = sorted(qs, key=lambda q: q[0])
    half, run = sum(q[1] for q in qs) / 2, 0.0
    for q in qs:
        run += q[1]
        if run >= half:
            return q[0]
    return qs[-1][0]


def settle(st, token, fresh, qs, hype_usd, now, tip, bases):
    """The price to use: `fresh`, unless it jumped since the last run and nothing confirms it yet. A jump is taken at
    once when a second pool that is not brand new agrees, otherwise after HOLD_RUNS runs in a row. A move that is
    only the reference token's own (same price in USD, HYPE, KNTQ or MONTRA as before) is not a jump. So a crash
    always gets through."""
    px = st.setdefault("px", {})
    old = px.get(token)                                # [USD, HYPE, time, runs held, direction, KNTQ, MONTRA]
    usd = fresh * hype_usd
    rel = [fresh / bases[r] if r in bases and r != token else None for r in (KNTQ, MONTRA)]
    if old and now - old[2] < PRICE_KEEP:
        near = lambda x, y: 1 / (1 + MAX_JUMP) <= x / y <= 1 + MAX_JUMP
        if not any(x and y and near(x, y) for x, y in zip([usd, fresh] + rel, old[:2] + old[5:])):
            hour = tip // BUCKET
            voices = [q for q in qs if abs(q[0] / fresh - 1) < 0.10 and q[1] >= 0.1 * sum(x[1] for x in qs)
                      and min(map(int, st["buckets"].get(q[3]["key"], {hour: 0}))) < hour - 1]
            up = 1 if usd > old[0] else -1
            held = old[3] + 1 if old[4] == up else 1
            if len(voices) < 2 and held < HOLD_RUNS:
                warn(f"price of {OFFICIAL.get(token, token)}: {old[0]:.6g} -> {usd:.6g} waits for confirmation ({held})")
                px[token] = old[:3] + [held, up] + old[5:]
                return old[0] / hype_usd
    px[token] = [usd, fresh, int(now), 0, 0] + rel
    return fresh


def find_prices(st, pools, lads, hype_usd, tip, now=None):
    """(price, backing, guess), prices in HYPE.
    price: tokens with a trustworthy price. HYPE and USDC are fixed (USDC = $1). The other reference tokens are
      priced against those, then every other token against the reference tokens, from trusted pools only. A token
      priced this way never prices another one unless it is a reference token itself.
    backing: per such token, the USD its trusted pools hold against it (what a holder could get at the very most).
    guess: tokens without a trustworthy pool, from their deepest pool against a priced token. Good enough to show
      that pool's own row; never used for TVL, for vaults or for another token."""
    now = now or time.time()
    price = {NATIVE: 1.0, WHYPE: 1.0, USDC: 1.0 / hype_usd}
    ok = trusted_pools(pools, lads)
    by = {}
    for p in pools:
        for t in {p["meta"]["t0"], p["meta"]["t1"]}:
            by.setdefault(t, []).append(p)
    backing, bases, guess = {}, dict(price), {}
    for t in list(REFERENCE) + [t for t in by if t not in REFERENCE]:
        if t in price:
            continue
        qs = quotes(t, [p for p in by.get(t, []) if p["key"] in ok], lads, bases, hype_usd)
        qs = [q for q in qs if q[1] >= (MIN_DEPTH_OFFICIAL if t in OFFICIAL else MIN_DEPTH)]
        if qs:
            price[t] = settle(st, t, middle(qs), qs, hype_usd, now, tip, bases)
            backing[t] = 0.0
            for q in qs:
                p, r = q[3], side_amounts(lads[q[3]["key"]], 0.5)
                o, a, d = (p["meta"]["t1"], r[1], p["t1"]["dec"]) if p["meta"]["t0"] == t else (p["meta"]["t0"], r[0], p["t0"]["dec"])
                backing[t] += a / 10 ** d * bases[o] * hype_usd
        else:
            old = st.get("px", {}).get(t)
            if old and now - old[2] < PRICE_KEEP:       # its pool is gone for the moment: keep the last price a while
                price[t], backing[t] = old[0] / hype_usd, 0.0
        if t in REFERENCE and t in price:
            bases[t] = price[t]
    for t in by:
        if t not in price:
            qs = quotes(t, by[t], lads, price, hype_usd)
            best = max(qs, key=lambda q: (q[1], q[2]), default=None)
            if best:
                guess[t] = best[0]
    return price, backing, guess


_PRICES = {}    # trusted prices of the last build: address -> (decimals, HYPE per token, USD backing it or None)


def day_start(st, tip, ts):
    """The block of 24 hours before `ts`, the time of block `tip`. The chain's speed changes, so it is asked for each run; without
    an answer the last measured length counts on."""
    b = max(1, tip - (st.get("day") or WINDOW))
    try:
        for _ in range(4):
            t = u(rpc("eth_getBlockByNumber", [hex(b), False])["timestamp"])
            if abs(ts - 86400 - t) < 120 or t >= ts or b >= tip:
                break
            b = max(1, tip - int((tip - b) * 86400 / (ts - t)))
        if t < ts and tip - b <= WINDOW:
            st["day"] = tip - b
    except (RpcDown, TypeError, KeyError, ValueError) as e:
        warn(f"length of a day: {e}")
    return tip - (st.get("day") or WINDOW)


def build(st, tip, hype_usd, lads=None):
    """pools.json. `lads`: read_ladders() of these pools (default: read them now)."""
    lo_bucket = round((tip - (st.get("day") or WINDOW)) / BUCKET)       # a bucket that is mostly older than a day is out
    for key in list(st["buckets"]):                 # drop old buckets
        bk = {k: v for k, v in st["buckets"][key].items() if int(k) >= lo_bucket}
        if bk:
            st["buckets"][key] = bk
        else:
            del st["buckets"][key]
            st.get("live", {}).pop(key, None)

    pools = traded_pools(st)
    if lads is None:
        lads = read_ladders(st, pools)
    price, backing, guess = find_prices(st, pools, lads, hype_usd, tip)
    _PRICES.clear()
    for a, x in price.items():
        if a in st["tokens"]:
            _PRICES[a] = (st["tokens"][a]["dec"], x, None if a in OFFICIAL else backing.get(a, 0.0))

    out, rdepth = [], {}
    for p in pools:
        try:
            row, real = pool_row(p, lads.get(p["key"]), price, guess, hype_usd)
        except (ArithmeticError, ValueError, KeyError, TypeError) as e:
            warn(f"pool {p['key']} skipped: {type(e).__name__}")
            continue
        if row:
            if p["key"] not in lads:                # not read this time: rank it by what it held last time
                real = st.get("rdepth", {}).get(p["key"], 0.0)
            out.append((real, row))
        if p["key"] in lads:
            rdepth[p["key"]] = round(real, 2)
    st["rdepth"] = {**st.get("rdepth", {}), **rdepth}

    # Which pools are listed: pairs of official tokens first, then by volume as far as real depth backs it. The
    # list itself stays sorted by volume.
    def weight(x):
        real, r = x
        both = r["t0"]["addr"] in OFFICIAL and r["t1"]["addr"] in OFFICIAL
        return (both and real >= MIN_DEPTH_OFFICIAL, min(r["vol24h"], 50 * real), real, r["vol24h"])
    out.sort(key=weight, reverse=True)
    ranked = out[:MAX_POOLS_OUT]
    out = sorted((r for _, r in ranked), key=lambda r: -r["vol24h"])

    try:
        v3_tvl([p for p in out if p["key"].startswith("v3:")], price, hype_usd)
    except RpcDown as e:                            # an extra: the rows are fine without it
        warn(f"v3 balances: {e}")

    # Tokens with a trustworthy price, official ones first, then by the real depth of their pools (not by volume)
    depth_of = {}
    for real, r in ranked:
        for t in ("t0", "t1"):
            depth_of[r[t]["addr"]] = depth_of.get(r[t]["addr"], 0) + real
    official = list(OFFICIAL)
    order = sorted((a for a in depth_of if a in price and a in st["tokens"]),
                   key=lambda a: (official.index(a) if a in OFFICIAL else len(official), -depth_of[a]))
    tokens = {a: {"sym": st["tokens"][a]["sym"], "dec": st["tokens"][a]["dec"], "hype": price[a]} for a in order}
    venues = {}
    for p in out:
        v = venues.setdefault(p["venue"], {"vol24h": 0, "fees24h": 0, "pools": 0, "swaps24h": 0})
        v["vol24h"] += p["vol24h"]; v["fees24h"] += p["fees24h"]; v["pools"] += 1; v["swaps24h"] += p["swaps24h"]
    return {"updated": int(time.time()), "block": tip, "hypeUsd": hype_usd,
            "venues": venues, "pools": out, "tokens": tokens}


def traded_pools(st):
    """Every pool with swaps in the window whose pair and tokens are known."""
    pools = []
    for key, bk in st["buckets"].items():
        if key.startswith("v3:"):
            meta = st["v3pools"].get(key[3:])
            venue, pid = "Uniswap v3", key[3:]
        else:
            meta = st["v4pools"].get(key)
            _, pm, pid = key.split(":")
            venue = VENUES.get(pm, "v4-style " + pm[:8] + "…")
        if not meta:
            continue
        live = st.get("live", {}).get(key)
        if not live:
            continue
        t0, t1 = st["tokens"].get(meta["t0"]), st["tokens"].get(meta["t1"])
        if not t0 or not t1:
            continue
        tot = [sum(v[i] for v in bk.values()) for i in range(5)]
        pools.append({"key": key, "venue": venue, "id": pid, "pm": key.split(":")[1] if key.startswith("v4") else None,
                      "meta": meta, "t0": t0, "t1": t1, "tot": tot, "live": live})
    return pools


def pool_row(p, lad, price, guess, hype_usd):
    """(pools.json row or None, USD really within 10% of the price)."""
    m, t0, t1 = p["meta"], p["t0"], p["t1"]
    known0, known1 = m["t0"] in price, m["t1"] in price
    if not known0 and not known1:
        return None, 0.0
    p0, p1 = price.get(m["t0"], guess.get(m["t0"])), price.get(m["t1"], guess.get(m["t1"]))
    sqrtp, L, tick = (lad["sqrtp"], lad["L"], lad["tick"]) if lad else (int(p["live"][1]), int(p["live"][2]), p["live"][3])
    px = human_price(sqrtp, t0["dec"], t1["dec"]) if sqrtp else 0
    # no other pool says what this token is worth: this pool's own price, for this row only
    if p0 is None and px > 0:
        p0 = p1 * px
    if p1 is None and px > 0:
        p1 = p0 / px
    if not p0 or not p1:
        return None, 0.0
    in0, in1, f0, f1, n = p["tot"]

    def value(a0, a1):
        return (a0 / 10 ** t0["dec"] * p0 + a1 / 10 ** t1["dec"] * p1) * hype_usd

    # ±2% depth, and the capital within ±10%: what is there, tick by tick (nothing if the pool could not be read)
    depth2 = value(*side_amounts(lad, 0.02)) if lad and L else 0.0
    band10 = value(*side_amounts(lad, BAND)) if lad and L else 0.0
    cap = max(MAX_VOL_FLOOR, MAX_TURNOVER * band10)
    vol, fees = value(in0, in1), value(f0, f1)
    if vol > cap:                                   # far more than its liquidity could have carried
        vol, fees = cap, fees * cap / vol
    # below ~$10k of in-band liquidity the APR figure is noise (one LP, a few swaps)
    apr10 = fees * 365 / band10 if band10 >= 10_000 else None
    row = {
        "key": p["key"], "venue": p["venue"], "id": p["id"], "pm": p["pm"],
        "t0": {"addr": m["t0"], **t0, "hype": p0}, "t1": {"addr": m["t1"], **t1, "hype": p1},
        "fee": m["fee"], "lastFee": p["live"][4], "tickSpacing": m["ts"], "hooks": m.get("hooks"),
        "sqrtPriceX96": str(sqrtp), "liquidity": str(L), "tick": tick,
        "price": px, "swaps24h": n, "vol24h": vol, "fees24h": fees, "depth2": depth2, "band10": band10,
        "apr10": apr10,
    }
    if not all(math.isfinite(x) for x in (p0, p1, px, vol, fees, depth2, band10)) or max(vol, depth2, band10) > 1e15:
        raise ValueError("out of range")
    return row, band10


def v3_tvl(rows, price, hype_usd):
    """v3 TVL from token balances. A token without a trustworthy price counts at most as much as the other side."""
    calls = [(p[t]["addr"], "0x70a08231" + p["id"][2:].rjust(64, "0")) for p in rows for t in ("t0", "t1")]
    res = multicall(calls)
    for i, p in enumerate(rows):
        b = res[2 * i: 2 * i + 2]
        if not all(x and len(x) == 66 for x in b):
            continue
        v = [u(x) / 10 ** p[t]["dec"] * p[t]["hype"] * hype_usd for x, t in zip(b, ("t0", "t1"))]
        for j, t in enumerate(("t0", "t1")):
            if p[t]["addr"] not in price:
                v[j] = min(v[j], v[1 - j])
        p["tvl"] = sum(v)
        p["apr"] = p["fees24h"] * 365 / p["tvl"] if p["tvl"] > 0 else None


# ---------------------------------------------------------------- liquidity depth (Uniswap v4)
DEPTH_POOLS = 200          # active Uniswap v4 pools (cap)


def build_depth(data, st, lads):
    """Tick-level liquidity for the top Uniswap v4 pools: price, active liquidity, every initialised tick within
    -50%..+50% of price, and the liquidity curve rebuilt from the current tick outward.
    Output segments [tickStart, L]: liquidity L applies from tickStart up to the next segment.
    The pools with the most 24h fees, as far as their real depth backs them."""
    pools = [p for p in data["pools"] if p["venue"] == "Uniswap v4" and p["key"] in lads and int(p["liquidity"]) > 0]
    both = lambda p: p["t0"]["addr"] in OFFICIAL and p["t1"]["addr"] in OFFICIAL and p["band10"] >= MIN_DEPTH_OFFICIAL
    pools.sort(key=lambda p: (not both(p), -min(p["fees24h"], p["band10"])))
    pools = sorted(pools[:DEPTH_POOLS], key=lambda p: -p["fees24h"])
    if not pools:
        return None
    out = []
    for p in pools:
        lad = lads[p["key"]]
        out.append({
            "key": p["key"], "id": p["id"], "fee": p["fee"], "tickSpacing": p["tickSpacing"],
            "hooks": p["hooks"] if p["hooks"] and p["hooks"] != NATIVE else None,
            "t0": {k2: p["t0"][k2] for k2 in ("addr", "sym", "dec", "hype")},
            "t1": {k2: p["t1"][k2] for k2 in ("addr", "sym", "dec", "hype")},
            "vol24h": p["vol24h"], "fees24h": p["fees24h"], "swaps24h": p["swaps24h"],
            "sqrtPriceX96": str(lad["sqrtp"]), "tick": lad["tick"], "liquidity": str(lad["L"]),
            "lo": lad["lo"], "hi": lad["hi"],
            "segments": [[t, str(Lv)] for t, Lv in lad.get("segs") or segments(lad)],
            "hours": _hours(st, p, data["hypeUsd"]),
        })
    return {"updated": int(time.time()), "block": data["block"], "hypeUsd": data["hypeUsd"], "pools": out}


CL_KEEP, CL_LEAST = 25 * 3600, 6 * 3600     # samples kept, and the least they must cover for an estimate


def cl_depth(st, hype_usd, now=None):
    """depth.json's "cl": the v3-style pools our official vaults are in, in the shape of build_depth(). Their trades are not
    indexed, so the fees come from the pool's own counters: what one unit of liquidity earned, after the exchange's part.
    `fees24h` and `hours` are therefore what the last 24 hours paid the liquidity that is active now."""
    now = now or int(time.time())
    vaults = [v for f in CL_FACTORIES for v in st.get("vaults", {}).get(f, [])]
    pools = list(dict.fromkeys(addr(r[2:]) for r in (multicall([(v, CL_CARD["pool"]) for v in vaults]) if vaults else []) if r))
    kept, out = st.setdefault("cl", {}), []
    for gone in set(kept) - set(pools):
        del kept[gone]
    for a in pools:
        r = multicall([(a, x) for x in (V3_SLOT0, SEL_GROWTH0, SEL_GROWTH1, SEL_FEE, "0x0dfe1681", "0xd21220a7", "0xd0c93a7c")])
        if not all(r):
            warn(f"pool {a}: no answer")
            continue
        rec = kept.setdefault(a, {"pts": [], "tried": 0})
        rec["pts"] = [p for p in rec["pts"] if now - CL_KEEP < p[0] < now] + [[now, s(word(r[0], 1)), r[1], r[2]]]
        if now - rec["pts"][0][0] < 23 * 3600 and now - rec["tried"] > 3600:
            rec["tried"] = now
            try:
                rec["pts"] = _cl_past(a, now, rec["pts"][0][0]) + rec["pts"]
            except (RpcDown, CallFailed, TypeError, ValueError, KeyError) as e:
                warn(f"pool {a}: no past: {e}")
        span = now - rec["pts"][0][0]
        t0, t1 = addr(word(r[4], 0)), addr(word(r[5], 0))
        px = {NATIVE: (18, 1.0), WHYPE: (18, 1.0)} | {k: (d, x) for k, (d, x, _) in _PRICES.items()}
        if span < CL_LEAST or t0 not in px or t1 not in px:
            continue
        ts = s(word(r[6], 0))
        lad = _read_group([{"key": "v3:" + a, "meta": {"ts": ts}}], [MAX_WORDS, MAX_TICKS]).get("v3:" + a)
        if not lad or lad["L"] <= 0:
            continue
        side = lambda t: {"addr": t, "sym": OFFICIAL.get(t) or st["tokens"].get(t, {}).get("sym", t[:6]), "dec": px[t][0], "hype": px[t][1]}
        usd = [lad["L"] / 2 ** 128 * px[t][1] * hype_usd / 10 ** px[t][0] * max(1, 86400 / span) for t in (t0, t1)]
        hours = {}
        for (_, k0, x0, y0), (t, k1, x1, y1) in zip(rec["pts"], rec["pts"][1:]):
            h = hours.setdefault(t // 3600, [k1, k1, 0.0])
            h[0], h[1] = min(h[0], k0, k1), max(h[1], k0, k1)
            h[2] += (u(x1[2:]) - u(x0[2:])) % 2 ** 256 * usd[0] + (u(y1[2:]) - u(y0[2:])) % 2 ** 256 * usd[1]
        out.append({"id": a, "fee": u(word(r[3], 0)), "tickSpacing": ts, "t0": side(t0), "t1": side(t1),
                    "fees24h": round(sum(h[2] for h in hours.values()), 2),
                    "sqrtPriceX96": str(lad["sqrtp"]), "tick": lad["tick"], "liquidity": str(lad["L"]), "lo": lad["lo"], "hi": lad["hi"],
                    "segments": [[t, str(Lv)] for t, Lv in segments(lad)],
                    "hours": [[k, lo, hi, round(f, 2)] for k, (lo, hi, f) in sorted(hours.items())]})
    return out


def _cl_past(a, now, before):
    """Hourly samples of a pool from the last day's blocks, for a pool that is new to us. Needs a node that keeps old state."""
    tip = u(rpc("eth_blockNumber", []))
    far = max(1, tip - 200_000)
    t1, t0 = (u(rpc("eth_getBlockByNumber", [hex(b), False])["timestamp"]) for b in (tip, far))
    rate, at = (tip - far) / max(1, t1 - t0), [t for t in range(now - 86400, before - 1800, 3600)]
    data = _enc_aggregate3([(a, V3_SLOT0), (a, SEL_GROWTH0), (a, SEL_GROWTH1)])
    res = rpc_batch([("eth_call", [{"to": MULTICALL3, "data": data}, hex(max(1, int(tip - (t1 - t) * rate)))]) for t in at], size=3)
    pts = []
    for t, r in zip(at, res):
        x = _dec_aggregate3(r) if r else [None]
        if all(x) and len(x[0]) > 66:
            pts.append([t, s(word(x[0], 1)), x[1], x[2]])
    return pts


def _hours(st, p, hype_usd):
    """Per ~1h bucket over the last 24h: [bucket, minTick, maxTick, feesUsd, liquidity]. Lets the site count only the fees
    earned while price was inside a chosen range (min/max are None for buckets indexed before ticks were kept), and share
    them with the liquidity that was there then: the fee-weighted (harmonic) mean over the hour's swaps, None if not known."""
    bk = (st or {}).get("buckets", {}).get(p["key"], {})
    u0 = p["t0"]["hype"] * hype_usd / 10 ** p["t0"]["dec"]
    u1 = p["t1"]["hype"] * hype_usd / 10 ** p["t1"]["dec"]
    out = []
    for k in sorted(bk, key=int):
        v = bk[k]
        lo, hi = (v[5], v[6]) if len(v) >= 7 else (None, None)
        fees, per = v[2] * u0 + v[3] * u1, (v[7] * u0 + v[8] * u1) if len(v) >= 9 else 0
        out.append([int(k), lo, hi, round(fees, 2), int(fees / per) if per > 0 else None])
    return out


# ---------------------------------------------------------------- Pactolus TVL (vaults + tagged direct positions)
MAX_VAULTS = 500            # per factory, oldest first
MAX_CARDS = 40              # official V9 vaults with their full state in stats.json
FACTORIES = ["0xaadf283a5d360e2e752bbfe3edaa6d25cae76a54",   # V7 (hookless pools)
             "0xd3d4ca4bc6ec2c1220b1c0d7d594f309ac7ad27b",   # V8 (reviewed hooks: Montra)
             "0x58e818697231845c458cf3fb69542d7808378aa2",   # first community factory (no vaults)
             "0xf7581ddc5eb9a122585fd0f5c6ca1f3fe647c40b",   # community (permissionless, Montra pools; fees to router V2)
             "0x7f055ce3c20ca04e3c1f2b6bb91b5937e888bfda"]   # Nest (V8 vaults on Nest pools)
# V9 factories: {"0x… (lower case)": block it was deployed in}. Anyone can open a vault there, so only the ones its owner
# made official are followed. They come from its OfficialSet events, never from the list of all vaults, which can get endless.
V9_FACTORIES = {"0x37cc8642cd80d6a35b98a985a4d98600cb3058bc": 30013257,
                "0x6e77ba3468718e71609aa8385a7deeeb770a0011": 30036034,    # Ramses: vaults on v3-style pools, see CL_FACTORIES
                "0xbd89ad6011c4073223a4c609cc63d98a4f4bc28e": 30655041}   # Nest: v4 pools with a hook of Nest's own
CL_FACTORIES = {"0x6e77ba3468718e71609aa8385a7deeeb770a0011"}             # vaults that read their pool with pool() and params()
T_OFFICIAL = "0x602f2bd3d4accc0599d0fac860f8ebbd5f3e244cb5f93ead955b22dec0ce8b3e"      # OfficialSet(vault indexed, on)
SEL_OFFICIAL = "0x0b676d88"                 # official(address)
# What the site needs to draw a V9 vault before it has asked the chain itself: name in the site's code -> function.
# The answers go into stats.json as they are ("card"); the site decodes them like its own reads and replaces them at once.
V9_CARD = {
    "currency0": "0x79f1232b", "currency1": "0x10d737b8", "fee": "0xddca3f43", "tickSpacing": "0xd0c93a7c", "hooks": "0xcd7033c4",
    "lower": "0xb951486d", "upper": "0x4bdf4a6d", "getTotalAmounts": "0xc4a7761e", "totalSupply": "0x18160ddd", "sqrtPrice": "0xb83d2683",
    "maxTotalSupply": "0x2ab4d052", "paused": "0x5c975abb", "name": "0x06fdde03", "symbol": "0x95d89b41", "performanceFeeBps": "0xb9d4e879",
    "refUpdatedAt": "0x3b0b3260", "maxRefAge": "0x777a8e5b", "limitLower": "0x51e87af7", "limitUpper": "0x0f35bcac",
    "limitLiquidity": "0xde961d93", "creator": "0x02d05d3f", "pricer": "0xa6138ed9", "module": "0xb86d5298",
    "oracle": "0x7dc0d1d0", "ref": "0x29bbfb30", "anchor": "0xf13a5921", "recentLow": "0x57773324", "recentHigh": "0x04d5d0a2",
    "used": "0x98f3da8c", "usedAt": "0x7640fa32", "maxDev": "0x3ee7a701", "feeTo": "0x46904840",
}
# The same for a vault on a v3-style pool: it has no fee(), hooks(), maxRefAge() and maxDevBps() of its own.
CL_CARD = {k: x for k, x in V9_CARD.items() if k not in ("fee", "hooks", "creator", "pricer", "maxRefAge", "maxDev")} | {"pool": "0x16f0115b", "params": "0xcff0ab96"}
SEL_FEE, SEL_GROWTH0, SEL_GROWTH1 = "0xddca3f43", "0xf3058399", "0x46141319"      # v3-style pool: fee(), feeGrowthGlobal0X128/1X128()
SEL_PASSES, SEL_MARKS, SEL_NOW = "0x4bd65495", "0x1b1a1e24", "0x0f28c97d"     # price check: passes(vault, price), marks(vault); Multicall3: block time
POSM = "0x1d1c51b9d07fd27d36412a2b66cc23d19eb3e518"
PACTOLUS_TAG = "706163746f6c7573"          # "pactolus" in the hookData of mints made from the site
T_TRANSFER = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"
T_V_DEPOSIT = "0x4e2ca0515ed1aef1395f66b5303bb5d6f1bf9d61a353fa53f73f8ac9973fa9f6"     # Deposit(sender,to,shares,a0,a1)
T_V_FEES = "0xd26e4be0d81e07d25b9e783e24adfe4f3ffc3dfdbf7e7992b248c09628e7609d"        # FeesEarned(f0,f1,perf0,perf1)
VAULTS_FROM_BLOCK = 21506400                # v4 factory deployment
MIN_SHARES = 1000                           # burned on a vault's first deposit
ZERO_TOPIC = "0x" + "0" * 64


def _amounts(L, sp, lo, hi):
    """raw token amounts held by liquidity L in [lo, hi] ticks at sqrt price sp (float, raw units)."""
    sa, sb = 1.0001 ** (lo / 2), 1.0001 ** (hi / 2)
    if sp <= sa:
        return L * (sb - sa) / (sa * sb), 0.0
    if sp >= sb:
        return 0.0, L * (sb - sa)
    return L * (sb - sp) / (sp * sb), L * (sp - sa)


MAX_MINTS = 600             # new position NFTs checked per run
MAX_IDS = 5000              # positions kept


def scan_pactolus_mints(st, tip):
    """Find position NFTs minted from the site (tagged hookData) since the last run."""
    ids = set(st.setdefault("pactolus_ids", []))
    start = st.get("mint_scan_last") or tip - 3000
    if start >= tip:
        return
    logs = logs_range({"address": POSM, "topics": [T_TRANSFER, ZERO_TOPIC]}, start + 1, tip, chunk=100_000)
    by_tx = {}
    for l in logs:
        by_tx.setdefault((u(l["blockNumber"]), l["transactionHash"]), []).append(int(l["topics"][3], 16))
    todo, done = sorted(by_tx), tip
    if len(todo) > MAX_MINTS:              # the rest next run: stop before the first block not fully checked
        done = todo[MAX_MINTS][0] - 1
        fit = [k for k in todo if k[0] <= done]
        if not fit:                        # a single crowded block: check what fits and move on
            done, fit = todo[0][0], todo[:MAX_MINTS]
        todo = fit
    txs = rpc_batch([("eth_getTransactionByHash", [h]) for _, h in todo]) if todo else []
    for k, tx in zip(todo, txs):
        if tx and PACTOLUS_TAG in (tx.get("input") or ""):
            ids.update(by_tx[k])
    ids = sorted(ids)
    if len(ids) > MAX_IDS:
        empty = st.get("pactolus_empty", {})
        ids = sorted(sorted(ids, key=lambda i: str(i) in empty)[:MAX_IDS])
        warn("too many tagged positions: list capped")
    st["pactolus_ids"] = ids
    st["mint_scan_last"] = done


def together(st, keys, fn, *a):
    """Run a scan that updates several state entries: all of its changes, or none if it fails half way."""
    was = {k: copy.deepcopy(st[k]) for k in keys if k in st}
    try:
        return fn(st, *a)
    except BaseException:
        for k in keys:
            st.pop(k, None)
        st.update(was)
        raise


def read_vaults(st):
    """(all vaults, True if every factory answered). A factory that does not answer keeps its known vaults."""
    known = st.setdefault("vaults", {})
    res, ok, out = multicall([(f, "0x063effeb") for f in FACTORIES]), True, []
    for f, r in zip(FACTORIES, res):
        try:
            n = u(word(r, 1))
            if len(r) < 2 + 64 * (2 + n):
                raise ValueError("short answer")
            if n > MAX_VAULTS:
                warn(f"factory {f}: {n} vaults, the first {MAX_VAULTS} are followed")
            known[f] = [addr(word(r, 2 + i)) for i in range(min(n, MAX_VAULTS))]
        except (TypeError, ValueError):
            ok = False
            warn(f"factory {f}: no vault list this run")
        out += known.get(f, [])
    for f, born in V9_FACTORIES.items():
        try:
            out += official_vaults(st, f, born)
        except (RpcDown, TypeError, ValueError) as e:
            ok = False
            warn(f"factory {f}: no official vaults read this run: {e}")
            out += known.get(f, [])
    return out, ok


def official_vaults(st, f, born):
    """The vaults a V9 factory calls official right now. Events say which were ever named, official() has the last word."""
    seen = st.setdefault("v9named", {}).setdefault(f, {"last": born - 1, "vaults": []})
    tip = u(rpc("eth_blockNumber", []))
    a = max(born, seen["last"] - 200)                         # the last blocks again: they can be replaced
    logs = logs_range({"address": f, "topics": [T_OFFICIAL]}, a, tip, chunk=CHUNK_WIDE) if a <= tip else []
    named = list(dict.fromkeys(seen["vaults"] + [addr(l["topics"][1][2:]) for l in logs]))
    res = multicall([(f, SEL_OFFICIAL + v[2:].rjust(64, "0")) for v in named])
    if any(r is None for r in res):
        raise ValueError("incomplete answer")
    seen.update({"last": tip, "vaults": named})
    st["vaults"][f] = [v for v, r in zip(named, res) if u(r)]
    return st["vaults"][f]


def v9_cards(st):
    """{vault: raw answers} for the official V9 vaults. Only complete ones: a vault without a card is drawn once the site has read it."""
    kinds = {v: CL_CARD if f in CL_FACTORIES else V9_CARD for f in V9_FACTORIES for v in st.get("vaults", {}).get(f, [])}
    ours = [(v, k, kinds[v][k]) for v in list(kinds)[:MAX_CARDS] for k in kinds[v]]
    if not ours:
        return {}
    r, out = multicall([(MULTICALL3, SEL_NOW)] + [(v, sel) for v, _, sel in ours]), {}
    for (v, k, _), x in zip(ours, r[1:]):
        out.setdefault(v, {})[k] = x
    out = {v: c for v, c in out.items() if r[0] and all(x and len(x) <= 2 + 64 * 12 for x in c.values())}
    cl = [v for v in out if "params" in out[v]]
    for v, fee in zip(cl, multicall([(addr(out[v]["pool"][2:]), SEL_FEE) for v in cl]) if cl else []):
        p = out[v].pop("params")
        out[v].update({"fee": fee, "maxRefAge": "0x" + word(p, 0), "maxDev": "0x" + word(p, 1)})
        if not fee:
            del out[v]
    say = multicall([q for v, c in out.items() for q in ((addr(c["oracle"][2:]), SEL_PASSES + v[2:].rjust(64, "0") + c["sqrtPrice"][2:66]),
                                                         (addr(c["oracle"][2:]), SEL_MARKS + v[2:].rjust(64, "0")))])
    for i, c in enumerate(out.values()):
        c.update({"now": r[0], "passes": say[2 * i], "mark": say[2 * i + 1]})
    return out


def scan_vault_events(st, vaults, tip):
    """Per vault, from its own events: the token mix of the first deposit (the 'just hold' baseline) and the
    swap fees it has earned (gross and the performance-fee part). Incremental: only new blocks each run."""
    vp = st.setdefault("vperf", {})
    start = st.get("vperf_last") or VAULTS_FROM_BLOCK - 1
    if not vaults or start >= tip:
        return
    logs = logs_range({"address": vaults, "topics": [[T_V_DEPOSIT, T_V_FEES]]}, start + 1, tip, chunk=CHUNK_WIDE)
    for l in sorted(logs, key=lambda x: (int(x["blockNumber"], 16), int(x["logIndex"], 16))):
        v = l["address"].lower()
        e = vp.setdefault(v, {"fees0": 0, "fees1": 0, "perf0": 0, "perf1": 0})
        d = l["data"]
        if l["topics"][0] == T_V_DEPOSIT:
            shares = u(word(d, 0))
            if "first" not in e and shares > 0:
                blk = rpc("eth_getBlockByNumber", [l["blockNumber"], False])
                e["first"] = {"block": int(l["blockNumber"], 16), "ts": u(blk["timestamp"]),
                              "shares": shares + MIN_SHARES, "a0": u(word(d, 1)), "a1": u(word(d, 2))}
        else:
            for i, k in enumerate(("fees0", "fees1", "perf0", "perf1")):
                e[k] += u(word(d, i))
    st["vperf_last"] = tip


def vault_perf(e, tot0, tot1, supply, usd, a0, a1, pend=(0, 0), perf_bps=0):
    """Since launch, per share: the vault's value now vs holding the launch token mix (both at today's prices)."""
    if e and 0 < supply <= MIN_SHARES:
        # everyone withdrew: only the locked starter shares are left. Start over, so the next deposit becomes
        # the new "first" baseline and fees count from there
        e.pop("first", None)
        for k in ("fees0", "fees1", "perf0", "perf1"):
            e[k] = 0
        return None
    f = e.get("first") if e else None
    if not f or supply == 0:
        return None
    vault = (usd(a0, tot0 * f["shares"] / supply) or 0) + (usd(a1, tot1 * f["shares"] / supply) or 0)
    hold = (usd(a0, f["a0"]) or 0) + (usd(a1, f["a1"]) or 0)
    if hold <= 0:
        return None
    # collected fees (events) + fees still waiting in the position, both after the performance fee
    k = 1 - perf_bps / 10_000
    net0 = e["fees0"] - e["perf0"] + pend[0] * k
    net1 = e["fees1"] - e["perf1"] + pend[1] * k
    return {"since": f["ts"], "days": round((time.time() - f["ts"]) / 86400, 2),
            "vsHold": round(vault / hold - 1, 6),
            "feesUsd": round((usd(a0, net0) or 0) + (usd(a1, net1) or 0), 2),
            "perfFeeUsd": round((usd(a0, e["perf0"]) or 0) + (usd(a1, e["perf1"]) or 0), 2),
            "_net": (net0, net1)}   # raw net fee amounts, for track_realised (popped before output)


# ---------------------------------------------------------------- realised fee yield (per vault, from our own samples)
REAL_EVERY = 3 * 3600          # one stored sample per vault every 3h
REAL_KEEP = 61 * 86400         # keep ~2 months of samples
REAL_MIN_TVL = 25.0            # below this average TVL an APR is noise


_HIST = {}     # vault -> [[t, feesUsd, tvl, vsHold]], read from the history files at most once per run


def _seed_from_history(state_dir, vault):
    """First time we track a vault: seed its samples from the hourly history files (tvl, feesUsd, vsHold)."""
    if "read" not in _HIST:
        _HIST["read"] = True
        try:
            hd = os.path.join(state_dir, "history")
            for fn in sorted(f for f in os.listdir(hd) if f.startswith("pools-") and f.endswith(".jsonl.gz"))[-3:]:
                with gzip.open(os.path.join(hd, fn), "rt") as f:
                    for line in f:
                        try:
                            snap = json.loads(line)
                        except ValueError:
                            continue
                        for x in snap.get("vaults") or []:
                            if x.get("feesUsd") is not None and x.get("tvl"):
                                pts = _HIST.setdefault((x.get("vault") or "").lower(), [])
                                if not pts or snap["t"] - pts[-1][0] >= REAL_EVERY:
                                    pts.append([snap["t"], round(x["feesUsd"], 4), round(x["tvl"], 2),
                                                x.get("vsHold")])
        except (OSError, EOFError):
            pass
    pts = list(_HIST.get(vault, []))
    # a fees counter that drops means the vault was emptied and restarted: keep only the run since then
    for k in range(len(pts) - 1, 0, -1):
        if pts[k][1] < pts[k - 1][1] - 0.01:
            return pts[k:]
    return pts


def _window(pts, now, secs):
    """Fees earned and time-weighted average TVL over the last `secs` (or as much of it as we have)."""
    start = now - secs
    i = 0
    while i + 1 < len(pts) and pts[i + 1][0] <= start:
        i += 1
    seg = pts[i:]
    if len(seg) < 2:
        return None
    t0 = seg[0][0]
    span = seg[-1][0] - t0
    if span <= 0:
        return None
    area = sum((b[0] - a[0]) * (a[2] + b[2]) / 2 for a, b in zip(seg, seg[1:]))
    return {"fees": seg[-1][1] - seg[0][1], "avgTvl": area / span, "days": span / 86400}


def _apr(w):
    if not w or w["avgTvl"] < REAL_MIN_TVL:
        return None
    return round(w["fees"] / w["avgTvl"] / w["days"] * 365 * 100, 2)


def track_realised(st, state_dir, v, perf, tvl, usd, a0, a1, now=None):
    """Keep a rolling sample series per vault: [t, cumulative depositor fees USD, TVL USD, vsHold].
    The fee counter only grows by each run's new net fees (valued at that run's prices), so a later price move
    does not rewrite fees already earned. Returns the realised-APR fields for the stats row."""
    now = int(now or time.time())
    vr = st.setdefault("vreal", {})
    e = vr.get(v)
    n0, n1 = perf["_net"]
    if e is None:
        e = vr[v] = {"n0": n0, "n1": n1, "cum": perf["feesUsd"], "s": _seed_from_history(state_dir, v)}
    else:
        d = (usd(a0, n0 - e["n0"]) or 0) + (usd(a1, n1 - e["n1"]) or 0)
        if d < -max(0.5, 0.01 * e["cum"]):   # counter went backwards: the vault restarted, start a new series
            e.update({"n0": n0, "n1": n1, "cum": perf["feesUsd"], "s": []})
        else:
            e.update({"n0": n0, "n1": n1, "cum": round(e["cum"] + d, 6)})
    live = [now, round(e["cum"], 4), round(tvl, 2), perf.get("vsHold")]
    s = e["s"]
    if not s or now - s[-1][0] >= REAL_EVERY:
        s.append(live)
    while s and s[0][0] < now - REAL_KEEP:
        s.pop(0)
    pts = s if s[-1][0] == now else s + [live]
    out = {"realisedDays": round((pts[-1][0] - pts[0][0]) / 86400, 2) if len(pts) > 1 else 0}
    w7, w30 = _window(pts, now, 7 * 86400), _window(pts, now, 30 * 86400)
    out["realised7d"] = _apr(w7) if w7 and w7["days"] >= 2 else None
    out["realised30d"] = _apr(w30) if w30 and w30["days"] >= 10 else None
    if w7 and w7["days"] >= 2:
        out["fees7dUsd"] = round(w7["fees"], 2)
    # chart points: every 6h for the last 14 days, one per day before that (max 60 days)
    hist, last = [], None
    for p in pts:
        step = 6 * 3600 if p[0] >= now - 14 * 86400 else 86400
        b = p[0] - p[0] % step
        pt = {"t": p[0], "tvl": p[2], "vs": p[3]}
        if last == b:
            hist[-1] = pt
        else:
            hist.append(pt)
            last = b
    out["hist"] = hist[-120:]
    return out


_CTX = {}   # per vault, filled by build_stats for build_positions: tokens, totals, supply, USD pricer


def build_stats(st, data, state_dir):
    """stats.json for the site's top bar: Pactolus TVL = vault holdings + value of tagged positions."""
    hu = data["hypeUsd"] or 0
    tok = {a: (dec, x * hu) for a, (dec, x, _) in _PRICES.items()}     # trustworthy prices only
    tok[NATIVE] = (18, hu)
    tok.setdefault(WHYPE, (18, hu))
    caps = {a: c for a, (_, _, c) in _PRICES.items() if c is not None}
    share = {}

    def usd(a, raw):
        """USD value of a raw amount, None without a trustworthy price. A token that is not official counts at most
        as much as its pools hold against it: a large supply times a thin market's price is not value."""
        if a not in tok:
            return None
        x = (raw / 10 ** tok[a][0]) * tok[a][1]
        return x if a not in caps else max(-caps[a], min(x * share.get(a, 1.0), caps[a]))

    def limit(held):
        """Same cap for all holdings of a token together."""
        for a, raw in held.items():
            if a in caps:
                x = (raw / 10 ** tok[a][0]) * tok[a][1]
                share[a] = min(1.0, caps[a] / x) if x > 0 else 1.0

    _CTX.clear()

    # vaults
    vaults, _ = read_vaults(st)
    factory = {v: f for f in V9_FACTORIES for v in st["vaults"].get(f, [])}
    vtvl, vrows, missing, held = 0.0, [], [], {}
    if vaults:
        n = 7
        r = multicall([(v, sel) for v in vaults for sel in ("0x79f1232b", "0x10d737b8", "0xc4a7761e", "0x95d89b41", "0x18160ddd", "0x224438d1", "0xb9d4e879")], 210)
        for i in range(len(vaults)):
            c0, c1, tot = r[n * i: n * i + 3]
            if c0 and c1 and tot:
                for a, k in ((addr(word(c0, 0)), 0), (addr(word(c1, 0)), 1)):
                    held[a] = held.get(a, 0) + u(word(tot, k))
        limit(held)
        for i, v in enumerate(vaults):
            c0, c1, tot, sup = r[n * i], r[n * i + 1], r[n * i + 2], r[n * i + 4]
            if not (c0 and c1 and tot and sup):
                missing.append(v)
            if not (c0 and c1 and tot):
                continue
            a0, a1 = addr(word(c0, 0)), addr(word(c1, 0))
            x0, x1 = usd(a0, u(word(tot, 0))), usd(a1, u(word(tot, 1)))
            val = (x0 or 0) + (x1 or 0)
            vtvl += val
            row = {"vault": v, "symbol": decode_string(r[n * i + 3]) or "", "tvl": round(val, 2)}
            if v in factory:
                row["factory"] = factory[v]
            perf = vault_perf(st.get("vperf", {}).get(v.lower()), u(word(tot, 0)), u(word(tot, 1)),
                              u(word(sup, 0)) if sup else 0, usd, a0, a1,
                              (u(word(r[n * i + 5], 0)), u(word(r[n * i + 5], 1))) if r[n * i + 5] else (0, 0),
                              u(word(r[n * i + 6], 0)) if r[n * i + 6] else 0)
            if perf:
                net = perf.pop("_net", None)
                row["perf"] = perf
                try:   # realised fee yield from our own samples; never blocks the row
                    if net is not None:
                        row.update(track_realised(st, state_dir, v.lower(), dict(perf, _net=net), val, usd, a0, a1))
                except Exception as ex:
                    print(f"realised {v}: {ex}", file=sys.stderr)
            elif sup and u(word(sup, 0)) <= MIN_SHARES:
                st.get("vreal", {}).pop(v.lower(), None)   # emptied: its series starts over with the next deposit
            _CTX[v.lower()] = {"a0": a0, "a1": a1, "tot0": u(word(tot, 0)), "tot1": u(word(tot, 1)),
                               "supply": u(word(sup, 0)) if sup else 0, "symbol": row["symbol"], "usd": usd,
                               "dec0": tok.get(a0, (18,))[0], "dec1": tok.get(a1, (18,))[0],
                               # fees waiting in the position (gross) and the performance fee, for wallet fees
                               "pend": (u(word(r[n * i + 5], 0)), u(word(r[n * i + 5], 1))) if r[n * i + 5] else (0, 0),
                               "perfBps": u(word(r[n * i + 6], 0)) if r[n * i + 6] else 0}
            vrows.append(row)

    try:   # an extra for the site's first picture; never blocks the figures
        cards = v9_cards(st)
        for row in vrows:
            if row["vault"].lower() in cards:
                row["card"] = cards[row["vault"].lower()]
    except (RpcDown, TypeError, ValueError, IndexError) as e:
        warn(f"no vault cards this run: {e}")

    # direct positions minted from the site (+ any listed by hand in extra_positions.json)
    ids = set(st.get("pactolus_ids", []))
    try:
        with open(os.path.join(state_dir, "extra_positions.json")) as f:
            ids.update(int(x) for x in json.load(f))
    except (OSError, ValueError):
        pass
    # closed positions are looked at again once an hour, the others every run
    now, empty = int(time.time()), st.setdefault("pactolus_empty", {})
    ids = sorted(i for i in ids if now - empty.get(str(i), 0) > 3600)
    v4 = {(p["t0"]["addr"], p["t1"]["addr"], p["fee"], p["tickSpacing"], p["hooks"] or NATIVE): p for p in data["pools"] if p["venue"] == "Uniswap v4"}
    dtvl, dcount, mine = 0.0, 0, []
    if ids:
        r = multicall([(POSM, sel + format(i, "064x")) for i in ids for sel in ("0x7ba03aad", "0x1efeed33")])
        for k, i in enumerate(ids):
            info, liq = r[2 * k], r[2 * k + 1]
            if not info or not liq or u(word(liq, 0)) == 0:
                if liq:
                    empty[str(i)] = now - i % 600                 # spread out
                continue
            empty.pop(str(i), None)
            key = (addr(word(info, 0)), addr(word(info, 1)), u(word(info, 2)), s(word(info, 3)), addr(word(info, 4)))
            pool = v4.get(key)
            if not pool:
                continue
            packed = u(word(info, 5))
            sx = lambda v: v - (1 << 24) if v >= 1 << 23 else v
            lo, hi = sx((packed >> 8) & 0xFFFFFF), sx((packed >> 32) & 0xFFFFFF)
            a0, a1 = _amounts(u(word(liq, 0)), int(pool["sqrtPriceX96"]) / Q96, lo, hi)
            mine.append(((key[0], a0), (key[1], a1)))
            dcount += 1
    if mine:
        for side in mine:
            for a, x in side:
                held[a] = held.get(a, 0) + x
        limit(held)
        dtvl = sum(usd(a, x) or 0 for side in mine for a, x in side)
    _CTX["missing"] = missing                       # vaults that did not answer: see main()
    uni = data["venues"].get("Uniswap v4", {})
    return {"updated": int(time.time()), "hypeUsd": hu,
            "tvl": round(vtvl + dtvl, 2),
            "vaults": {"tvl": round(vtvl, 2), "count": len(vrows), "list": vrows},
            "direct": {"tvl": round(dtvl, 2), "positions": dcount},
            "uniswapV4": {"vol24h": round(uni.get("vol24h", 0), 2), "fees24h": round(uni.get("fees24h", 0), 2)}}


DEAD = "0x000000000000000000000000000000000000dead"
T_V_WITHDRAW = "0xebff2602b3f468259e1e99f613fed6691f3a6526effe6ef3e768ba7ae7a36c4f"    # Withdraw(from,to,shares,a0,a1)


def scan_vault_positions(st, vaults, tip):
    """Per vault and holder, the 'just hold' basis of their shares, from the vault's own events. Incremental.
    Entry: [shares, b0, b1, o0, o1, ob0, ob1]: b = tokens deposited for the shares still held; on any share
    move out (withdraw or transfer) the basis leaves pro rata. o = tokens received on withdrawals,
    ob = basis of the shares withdrawn, so realised profit vs holding = o - ob (at today's prices)."""
    ps = st.setdefault("pos", {})
    start = st.get("pos_last") or VAULTS_FROM_BLOCK - 1
    if not vaults or start >= tip:
        return
    logs = logs_range({"address": vaults, "topics": [[T_TRANSFER, T_V_DEPOSIT, T_V_WITHDRAW]]}, start + 1, tip, chunk=CHUNK_WIDE)
    for l in sorted(logs, key=lambda x: (int(x["blockNumber"], 16), int(x["logIndex"], 16))):
        if len(l["topics"]) < 3:
            continue
        pv = ps.setdefault(l["address"].lower(), {})
        get = lambda a: pv.setdefault(a, [0, 0, 0, 0, 0, 0, 0])
        t0, a, b = l["topics"][0], addr(l["topics"][1]).lower(), addr(l["topics"][2]).lower()
        d = l["data"]
        if t0 == T_V_DEPOSIT:                    # shares arrive via the mint Transfer; the tokens are the basis
            e = get(b)
            e[1] += u(word(d, 1)); e[2] += u(word(d, 2))
        elif t0 == T_V_WITHDRAW:                 # tokens paid out for burned shares (basis left at the burn)
            e = get(a)
            e[3] += u(word(d, 1)); e[4] += u(word(d, 2))
        else:
            v = u(word(d, 0))
            if a == NATIVE:                      # mint
                get(b)[0] += v
                continue
            e = get(a)
            m0, m1 = (e[1] * v // e[0], e[2] * v // e[0]) if e[0] > 0 else (0, 0)
            e[0] = max(0, e[0] - v); e[1] -= m0; e[2] -= m1
            if b == NATIVE:                      # burn: basis of the withdrawn shares
                e[5] += m0; e[6] += m1
            else:                                # transfer: the basis travels with the shares
                r = get(b)
                r[0] += v; r[1] += m0; r[2] += m1
    for pv in ps.values():                       # forget wallets that left and never withdrew anything
        for h in [h for h, e in pv.items() if e[0] == 0 and e[3] == 0 and e[4] == 0]:
            del pv[h]
    st["pos_last"] = tip


# Every contract that parks shares: PactolusAutoBuy and its PactolusAutoBuyAny. To follow a new pair (PactolusAutoBuyV2 and the Any
# that belongs to it), add both addresses in small letters. An address that is new here is read from the beginning by itself.
AUTOBUY = ["0x08c75f673f890f92ee446160f57bf58e3c71c60f", "0x239fa01291cc18ea89820fa53163eda4bef97102",
           "0xec92ad63835f768775124a8833e6fa0adb918531", "0xd3487a81c3c8e2dc05594627df8a699a1d064475"]     # Ramses and Nest
AUTOBUY_FIRST = tuple(AUTOBUY[:2])               # those that "boxes_last" in an older state file stands for
T_AB_OPENED = ["0xbff9b0a1144660ad8a319b82d38f382ec45d912586f412ab0725aa9467f1267e",     # Opened(id, owner, vault, target, box, shares)
               "0xcbe9b32da6a5ed9c215275030b3cea71c16c8002d43d05bded60e381ae273fdb"]     # Opened(id, owner, pool, vault, box, parkedId, shares, maxCostBps)


def scan_boxes(st, tip):
    """Auto-buy parks a wallet's vault shares in a box of its own: {box: owner}. Incremental, for each contract on its own:
    one that was added later is read from the beginning, whatever block the others have reached."""
    bx, at = st.setdefault("boxes", {}), st.setdefault("boxes_at", {})
    old = st.pop("boxes_last", None)
    if old:
        for a in AUTOBUY_FIRST:
            at.setdefault(a, old)
    todo = {}
    for a in AUTOBUY:
        start = at.get(a) or VAULTS_FROM_BLOCK - 1
        if start < tip:
            todo.setdefault(start, []).append(a)
    for start, who in todo.items():
        for l in logs_range({"address": who, "topics": [T_AB_OPENED]}, start + 1, tip, chunk=CHUNK_WIDE):
            bx[addr(word(l["data"], 1)).lower()] = addr(l["topics"][2]).lower()
        for a in who:
            at[a] = tip


def owner_of(st, a):
    """The wallet behind a box, or the address itself. A pasted token has two boxes, one inside the other."""
    bx = st.get("boxes", {})
    for _ in range(4):
        if a not in bx:
            break
        a = bx[a]
    return a


def build_positions(st):
    """positions.json: per wallet (lowercase), each vault position's value now vs holding what it deposited.
    Shares parked in Auto-buy count for the wallet that parked them."""
    out = {}
    for v, pv in st.get("pos", {}).items():
        c = _CTX.get(v)
        if not c or not c["supply"]:
            continue
        usd = c["usd"]
        val = lambda r0, r1: (usd(c["a0"], r0) or 0) + (usd(c["a1"], r1) or 0)
        mine = {}
        for h, e in pv.items():
            h = owner_of(st, h)
            mine[h] = [x + y for x, y in zip(mine.get(h, [0] * 7), e)]
        for h, e in mine.items():
            if h in (DEAD, NATIVE) or (e[0] == 0 and e[3] == 0 and e[4] == 0):
                continue
            now = val(c["tot0"] * e[0] / c["supply"], c["tot1"] * e[0] / c["supply"]) if e[0] else 0.0
            hold = val(e[1], e[2])
            real = val(e[3], e[4]) - val(e[5], e[6])
            out.setdefault(h, []).append({
                "vault": v, "symbol": c["symbol"], "shares": str(e[0]),
                "usd": round(now, 2), "holdUsd": round(hold, 2), "vsHoldUsd": round(now - hold, 2),
                "realisedUsd": round(real, 2),
                "dep0": e[1] / 10 ** c["dec0"], "dep1": e[2] / 10 ** c["dec1"]})
    if len(out) > MAX_WALLETS:                  # keep the file small: the largest
        top = sorted(out, key=lambda h: -sum(x["usd"] + abs(x["realisedUsd"]) for x in out[h]))[:MAX_WALLETS]
        out = {h: out[h] for h in top}
    return {"updated": int(time.time()), "wallets": out}


MAX_WALLETS = 5000          # wallets in positions.json
MAX_BALANCES = 6000         # balances read for the leaderboard


def scan_vault_holders(st, vaults, tip):
    """Every address that ever held vault shares (from the share token's Transfer events). Incremental."""
    hs = st.setdefault("holders", {})
    start = st.get("holders_last") or VAULTS_FROM_BLOCK - 1
    if not vaults or start >= tip:
        return
    new = {}
    for l in logs_range({"address": vaults, "topics": [T_TRANSFER]}, start + 1, tip, chunk=CHUNK_WIDE):
        if len(l["topics"]) < 3:
            continue
        lst = new.setdefault(l["address"].lower(), {})
        for t in l["topics"][1:3]:
            a = addr(t).lower()
            if a not in (NATIVE, DEAD):
                lst[a] = 1
    for v, lst in new.items():
        hs[v] = list(dict.fromkeys(hs.get(v, []) + list(lst)))
    st["holders_last"] = tip


WF_ACC = 10 ** 36


def scan_wallet_fees(st, vaults, tip):
    """Fees earned per wallet and vault, replayed from the vault's own events. Incremental (cursor wfees_last).

    Method: the same per-share accumulator the V7/V8 vaults keep on chain (accFee0/1). Events are replayed in
    block/log order per vault:
      * Transfer (mint / burn / transfer) moves share balances and the tracked totalSupply. Before a balance
        changes, the holder is settled: earned += balance * (acc - snapshot) / 1e36, snapshot = acc.
      * FeesEarned(fees, fees1, perf0, perf1): the depositors' part, net = fees - perf (the performance fee
        never reaches holders), is spread over the shares outstanding: acc += net * 1e36 / supply.
        A withdrawal burns the shares first and then collects fees with the supply from before the burn
        (the withdrawer is paid their slice in the same transaction), so a FeesEarned right after a burn in
        the same transaction uses supply + burned shares and credits the burned slice to the withdrawer.
    The result is exact token amounts per wallet for current AND past holdings, back to each vault's first
    block (the 1000 dead shares of the first deposit earn a dust slice that belongs to nobody). Fees still
    sitting uncollected in the position are added for current holders in build_leaderboard.
    Entry per holder: [shares, snap0, snap1, earned0, earned1]."""
    wf = st.setdefault("wfees", {})
    start = st.get("wfees_last") or VAULTS_FROM_BLOCK - 1
    if not vaults or start >= tip:
        return
    logs = logs_range({"address": vaults, "topics": [[T_TRANSFER, T_V_FEES]]}, start + 1, tip, chunk=CHUNK_WIDE)
    for l in sorted(logs, key=lambda x: (int(x["blockNumber"], 16), int(x["logIndex"], 16))):
        v = wf.setdefault(l["address"].lower(), {"sup": 0, "acc0": 0, "acc1": 0, "h": {}, "burn": None})
        hs = v["h"]

        def settle(a):
            e = hs.setdefault(a, [0, v["acc0"], v["acc1"], 0, 0])
            if e[0]:
                e[3] += e[0] * (v["acc0"] - e[1]) // WF_ACC
                e[4] += e[0] * (v["acc1"] - e[2]) // WF_ACC
            e[1], e[2] = v["acc0"], v["acc1"]
            return e

        d, tx = l["data"], l["transactionHash"]
        if l["topics"][0] == T_V_FEES:
            n0 = u(word(d, 0)) - u(word(d, 2))
            n1 = u(word(d, 1)) - u(word(d, 3))
            sup, b = v["sup"], v["burn"]
            if b and b[0] == tx:                  # fees of a withdrawal: the burned shares still count
                tot = sup + b[2]
                if tot:
                    e = hs.setdefault(b[1], [0, v["acc0"], v["acc1"], 0, 0])
                    e[3] += n0 * b[2] // tot
                    e[4] += n1 * b[2] // tot
                    v["acc0"] += n0 * WF_ACC // tot
                    v["acc1"] += n1 * WF_ACC // tot
            elif sup:
                v["acc0"] += n0 * WF_ACC // sup
                v["acc1"] += n1 * WF_ACC // sup
            continue
        if len(l["topics"]) < 3:
            continue
        a, b, n = addr(l["topics"][1]).lower(), addr(l["topics"][2]).lower(), u(word(d, 0))
        if a != NATIVE:
            settle(a)[0] -= n
        else:
            v["sup"] += n
        if b != NATIVE:
            settle(b)[0] += n
        else:
            v["sup"] -= n
            v["burn"] = [tx, a, n]
    st["wfees_last"] = tip


def wallet_fees(st):
    """{wallet: {vault: (earned0, earned1)}} raw token amounts settled up to the last scanned block, incl. fees
    collected since the holder's last balance change (dead and zero addresses dropped)."""
    out = {}
    for vv, v in st.get("wfees", {}).items():
        for h, e in v["h"].items():
            if h in (DEAD, NATIVE):
                continue
            f0 = e[3] + e[0] * (v["acc0"] - e[1]) // WF_ACC
            f1 = e[4] + e[0] * (v["acc1"] - e[2]) // WF_ACC
            if f0 or f1:
                out.setdefault(h, {})[vv] = (f0, f1)
    return out


def build_leaderboard(st, stats):
    """leaderboard.json: wallets ranked by the USD value they hold in Pactolus vaults right now.
    feesUsd per wallet: all fees it has earned in Pactolus vaults (current and past holdings, net of the
    performance fee; see scan_wallet_fees), plus its slice of fees still uncollected in the position.
    Token amounts are valued at today's prices."""
    rows = {v["vault"].lower(): v for v in stats["vaults"]["list"]}
    pairs = [(v, h) for v, hs in st.get("holders", {}).items() if v in rows for h in hs]
    if not pairs:
        return {"updated": int(time.time()), "wallets": []}
    if len(pairs) > MAX_BALANCES:                # the largest holders by the shares we have counted
        wf = st.get("wfees", {})
        def part(x):
            v = wf.get(x[0]) or {}
            return (v.get("h", {}).get(x[1]) or [0])[0] / max(1, v.get("sup") or 1)
        pairs = sorted(pairs, key=part, reverse=True)[:MAX_BALANCES]
    vs = sorted({v for v, _ in pairs})
    sup = dict(zip(vs, multicall([(v, "0x18160ddd") for v in vs])))
    bal = multicall([(v, "0x70a08231" + h[2:].rjust(64, "0")) for v, h in pairs])
    have = bool(st.get("wfees_last"))          # fee replay done at least once (else no fee fields at all)
    earned = {}
    for h, per in (wallet_fees(st) if have else {}).items():
        to = earned.setdefault(owner_of(st, h), {})
        for v, f in per.items():
            to[v] = tuple(x + y for x, y in zip(to.get(v, (0, 0)), f))

    def fee_usd(v, raw0, raw1):
        c = _CTX.get(v)
        if not c:
            return 0.0
        return (c["usd"](c["a0"], raw0) or 0) + (c["usd"](c["a1"], raw1) or 0)

    fees = {}                                   # wallet -> {vault: usd}, settled fees (current + past holdings)
    for h, per in earned.items():
        for v, (f0, f1) in per.items():
            fees.setdefault(h, {})[v] = fee_usd(v, f0, f1)
    by, own = {}, {}
    for (v, h), b in zip(pairs, bal):           # shares parked in Auto-buy count for the wallet that parked them
        k = (v, owner_of(st, h))
        own[k] = own.get(k, 0) + (u(word(b, 0)) if b else 0)
    for (v, h), n in own.items():
        tot = u(word(sup[v], 0)) if sup.get(v) else 0
        if n == 0 or tot == 0:
            continue
        val = rows[v]["tvl"] * n / tot
        c = _CTX.get(v)
        if have and c and any(c["pend"]):               # their slice of fees not yet collected, after the performance fee
            k = n / tot * (1 - c["perfBps"] / 10_000)
            fv = fees.setdefault(h, {})
            fv[v] = fv.get(v, 0.0) + fee_usd(v, c["pend"][0] * k, c["pend"][1] * k)
        w = by.setdefault(h, {"addr": h, "usd": 0.0, "vaults": []})
        w["usd"] += val
        w["vaults"].append({"vault": v, "symbol": rows[v]["symbol"], "usd": round(val, 2)})
        if have:
            w["vaults"][-1]["feesUsd"] = round(fees.get(h, {}).get(v, 0.0), 2)
    total = stats["vaults"]["tvl"] or 0
    out = sorted(by.values(), key=lambda w: -w["usd"])
    for i, w in enumerate(out):
        w["rank"], w["usd"] = i + 1, round(w["usd"], 2)
        w["share"] = round(w["usd"] / total, 6) if total else 0
        if have:
            w["feesUsd"] = round(sum(fees.get(w["addr"], {}).values()), 2)   # incl. vaults it has since left
        w["vaults"].sort(key=lambda x: -x["usd"])
    lb = {"updated": int(time.time()), "tvl": total, "wallets": out[:200], "holders": len(out)}
    if have:
        lb["feesUsd"] = round(sum(x for per in fees.values() for x in per.values()), 2)   # every wallet, ever
    return lb


def hype_usd():
    """HYPE in USD from Hyperliquid's own market, or None."""
    try:
        x = float(_post(HL_API, {"type": "allMids"}, timeout=15)["HYPE"])
        return x if 0.01 < x < 1e6 else None
    except Exception:
        return None


def settle_hype(st, hl, pools, lads):
    """HYPE in USD: Hyperliquid's price. If it is missing, or jumped since the last run, the trusted HYPE / USDC pools
    are asked as well: they stand in for it, or confirm the jump. An unconfirmed jump is taken after HOLD_RUNS runs."""
    now, old = time.time(), st.get("hypePx")                  # [USD, time, runs held]
    fresh_old = bool(old) and now - old[1] < PRICE_KEEP
    if hl and (not fresh_old or 1 / (1 + MAX_JUMP) <= hl / old[0] <= 1 + MAX_JUMP):
        st["hypePx"] = [hl, int(now), 0]
        return hl
    ok = trusted_pools(pools, lads)
    qs = [q for t in (NATIVE, WHYPE) for q in quotes(t, [p for p in pools if p["key"] in ok], lads, {USDC: 1.0}, 1.0)
          if q[1] >= MIN_DEPTH_OFFICIAL]
    chain = middle(qs) if qs else None
    if hl:
        held = old[2] + 1
        if held < HOLD_RUNS and not (chain and abs(hl / chain - 1) < 0.10):
            warn(f"HYPE {old[0]:.4g} -> {hl:.4g} waits for confirmation ({held})")
            st["hypePx"] = [old[0], old[1], held]
            return old[0]
        chain = hl
    if chain:
        st["hypePx"] = [chain, int(now), 0]
        return chain
    return old[0] if old and now - old[1] < 6 * 3600 else None


def save_history(state_dir, data, stats=None, min_vol=1000.0):
    """Once per hour, append a snapshot of every traded pool (and the Pactolus vaults) to
    <state>/history/pools-YYYY-MM.jsonl.gz. Private research data for backtests; not served to the site."""
    now = int(time.time())
    hour = now - now % 3600
    hd = os.path.join(state_dir, "history")
    os.makedirs(hd, exist_ok=True)
    mark = os.path.join(hd, "last_hour")
    try:
        if int(open(mark).read().strip() or 0) >= hour:
            return 0
    except (OSError, ValueError):
        pass
    rows = []
    for p in data.get("pools", []):
        if (p.get("vol24h") or 0) < min_vol and (p.get("depth2") or 0) < 5000:
            continue
        rows.append({"id": p.get("id") or p.get("key"), "venue": p.get("venue"),
                     "s0": p["t0"]["sym"], "s1": p["t1"]["sym"], "a0": p["t0"]["addr"], "a1": p["t1"]["addr"],
                     "fee": p.get("fee"), "lastFee": p.get("lastFee"), "ts": p.get("tickSpacing"), "hooks": p.get("hooks"),
                     "tick": p.get("tick"), "price": p.get("price"), "L": p.get("liquidity"),
                     "swaps24h": p.get("swaps24h"), "vol24h": p.get("vol24h"), "fees24h": p.get("fees24h"),
                     "depth2": p.get("depth2"), "band10": p.get("band10"), "apr10": p.get("apr10")})
    vaults = []
    if stats:
        for v in (stats.get("vaults") or {}).get("list", []):
            pf = v.get("perf") or {}
            vaults.append({"vault": v.get("vault"), "sym": v.get("symbol"), "tvl": v.get("tvl"),
                           "vsHold": pf.get("vsHold"), "feesUsd": pf.get("feesUsd"), "r7": v.get("realised7d")})
    path = os.path.join(hd, time.strftime("pools-%Y-%m.jsonl.gz", time.gmtime(hour)))
    with gzip.open(path, "at") as f:   # appended gzip members: read with gzip.open(path, "rt")
        f.write(json.dumps({"t": hour, "hypeUsd": data.get("hypeUsd"), "block": data.get("block"),
                            "pools": rows, "vaults": vaults}, separators=(",", ":")) + "\n")
    with open(mark, "w") as f:
        f.write(str(hour))
    return len(rows)


def publish(st, out, name, obj, doubts):
    """Write one of the site's files, unless `doubts` (reasons why it cannot be right) is not empty: then the last
    good file stays, for at most HOLD_RUNS - 1 runs in a row. True if written."""
    held = st.setdefault("held", {})
    path = os.path.join(out, name)
    if doubts and os.path.exists(path) and held.get(name, 0) + 1 < HOLD_RUNS:
        held[name] = held.get(name, 0) + 1
        warn(f"{name} kept as it was ({held[name]}): " + "; ".join(doubts))
        return False
    save_json(path, obj)
    held.pop(name, None)
    return True


def pools_doubts(st, data):
    """What a 24h window cannot do between two runs a few minutes apart. Prices are checked in settle()."""
    was, now = st.get("good") or {}, time.time()
    if not data["pools"]:
        return ["no pools"]
    if not was or now - was.get("t", 0) > PRICE_KEEP:
        return []
    out = []
    if len(data["pools"]) < 0.5 * was["pools"]:
        out.append(f"{len(data['pools'])} pools after {was['pools']}")
    gone = [OFFICIAL[a] for a in was.get("official", []) if a not in data["tokens"] and a in OFFICIAL]
    if len(gone) > 0.5 * len(was.get("official", [])):
        out.append("no price for " + ", ".join(gone))
    return out


def stats_doubts(st, stats):
    """A lower TVL is believed as soon as every vault answered (withdrawals are real). A vault that had a value and
    did not answer, or a sudden multiple of the TVL, waits."""
    was, out = st.get("goodStats") or {}, []
    rows = set(was.get("vaults", []))
    gone = [v for v in _CTX.get("missing", []) if v in rows]
    if gone:
        out.append(f"{len(gone)} vaults did not answer")
    if was and stats["tvl"] > 5 * was["tvl"] + 25_000:
        out.append(f"TVL {was['tvl']} -> {stats['tvl']}")
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True, help="directory to write pools.json")
    ap.add_argument("--state", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "state"))
    args = ap.parse_args()
    os.makedirs(args.out, exist_ok=True)
    os.makedirs(args.state, exist_ok=True)
    lock = open(os.path.join(args.state, "lock"), "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        sys.exit("another run is still going")
    try:
        run(args.out, args.state)
    except (RpcDown, CallFailed) as e:          # nothing half-done was written; the next run tries again
        sys.exit(f"run stopped, files kept as they were: {e}")


def run(out, state_dir):
    sp = os.path.join(state_dir, "state.json")
    st = load_state(sp)
    save = lambda: save_state(sp, st)
    t = _CLOCK["start"] = time.time()
    _CLOCK["deadline"] = t + RUN_BUDGET
    _HIST.clear()

    head = rpc("eth_getBlockByNumber", ["latest", False])
    if time.time() - u(head["timestamp"]) > 900:
        raise RpcDown(f"the node's latest block is {int(time.time() - u(head['timestamp']))}s old")
    tip = u(head["number"]) - 2
    check_reorg(st, tip)
    day_start(st, tip, u(head["timestamp"]))
    tip = max(tip, st["last"] or 0)                # a node a few blocks behind must not turn time back
    try:
        sync_v3_pools(st, tip)
    except RpcDown as e:
        warn(f"v3 pools: {e}")
    start = max(st["last"] + 1 if st["last"] else 0, tip - WINDOW)
    if start <= tip:
        print(f"ingesting blocks {start}..{tip} ({tip - start + 1})", file=sys.stderr, flush=True)
        long = tip - start > 5 * CHUNK
        if long:
            _CLOCK["deadline"] = t + BACKFILL_BUDGET
        try:
            catch_up(st, start, tip, BACKFILL_BUDGET - 200 if long else RUN_BUDGET * 0.45, save)
        except RpcDown:
            if st["last"]:
                save()                             # keep the blocks that were read
            raise
        if long:
            _CLOCK["deadline"] = min(t + BACKFILL_BUDGET, time.time() + RUN_BUDGET)
        behind = tip - st["last"]
        if behind:
            warn(f"{behind} blocks left for the next run")
            path = os.path.join(out, "pools.json")     # better a file from a while ago than half a day's volume
            if behind > BUCKET and os.path.exists(path) and time.time() - os.path.getmtime(path) < PRICE_KEEP:
                save()
                raise RpcDown("too far behind to publish")
            tip = st["last"]
    mark_block(st, tip)
    resolve_v4_meta(st, [k for k in st["buckets"] if k.startswith("v4:")], tip)
    toks = []                                      # only pools that traded in the window, busiest first
    for k in sorted(st["buckets"], key=lambda k: -sum(v[4] for v in st["buckets"][k].values())):
        m = st["v3pools"].get(k[3:]) if k.startswith("v3:") else st["v4pools"].get(k)
        if m:
            toks += [m["t0"], m["t1"]]
    ensure_tokens(st, toks)
    save()                                         # from here on nothing that goes wrong costs the blocks read
    pools = traded_pools(st)
    lads = read_ladders(st, pools)
    usd = settle_hype(st, hype_usd(), pools, lads)
    if not usd:
        save()
        raise RpcDown("no HYPE price")
    st["hypeUsd"] = usd
    data = build(st, tip, usd, lads)
    prune(st)
    if publish(st, out, "pools.json", data, pools_doubts(st, data)):
        st["good"] = {"t": int(time.time()), "pools": len(data["pools"]), "official": [a for a in data["tokens"] if a in OFFICIAL]}
        try:                                       # depth is extra: a failure here never blocks pools.json
            depth = build_depth(data, st, lads)
            if depth:
                try:                               # the pools of our vaults on v3-style exchanges, an extra of their own
                    cl = cl_depth(st, usd)
                    if cl:
                        depth["cl"] = cl
                except Exception as e:
                    warn(f"cl pools failed: {type(e).__name__} {e}")
                save_json(os.path.join(out, "depth.json"), depth)
                print(f"depth: {len(depth['pools'])} pools", file=sys.stderr)
        except Exception as e:
            warn(f"depth failed: {e}")
        stats = pactolus_files(st, data, out, state_dir, tip)
        try:                                       # hourly pool history for backtests (never blocks the rest)
            n = save_history(state_dir, data, stats)
            if n:
                print(f"history: {n} pools", file=sys.stderr)
        except Exception as e:
            warn(f"history failed: {e}")
    save()
    print(f"block {tip}: {len(data['pools'])} pools, {len(data['tokens'])} priced tokens, "
          f"HYPE ${usd:.2f}, {time.time() - t:.1f}s", file=sys.stderr)


def pactolus_files(st, data, out, state_dir, tip):
    """stats.json, leaderboard.json and positions.json. Each scan and each file fails on its own."""
    def attempt(what, fn, *a):
        try:
            return fn(*a)
        except Exception as e:
            warn(f"{what} failed: {type(e).__name__} {e}")

    attempt("mints", scan_pactolus_mints, st, tip)
    lists = attempt("vault lists", read_vaults, st)
    if lists and lists[1]:                         # with a factory missing, its events would be skipped for good
        vs = lists[0]
        attempt("vault events", together, st, ("vperf", "vperf_last"), scan_vault_events, vs, tip)
        attempt("vault holders", together, st, ("holders", "holders_last"), scan_vault_holders, vs, tip)
        attempt("vault positions", together, st, ("pos", "pos_last"), scan_vault_positions, vs, tip)
        attempt("wallet fees", together, st, ("wfees", "wfees_last"), scan_wallet_fees, vs, tip)
        attempt("auto-buy boxes", together, st, ("boxes", "boxes_at", "boxes_last"), scan_boxes, tip)
    stats = attempt("stats", together, st, ("vperf", "vreal"), build_stats, data, state_dir)
    if not stats or not attempt("stats file", publish, st, out, "stats.json", stats, stats_doubts(st, stats)):
        return None                                # the other two are made from these numbers
    st["goodStats"] = {"tvl": stats["tvl"], "vaults": [v["vault"] for v in stats["vaults"]["list"]]}
    lb = attempt("leaderboard", build_leaderboard, st, stats)
    if lb:
        attempt("leaderboard file", save_json, os.path.join(out, "leaderboard.json"), lb)
        print(f"leaderboard: {len(lb['wallets'])} wallets", file=sys.stderr)
    pos = attempt("positions", build_positions, st)
    if pos:
        attempt("positions file", save_json, os.path.join(out, "positions.json"), pos)
        print(f"positions: {len(pos['wallets'])} wallets", file=sys.stderr)
    print(f"stats: TVL ${stats['tvl']:.2f} (vaults ${stats['vaults']['tvl']:.2f}, "
          f"{stats['direct']['positions']} direct positions)", file=sys.stderr)
    return stats


if __name__ == "__main__":
    main()
