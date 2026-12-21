#!/usr/bin/env python3
"""Pactolus indexer — rolling 24h pool stats for Uniswap v3 + v4-style pools on Elysium.

Stdlib only. Run every few minutes; it keeps state in STATE_DIR and writes
pools.json for the site. First run backfills the last 24h (a few minutes).

    python3 indexer.py --out ../site/data
"""
import argparse, gzip, json, math, os, sys, time, urllib.request
from concurrent.futures import ThreadPoolExecutor

RPC = os.environ.get("PACTOLUS_RPC", "https://rpc.elysium.kinetiq.xyz")
HL_API = "https://api.hyperliquid.xyz/info"
BLOCKS_PER_SEC = 9.5
BUCKET = 34_200                       # ~1h of blocks
WINDOW = int(24 * 3600 * BLOCKS_PER_SEC)
CHUNK = 10_000
MAX_POOLS_OUT = 400

V3_FACTORY = "0x1707327f626496a7b5b3872e7e4d2879df7d7a9f"
V3_FACTORY_BLOCK = 0x3e837
UNI_POOL_MANAGER = "0xe2e105d3f7209a9da11f83ccf3e7398a753823f1"
WHYPE = "0xba876237b0f021a6c6d852d6c26e107997cc5e81"
NATIVE = "0x0000000000000000000000000000000000000000"

T_V3_CREATED = "0x783cca1c0412dd0d695e784568c96da2e9c22ff989357a2e8b1d9b2b4e6b7118"
T_V3_SWAP = "0xc42079f94a6350d7e6235f29174924f928cc2ac818eb64fed8004e115fbcca67"
T_V4_SWAP = "0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f"
T_V4_INIT = "0xdd466e674ea557f56295e2d0218a125ea4b4f0f6f3307b95f85e6110838d6438"

# Known v4-style PoolManagers. Anything else emitting the v4 Swap event is labelled by address.
VENUES = {UNI_POOL_MANAGER: "Uniswap v4"}
Q96 = 2 ** 96


