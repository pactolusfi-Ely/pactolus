// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {PactolusMathV9} from "../../src/PactolusMathV9.sol";
import {PactolusMathV7} from "../../reference/PactolusMathV7.sol";
import {PactolusOracleV9} from "../../src/PactolusOracleV9.sol";
import {FullMath} from "../../src/lib/FullMath.sol";
import {TickMath} from "../../src/lib/TickMath.sol";

contract FeedStub {
    uint8 public constant decimals = 8;
    int256 public answer;
    uint256 public at;
    bool public broken;
    function set(int256 a, uint256 t) external { (answer, at) = (a, t); }
    function setBroken(bool b) external { broken = b; }
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        require(!broken);
        return (1, answer, at, at, 1);
    }
}

/// Rules of the V9 math contract, fuzzed. No fork needed.
contract MathV9Test is Test {
    PactolusMathV9 m = new PactolusMathV9(30);
    uint256 constant Q96 = 1 << 96;

    function _in1(uint256 a, uint160 p) internal pure returns (uint256) {
        return FullMath.mulDiv(FullMath.mulDiv(a, p, Q96), p, Q96);
    }

    function _sqrtBps(uint160 p, int256 bps) internal pure returns (uint160) {
        return uint160(uint256(p) * uint256(20_000 + bps) / 20_000);
    }

    function _quote(uint256 a0, uint256 a1, uint256 t0, uint256 t1, uint160 p) internal pure returns (PactolusMathV9.Quote memory q) {
        q = PactolusMathV9.Quote(a0, a1, t0, t1, 1e24, p, p, p, p, 0, 1 days);
    }

    // ---------------------------------------------------------------- deposits
    /// the depositor never owns more than was put in, at every price between the slow bounds
    function testFuzz_noShareIsCheap(uint256 a0, uint256 a1, uint256 t0, uint256 t1, uint256 p, uint256 d1, uint256 d2, uint256 at) public {
        a0 = bound(a0, 0, 1e26); a1 = bound(a1, 0, 1e26);
        t0 = bound(t0, 0, 1e26); t1 = bound(t1, 0, 1e26);
        vm.assume(a0 + a1 > 1e9 && t0 + t1 > 1e9);
        uint160 mid = uint160(bound(p, Q96 / 1e3, Q96 * 1e3));
        PactolusMathV9.Quote memory q = _quote(a0, a1, t0, t1, mid);
        q.wideLow = _sqrtBps(mid, -int256(bound(d1, 0, 5000)));
        q.wideHigh = _sqrtBps(mid, int256(bound(d2, 0, 5000)));
        try m.sharesFor(q) returns (uint256 s, uint256) {
            uint160 x = uint160(bound(at, q.wideLow, q.wideHigh));
            uint256 v = _in1(t0, x) + t1;
            uint256 d = _in1(a0, x) + a1;
            vm.assume(v > 1e6 && d > 1e6);
            // s / supply <= d / v, up to rounding of the two values
            assertLe(FullMath.mulDiv(s, v - 2, q.supply), d + 2 + d / 1e5);
        } catch {}
    }

    /// a deposit in the vault's own ratio is never refused and never priced, whatever the slow bounds say
    function testFuzz_ownRatioAlwaysAccepted(uint256 t0, uint256 t1, uint256 part, uint256 used, uint256 low, uint256 high) public view {
        t0 = bound(t0, 1e12, 1e26); t1 = bound(t1, 1e12, 1e26); part = bound(part, 1, 1e6);
        PactolusMathV9.Quote memory q = _quote(t0 / 1e3 * part, t1 / 1e3 * part, t0, t1, uint160(Q96));
        q.wideLow = uint160(bound(low, Q96 / 10, Q96)); q.wideHigh = uint160(bound(high, Q96, Q96 * 10));
        (q.used, q.elapsed) = (bound(used, 0, 0.2e18), 0);
        (uint256 s,) = m.sharesFor(q);
        assertApproxEqRel(s, q.supply / 1e3 * part, 1e10);
    }

    /// a vault out of range holds one token and a few units of the other: deposits of that token always work
    function testFuzz_outOfRangeVaultTakesItsToken(uint256 t0, uint256 few, uint256 a0, uint256 used) public view {
        t0 = bound(t0, 1e12, 1e26); few = bound(few, 0, 1e4); a0 = bound(a0, 1e9, 100 * t0);
        PactolusMathV9.Quote memory q = _quote(a0, 0, t0, few, uint160(Q96));
        (q.used, q.elapsed) = (bound(used, 0, 0.2e18), 0);
        (uint256 s, uint256 u) = m.sharesFor(q);
        assertApproxEqRel(s, FullMath.mulDiv(a0, q.supply, t0), 1e11);
        assertEq(u, q.used);
        (q.a0, q.a1, q.used) = (0, a0, 0); // the other token is still one-sided
        try m.sharesFor(q) returns (uint256 s2, uint256 u2) { assertTrue(u2 > 0 || a0 > 50 * t0 || s2 * 1e18 < q.supply); } catch {}
    }

    /// fees and leftovers in the other token do not change that, up to 0.25% of the vault; above it the ratio has both
    function testFuzz_outOfRangeWithFeesWaiting(uint256 t0, uint256 part, uint256 a0, bool side) public view {
        t0 = bound(t0, 1e15, 1e26); part = bound(part, 0, 1e18 / 400 - 1e13); a0 = bound(a0, 1e12, 100 * t0);
        PactolusMathV9.Quote memory q = _quote(a0, 0, t0, t0 * part / 1e18, uint160(Q96));
        if (side) (q.a0, q.a1, q.t0, q.t1) = (q.a1, q.a0, q.t1, q.t0);
        (q.used, q.elapsed) = (0.2e18, 0); // nothing left for one-sided shares
        (uint256 s, uint256 u) = m.sharesFor(q);
        assertEq(u, 0.2e18);
        assertLe(s, FullMath.mulDiv(a0, q.supply, q.t0 + q.t1), "never more than its value");
        assertApproxEqRel(s, FullMath.mulDiv(a0, q.supply, q.t0 + q.t1), 1e12);
    }

    function test_aboveThatLineTheRatioHasBothTokens() public {
        PactolusMathV9.Quote memory q = _quote(1e22, 0, 1e24, uint256(1e24) / 398, uint160(Q96));
        (, uint256 u) = m.sharesFor(q);
        assertGt(u, 0);
        (q.used, q.elapsed) = (0.2e18, 0);
        vm.expectRevert(PactolusMathV9.ImbalanceTooLarge.selector);
        m.sharesFor(q);
    }

    /// one call with a part in the ratio is worth the same, and uses the same allowance, as that part first and then the rest
    function testFuzz_oneCallLikeTwo(uint256 part, uint256 extra, uint256 used, bool side) public view {
        (uint256 t0, uint256 t1) = (4e23, 6e23);
        part = bound(part, 1e15, 100e18); // of the vault
        used = bound(used, 0, 0.19e18);
        uint256 total = 1e24 * (1e18 + part) / 1e18;
        extra = bound(extra, 1e18, total * (0.2e18 - used) / 1e18 * 99 / 100);
        PactolusMathV9.Quote memory q = _quote(t0 * part / 1e18, t1 * part / 1e18, t0, t1, uint160(Q96));
        (q.used, q.elapsed) = (used, 0);
        (uint256 s1, uint256 u1) = m.sharesFor(q);
        assertEq(u1, used);
        if (side) q.a1 += extra; else q.a0 += extra;
        (uint256 s, uint256 u) = m.sharesFor(q);
        PactolusMathV9.Quote memory r = _quote(side ? 0 : extra, side ? extra : 0, t0 + t0 * part / 1e18, t1 + t1 * part / 1e18, uint160(Q96));
        (r.supply, r.used, r.elapsed) = (q.supply + s1, used, 0);
        (uint256 s2, uint256 u2) = m.sharesFor(r);
        assertApproxEqRel(s, s1 + s2, 1e11);
        assertApproxEqAbs(u, u2, 1e9);
    }

    // ---------------------------------------------------------------- the fee
    function testFuzz_oneSidedFee(uint256 fee, uint256 a0) public {
        fee = bound(fee, 0, 1200);
        if (fee < 30 || fee > 1000) {
            vm.expectRevert(PactolusMathV9.BadConfig.selector);
            new PactolusMathV9(fee);
            return;
        }
        PactolusMathV9 c = new PactolusMathV9(fee);
        assertEq(c.ONE_SIDED_FEE_BPS(), fee);
        a0 = bound(a0, 1e18, 1e23);
        PactolusMathV9.Quote memory q = _quote(a0, 0, 5e23, 5e23, uint160(Q96));
        (uint256 s, uint256 u) = c.sharesFor(q);
        assertApproxEqRel(s, a0 * (10_000 - fee) / 10_000, 1e10);
        assertApproxEqRel(u, a0 * 1e18 / 1e24, 1e10); // the allowance counts the same at any fee
        q.a1 = a0;
        (s,) = c.sharesFor(q);
        assertApproxEqRel(s, 2 * a0, 1e10); // in the ratio: no fee
    }

    /// one-sided shares over a day stay within the allowance, however the deposits are split
    function testFuzz_oneSidedAllowancePerDay(uint256[12] memory sizes, uint256[12] memory gaps) public view {
        uint256 supply = 1e24; uint256 minted; uint256 used; uint256 t;
        for (uint256 i; i < 12; i++) {
            // the vault may be any size for the moment of the deposit: the old holders' dilution counts, not the amount
            uint256 scale = 1 + uint256(keccak256(abi.encode(sizes[i]))) % 1000;
            PactolusMathV9.Quote memory q = _quote(bound(sizes[i], 1e18, 3e23), 0, 5e23, 5e23, uint160(Q96));
            (q.t0, q.t1) = (q.t0 * (supply + minted) / supply, q.t1 * (supply + minted) / supply);
            q.supply = (supply + minted) * scale; q.used = used; (q.t0, q.t1) = (q.t0 * scale, q.t1 * scale); q.a0 *= scale;
            q.elapsed = bound(gaps[i], 0, 2 hours);
            t += q.elapsed;
            try m.sharesFor(q) returns (uint256 s, uint256 u) { minted += s / scale; used = u; } catch {}
        }
        // 20% a day of a supply that itself grew by what was minted
        assertLe(minted, (supply + minted) * 2000 / 10_000 * (1 days + t) / 1 days + 1);
    }

    /// a deposit many times the vault may always enter, and leaves the old holders a premium
    function testFuzz_smallVaultTakesNormalDeposits(uint256 t0, uint256 a0, uint256 used) public view {
        t0 = bound(t0, 1e4, 1e15); a0 = bound(a0, t0 * 120, t0 * 1e9);
        PactolusMathV9.Quote memory q = _quote(a0, 0, t0, t0, uint160(Q96));
        q.supply = 2 * t0; (q.used, q.elapsed) = (bound(used, 0, 0.2e18), 0);
        (uint256 s,) = m.sharesFor(q);
        uint256 total = 2 * t0 + a0;
        uint256 old = FullMath.mulDiv(total, q.supply, q.supply + s);
        assertGe(old, 2 * t0 * 135 / 100, "old holders gain");
        assertLe(a0 - (total - old), a0 / 90, "the entry costs little");
    }

    function test_refusedWhenSlowPricesCostTooMuch() public {
        PactolusMathV9.Quote memory q = _quote(1e22, 0, 5e23, 5e23, uint160(Q96));
        m.sharesFor(q);
        q.wideLow = _sqrtBps(uint160(Q96), -150); // token0 at 1.5% less, half the vault in token0: 0.75% cost
        m.sharesFor(q);
        q.wideLow = _sqrtBps(uint160(Q96), -300);
        vm.expectRevert(PactolusMathV9.ImbalanceTooLarge.selector);
        m.sharesFor(q);
        (q.a0, q.a1) = (0, 1e22); // the other token is not affected by the low bound
        m.sharesFor(q);
    }

    // ---------------------------------------------------------------- swap
    /// after the planned swap, at a flat price, the balances have the target ratio; any price, no reverts
    function testFuzz_swapPlanReachesTheRatio(uint256 sq, uint256 b0, uint256 b1, uint256 x0, uint256 x1, uint16 cap) public view {
        uint160 p = uint160(bound(sq, Q96 / 1e14, Q96 * 1e6));
        b0 = bound(b0, 0, 1e33); b1 = bound(b1, 0, 1e33); x0 = bound(x0, 0, 1e33); x1 = bound(x1, 0, 1e33);
        (bool z, uint256 a) = m.swapPlan(x0, x1, b0, b1, p, cap % 10_001);
        assertLe(a, FullMath.mulDiv(z ? b0 : b1, cap % 10_001, 10_000));
        (z, a) = m.swapPlan(x0, x1, b0, b1, p, 10_000);
        if (z) { b0 -= a; b1 += _in1(a, p); } else { b1 -= a; b0 += FullMath.mulDiv(FullMath.mulDiv(a, Q96, p), Q96, p); }
        uint256 w0 = _in1(b0, p); uint256 y0 = _in1(x0, p);
        if (w0 + b1 < 1e12 || y0 + x1 < 1e12 || b0 < 1e9 || b1 < 1e9 || x0 < 1e9 || x1 < 1e9) return;
        assertApproxEqAbs(FullMath.mulDiv(w0, 1e6, w0 + b1), FullMath.mulDiv(y0, 1e6, y0 + x1), 100);
    }

    /// the swap bound is never looser than the bound from the anchor, the reference or the current price alone
    function testFuzz_swapLimitIsTheTightest(uint256 a, uint256 r, uint256 s, uint16 bps, bool z) public view {
        uint160 A = uint160(bound(a, Q96 / 1e9, Q96 * 1e9)); uint160 R = uint160(bound(r, A / 2, uint256(A) * 2));
        uint160 S = uint160(bound(s, A / 2, uint256(A) * 2)); bps = uint16(bound(bps, 1, 1000));
        uint160 l = m.swapLimit(A, R, S, bps, z);
        uint160 fa = m.swapLimit(A, A, A, bps, z); uint160 fr = m.swapLimit(R, R, R, bps, z); uint160 fs = m.swapLimit(S, S, S, bps, z);
        if (z) assertTrue(l >= fa && l >= fr && l >= fs); else assertTrue(l <= fa && l <= fr && l <= fs);
        if (S == A && R == A && bps > 0) assertTrue(z ? l < S : l > S);
    }

    // ---------------------------------------------------------------- slow prices
    /// a swap within the limit pays if the pool's fee is all that comes off, and does not if a hook takes more than the room
    function testFuzz_swapPays(uint256 limit, uint256 sold, uint24 lpFee, uint256 taken, bool z) public view {
        limit = bound(limit, Q96 / 1e6, Q96 * 1e6); sold = bound(sold, 1e14, 1e26); lpFee = uint24(bound(lpFee, 0, 100_000));
        taken = bound(taken, 0, 100_000); // of the hook, in 1e-6
        // the pool fills it at 0.4% better than the limit (in price)
        uint256 out = z ? _in1(sold, uint160(limit)) : FullMath.mulDiv(FullMath.mulDiv(sold, Q96, limit), Q96, limit);
        vm.assume(out > 1e9 && out < 1e37);
        out = out * 1004 / 1000 * (1e6 - lpFee) / 1e6;
        out = out * (1e6 - taken) / 1e6;
        int256 delta = z ? (-int256(sold) << 128) | int256(out) : (int256(out) << 128) | int256(uint256(uint128(int128(-int256(sold)))));
        bool ok = m.swapPays(delta, uint160(limit), lpFee, z);
        if (taken < 3_900) assertTrue(ok);
        if (taken > 4_000) assertFalse(ok);
        assertFalse(m.swapPays(delta, uint160(limit), lpFee, !z), "the other way round nothing came in");
        assertFalse(m.swapPays(0, uint160(limit), lpFee, z));
    }

    function testFuzz_slowPricesFollow(uint256 a, uint256 r, uint256 lo, uint256 hi, uint256 dt, uint16 daily) public view {
        uint160 A = uint160(bound(a, Q96 / 1e6, Q96 * 1e6)); uint160 R = uint160(bound(r, A / 3, uint256(A) * 3));
        uint160 L = uint160(bound(lo, A / 3, A)); uint160 H = uint160(bound(hi, A, uint256(A) * 3));
        dt = bound(dt, 0, 3 days); daily = uint16(bound(daily, 1, 2000));
        (uint160 A2, uint160 L2, uint160 H2) = m.follow(A, L, H, R, dt, daily);
        assertTrue(L2 <= R && R <= H2, "the reference is inside the bounds");
        assertTrue(R >= A ? (A2 >= A && A2 <= R) : (A2 <= A && A2 >= R), "the anchor moves toward the reference, not past it");
        uint256 q = FullMath.mulDiv(A2, 1e18, A); q = q * q / 1e18;
        assertLe(q, 1e18 + uint256(daily) * 1e14 + 1e6); assertGe(q + uint256(daily) * 1e14 + 1e6, 1e18);
        if (dt == 0) assertEq(A2, A);
        if (dt > 15 minutes) { (uint160 A3, uint160 L3, uint160 H3) = m.follow(A, L, H, R, 15 minutes, daily); assertTrue(A3 == A2 && L3 == L2 && H3 == H2, "no more than 15 minutes"); }
    }

    function testFuzz_withinMatchesV7(uint160 a, uint160 b, uint16 bps) public {
        a = uint160(bound(a, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE)); b = uint160(bound(b, a / 2, uint256(a) * 3 / 2 > type(uint160).max ? type(uint160).max : uint256(a) * 3 / 2));
        assertEq(m.within(a, b, bps % 10_000), new PactolusMathV7().within(a, b, bps % 10_000));
    }

    // ---------------------------------------------------------------- oracle veto
    FeedStub[5] f;

    function _oracle(uint256 n) internal returns (PactolusOracleV9) {
        vm.warp(1_800_000_000);
        (address[] memory l, uint32[] memory age) = (new address[](n), new uint32[](n));
        for (uint256 i; i < n; i++) { f[i] = new FeedStub(); (l[i], age[i]) = (address(f[i]), i < 3 ? 90 minutes : 390 minutes); f[i].set(64e8, block.timestamp); }
        return new PactolusOracleV9(l, age, true, 18, 6, 150);
    }

    function _says(PactolusOracleV9 o, bool yes) internal {
        if (!yes) vm.expectRevert(PactolusOracleV9.OracleDisagrees.selector);
        o.check(uint160(uint256(8) * Q96 / 1e6)); // 64 of a 6-decimal stable per 18-decimal asset
    }

    /// feeds that are wrong (either way), broken, old or from the future: with one or two it goes on, with three it stops
    function testFuzz_oracleNeedsMoreThanHalf(uint256 seed, uint256 bad) public {
        PactolusOracleV9 o = _oracle(5);
        assertApproxEqAbs(o.assetPrice(uint160(uint256(8) * Q96 / 1e6)), 64e8, 10);
        bad = bound(bad, 0, 5);
        for (uint256 i; i < bad; i++) {
            FeedStub x = f[(seed % 5 + i) % 5];
            uint256 how = uint256(keccak256(abi.encode(seed, i))) % 6;
            if (how == 0) x.set(66e8, block.timestamp);
            else if (how == 1) x.set(62e8, block.timestamp);
            else if (how == 2) x.setBroken(true);
            else if (how == 3) x.set(64e8, block.timestamp - 390 minutes - 1);
            else if (how == 4) x.set(64e8, block.timestamp + 1);
            else x.set(-64e8, block.timestamp);
        }
        _says(o, bad < 3);
    }

    /// two that agree are not enough, even when nobody disagrees; every feed is held to its own age
    function test_oracleAges() public {
        PactolusOracleV9 o = _oracle(5);
        assertEq(o.minAgree(), 3);
        assertEq(o.feeds()[3].maxAge, 390 minutes);
        vm.warp(block.timestamp + 90 minutes);
        _says(o, true);
        vm.warp(block.timestamp + 1);
        _says(o, false);                     // the last two alone
        f[0].set(64e8, block.timestamp);
        _says(o, true);
        vm.warp(block.timestamp + 300 minutes);
        for (uint256 i; i < 3; i++) f[i].set(64e8, block.timestamp);
        (uint256 agree, uint256 disagree) = o.votes(uint160(uint256(8) * Q96 / 1e6));
        assertEq(agree, 3); assertEq(disagree, 0); // the last two are too old now
        _says(o, true);
        assertEq(_oracle(3).minAgree(), 2); assertEq(_oracle(4).minAgree(), 3);
    }

    function test_oracleSettings() public {
        address[] memory l = new address[](3); uint32[] memory age = new uint32[](3);
        for (uint256 i; i < 3; i++) (l[i], age[i]) = (address(new FeedStub()), 1 hours);
        new PactolusOracleV9(l, age, true, 18, 6, 150);
        vm.expectRevert(PactolusOracleV9.BadConfig.selector); new PactolusOracleV9(l, new uint32[](2), true, 18, 6, 150);
        uint32[] memory more = new uint32[](4); for (uint256 i; i < 4; i++) more[i] = 1 hours;
        vm.expectRevert(PactolusOracleV9.BadConfig.selector); new PactolusOracleV9(l, more, true, 18, 6, 150);
        age[2] = 1 days + 1; vm.expectRevert(PactolusOracleV9.BadConfig.selector); new PactolusOracleV9(l, age, true, 18, 6, 150);
        age[2] = 299; vm.expectRevert(PactolusOracleV9.BadConfig.selector); new PactolusOracleV9(l, age, true, 18, 6, 150);
        (age[2], l[2]) = (300, l[0]); vm.expectRevert(PactolusOracleV9.BadConfig.selector); new PactolusOracleV9(l, age, true, 18, 6, 150);
    }
}
