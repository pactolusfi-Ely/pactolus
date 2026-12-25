#!/usr/bin/env python3
"""Regression tests for indexer.py. No network: a small stand-in for the node answers every request.

    python3 indexer/test_indexer.py
"""
import contextlib, importlib.util, io, json, math, os, tempfile, time, unittest
from unittest.mock import patch

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("indexer", os.path.join(HERE, "indexer.py"))
ix = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ix)

W = lambda v: format(v % (1 << 256), "064x")
A = lambda n: "0x" + format(n, "040x")
T1, T2, T3 = A(0x1111), A(0x2222), A(0x3333)
OTHER_HOOK = A(0xabcdef)
HYPE = 60.0
VAULT = A(0x7a017)


def string(s):
    b = s.encode()
    return "0x" + W(32) + W(len(b)) + b.hex().ljust(-(-len(b) // 32) * 64, "0")


def tick_of(px, d0, d1):
    return math.floor(math.log(px / 10 ** (d0 - d1)) / math.log(1.0001))


class Node:
    """The parts of the chain the indexer reads: tokens, v4 pools with one range each, one vault."""

    def __init__(self):
        self.head, self.ts, self.salt = 30_000_000, None, 0
        self.down = False
        self.hype = HYPE
        self.tokens, self.pools, self.logs = {}, {}, []
        self.vault = {"tot": (0, 0), "supply": 0, "ok": True}
        self.calls, self.token_reads = 0, 0
        self.token(ix.WHYPE, "WHYPE")
        self.token(ix.USDC, "USDC", 6)
        self.token(ix.KNTQ, "KNTQ")

    def token(self, a, sym, dec=18, **kw):
        self.tokens[a] = dict({"sym": sym, "dec": dec, "name": sym, "ok": True}, **kw)

    def pool(self, t0, t1, px, usd, fee=3000, ts=60, hooks=ix.NATIVE, width=0.2, sided=0, block=None, p0=None):
        """A pool of t0 (18 decimals) and t1 at `px` t1 per t0 holding about `usd` in all, within +-width.
        sided: +1 only t0 (above the price), -1 only t1."""
        d1 = 18 if t1 == ix.NATIVE else self.tokens[t1]["dec"]
        pid = "0x" + W(len(self.pools) + 1)
        tick = tick_of(px, 18, d1)
        half = max(1, round(math.log(1 + width) / math.log(1.0001) / ts))
        c = tick // ts
        lo, hi = (c - half) * ts, (c + half) * ts
        if sided > 0:
            lo = (c + 1) * ts
        if sided < 0:
            hi = c * ts
        sp, sb = 1.0001 ** (tick / 2), 1.0001 ** (hi / 2)
        p0 = p0 or HYPE                                     # USD per t0
        L = int(usd / 2 / p0 * 1e18 / (1 / sp - 1 / sb)) if sided <= 0 and sb > sp else int(usd / p0 * 1e18 * sp)
        self.pools[pid] = {"t0": t0, "t1": t1, "fee": fee, "ts": ts, "hooks": hooks, "tick": tick, "L": L,
                           "lo": lo, "hi": hi, "d1": d1, "block": block or self.head - 5}
        self.swap(pid, 10 ** 17)
        return "v4:" + ix.UNI_POOL_MANAGER + ":" + pid

    def swap(self, pid, amount, n=1, block=None):
        p = self.pools[pid]
        for _ in range(n):
            self.logs.append({"block": block or self.head - 5, "pid": pid, "in0": amount})

    def move(self, key, factor):
        p = self.pools[key.split(":")[2]]
        d = round(math.log(factor) / math.log(1.0001))
        p["tick"] += d; p["lo"] += d // p["ts"] * p["ts"]; p["hi"] += d // p["ts"] * p["ts"]

    def sqrtp(self, p):
        return int(1.0001 ** ((p["tick"] + 0.5) / 2) * 2 ** 96)

    def active(self, p):
        return p["L"] if p["lo"] <= p["tick"] < p["hi"] else 0

    # -- requests
    def post(self, url, body, timeout=0):
        if url == ix.HL_API:
            if self.hype is None:
                raise OSError("no answer")
            return {"HYPE": str(self.hype)}
        if self.down:
            raise OSError("no answer")
        self.calls += 1
        if isinstance(body, list):
            return [dict(self.one(b), id=b["id"]) for b in body]
        return self.one(body)

    def one(self, b):
        try:
            return {"result": getattr(self, b["method"])(*b["params"])}
        except ix.CallFailed as e:
            return {"error": {"code": 3, "message": "execution reverted: " + str(e)}}

    def eth_blockNumber(self):
        return hex(self.head)

    def eth_getBlockByNumber(self, n, full):
        n = self.head if n == "latest" else int(n, 16)
        return {"number": hex(n), "hash": f"0x{n:x}/{self.salt if n > self.head - 50_000 else 0}",
                "timestamp": hex(int(self.ts or time.time()))}

    def eth_getTransactionByHash(self, h):
        return {"input": "0x"}

    def eth_getLogs(self, f):
        a, z, t = int(f["fromBlock"], 16), int(f["toBlock"], 16), f["topics"][0]
        pm = ix.UNI_POOL_MANAGER
        if t == ix.T_V4_SWAP:
            out = []
            for l in self.logs:
                p = self.pools[l["pid"]]
                if a <= l["block"] <= z:
                    out.append({"address": pm, "topics": [t, l["pid"], W(1)], "blockNumber": hex(l["block"]),
                                "data": "0x" + W(-l["in0"]) + W(1) + W(self.sqrtp(p)) + W(p["L"]) + W(p["tick"]) + W(p["fee"])})
            return out
        if t == ix.T_V4_INIT:
            return [{"address": pm, "topics": [t, i, "0x" + W(int(p["t0"], 16)), "0x" + W(int(p["t1"], 16))], "blockNumber": "0x1",
                     "data": "0x" + W(p["fee"]) + W(p["ts"]) + W(int(p["hooks"], 16)) + W(1) + W(1)}
                    for i in f["topics"][1] for p in [self.pools.get(i)] if p]
        return []

    def eth_call(self, tx, block):
        """multicall3.aggregate3 with a gas limit"""
        raw = bytes.fromhex(tx["data"][10:])
        w = lambda o: int.from_bytes(raw[o:o + 32], "big")
        n, gas, res = w(32), int(tx["gas"], 16), []
        for i in range(n):
            o = 64 + w(64 + 32 * i)
            to, ln = "0x" + raw[o + 12:o + 32].hex(), w(o + 96)
            data = "0x" + raw[o + 128:o + 128 + ln].hex()
            r, cost = self.read(to, data)
            if cost > gas * 63 // 64 or r is None and cost > 10 ** 6:
                r, gas = None, gas // 64
            else:
                gas -= cost
            if gas < 60_000 and i < n - 1:
                raise ix.CallFailed("out of gas")
            res.append(r)
        head, tail, off = "", "", 32 * n
        for r in res:
            b = (r or "0x")[2:]
            b = b.ljust(-(-len(b) // 64) * 64, "0")
            t = W(1 if r is not None else 0) + W(64) + W(len((r or "0x")[2:]) // 2) + b
            head += W(off); tail += t; off += len(t) // 2
        return "0x" + W(32) + W(n) + head + tail

    def read(self, to, data):
        sel, arg = data[:10], data[10:]
        if to in self.tokens:
            t = self.tokens[to]
            self.token_reads += 1
            if not t["ok"]:
                return None, 10 ** 12
            if sel == "0x95d89b41":
                return (string(t["sym"]) if isinstance(t["sym"], str) else t["sym"]), 30_000
            if sel == "0x313ce567":
                return "0x" + W(t["dec"]), 30_000
            return string(t["name"]), 30_000
        if to == ix.STATE_VIEW:
            p = self.pools.get("0x" + arg[:64])
            v = int(arg[64:], 16) if len(arg) > 64 else 0
            v = v - (1 << 256) if v >> 255 else v
            if not p:
                return "0x" + W(0) * 4, 10_000
            if sel == ix.SEL_SLOT0:
                return "0x" + W(self.sqrtp(p)) + W(p["tick"]) + W(0) + W(p["fee"]), 10_000
            if sel == ix.SEL_LIQ:
                return "0x" + W(self.active(p)), 10_000
            ticks = {p["lo"]: p["L"], p["hi"]: -p["L"]}
            if sel == ix.SEL_BITMAP:
                return "0x" + W(sum(1 << (t // p["ts"] % 256) for t in ticks if t // p["ts"] >> 8 == v)), 10_000
            return "0x" + W(abs(ticks.get(v, 0))) + W(ticks.get(v, 0)), 10_000
        if to == ix.NEST_FACTORY and sel == ix.SEL_HOOK_USABLE:
            return "0x" + W(0), 10_000
        if to == ix.FACTORIES[0]:
            return "0x" + W(32) + W(1) + W(int(VAULT, 16)), 10_000
        if to in ix.FACTORIES:
            return "0x" + W(32) + W(0), 10_000
        if to == VAULT:
            v = self.vault
            if not v["ok"]:
                return None, 30_000
            return {"0x79f1232b": "0x" + W(0), "0x10d737b8": "0x" + W(int(ix.USDC, 16)),
                    "0xc4a7761e": "0x" + W(v["tot"][0]) + W(v["tot"][1]), "0x95d89b41": string("pHYPE-USDC"),
                    "0x18160ddd": "0x" + W(v["supply"]), "0x224438d1": "0x" + W(0) * 2,
                    "0xb9d4e879": "0x" + W(1000)}.get(sel), 30_000
        return None, 1000


class Case(unittest.TestCase):
    def setUp(self):
        self.node = n = Node()
        ix._post = n.post
        self.sleep, ix.time.sleep = ix.time.sleep, lambda s: None
        self.dir = tempfile.TemporaryDirectory()
        self.out, self.state = (os.path.join(self.dir.name, x) for x in ("out", "state"))
        os.makedirs(self.out); os.makedirs(self.state)
        self.usdc = n.pool(ix.NATIVE, ix.USDC, HYPE, 200_000, block=n.head - 80_000)
        self.kntq = n.pool(ix.NATIVE, ix.KNTQ, 300, 60_000, block=n.head - 80_000)      # KNTQ = $0.20

    def tearDown(self):
        ix.time.sleep = self.sleep
        self.dir.cleanup()

    def run_once(self, blocks=2000):
        self.node.head += blocks
        log = io.StringIO()
        with contextlib.redirect_stderr(log):
            try:
                ix.run(self.out, self.state)
                self.failed = None
            except (ix.RpcDown, ix.CallFailed) as e:
                self.failed = str(e)
        self.log = log.getvalue()
        return self.file("pools.json")

    def file(self, name):
        p = os.path.join(self.out, name)
        if not os.path.exists(p):
            return None
        with open(p) as f:
            return json.loads(f.read(), parse_constant=lambda c: self.fail(f"{name} holds {c}"))

    def st(self):
        with open(os.path.join(self.state, "state.json")) as f:
            return json.load(f)

    def usd(self, d, a):
        return d["tokens"][a]["hype"] * d["hypeUsd"]


class Tokens(Case):
    def test_unusable_decimals_skip_the_token_only(self):
        n = self.node
        for i, dec in enumerate((37, 255, 400, 2 ** 200)):
            n.token(A(0x100 + i), f"T{i}", dec)
            n.pools["0x" + W(900 + i)] = dict(n.pools["0x" + W(1)], t0=A(0x100 + i))
            n.swap("0x" + W(900 + i), 1)
        n.token(T1, "GOOD"); key = n.pool(ix.NATIVE, T1, 1000, 5000)
        d = self.run_once()
        self.assertIsNone(self.failed)
        self.assertEqual({p["key"] for p in d["pools"]}, {self.usdc, self.kntq, key})

    def test_text_is_cleaned(self):
        self.assertEqual(ix.clean_text("A\u202eB\u200b\n<b>C\"", 24), "AB bC")
        self.assertEqual(ix.clean_text("ƸӜƷ", 24), "ƸӜƷ")
        self.assertEqual(len(ix.clean_text("x" * 10_000, 24)), 24)
        self.assertIsNone(ix.decode_string("0x" + W(2 ** 255) + W(5)))
        self.assertIsNone(ix.decode_string("0x" + W(32) + W(2 ** 200)))
        self.assertEqual(ix.decode_string("0x" + b"MKR".hex().ljust(64, "0")), "MKR")

    def test_a_failing_member_does_not_affect_the_others(self):
        n = self.node
        good = [A(0x500 + i) for i in range(30)]
        for i, a in enumerate(good):
            n.token(a, f"G{i}"); n.pool(ix.NATIVE, a, 1000, 5000)
            if i % 10 == 5:
                n.token(A(0x900 + i), "X", ok=False); n.pool(ix.NATIVE, A(0x900 + i), 1000, 5000)
        d = self.run_once()
        self.assertIsNone(self.failed)
        self.assertTrue(set(good) <= set(d["tokens"]))
        self.assertEqual(len(self.st()["tokwait"]), 3)
        n.token_reads = 0
        self.run_once()                                    # not asked again right away
        self.assertEqual(n.token_reads, 0)

    def test_a_call_without_an_answer_does_not_hold_up_the_others(self):
        n, st = self.node, {"tokens": {}}
        for a in (T1, T2, T3):
            n.token(a, "T", ok=a != T2)
        real = n.eth_call

        def eth_call(tx, block):
            if T2[2:] in tx["data"]:
                raise OSError("no answer")
            return real(tx, block)
        n.eth_call = eth_call
        one = n.one

        def guarded(b):
            try:
                return one(b)
            except OSError:
                return {"error": {"code": -32000, "message": "upstream trouble"}}
        n.one = guarded
        ix.ensure_tokens(st, [T1, T2, T3])
        self.assertEqual((set(st["tokens"]), set(st["tokwait"])), ({T1, T3}, {T2}))

    def test_an_outage_is_not_held_against_a_token(self):
        n, st = self.node, {"tokens": {}}
        n.token(T1, "GOOD")
        n.down = True
        with contextlib.redirect_stderr(io.StringIO()):
            ix.ensure_tokens(st, [T1])
        self.assertEqual((st["tokens"], st["tokwait"]), ({}, {}))
        n.down = False
        ix.ensure_tokens(st, [T1])
        self.assertEqual(st["tokens"][T1]["sym"], "GOOD")

    def test_multicall_reads_failed_members_again(self):
        n = self.node
        n.token(T1, "A"); n.token(T2, "B", ok=False)
        r = ix.multicall([(T1, "0x313ce567"), (T2, "0x313ce567")] + [(T1, "0x313ce567")] * 40)
        self.assertIsNone(r[1])
        self.assertTrue(all(x for i, x in enumerate(r) if i != 1))


class Prices(Case):
    def test_reference_prices(self):
        d = self.run_once()
        self.assertAlmostEqual(self.usd(d, ix.USDC), 1.0)
        self.assertAlmostEqual(self.usd(d, ix.KNTQ), 0.2, delta=0.001)
        self.assertEqual(list(d["tokens"])[:3], [ix.NATIVE, ix.USDC, ix.KNTQ])

    def test_only_trusted_pools_with_two_sided_depth_set_a_price(self):
        n = self.node
        n.token(T1, "T"); n.pool(ix.NATIVE, T1, 1000, 5000)                         # $0.06
        n.pool(ix.NATIVE, T1, 10, 900_000, hooks=OTHER_HOOK)                        # unknown hook
        n.pool(ix.NATIVE, T1, 10, 900_000, fee=200_000)                             # high fee
        n.pool(ix.NATIVE, T1, 10, 900_000, sided=1)                                 # one side only
        n.pool(ix.NATIVE, T1, 10, 600, ts=1, width=0.0002, fee=100)                 # narrow
        n.pool(ix.NATIVE, ix.KNTQ, 3, 900_000, hooks=OTHER_HOOK)
        n.pool(ix.NATIVE, ix.USDC, 0.06, 900_000)
        d = self.run_once()
        self.assertAlmostEqual(self.usd(d, T1), 0.06, delta=0.001)
        self.assertAlmostEqual(self.usd(d, ix.KNTQ), 0.2, delta=0.001)
        self.assertAlmostEqual(self.usd(d, ix.USDC), 1.0)

    def test_a_token_without_a_trusted_pool_is_shown_but_not_priced(self):
        n = self.node
        n.token(T1, "T"); key = n.pool(ix.NATIVE, T1, 1000, 5000, hooks=OTHER_HOOK)
        n.token(T2, "U"); n.pool(T1, T2, 1, 5000, p0=0.06)                          # priced by T1 only: not shown
        d = self.run_once()
        self.assertNotIn(T1, d["tokens"])
        row = {p["key"]: p for p in d["pools"]}[key]
        self.assertAlmostEqual(row["t1"]["hype"] * HYPE, 0.06, delta=0.001)
        self.assertNotIn(T2, {p[t]["addr"] for p in d["pools"] for t in ("t0", "t1")})

    def test_hook_reviewed_by_pactolus_prices_its_token(self):
        self.node.token(T1, "T"); self.node.pool(ix.NATIVE, T1, 1000, 5000, hooks=ix.MONTRA_HOOK)
        self.assertIn(T1, self.run_once()["tokens"])

    def test_a_market_drop_gets_through(self):
        n = self.node
        n.token(T1, "ONE"); one = n.pool(ix.NATIVE, T1, 1000, 5000)
        b = n.pool(ix.USDC, ix.KNTQ, 5e12, 60_000, p0=1e12, block=n.head - 80_000)   # USDC has 6 decimals
        for p in (self.kntq, b):                            # both have traded for hours
            n.swap(p.split(":")[2], 10 ** 17, block=n.head - 80_000)
        self.run_once()
        for p in (self.kntq, b):
            n.move(p, 1 / 0.6)
        n.move(one, 1 / 0.4)
        d = self.run_once()
        self.assertAlmostEqual(self.usd(d, ix.KNTQ), 0.12, delta=0.002)            # two pools agree: at once
        self.assertAlmostEqual(self.usd(d, T1), 0.06, delta=0.001)                 # one pool: waits
        self.run_once()
        d = self.run_once()
        self.assertAlmostEqual(self.usd(d, T1), 0.024, delta=0.001)                # third run
        n.hype = 0.6 * HYPE; n.move(self.usdc, 0.6)
        d = self.run_once()                                 # HYPE itself falls: at once, everywhere
        self.assertAlmostEqual(d["hypeUsd"], 0.6 * HYPE)
        self.assertAlmostEqual(self.usd(d, T1), 0.0144, delta=0.001)

    def test_a_token_that_moves_with_its_reference_token_does_not_wait(self):
        n = self.node
        n.token(T1, "T"); n.pool(ix.KNTQ, T1, 10, 5000, p0=0.2)                    # $0.02
        self.run_once()
        n.move(self.kntq, 0.4)                                                      # KNTQ up 150%
        for want in (0.02, 0.02, 0.05):                                             # held together, moved together
            self.assertAlmostEqual(self.usd(self.run_once(), T1), want, delta=0.001)

    def test_a_short_spike_does_not(self):
        n = self.node
        n.token(T1, "ONE"); one = n.pool(ix.NATIVE, T1, 1000, 5000)
        self.run_once()
        n.move(one, 0.01)
        self.assertAlmostEqual(self.usd(self.run_once(), T1), 0.06, delta=0.001)
        n.move(one, 100)
        self.assertAlmostEqual(self.usd(self.run_once(), T1), 0.06, delta=0.001)

    def test_hype_without_hyperliquid(self):
        self.node.hype = None
        d = self.run_once()
        self.assertAlmostEqual(d["hypeUsd"], HYPE, delta=0.1)

    def test_volume_is_bounded_by_depth(self):
        n = self.node
        n.token(T1, "T"); key = n.pool(ix.NATIVE, T1, 1000, 100)
        n.swap(key.split(":")[2], 10 ** 26, 50)
        d = self.run_once()
        self.assertLessEqual(max(p["vol24h"] for p in d["pools"]), ix.MAX_VOL_FLOOR)
        self.assertEqual(list(d["tokens"])[:3], [ix.NATIVE, ix.USDC, ix.KNTQ])

    def test_real_pools_are_listed_before_empty_ones(self):
        n, was = self.node, ix.MAX_POOLS_OUT
        ix.MAX_POOLS_OUT = 3
        try:
            n.token(T1, "T"); real = n.pool(ix.NATIVE, T1, 1000, 5000)
            for i in range(5):
                k = n.pool(ix.NATIVE, T1, 1000, 1, fee=0)
                n.swap(k.split(":")[2], 10 ** 21); n.pools[k.split(":")[2]]["L"] = 0
            d = self.run_once()
        finally:
            ix.MAX_POOLS_OUT = was
        self.assertEqual({p["key"] for p in d["pools"]}, {self.usdc, self.kntq, real})


class Files(Case):
    def test_an_outage_keeps_every_file(self):
        self.run_once()
        was = {f: self.file(f) for f in os.listdir(self.out)}
        self.assertEqual(set(was), {"pools.json", "depth.json", "stats.json", "leaderboard.json", "positions.json"})
        self.node.down = True
        self.run_once()
        self.assertTrue(self.failed)
        self.assertEqual(was, {f: self.file(f) for f in os.listdir(self.out)})
        self.node.down = False
        self.run_once()
        self.assertIsNone(self.failed)

    def test_a_stopped_chain_is_not_shown_as_current(self):
        self.run_once()
        self.node.ts = time.time() - 3600
        self.run_once()
        self.assertIn("old", self.failed)

    def test_tvl_falls_at_once_but_not_because_a_vault_did_not_answer(self):
        v = self.node.vault
        v.update(tot=(10 * 10 ** 18, 1000 * 10 ** 6), supply=10 ** 18)
        self.run_once()
        self.assertAlmostEqual(self.file("stats.json")["tvl"], 1600, delta=1)
        v["ok"] = False
        self.run_once()
        self.assertAlmostEqual(self.file("stats.json")["tvl"], 1600, delta=1)
        v.update(ok=True, tot=(10 ** 15, 7 * 10 ** 4), supply=1000)
        self.run_once()
        self.assertAlmostEqual(self.file("stats.json")["tvl"], 0.13, delta=0.01)
        v["ok"] = False                                     # gone for good: believed in the end
        for _ in range(3):
            self.run_once()
        self.assertEqual(self.file("stats.json")["vaults"]["count"], 0)

    def test_numbers_a_browser_cannot_parse_are_never_written(self):
        p = os.path.join(self.out, "x.json")
        ix.save_json(p, {"a": 1})
        for x in (float("nan"), float("inf")):
            with self.assertRaises(ValueError):
                ix.save_json(p, {"a": x})
        self.assertEqual(self.file("x.json"), {"a": 1})

    def test_state_from_before_and_damaged_state(self):
        self.run_once()
        st = self.st()
        old = {k: st[k] for k in ("tokens", "v3pools", "v4pools", "buckets", "last", "v3scan", "live", "hypeUsd")}
        old["tokens"][T1] = {"sym": "X", "dec": 400, "name": ""}
        path = os.path.join(self.state, "state.json")
        with open(path, "w") as f:
            json.dump(old, f)
        self.run_once()
        self.assertIsNone(self.failed)
        self.assertNotIn(T1, self.st()["tokens"])
        last = self.st()["last"]
        with open(path, "w") as f:
            f.write('{"tokens": {')
        self.run_once()
        self.assertIsNone(self.failed)
        self.assertGreater(self.st()["last"], last)

    def test_hours_carry_the_liquidity_the_fees_were_shared_with(self):
        st, k = {"buckets": {}}, "v4:x:y"
        for fee, liq in ((300, 100), (100, 400), (5, 0)):             # 3 + 0.25 per unit; no liquidity left: nothing to share with
            ix.bucket_add(st, k, 7, 0, 0, fee, 0, [7, "1", str(liq), 5, 3000])
        side = {"hype": 1.0, "dec": 0}
        row = lambda: ix._hours(st, {"key": k, "t0": side, "t1": side}, 1.0)[0]
        self.assertEqual(row(), [0, 5, 5, 405.0, int(405 / 3.25)])
        st["buckets"][k]["0"] = st["buckets"][k]["0"][:7]             # an hour begun before this was kept
        ix.bucket_add(st, k, 7, 0, 0, 1, 0, [8, "1", "10", 6, 3000])
        self.assertEqual(row(), [0, 5, 6, 406.0, None])

    def test_a_day_is_measured_not_assumed(self):
        now, tip, st = 2_000_000_000, 5_000_000, {}
        speed = lambda b: now - (tip - b) / (7.0 if b > tip - 300_000 else 6.5)       # it was slower earlier
        was = ix.rpc
        ix.rpc = lambda m, p: {"timestamp": hex(int(speed(int(p[0], 16))))}
        try:
            self.assertAlmostEqual(speed(ix.day_start(st, tip, now)), now - 86400, delta=121)
            kept = st["day"]

            def down(m, p):
                raise ix.RpcDown("stop")
            ix.rpc = down
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(ix.day_start(st, tip + 10, now), tip + 10 - kept)
                self.assertEqual(ix.day_start({}, tip, now), tip - ix.WINDOW)
        finally:
            ix.rpc = was

    def test_replaced_blocks_are_counted_once(self):
        n = self.node
        self.run_once(); self.run_once(60_000)
        n.swap(self.usdc.split(":")[2], 5 * 10 ** 17, block=n.head + 1990)
        d = self.run_once()
        self.assertEqual({p["key"]: p for p in d["pools"]}[self.usdc]["swaps24h"], 2)
        n.logs.pop(); n.salt = 1                            # that block was replaced by one without the swap
        d = self.run_once()
        self.assertIn("reorganised", self.log)
        self.assertEqual({p["key"]: p for p in d["pools"]}[self.usdc]["swaps24h"], 1)

    def test_a_scan_that_fails_half_way_changes_nothing(self):
        st = {"x": {"n": 1}}

        def scan(st):
            st["x"]["n"] = 2
            st["y"] = 3
            raise ix.RpcDown("stop")
        with self.assertRaises(ix.RpcDown):
            ix.together(st, ("x", "y"), scan)
        self.assertEqual(st, {"x": {"n": 1}})

    def test_a_full_block_does_not_stop_the_scan(self):
        def rpc(method, params, retries=0):
            a, b = int(params[0]["fromBlock"], 16), int(params[0]["toBlock"], 16)
            if a <= 7 <= b:
                raise ix.LogLimit("logs count limit exceeded")
            return [{"n": i} for i in range(a, b + 1)]
        was, ix.rpc = ix.rpc, rpc
        try:
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual([l["n"] for l in ix.get_logs({}, 0, 15)], [i for i in range(16) if i != 7])
        finally:
            ix.rpc = was

    def test_v9_factory_counts_only_official_vaults(self):
        f, ours, was, st = "0x" + "9" * 40, "0x" + "a1" * 20, "0x" + "b2" * 20, {}
        say = {ours: 1, was: 0}                                       # was: official once, taken back since
        logs, read = self.node.eth_getLogs, self.node.read
        self.node.eth_getLogs = lambda q: [{"topics": [ix.T_OFFICIAL, "0x" + W(int(v, 16))]} for v in say] if q["topics"][0] == ix.T_OFFICIAL else logs(q)
        self.node.read = lambda to, d: ("0x" + W(say["0x" + d[-40:]]), 10_000) if to == f and d[:10] == ix.SEL_OFFICIAL else read(to, d)
        with patch.dict(ix.V9_FACTORIES, {f: 5}):
            vaults, ok = ix.read_vaults(st)
            self.assertTrue(ok)
            self.assertIn(ours, vaults)
            self.assertNotIn(was, vaults)
            self.node.read = lambda to, d: (None, 10_000) if to == f else read(to, d)      # no answer: the known ones stay
            vaults, ok = ix.read_vaults(st)
            self.assertFalse(ok)
            self.assertIn(ours, vaults)

    def test_v9_cards_are_complete_or_left_out(self):
        f, v1, v2, oracle, st = "0x" + "9" * 40, "0x" + "a1" * 20, "0x" + "b2" * 20, "0x" + "c3" * 20, {}
        st["vaults"] = {f: [v1, v2], "0x" + "8" * 40: ["0x" + "d4" * 20]}         # the last one: a factory that is not V9
        gone, asked = set(), []

        def read(calls, **kw):
            asked.extend(calls)
            name = {sel: k for k, sel in ix.V9_CARD.items()}
            out = []
            for to, d in calls:
                if d == ix.SEL_NOW:
                    out.append("0x" + W(1234))
                elif d[:10] == ix.SEL_PASSES:
                    out.append(None if to != oracle or d[10:] != W(int(v1, 16)) + W(77) else "0x" + W(1) + W(0))
                elif d[:10] == ix.SEL_MARKS:
                    out.append(None)
                else:
                    out.append(None if (to, name[d]) in gone else "0x" + W(int(oracle, 16) if name[d] == "oracle" else 77))
            return out
        with patch.dict(ix.V9_FACTORIES, {f: 5}, clear=True), patch.object(ix, "multicall", read):
            self.assertEqual(ix.v9_cards({}), {})
            self.assertEqual(asked, [])                                           # nothing to ask, no request
            gone.add((v2, "upper"))
            c = ix.v9_cards(st)
            self.assertEqual(set(c), {v1})                                        # v2 did not answer everything
            self.assertEqual(set(c[v1]), set(ix.V9_CARD) | {"now", "passes", "mark"})
            self.assertEqual((c[v1]["now"], c[v1]["passes"], c[v1]["mark"]), ("0x" + W(1234), "0x" + W(1) + W(0), None))

    def test_card_of_a_vault_on_a_v3_style_pool(self):
        f, v, oracle, pool = "0x" + "9" * 40, "0x" + "a1" * 20, "0x" + "c3" * 20, "0x" + "e5" * 20
        fee, name = ["0x" + W(837)], {sel: k for k, sel in ix.CL_CARD.items()}

        def read(calls, **kw):
            say = {"oracle": "0x" + W(int(oracle, 16)), "pool": "0x" + W(int(pool, 16)), "params": "0x" + W(900) + W(300) + W(50) * 6}
            return ["0x" + W(1234) if d == ix.SEL_NOW else fee[0] if (to, d) == (pool, ix.SEL_FEE) else say.get(name.get(d), "0x" + W(77)) for to, d in calls]
        with patch.dict(ix.V9_FACTORIES, {f: 5}, clear=True), patch.object(ix, "CL_FACTORIES", {f}), patch.object(ix, "multicall", read):
            c = ix.v9_cards({"vaults": {f: [v]}})[v]
            self.assertEqual([int(c[k], 16) for k in ("fee", "maxRefAge", "maxDev")], [837, 900, 300])      # fee: the pool's own, now
            self.assertNotIn("params", c)
            self.assertNotIn("hooks", c)
            fee[0] = None                                                         # the pool does not answer: no card
            self.assertEqual(ix.v9_cards({"vaults": {f: [v]}}), {})

    def test_fees_of_a_v3_style_pool(self):
        f, v, pool, usdc, now = "0x" + "9" * 40, "0x" + "a1" * 20, "0x" + "e5" * 20, "0x" + "d6" * 20, 1_800_000_000
        L, grown, down = 10 ** 15, [0], [False]

        def read(calls, **kw):
            say = {ix.CL_CARD["pool"]: W(int(pool, 16)), ix.V3_SLOT0: W(2 ** 96) + W(5), ix.SEL_GROWTH0: W(grown[0]), ix.SEL_GROWTH1: W(0),
                   ix.SEL_FEE: W(837), "0x0dfe1681": W(int(usdc, 16)), "0xd21220a7": W(int(ix.WHYPE, 16)), "0xd0c93a7c": W(5)}
            return [None if down[0] else "0x" + say[d] for _, d in calls]
        lad = {"L": L, "sqrtp": 2 ** 96, "tick": 5, "lo": 0, "hi": 10, "net": {}}
        st = {"tokens": {}, "vaults": {f: [v]}}
        with patch.object(ix, "CL_FACTORIES", {f}), patch.object(ix, "multicall", read), patch.object(ix, "_cl_past", lambda *a: []), \
                patch.object(ix, "_read_group", lambda g, w: {g[0]["key"]: lad}), patch.object(ix, "segments", lambda x: [[0, L]]), \
                patch.dict(ix._PRICES, {usdc: (6, 0.02, 1.0)}, clear=True), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(ix.cl_depth({"vaults": {}}, 50, now), [])            # no vault: nothing
            self.assertEqual(ix.cl_depth(st, 50, now), [])                        # one sample says nothing about a day
            grown[0] = 6 * 10 ** 6 * 2 ** 128 // L                                # 6 USDC for the liquidity in 6 hours
            self.assertEqual(ix.cl_depth(st, 50, now + 5 * 3600), [])
            p = ix.cl_depth(st, 50, now + 6 * 3600)[0]
            self.assertAlmostEqual(p["fees24h"], 24, places=1)
            self.assertEqual((p["id"], p["fee"], p["t1"]["addr"]), (pool, 837, ix.WHYPE))
            p = ix.cl_depth(st, 50, now + 24 * 3600)[0]                           # nothing more earned: it is 6 for the whole day
            self.assertAlmostEqual(p["fees24h"], 6, places=1)
            down[0] = True
            self.assertEqual(ix.cl_depth(st, 50, now + 25 * 3600), [])

    def test_several_v9_factories(self):
        one, two = "0x" + "9" * 40, "0x" + "8" * 40                   # the main one and one for another exchange
        a, b, stranger = "0x" + "a1" * 20, "0x" + "b2" * 20, "0x" + "c3" * 20
        named, down, st = {one: {a: 1}, two: {b: 1, stranger: 0}}, set(), {}
        logs, read = self.node.eth_getLogs, self.node.read
        self.node.eth_getLogs = lambda q: [{"topics": [ix.T_OFFICIAL, "0x" + W(int(v, 16))]} for v in named[q["address"]]] if q["topics"][0] == ix.T_OFFICIAL else logs(q)
        self.node.read = lambda to, d: read(to, d) if to not in named else (None, 10_000) if to in down else ("0x" + W(named[to]["0x" + d[-40:]]), 10_000)
        with patch.dict(ix.V9_FACTORIES, {one: 5, two: 7}, clear=True):
            vaults, ok = ix.read_vaults(st)
            self.assertTrue(ok)
            self.assertEqual([v for v in vaults if v in (a, b, stranger)], [a, b])
            down.add(two)                                             # one factory does not answer: the other is read, its vaults stay
            named[one][a] = 0
            vaults, ok = ix.read_vaults(st)
            self.assertFalse(ok)
            self.assertEqual([v for v in vaults if v in (a, b, stranger)], [b])

    def test_parked_shares_count_for_their_owner(self):
        v, me, box, inner, token_box = ("0x" + x * 20 for x in ("a1", "b2", "c3", "d4", "e5"))
        log = lambda topic, owner, b: {"topics": [topic, "0x" + W(0), "0x" + W(int(owner, 16)), "0x" + W(int(v, 16))], "data": "0x" + W(0) + W(int(b, 16)) + W(5)}
        st = {}
        with patch.object(ix, "logs_range", lambda *a, **k: [log(ix.T_AB_OPENED[0], me, box), log(ix.T_AB_OPENED[1], me, token_box), log(ix.T_AB_OPENED[0], token_box, inner)]):
            ix.scan_boxes(st, 40_000_000)
        self.assertEqual([ix.owner_of(st, x) for x in (me, box, inner, v)], [me, me, me, v])
        st["pos"] = {v: {me: [0, 0, 0, 7, 0, 5, 0], box: [60, 30, 0, 1, 0, 1, 0], inner: [40, 20, 0, 0, 0, 0, 0]}}
        ctx = {"supply": 100, "tot0": 80, "tot1": 0, "a0": "a", "a1": "b", "dec0": 0, "dec1": 0, "symbol": "p", "usd": lambda a, r: float(r)}
        with patch.dict(ix._CTX, {v: ctx}, clear=True):
            w = ix.build_positions(st)["wallets"]
        self.assertEqual(list(w), [me])
        p = w[me][0]
        self.assertEqual((p["shares"], p["usd"], p["holdUsd"], p["vsHoldUsd"], p["realisedUsd"], p["dep0"]), ("100", 80, 50, 30, 2, 50))

    def test_an_auto_buy_contract_added_later_is_read_from_its_own_beginning(self):
        me, other = "0x" + "b2" * 20, "0x" + "b3" * 20
        old, new = list(ix.AUTOBUY_FIRST), ["0x" + "a7" * 20, "0x" + "a8" * 20]
        chain = [(old[0], 30_000_000, me, "0x" + "c1" * 20), (new[0], 31_000_000, other, "0x" + "c2" * 20), (new[1], 45_000_000, me, "0x" + "c3" * 20)]
        asked = []

        def logs(q, lo, hi, **k):
            asked.append((sorted(q["address"]), lo, hi))
            return [{"topics": [ix.T_AB_OPENED[0], "0x" + W(0), "0x" + W(int(o, 16))], "data": "0x" + W(0) + W(int(b, 16)) + W(5)}
                    for a, n, o, b in chain if a in q["address"] and lo <= n <= hi]
        # a state file from before: only the block all of them had reached
        st = {"boxes": {"0x" + "c1" * 20: me}, "boxes_last": 40_000_000}
        with patch.object(ix, "logs_range", logs):
            with patch.object(ix, "AUTOBUY", old):
                ix.scan_boxes(st, 41_000_000)
            self.assertEqual(asked, [(sorted(old), 40_000_001, 41_000_000)])
            self.assertNotIn("boxes_last", st)
            with patch.object(ix, "AUTOBUY", old + new):
                ix.scan_boxes(st, 42_000_000)
                self.assertEqual(asked[1:], [(sorted(old), 41_000_001, 42_000_000), (sorted(new), ix.VAULTS_FROM_BLOCK, 42_000_000)])
                self.assertEqual(ix.owner_of(st, "0x" + "c2" * 20), other)          # opened long before the others' last block
                ix.scan_boxes(st, 46_000_000)
                self.assertEqual(asked[3:], [(sorted(old + new), 42_000_001, 46_000_000)])
                ix.scan_boxes(st, 46_000_000)                                       # nothing new: nothing asked
                self.assertEqual(len(asked), 4)
        self.assertEqual([ix.owner_of(st, "0x" + x * 20) for x in ("c1", "c2", "c3")], [me, other, me])

    def test_fields_the_site_reads(self):
        d = self.run_once()
        self.assertEqual(set(d), {"updated", "block", "hypeUsd", "venues", "pools", "tokens"})
        self.assertEqual(set(d["pools"][0]), {
            "key", "venue", "id", "pm", "t0", "t1", "fee", "lastFee", "tickSpacing", "hooks", "sqrtPriceX96", "liquidity",
            "tick", "price", "swaps24h", "vol24h", "fees24h", "depth2", "band10", "apr10"})
        self.assertEqual(set(d["pools"][0]["t0"]), {"addr", "sym", "dec", "name", "hype"})
        self.assertEqual(set(self.file("depth.json")["pools"][0]), {
            "key", "id", "fee", "tickSpacing", "hooks", "t0", "t1", "vol24h", "fees24h", "swaps24h", "sqrtPriceX96", "tick",
            "liquidity", "lo", "hi", "segments", "hours"})
        self.assertEqual(set(self.file("stats.json")), {"updated", "hypeUsd", "tvl", "vaults", "direct", "uniswapV4"})


if __name__ == "__main__":
    unittest.main()