# ---------------------------------------------------------------- rpc
def _post(url, body, timeout=90):
    req = urllib.request.Request(url, json.dumps(body).encode(),
                                 {"content-type": "application/json", "user-agent": "pactolus-indexer"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.load(r)


def rpc(method, params, retries=8):
    for i in range(retries):
        try:
            d = _post(RPC, {"jsonrpc": "2.0", "id": 1, "method": method, "params": params})
            if "error" in d:
                raise RuntimeError(d["error"])
            return d["result"]
        except Exception as e:
            # the node's 10k-log cap is answered by splitting the range, not by retrying
            if i == retries - 1 or "logs count limit" in str(e):
                raise
            time.sleep(min(1.0 * 2 ** i, 20))


def rpc_batch(calls, size=6):
    """calls: list of (method, params) -> results in order (None where the call failed for good).
    The public Elysium node (Conduit) answers only ~7 calls per burst, so batches stay small and
    rate-limited items are retried with backoff."""
    out = [None] * len(calls)
    todo = list(range(len(calls)))
    for rnd in range(8):
        failed = []
        for s in range(0, len(todo), size):
            idx = todo[s:s + size]
            body = [{"jsonrpc": "2.0", "id": i, "method": calls[i][0], "params": calls[i][1]} for i in idx]
            try:
                res = _post(RPC, body)
            except Exception:
                failed += idx
                continue
            for r in res if isinstance(res, list) else []:
                err = r.get("error")
                if err and err.get("code") in (-32017, -32005, 429):
                    failed.append(r["id"])
                else:
                    out[r["id"]] = r.get("result")  # execution reverts stay None
            time.sleep(0.15)
        if not failed:
            break
        todo = sorted(set(failed))
        time.sleep(1.5 * (rnd + 1))
    return out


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


def multicall(calls, size=300):
    """calls: [(to, data)] -> [hex result or None]. One eth_call per `size` reads (rate-limit friendly)."""
    out = []
    for s in range(0, len(calls), size):
        chunk = calls[s:s + size]
        res = rpc("eth_call", [{"to": MULTICALL3, "data": _enc_aggregate3(chunk)}, "latest"])
        out += [r if r and r != "0x" else None for r in _dec_aggregate3(res)]
    return out


def get_logs(flt, a, b):
    """getLogs over [a,b], splitting the range when the node's 10k-log cap is hit."""
    try:
        return rpc("eth_getLogs", [dict(flt, fromBlock=hex(a), toBlock=hex(b))])
    except RuntimeError as e:
        if "limit exceeded" not in str(e) or a == b:
            raise
        m = (a + b) // 2
        return get_logs(flt, a, m) + get_logs(flt, m + 1, b)


def logs_range(flt, a, b, workers=4):
    ranges = [(s, min(s + CHUNK - 1, b)) for s in range(a, b + 1, CHUNK)]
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


def decode_string(res):
    if not res or res == "0x":
        return None
    try:
        raw = bytes.fromhex(res[2:])
        if len(raw) == 32:                       # bytes32 symbol (MKR-style)
            return raw.rstrip(b"\0").decode(errors="ignore") or None
        off = int.from_bytes(raw[:32], "big")
        ln = int.from_bytes(raw[off:off + 32], "big")
        return raw[off + 32: off + 32 + ln].decode(errors="ignore") or None
    except Exception:
        return None


# ---------------------------------------------------------------- state
def load_state(path):
    if os.path.exists(path):
        with open(path) as f:
            return json.load(f)
    return {"tokens": {}, "v3pools": {}, "v4pools": {}, "buckets": {}, "last": None, "v3scan": V3_FACTORY_BLOCK - 1}


def save_json(path, obj):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(obj, f, separators=(",", ":"))
    os.replace(tmp, path)


def ensure_tokens(st, addrs):
    need = [a for a in set(addrs) if a not in st["tokens"]]
    for a in [x for x in need if x == NATIVE]:
        st["tokens"][a] = {"sym": "HYPE", "dec": 18, "name": "HYPE"}
    need = [a for a in need if a != NATIVE]
    if not need:
        return
    calls = []
    for a in need:
        calls += [(a, "0x95d89b41"), (a, "0x313ce567"), (a, "0x06fdde03")]
    res = multicall(calls)
    for i, a in enumerate(need):
        sym, dec, name = res[3 * i: 3 * i + 3]
        if not dec or dec == "0x" or not decode_string(sym):
            continue  # unresolved (rate limit or not a token): retried next run, never guessed
        st["tokens"][a] = {
            "sym": (decode_string(sym) or a[:6] + "…")[:24],
            "dec": u(dec),
            "name": (decode_string(name) or "")[:48],
        }


# ---------------------------------------------------------------- sync
def sync_v3_pools(st, tip):
    a = st["v3scan"] + 1
    if a > tip:
        return
    # pool creations are rare: one wide query (get_logs splits it only if the node's cap is hit)
    for l in get_logs({"address": V3_FACTORY, "topics": [T_V3_CREATED]}, a, tip):
        pool = addr(word(l["data"], 1))
        st["v3pools"][pool] = {"t0": addr(l["topics"][1]), "t1": addr(l["topics"][2]),
                               "fee": u(l["topics"][3]), "ts": s(word(l["data"], 0))}
    st["v3scan"] = tip


def bucket_add(st, key, b, in0, in1, f0, f1, last):
    bk = st["buckets"].setdefault(key, {})
    k = str(b // BUCKET)
    v = bk.setdefault(k, [0, 0, 0, 0, 0, None, None])
    v[0] += in0; v[1] += in1; v[2] += f0; v[3] += f1; v[4] += 1
    if len(v) < 7:                       # buckets from before price ranges were recorded
        v += [None, None]
    t = last[3]                          # tick after this swap: the hour's price range for fee attribution
    v[5] = t if v[5] is None else min(v[5], t)
    v[6] = t if v[6] is None else max(v[6], t)
    cur = st.setdefault("live", {}).get(key)
    if cur is None or last[0] >= cur[0]:
        st["live"][key] = last


def ingest(st, a, b):
    v3 = st["v3pools"]
    # --- v3 swaps (only pools created by the Uniswap v3 factory)
    for l in logs_range({"topics": [T_V3_SWAP]}, a, b):
        pool = l["address"].lower()
        p = v3.get(pool)
        if not p:
            continue
        d = l["data"]
        a0, a1 = s(word(d, 0)), s(word(d, 1))
        in0, in1 = max(a0, 0), max(a1, 0)          # v3: positive = paid into pool
        blk = u(l["blockNumber"])
        bucket_add(st, "v3:" + pool, blk, in0, in1, in0 * p["fee"] // 10**6, in1 * p["fee"] // 10**6,
                   [blk, str(u(word(d, 2))), str(u(word(d, 3))), s(word(d, 4)), p["fee"]])
    # --- v4 swaps from the known PoolManagers (launchpad managers emit millions of swaps a day)
    for l in logs_range({"address": list(VENUES), "topics": [T_V4_SWAP]}, a, b, workers=6):
        pm = l["address"].lower()
        pid = l["topics"][1]
        d = l["data"]
        a0, a1 = s(word(d, 0)), s(word(d, 1))
        in0, in1 = max(-a0, 0), max(-a1, 0)        # v4: negative = user paid
        fee = u(word(d, 5))
        blk = u(l["blockNumber"])
        bucket_add(st, f"v4:{pm}:{pid}", blk, in0, in1, in0 * fee // 10**6, in1 * fee // 10**6,
                   [blk, str(u(word(d, 2))), str(u(word(d, 3))), s(word(d, 4)), fee])


def resolve_v4_meta(st, keys, tip):
    need = {}
    for k in keys:
        if k not in st["v4pools"]:
            _, pm, pid = k.split(":")
            need.setdefault(pm, []).append(pid)
    for pm, ids in need.items():
        for i in range(0, len(ids), 50):
            batch = ids[i:i + 50]
            logs = get_logs({"address": pm, "topics": [T_V4_INIT, batch]}, 0, tip)
            for l in logs:
                d = l["data"]
                st["v4pools"][f"v4:{pm}:{l['topics'][1]}"] = {
                    "t0": addr(l["topics"][2]), "t1": addr(l["topics"][3]),
                    "fee": u(word(d, 0)), "ts": s(word(d, 1)), "hooks": addr(word(d, 2))}
            for pid in batch:                       # not found: remember so we don't retry each run
                st["v4pools"].setdefault(f"v4:{pm}:{pid}", None)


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


def build(st, tip, hype_usd):
    lo_bucket = (tip - WINDOW) // BUCKET
    for key in list(st["buckets"]):                 # drop old buckets
        bk = {k: v for k, v in st["buckets"][key].items() if int(k) >= lo_bucket}
        if bk:
            st["buckets"][key] = bk
        else:
            del st["buckets"][key]
            st.get("live", {}).pop(key, None)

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
        live = st["live"].get(key)
        if not live:
            continue
        tot = [sum(v[i] for v in bk.values()) for i in range(5)]
        t0, t1 = st["tokens"].get(meta["t0"]), st["tokens"].get(meta["t1"])
        if not t0 or not t1:
            continue
        pools.append({"key": key, "venue": venue, "id": pid, "pm": key.split(":")[1] if key.startswith("v4") else None,
                      "meta": meta, "t0": t0, "t1": t1, "tot": tot, "live": live})

    # price discovery in HYPE: start from HYPE/WHYPE, propagate through the deepest pools
    price = {NATIVE: 1.0, WHYPE: 1.0}
    depth_of = {}
    for _ in range(3):
        best = {}
        for p in pools:
            sqrtp, L = int(p["live"][1]) / Q96, int(p["live"][2])
            if sqrtp <= 0 or L <= 0:
                continue
            a, b = p["meta"]["t0"], p["meta"]["t1"]
            d0, d1 = p["t0"]["dec"], p["t1"]["dec"]
            px = human_price(int(p["live"][1]), d0, d1)    # b per a
            if a in price and b not in price and px > 0:
                virt = L / sqrtp / 10 ** d0 * price[a]      # virtual reserve of known side, HYPE
                if virt > best.get(b, (0,))[0]:
                    best[b] = (virt, price[a] / px)
            elif b in price and a not in price:
                virt = L * sqrtp / 10 ** d1 * price[b]
                if virt > best.get(a, (0,))[0]:
                    best[a] = (virt, price[b] * px)
        for t, (virt, pr) in best.items():
            if virt >= 0.5:                                  # ignore dust pools for pricing
                price[t] = pr
                depth_of[t] = virt

    out = []
    for p in pools:
        m, t0, t1 = p["meta"], p["t0"], p["t1"]
        p0, p1 = price.get(m["t0"]), price.get(m["t1"])
        if p0 is None and p1 is None:
            continue
        # if only one side priced, infer the other from the pool price
        sqrtp_raw = int(p["live"][1])
        px = human_price(sqrtp_raw, t0["dec"], t1["dec"]) if sqrtp_raw else 0
        if p0 is None and px > 0:
            p0 = p1 * px
        if p1 is None and px > 0:
            p1 = p0 / px
        if not p0 or not p1:
            continue
        in0, in1, f0, f1, n = p["tot"]
        vol = in0 / 10 ** t0["dec"] * p0 + in1 / 10 ** t1["dec"] * p1
        fees = f0 / 10 ** t0["dec"] * p0 + f1 / 10 ** t1["dec"] * p1
        sp = sqrtp_raw / Q96
        L = int(p["live"][2])

        def value(a0, a1):
            return a0 / 10 ** t0["dec"] * p0 + a1 / 10 ** t1["dec"] * p1

        # ±2% depth and the capital that liquidity L would need inside a ±10% band
        depth2 = value(*amounts_in_range(L, sp, sp * math.sqrt(0.98), sp * math.sqrt(1.02))) if sp else 0
        band10 = value(*amounts_in_range(L, sp, sp * math.sqrt(0.90), sp * math.sqrt(1.10))) if sp else 0
        # below ~$10k of in-band liquidity the APR figure is noise (one LP, a few swaps)
        apr10 = fees * 365 / (band10 * hype_usd) * hype_usd if band10 * hype_usd >= 10_000 else None
        out.append({
            "key": p["key"], "venue": p["venue"], "id": p["id"], "pm": p["pm"],
            "t0": {"addr": m["t0"], **t0, "hype": p0}, "t1": {"addr": m["t1"], **t1, "hype": p1},
            "fee": m["fee"], "lastFee": p["live"][4], "tickSpacing": m["ts"], "hooks": m.get("hooks"),
            "sqrtPriceX96": p["live"][1], "liquidity": p["live"][2], "tick": p["live"][3],
            "price": px, "swaps24h": n,
            "vol24h": vol * hype_usd, "fees24h": fees * hype_usd,
            "depth2": depth2 * hype_usd, "band10": band10 * hype_usd,
            "apr10": apr10,
        })
    out.sort(key=lambda x: -x["vol24h"])
    out = out[:MAX_POOLS_OUT]

    # v3 TVL from token balances
    v3 = [p for p in out if p["key"].startswith("v3:")]
    calls = []
    for p in v3:
        for t in ("t0", "t1"):
            calls.append((p[t]["addr"], "0x70a08231" + p["id"][2:].rjust(64, "0")))
    res = multicall(calls) if calls else []
    for i, p in enumerate(v3):
        b0, b1 = res[2 * i], res[2 * i + 1]
        if b0 and b1:
            p["tvl"] = (u(b0) / 10 ** p["t0"]["dec"] * p["t0"]["hype"] +
                        u(b1) / 10 ** p["t1"]["dec"] * p["t1"]["hype"]) * hype_usd
            p["apr"] = p["fees24h"] * 365 / p["tvl"] if p["tvl"] > 0 else None

    used = {p[t]["addr"] for p in out for t in ("t0", "t1")}
    tokens = {a: {"sym": st["tokens"][a]["sym"], "dec": st["tokens"][a]["dec"], "hype": price[a]}
              for a in used if a in price and a in st["tokens"]}
    venues = {}
    for p in out:
        v = venues.setdefault(p["venue"], {"vol24h": 0, "fees24h": 0, "pools": 0, "swaps24h": 0})
        v["vol24h"] += p["vol24h"]; v["fees24h"] += p["fees24h"]; v["pools"] += 1; v["swaps24h"] += p["swaps24h"]
    return {"updated": int(time.time()), "block": tip, "hypeUsd": hype_usd,
            "venues": venues, "pools": out, "tokens": tokens}


# ---------------------------------------------------------------- liquidity depth (Uniswap v4)
STATE_VIEW = "0x27ed73ae0652fdcf71d6793412a7525f32be9dfe"
SEL_SLOT0, SEL_LIQ = "0xc815641c", "0xfa6793d5"            # getSlot0(bytes32), getLiquidity(bytes32)
SEL_BITMAP, SEL_TICKLIQ = "0x1c7ccb4c", "0xcaedab54"       # getTickBitmap(bytes32,int16), getTickLiquidity(bytes32,int24)
DEPTH_POOLS = 200          # every active Uniswap v4 pool, by 24h fees (cap)
DEPTH_DOWN, DEPTH_UP = 0.5, 1.5   # scan price range: -50% .. +50%
MAX_WORDS = 64


def _i(v, bits=256):
    return format(v % (1 << bits), "064x")


def build_depth(data, st=None):
    """Tick-level liquidity for the top Uniswap v4 pools: fresh slot0 + active liquidity, every initialised
    tick within -50%..+50% of price, and the liquidity curve rebuilt from the current tick outward.
    Output segments [tickStart, L]: liquidity L applies from tickStart up to the next segment."""
    pools = [p for p in data["pools"] if p["venue"] == "Uniswap v4" and int(p["liquidity"]) > 0
             and p["t0"].get("hype") and p["t1"].get("hype")]
    pools.sort(key=lambda p: -p["fees24h"])
    pools = pools[:DEPTH_POOLS]
    if not pools:
        return None
    sv = STATE_VIEW
    fresh = multicall([(sv, sel + p["id"][2:]) for p in pools for sel in (SEL_SLOT0, SEL_LIQ)])

    plans = []
    for i, p in enumerate(pools):
        s0, lq = fresh[2 * i], fresh[2 * i + 1]
        if not s0 or not lq:
            continue
        sqrtp, tick, L = u(word(s0, 0)), s(word(s0, 1)), u(word(lq, 0))
        if sqrtp == 0:
            continue
        ts = p["tickSpacing"]
        lo = tick + int(math.log(DEPTH_DOWN) / math.log(1.0001))
        hi = tick + int(math.log(DEPTH_UP) / math.log(1.0001))
        w_lo, w_hi = (lo // ts) >> 8, (hi // ts) >> 8
        if w_hi - w_lo + 1 > MAX_WORDS:                    # very fine tick spacing: narrow the window
            mid = (tick // ts) >> 8
            w_lo, w_hi = mid - MAX_WORDS // 2, mid + MAX_WORDS // 2 - 1
            lo, hi = w_lo * 256 * ts, (w_hi + 1) * 256 * ts - 1
        plans.append({"p": p, "sqrtp": sqrtp, "tick": tick, "L": L, "ts": ts, "lo": lo, "hi": hi,
                      "words": list(range(w_lo, w_hi + 1))})

    calls = [(sv, SEL_BITMAP + pl["p"]["id"][2:] + _i(w)) for pl in plans for w in pl["words"]]
    res = multicall(calls)
    k = 0
    tick_calls = []
    for pl in plans:
        ticks = []
        for w in pl["words"]:
            r = res[k]; k += 1
            bm = u(r) if r else 0
            while bm:
                bit = (bm & -bm).bit_length() - 1
                bm &= bm - 1
                t = (w * 256 + bit) * pl["ts"]
                if pl["lo"] <= t <= pl["hi"]:
                    ticks.append(t)
        pl["ticks"] = sorted(ticks)
        tick_calls += [(sv, SEL_TICKLIQ + pl["p"]["id"][2:] + _i(t)) for t in pl["ticks"]]
    tres = multicall(tick_calls)

    out, k = [], 0
    for pl in plans:
        net = {}
        for t in pl["ticks"]:
            r = tres[k]; k += 1
            if r:
                net[t] = s(word(r, 1), 128)
        cur = pl["tick"]
        # walk up from the current tick: crossing t upward adds net[t]
        up, L = [], pl["L"]
        for t in sorted(x for x in net if x > cur):
            L += net[t]
            up.append([t, max(L, 0)])
        # walk down: below an initialised tick t <= cur the liquidity is L - net[t]
        down, L = [], pl["L"]
        below = sorted((x for x in net if x <= cur), reverse=True)
        for i, t in enumerate(below):
            L -= net[t]
            down.append([below[i + 1] if i + 1 < len(below) else pl["lo"], max(L, 0)])
        start = below[0] if below else pl["lo"]
        segs = list(reversed(down)) + [[start, pl["L"]]] + up
        segs = [sg for j, sg in enumerate(segs) if j == 0 or sg[1] != segs[j - 1][1] or sg[0] != segs[j - 1][0]]
        p = pl["p"]
        out.append({
            "key": p["key"], "id": p["id"], "fee": p["fee"], "tickSpacing": p["tickSpacing"],
            "hooks": p["hooks"] if p["hooks"] and p["hooks"] != NATIVE else None,
            "t0": {k2: p["t0"][k2] for k2 in ("addr", "sym", "dec", "hype")},
            "t1": {k2: p["t1"][k2] for k2 in ("addr", "sym", "dec", "hype")},
            "vol24h": p["vol24h"], "fees24h": p["fees24h"], "swaps24h": p["swaps24h"],
            "sqrtPriceX96": str(pl["sqrtp"]), "tick": cur, "liquidity": str(pl["L"]),
            "lo": pl["lo"], "hi": pl["hi"],
            "segments": [[t, str(Lv)] for t, Lv in segs],
            "hours": _hours(st, p, data["hypeUsd"]),
        })
    return {"updated": int(time.time()), "block": data["block"], "hypeUsd": data["hypeUsd"], "pools": out}


def _hours(st, p, hype_usd):
    """Per ~1h bucket over the last 24h: [bucket, minTick, maxTick, feesUsd]. Lets the site count only the fees
    earned while price was inside a chosen range (min/max are None for buckets indexed before ticks were kept)."""
    bk = (st or {}).get("buckets", {}).get(p["key"], {})
    u0 = p["t0"]["hype"] * hype_usd / 10 ** p["t0"]["dec"]
    u1 = p["t1"]["hype"] * hype_usd / 10 ** p["t1"]["dec"]
    out = []
    for k in sorted(bk, key=int):
        v = bk[k]
        lo, hi = (v[5], v[6]) if len(v) >= 7 else (None, None)
        out.append([int(k), lo, hi, round(v[2] * u0 + v[3] * u1, 2)])
    return out


# ---------------------------------------------------------------- Pactolus TVL (vaults + tagged direct positions)
FACTORIES = ["0xaadf283a5d360e2e752bbfe3edaa6d25cae76a54",   # V7 (hookless pools)
             "0xd3d4ca4bc6ec2c1220b1c0d7d594f309ac7ad27b",   # V8 (reviewed hooks: Montra)
             "0x58e818697231845c458cf3fb69542d7808378aa2",   # first community factory (no vaults)
             "0xf7581ddc5eb9a122585fd0f5c6ca1f3fe647c40b",   # community (permissionless, Montra pools; fees to router V2)
             "0x7f055ce3c20ca04e3c1f2b6bb91b5937e888bfda"]   # Nest (V8 vaults on Nest pools)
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


def scan_pactolus_mints(st, tip):
    """Find position NFTs minted from the site (tagged hookData) since the last run."""
    ids = set(st.setdefault("pactolus_ids", []))
    start = st.get("mint_scan_last") or tip - 3000
    if start >= tip:
        return
    logs = logs_range({"address": POSM, "topics": [T_TRANSFER, ZERO_TOPIC]}, start + 1, tip)
    by_tx = {}
    for l in logs:
        by_tx.setdefault(l["transactionHash"], []).append(int(l["topics"][3], 16))
    hashes = list(by_tx)
    txs = rpc_batch([("eth_getTransactionByHash", [h]) for h in hashes]) if hashes else []
    for h, tx in zip(hashes, txs):
        if tx and PACTOLUS_TAG in (tx.get("input") or ""):
            ids.update(by_tx[h])
    st["pactolus_ids"] = sorted(ids)
    st["mint_scan_last"] = tip


def scan_vault_events(st, vaults, tip):
    """Per vault, from its own events: the token mix of the first deposit (the 'just hold' baseline) and the
    swap fees it has earned (gross and the performance-fee part). Incremental: only new blocks each run."""
    vp = st.setdefault("vperf", {})
    start = st.get("vperf_last") or VAULTS_FROM_BLOCK - 1
    if not vaults or start >= tip:
        return
    logs = logs_range({"address": vaults, "topics": [[T_V_DEPOSIT, T_V_FEES]]}, start + 1, tip)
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


def _seed_from_history(state_dir, vault):
    """First time we track a vault: seed its samples from the hourly history files (tvl, feesUsd, vsHold)."""
    pts = []
    try:
        hd = os.path.join(state_dir, "history")
        for fn in sorted(os.listdir(hd))[-3:]:
            if not fn.startswith("pools-") or not fn.endswith(".jsonl.gz"):
                continue
            with gzip.open(os.path.join(hd, fn), "rt") as f:
                for line in f:
                    try:
                        snap = json.loads(line)
                    except ValueError:
                        continue
                    for x in snap.get("vaults") or []:
                        if (x.get("vault") or "").lower() == vault and x.get("feesUsd") is not None and x.get("tvl"):
                            if not pts or snap["t"] - pts[-1][0] >= REAL_EVERY:
                                pts.append([snap["t"], round(x["feesUsd"], 4), round(x["tvl"], 2),
                                            x.get("vsHold")])
    except (OSError, EOFError):
        pass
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
    tok = {}
    for p in data["pools"]:
        for t in ("t0", "t1"):
            tok[p[t]["addr"]] = (p[t]["dec"], p[t]["hype"] * hu)
    tok[NATIVE] = (18, hu)
    usd = lambda a, raw: (raw / 10 ** tok[a][0]) * tok[a][1] if a in tok else None
    _CTX.clear()

    # vaults
    res = multicall([(f, "0x063effeb") for f in FACTORIES])
    vaults = []
    for r0 in res:
        if r0:
            w = [r0[2 + 64 * i: 2 + 64 * (i + 1)] for i in range((len(r0) - 2) // 64)]
            vaults += ["0x" + x[24:] for x in w[2: 2 + int(w[1], 16)]]
    vtvl, vrows = 0.0, []
    if vaults:
        n = 7
        r = multicall([(v, sel) for v in vaults for sel in ("0x79f1232b", "0x10d737b8", "0xc4a7761e", "0x95d89b41", "0x18160ddd", "0x224438d1", "0xb9d4e879")])
        for i, v in enumerate(vaults):
            c0, c1, tot, sup = r[n * i], r[n * i + 1], r[n * i + 2], r[n * i + 4]
            if not (c0 and c1 and tot):
                continue
            a0, a1 = addr(word(c0, 0)), addr(word(c1, 0))
            x0, x1 = usd(a0, u(word(tot, 0))), usd(a1, u(word(tot, 1)))
            val = (x0 or 0) + (x1 or 0)
            vtvl += val
            row = {"vault": v, "symbol": decode_string(r[n * i + 3]) if r[n * i + 3] else "", "tvl": round(val, 2)}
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

    # direct positions minted from the site (+ any listed by hand in extra_positions.json)
    ids = set(st.get("pactolus_ids", []))
    try:
        with open(os.path.join(state_dir, "extra_positions.json")) as f:
            ids.update(int(x) for x in json.load(f))
    except (OSError, ValueError):
        pass
    ids = sorted(ids)
    v4 = {(p["t0"]["addr"], p["t1"]["addr"], p["fee"], p["tickSpacing"], p["hooks"] or NATIVE): p for p in data["pools"] if p["venue"] == "Uniswap v4"}
    dtvl, dcount = 0.0, 0
    if ids:
        r = multicall([(POSM, sel + format(i, "064x")) for i in ids for sel in ("0x7ba03aad", "0x1efeed33")])
        for k, i in enumerate(ids):
            info, liq = r[2 * k], r[2 * k + 1]
            if not info or not liq or u(word(liq, 0)) == 0:
                continue
            key = (addr(word(info, 0)), addr(word(info, 1)), u(word(info, 2)), s(word(info, 3)), addr(word(info, 4)))
            pool = v4.get(key)
            if not pool:
                continue
            packed = u(word(info, 5))
            sx = lambda v: v - (1 << 24) if v >= 1 << 23 else v
            lo, hi = sx((packed >> 8) & 0xFFFFFF), sx((packed >> 32) & 0xFFFFFF)
            a0, a1 = _amounts(u(word(liq, 0)), int(pool["sqrtPriceX96"]) / Q96, lo, hi)
            dtvl += (usd(key[0], a0) or 0) + (usd(key[1], a1) or 0)
            dcount += 1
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
    logs = logs_range({"address": vaults, "topics": [[T_TRANSFER, T_V_DEPOSIT, T_V_WITHDRAW]]}, start + 1, tip)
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


def build_positions(st):
    """positions.json: per wallet (lowercase), each vault position's value now vs holding what it deposited."""
    out = {}
    for v, pv in st.get("pos", {}).items():
        c = _CTX.get(v)
        if not c or not c["supply"]:
            continue
        usd = c["usd"]
        val = lambda r0, r1: (usd(c["a0"], r0) or 0) + (usd(c["a1"], r1) or 0)
        for h, e in pv.items():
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
    return {"updated": int(time.time()), "wallets": out}


def scan_vault_holders(st, vaults, tip):
    """Every address that ever held vault shares (from the share token's Transfer events). Incremental."""
    hs = st.setdefault("holders", {})
    start = st.get("holders_last") or VAULTS_FROM_BLOCK - 1
    if not vaults or start >= tip:
        return
    for l in logs_range({"address": vaults, "topics": [T_TRANSFER]}, start + 1, tip):
        if len(l["topics"]) < 3:
            continue
        lst = hs.setdefault(l["address"].lower(), [])
        for t in l["topics"][1:3]:
            a = addr(t).lower()
            if a not in (NATIVE, DEAD) and a not in lst:
                lst.append(a)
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
    logs = logs_range({"address": vaults, "topics": [[T_TRANSFER, T_V_FEES]]}, start + 1, tip)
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
    vs = sorted({v for v, _ in pairs})
    sup = dict(zip(vs, multicall([(v, "0x18160ddd") for v in vs])))
    bal = multicall([(v, "0x70a08231" + h[2:].rjust(64, "0")) for v, h in pairs])
    have = bool(st.get("wfees_last"))          # fee replay done at least once (else no fee fields at all)
    earned = wallet_fees(st) if have else {}

    def fee_usd(v, raw0, raw1):
        c = _CTX.get(v)
        if not c:
            return 0.0
        return (c["usd"](c["a0"], raw0) or 0) + (c["usd"](c["a1"], raw1) or 0)

    fees = {}                                   # wallet -> {vault: usd}, settled fees (current + past holdings)
    for h, per in earned.items():
        for v, (f0, f1) in per.items():
            fees.setdefault(h, {})[v] = fee_usd(v, f0, f1)
    by = {}
    for (v, h), b in zip(pairs, bal):
        n, tot = (u(word(b, 0)) if b else 0), (u(word(sup[v], 0)) if sup.get(v) else 0)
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
    try:
        return float(_post(HL_API, {"type": "allMids"}, timeout=20)["HYPE"])
    except Exception:
        return None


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


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True, help="directory to write pools.json")
    ap.add_argument("--state", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "state"))
    args = ap.parse_args()
    os.makedirs(args.out, exist_ok=True)
    os.makedirs(args.state, exist_ok=True)
    sp = os.path.join(args.state, "state.json")
    st = load_state(sp)

    t = time.time()
    tip = u(rpc("eth_blockNumber", [])) - 2
    sync_v3_pools(st, tip)
    start = max(st["last"] + 1 if st["last"] else 0, tip - WINDOW)
    if start <= tip:
        print(f"ingesting blocks {start}..{tip} ({tip - start + 1})", file=sys.stderr, flush=True)
        ingest(st, start, tip)
        st["last"] = tip
    resolve_v4_meta(st, [k for k in st["buckets"] if k.startswith("v4:")], tip)
    toks = []
    for k in st["buckets"]:  # only pools that traded in the window
        m = st["v3pools"].get(k[3:]) if k.startswith("v3:") else st["v4pools"].get(k)
        if m:
            toks += [m["t0"], m["t1"]]
    ensure_tokens(st, toks)
    usd = hype_usd() or st.get("hypeUsd") or 0
    st["hypeUsd"] = usd
    data = build(st, tip, usd)
    save_json(sp, st)
    save_json(os.path.join(args.out, "pools.json"), data)
    try:                                   # depth is extra: a failure here never blocks pools.json
        td = time.time()
        depth = build_depth(data, st)
        if depth:
            save_json(os.path.join(args.out, "depth.json"), depth)
            print(f"depth: {len(depth['pools'])} pools, {time.time() - td:.1f}s", file=sys.stderr)
    except Exception as e:
        print(f"depth failed: {e}", file=sys.stderr)
    try:                                   # Pactolus TVL for the site's top bar
        scan_pactolus_mints(st, tip)
        try:
            lists = multicall([(f, "0x063effeb") for f in FACTORIES])
            vs = []
            for r0 in lists:
                if r0:
                    w = [r0[2 + 64 * i: 2 + 64 * (i + 1)] for i in range((len(r0) - 2) // 64)]
                    vs += ["0x" + x[24:] for x in w[2: 2 + int(w[1], 16)]]
            scan_vault_events(st, vs, tip)
            scan_vault_holders(st, vs, tip)
        except Exception as e:
            print(f"vault events failed: {e}", file=sys.stderr)
        try:
            scan_vault_positions(st, vs, tip)
        except Exception as e:
            print(f"vault positions failed: {e}", file=sys.stderr)
        try:
            scan_wallet_fees(st, vs, tip)
        except Exception as e:
            print(f"wallet fees failed: {e}", file=sys.stderr)
        stats = build_stats(st, data, args.state)
        save_json(sp, st)
        save_json(os.path.join(args.out, "stats.json"), stats)
        try:
            lb = build_leaderboard(st, stats)
            save_json(os.path.join(args.out, "leaderboard.json"), lb)
            print(f"leaderboard: {len(lb['wallets'])} wallets", file=sys.stderr)
        except Exception as e:
            print(f"leaderboard failed: {e}", file=sys.stderr)
        try:
            pos = build_positions(st)
            save_json(os.path.join(args.out, "positions.json"), pos)
            print(f"positions: {len(pos['wallets'])} wallets", file=sys.stderr)
        except Exception as e:
            print(f"positions failed: {e}", file=sys.stderr)
        print(f"stats: TVL ${stats['tvl']:.2f} (vaults ${stats['vaults']['tvl']:.2f}, {stats['direct']['positions']} direct positions)", file=sys.stderr)
    except Exception as e:
        print(f"stats failed: {e}", file=sys.stderr)
    try:                                   # hourly pool history for backtests (never blocks the rest)
        n = save_history(args.state, data, locals().get("stats"))
        if n:
            print(f"history: {n} pools", file=sys.stderr)
    except Exception as e:
        print(f"history failed: {e}", file=sys.stderr)
    print(f"block {tip}: {len(data['pools'])} pools, {len(data['tokens'])} priced tokens, "
          f"HYPE ${usd:.2f}, {time.time() - t:.1f}s", file=sys.stderr)


if __name__ == "__main__":
    main()
