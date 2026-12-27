// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {PactolusHyperPrice} from "../../src/PactolusHyperPrice.sol";
import {PactolusCheckV9} from "../../src/PactolusCheckV9.sol";
import {Core, MockClock, MockRead} from "./CoreMocks.sol";

contract AnyVault { address public keeper = address(0xBEEF); }
contract NextCheck { bool public no; uint160 public want; error Never(); function set(bool x, uint160 w) external { (no, want) = (x, w); }
    function check(uint160 p) external view returns (uint160) { if (no || (want != 0 && p != want)) revert Never(); return 5; } }

/// Hyperliquid's price in a contract, with stand-ins for the reads. HYPE is perp 159 here, with 2 size decimals: a raw price
/// has 4 decimals. The pool is HYPE (18 decimals, token0) against a stablecoin with 6.
contract HyperPriceTest is Test {
    uint32 constant PERP = 159;
    uint32 constant AGE = 3 minutes;
    uint32 constant SPAN = 2 minutes;
    uint32 constant WINDOW = 8 minutes;
    PactolusHyperPrice h;

    function setUp() public {
        Core.install();
        vm.warp(uint256(WINDOW) * 3_000_000); // the start of a slot
        h = new PactolusHyperPrice(_config());
        _set(64e4);
    }

    // ---------------------------------------------------------------- helpers
    function _config() internal pure returns (PactolusHyperPrice.Config memory) {
        return PactolusHyperPrice.Config(PERP, 2, true, 18, 6, AGE, SPAN, 200, 100, address(0));
    }
    function _set(uint256 raw) internal { Core.price(PERP, raw, raw); }
    function _wait(uint256 s) internal { vm.warp(vm.getBlockTimestamp() + s); }
    function _refresh(uint256 raw) internal { _set(raw); h.refresh(); }
    /// refreshed often enough for `s` seconds, always at this price
    function _hold(uint256 raw, uint256 s) internal { for (uint256 t; t < s; t += 60) { _wait(60); _refresh(raw); } }
    function _root(uint256 x) internal pure returns (uint256 z) { z = x; uint256 y = x / 2 + 1; while (y < z) { z = y; y = (x / y + y) / 2; } }
    /// sqrt price of the HYPE/USDC pool at `usd` dollars with 4 decimals: sqrt(usd / 1e4 * 1e6 / 1e18) * 2^96
    function _sp(uint256 usd) internal pure returns (uint160) { return uint160(_root((usd << 192) / 1e16)); }
    function _passes(uint256 usd) internal view returns (bool ok, bytes4 why) {
        try h.check(_sp(usd)) returns (uint160 r) { assertEq(r, 0); ok = true; } catch (bytes memory e) { why = bytes4(e); }
    }
    function _yes(uint256 usd) internal view { (bool ok,) = _passes(usd); assertTrue(ok, "should pass"); }
    function _no(uint256 usd, bytes4 why) internal view { (bool ok, bytes4 w) = _passes(usd); assertFalse(ok, "should not pass"); assertEq(w, why); }
    function _state() internal view returns (bytes32) { return keccak256(abi.encode(vm.load(address(h), 0), vm.load(address(h), bytes32(uint256(1))))); }
    /// refresh fails like this, and nothing is stored
    function _refused(bytes4 why) internal {
        bytes32 before = _state();
        (bool ok, bytes memory e) = address(h).call(abi.encodeCall(h.refresh, ()));
        assertFalse(ok);
        assertEq(bytes4(e), why);
        assertEq(_state(), before, "nothing stored");
    }

    // ---------------------------------------------------------------- units, worked out by hand
    /// $64.00 for 1 HYPE: 64e6 / 1e18 = 6.4e-11 per unit; its root is 8e-6; times 2^96 (79228162514264337593543950336)
    /// = 633825300114114700748351.6. Turned round, 1 / 8e-6 = 125000: 9903520314283042199192993792000000.
    function test_units_hype() public {
        assertApproxEqAbs(h.assetPrice(633825300114114700748351), 64e18, 1e6);
        PactolusHyperPrice.Config memory c = _config();
        c.assetIs0 = false;
        PactolusHyperPrice other = new PactolusHyperPrice(c);
        assertApproxEqAbs(other.assetPrice(9903520314283042199192993792000000), 64e18, 1e6);
        h.refresh();
        (uint256 low, uint256 high,,) = h.recent();
        assertEq(low, 64e18); // raw 640000 with 6 - 2 = 4 decimals
        assertEq(high, 64e18);
    }

    /// Bitcoin, 5 size decimals: a raw price has one decimal. $49,000.0 = 490000 raw. Token with 8 decimals against 6:
    /// 49000e6 / 1e8 = 490; its root is 22.135943621178654; times 2^96 = 1753790138625335518304896610987.
    function test_units_bitcoin() public {
        PactolusHyperPrice b = new PactolusHyperPrice(PactolusHyperPrice.Config(3, 5, true, 8, 6, AGE, SPAN, 200, 100, address(0)));
        Core.price(3, 490000, 490010);
        b.refresh();
        (uint256 low, uint256 high,,) = b.recent();
        assertEq(low, 49_000e18);
        assertEq(high, 49_001e18);
        assertApproxEqRel(b.assetPrice(uint160(_root(uint256(490) << 192))), 49_000e18, 1e4);
        assertApproxEqRel(b.assetPrice(1753790138625335518304896610987), 49_000e18, 1e4);
        // a cheap one: 0 size decimals, raw 12 = $0.000012, 18 decimals against 6: 12 / 1e18
        PactolusHyperPrice k = new PactolusHyperPrice(PactolusHyperPrice.Config(7, 0, true, 18, 6, AGE, SPAN, 200, 100, address(0)));
        Core.price(7, 12, 12);
        k.refresh();
        (low,,,) = k.recent();
        assertEq(low, 12e12);
        assertApproxEqRel(k.assetPrice(uint160(_root((uint256(12) << 192) / 1e18))), 12e12, 1e10);
    }

    /// any price, any decimals, either order: a pool at Hyperliquid's price passes, one 3% away does not
    function testFuzz_units(uint64 raw, uint8 sz, uint8 dec, uint8 stable, bool is0) public {
        (sz, dec, stable) = (uint8(bound(sz, 0, 6)), uint8(bound(dec, 6, 18)), uint8(bound(stable, 6, 18)));
        raw = uint64(bound(raw, 1000, 1e13));
        PactolusHyperPrice x = new PactolusHyperPrice(PactolusHyperPrice.Config(PERP, sz, is0, dec, stable, AGE, SPAN, 200, 100, address(0)));
        Core.price(PERP, raw, raw);
        x.refresh();
        _wait(SPAN);
        x.refresh();
        // dollars per asset = raw / 10^(6 - sz); in units of the tokens: raw * 10^stable / 10^(6 - sz + dec)
        for (uint256 i; i < 3; i++) {
            uint256 r = uint256(raw) * (i == 0 ? 1000 : i == 1 ? 1030 : 970);
            (uint256 num, uint256 den) = (r * 10 ** (uint256(stable) + sz), 10 ** (uint256(dec) + 9));
            if (!is0) (num, den) = (den, num);
            uint256 sp = num < den ? _root(num * 2 ** 128 / den * 2 ** 64) : _root(num * 2 ** 64 / den) << 64;
            vm.assume(sp > 1e9 && sp < type(uint160).max / 2); // coarser than the test's own root, or no pool price
            (bool ok, bytes memory e) = address(x).staticcall(abi.encodeCall(x.check, (uint160(sp))));
            if (i == 0) assertTrue(ok);
            else { assertFalse(ok); assertEq(bytes4(e), PactolusHyperPrice.HyperDisagrees.selector); }
        }
    }

    // ---------------------------------------------------------------- the band
    function test_band() public {
        h.refresh();
        _wait(SPAN);
        h.refresh();
        _yes(64e4); _yes(65_27e2); _yes(62_73e2); // 64 +- 2% = 62.72 to 65.28
        _no(65_29e2, PactolusHyperPrice.HyperDisagrees.selector);
        _no(62_71e2, PactolusHyperPrice.HyperDisagrees.selector);
        _no(0, PactolusHyperPrice.HyperDisagrees.selector);
        // mark and oracle price both count: the band is measured from the further one on each side
        Core.price(PERP, 64_60e2, 64_00e2);
        h.refresh();
        (uint256 low, uint256 high,,) = h.recent();
        assertEq(low, 64e18); assertEq(high, 646e17);
        _no(63_30e2, PactolusHyperPrice.HyperDisagrees.selector); // 2% under 64.60 is 63.31
        _yes(63_32e2); _yes(65_27e2);
    }

    /// The pool passes exactly when it is within the band of every price that counts.
    function testFuzz_band(uint256[6] memory raws, uint256 pool) public {
        uint256 lo = type(uint256).max; uint256 hi;
        for (uint256 i; i < 6; i++) {
            raws[i] = bound(raws[i], 62e4, 66e4);
            if (raws[i] < lo) lo = raws[i];
            if (raws[i] > hi) hi = raws[i];
            _wait(30);
            _refresh(raws[i]);
        }
        pool = bound(pool, 60e4, 68e4);
        uint256 p = h.assetPrice(_sp(pool)) / 1e14 + 1; // the root rounds down
        (uint256 a, uint256 b) = (p * 10_000, hi * 9_800);
        vm.assume(a > b + 10_000 || a + 10_000 < b);
        b = lo * 10_200;
        vm.assume(a > b + 10_000 || a + 10_000 < b);
        (bool ok,) = _passes(pool);
        assertEq(ok, p * 10_000 >= hi * 9_800 && p * 10_000 <= lo * 10_200);
    }

    /// More refreshes, by anybody, at any time, at any true price, never turn a no about this pool price into a yes,
    /// once there are two prices far enough apart.
    function testFuzz_moreRefreshesNeverHelp(uint256 a, uint256 b, uint256 pool, uint256 n) public {
        _hold(64e4, 4 minutes);
        pool = bound(pool, 60e4, 68e4);
        (bool before,) = _passes(pool);
        n = bound(n, 1, 20);
        for (uint256 i; i < n; i++) _refresh(bound(uint256(keccak256(abi.encode(a, b, i))), 50e4, 80e4));
        (bool later,) = _passes(pool);
        assertTrue(before || !later);
    }

    // ---------------------------------------------------------------- time
    function test_waitsForTwoMoments() public {
        _no(64e4, PactolusHyperPrice.NoHyperPrice.selector);
        for (uint256 i; i < 5; i++) h.refresh(); // one moment, stored five times
        _no(64e4, PactolusHyperPrice.TooFewMoments.selector);
        _wait(SPAN - 1);
        h.refresh();
        _no(64e4, PactolusHyperPrice.TooFewMoments.selector);
        _wait(1);
        _no(64e4, PactolusHyperPrice.TooFewMoments.selector); // waiting is not enough either
        h.refresh();
        _yes(64e4);
    }

    function test_getsTooOld() public {
        _hold(64e4, 4 minutes);
        _wait(AGE);
        _yes(64e4);
        _wait(1);
        _no(64e4, PactolusHyperPrice.NoHyperPrice.selector);
        _wait(30 days);
        _no(64e4, PactolusHyperPrice.NoHyperPrice.selector);
        h.refresh(); // back after a long time: what was before does not count
        _no(64e4, PactolusHyperPrice.TooFewMoments.selector);
        _wait(SPAN);
        h.refresh();
        _yes(64e4);
    }

    /// a price counts for at least one window, and is gone after two; whoever refreshes in time never has to wait
    function testFuzz_lookBack(uint256 start, uint256 step) public {
        _wait(bound(start, 0, 2 * WINDOW));
        step = bound(step, 1, AGE);
        _refresh(60e4);
        uint256 t0 = vm.getBlockTimestamp();
        uint256 warm;
        while (vm.getBlockTimestamp() < t0 + 3 * uint256(WINDOW)) {
            _wait(step);
            _refresh(64e4);
            uint256 age = vm.getBlockTimestamp() - t0;
            (uint256 low,, uint256 first, uint256 last) = h.recent();
            if (age <= WINDOW) assertEq(low, 60e18, "still counts");
            if (age >= 2 * WINDOW) assertEq(low, 64e18, "gone");
            if (age >= SPAN + AGE) { warm++; assertGe(last - first, SPAN, "always two moments"); }
            vm.warp(vm.getBlockTimestamp());
        }
        assertGt(warm, 0);
    }

    /// low and high are kept across the edge between two slots, whichever of the two is the further one
    function test_acrossSlots() public {
        uint256[4] memory a = [uint256(64e4), 64e4, 63e4, 65e4];
        uint256[4] memory b = [uint256(63e4), 65e4, 64e4, 64e4];
        for (uint256 i; i < 4; i++) {
            _wait(10 * uint256(WINDOW) - 1 - vm.getBlockTimestamp() % WINDOW); // the last second of a slot
            _refresh(a[i]);
            _wait(1);
            _refresh(b[i]);
            (uint256 low, uint256 high, uint256 first, uint256 last) = h.recent();
            assertEq(low, (a[i] < b[i] ? a[i] : b[i]) * 1e14);
            assertEq(high, (a[i] > b[i] ? a[i] : b[i]) * 1e14);
            assertEq(last - first, 1);
        }
    }

    // ---------------------------------------------------------------- what refresh refuses
    function test_attack_noAccessList() public {
        _hold(64e4, 4 minutes);
        Core.MARK.setMode(MockRead.Mode.Undeclared);
        _refused(PactolusHyperPrice.NoRead.selector);
        Core.MARK.setMode(MockRead.Mode.Ok);
        Core.ORACLE.setMode(MockRead.Mode.Undeclared); // only one of the two declared
        _refused(PactolusHyperPrice.NoRead.selector);
    }

    function test_badReads() public {
        for (uint256 side; side < 2; side++) {
            MockRead r = side == 0 ? Core.MARK : Core.ORACLE;
            for (uint256 m = 1; m <= uint256(MockRead.Mode.Fail); m++) {
                r.setMode(MockRead.Mode(m));
                uint256 g = gasleft();
                _refused(PactolusHyperPrice.NoRead.selector);
                assertLt(g - gasleft(), 300_000, "a bad read cannot burn everything");
            }
            r.setMode(MockRead.Mode.Ok);
            r.setPrice(PERP, 0);
            _refused(PactolusHyperPrice.NoRead.selector);
            r.setPrice(PERP, uint256(type(uint64).max) + 1 + 64e4);
            _refused(PactolusHyperPrice.NoRead.selector);
            r.setPrice(PERP, 64e4);
        }
        h.refresh();
        // both zero: no gap, but no price either
        Core.price(PERP, 0, 0);
        _refused(PactolusHyperPrice.NoRead.selector);
    }

    /// mainnet today: nothing lives at these addresses
    function test_noReadsOnThisChain() public {
        vm.etch(address(0x806), "");
        _refused(PactolusHyperPrice.NoRead.selector);
        vm.etch(address(0xE15), "");
        _refused(bytes4(0));
        _no(64e4, PactolusHyperPrice.NoHyperPrice.selector);
    }

    function test_attack_staleData() public {
        Core.CLOCK.set(0, 3_001, 0);
        _refused(MockClock.NotLive.selector);
        for (uint8 s = 1; s < 4; s++) { Core.CLOCK.set(s, 100, 0); _refused(MockClock.NotLive.selector); }
        Core.CLOCK.set(0, 0, -5_001); // says it is live, but its time is not now
        _refused(PactolusHyperPrice.ClockGap.selector);
        Core.CLOCK.set(0, 0, 5_001);
        _refused(PactolusHyperPrice.ClockGap.selector);
        Core.CLOCK.set(0, 3_000, 0);
        h.refresh();
    }

    function test_markFarFromOracle() public {
        uint256[4] memory mark = [uint256(64_65e2), 63_35e2, 57_00e2, 110_00e2];
        for (uint256 i; i < 4; i++) { Core.price(PERP, mark[i], 64e4); _refused(PactolusHyperPrice.MarkOffOracle.selector); }
        Core.price(PERP, 64_64e2, 64e4); // exactly 1%
        h.refresh();
    }

    /// with any amount of gas: all of it is done, or nothing
    function testFuzz_attack_lowGas(uint256 gas_) public {
        gas_ = bound(gas_, 1_000, 120_000);
        bytes32 before = _state();
        (bool ok,) = address(h).call{gas: gas_}(abi.encodeCall(h.refresh, ()));
        if (!ok) { assertEq(_state(), before); return; }
        (uint256 low, uint256 high, uint256 first, uint256 last) = h.recent();
        assertTrue(low == 64e18 && high == 64e18 && first == block.timestamp && last == first);
    }

    // ---------------------------------------------------------------- a price that moved for a moment
    /// The market stands at 64 and jumps to 70 for a moment. Whoever stores that moment gets no yes at 70, whether others
    /// refresh or not; only that nothing passes for a while.
    function test_attack_oneMoment() public {
        _hold(64e4, 4 minutes);
        for (uint256 i; i < 50; i++) _refresh(70e4);
        _no(70e4, PactolusHyperPrice.HyperDisagrees.selector);
        _no(64e4, PactolusHyperPrice.HyperDisagrees.selector);
        // after two windows without it all is well
        _hold(64e4, 2 * WINDOW);
        _yes(64e4);
        // nobody has refreshed for long: the moment is stored first, then the price is back
        _wait(1 days);
        _refresh(70e4);
        _wait(SPAN);
        _no(70e4, PactolusHyperPrice.TooFewMoments.selector);
        _refresh(64e4);
        _no(70e4, PactolusHyperPrice.HyperDisagrees.selector);
    }

    // ---------------------------------------------------------------- behind the two keys
    function test_attack_bothKeysLie() public {
        (address admin, address signer) = (makeAddr("admin"), makeAddr("signer"));
        AnyVault v = new AnyVault();
        PactolusCheckV9 without = new PactolusCheckV9(admin, signer, address(0), 1 days, 15 minutes, 100);
        PactolusCheckV9 with_ = new PactolusCheckV9(admin, signer, address(h), 1 days, 15 minutes, 100);
        _hold(64e4, 4 minutes);
        (address[] memory a, uint160[] memory p) = (new address[](1), new uint160[](1));
        (a[0], p[0]) = (address(v), _sp(50e4));
        vm.startPrank(signer);
        without.post(a, p, uint64(vm.getBlockTimestamp()));
        with_.post(a, p, uint64(vm.getBlockTimestamp()));
        vm.stopPrank();
        (bool ok,) = without.passes(address(v), _sp(50e4));
        assertTrue(ok, "two keys can agree on any price");
        bytes4 why;
        (ok, why) = with_.passes(address(v), _sp(50e4));
        assertFalse(ok);
        assertEq(why, PactolusHyperPrice.HyperDisagrees.selector);
        // and at the true price all three say yes, but only while the second key does
        p[0] = _sp(64e4);
        _wait(1);
        vm.prank(signer);
        with_.post(a, p, uint64(vm.getBlockTimestamp()));
        (ok,) = with_.passes(address(v), _sp(64e4));
        assertTrue(ok);
        vm.prank(admin);
        with_.removeSigner();
        (ok, why) = with_.passes(address(v), _sp(64e4));
        assertEq(why, PactolusCheckV9.NoFreshPrice.selector);
    }

    function test_nextCheckMustAgreeToo() public {
        NextCheck n = new NextCheck();
        PactolusHyperPrice.Config memory c = _config();
        c.next = address(n);
        h = new PactolusHyperPrice(c);
        _hold(64e4, 4 minutes);
        n.set(false, _sp(64e4)); // it is asked about the same price
        _yes(64e4);
        n.set(true, 0);
        _no(64e4, NextCheck.Never.selector);
        _no(70e4, PactolusHyperPrice.HyperDisagrees.selector);
        n.set(false, 0);
        _no(70e4, PactolusHyperPrice.HyperDisagrees.selector); // its yes does not replace ours
    }

    function test_settings() public {
        PactolusHyperPrice.Config[12] memory c;
        for (uint256 i; i < 12; i++) c[i] = _config();
        c[0].szDecimals = 7; c[1].assetDecimals = 19; c[2].stableDecimals = 19; c[3].maxAge = 59; c[4].maxAge = 901; c[5].minSpan = 59;
        c[6].minSpan = 901; c[7].bandBps = 49; c[8].bandBps = 501; c[9].maxGapBps = 9; c[10].maxGapBps = 201; c[11].next = address(1234);
        for (uint256 i; i < 12; i++) { vm.expectRevert(PactolusHyperPrice.BadConfig.selector); new PactolusHyperPrice(c[i]); }
        assertEq(h.window(), WINDOW);
    }
}
