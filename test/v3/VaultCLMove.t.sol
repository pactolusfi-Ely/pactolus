// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import "./CLBase.sol";

/// The slow prices follow the reference only as far as the pool's own 30-minute average goes too.
contract VaultCLMoveTest is CLBase {
    uint160 M;
    /// a range that may be moved: the market has walked away from its middle and stays at M
    function _edge(uint256 bps, bool down) internal {
        depBalanced(alice, 200e18);
        for (uint256 i = 1; i <= 24; i++) { uint160 s = shift(P, bps * i / 24, down); tr.pushTo(s); keeperFollows(s, 1 hours); }
        M = sp(); v.compound();
    }
    /// the reference as far off the average as it goes, by short pushes that are undone at once
    function _walkRef(bool down) internal {
        uint160 lie = shift(M, BAND - 4, down);
        for (uint256 i; i < 20; i++) { skip_(121); tr.pushTo(shift(lie, 2, down)); uint160 x = next(lie); vm.prank(keeper); try v.postReferencePrice(x) {} catch {} tr.pushTo(M); }
        assertFalse(CLMath.within(v.twapSqrtPrice(), v.refSqrtPriceX96(), BAND - 15), "it did not get there");
    }
    function _slow() internal view returns (uint160[3] memory) { return [v.anchorSqrtPriceX96(), v.recentLowSqrtPriceX96(), v.recentHighSqrtPriceX96()]; }
    /// A reference kept away from the market for hours: the slow prices come to the market and go no further
    function test_slow_prices_stop_at_the_market_while_the_reference_is_away() public {
        for (uint256 d; d < 2; d++) for (uint256 push; push < 2; push++) {
            uint256 q = vm.snapshotState(); bool down = d == 1; _edge(900, down); _walkRef(down); uint160 r = v.refSqrtPriceX96(); uint160[3] memory a = _slow();
            for (uint256 i; i < 400; i++) { skip_(14 minutes); if (push == 1) tr.pushTo(r); vm.prank(keeper); v.postReferencePrice(r); tr.pushTo(M); }
            uint160[3] memory b = _slow(); uint160 z = v.twapSqrtPrice(); // the far one of low and high is the reference itself: a new one counts at once
            assertEq(b[0], z); assertEq(b[down ? 2 : 1], z); assertEq(b[down ? 1 : 2], r); assertTrue(a[0] != z); assertTrue(CLMath.within(M, z, 5));
            vm.revertToState(q);
        }
    }
    /// reference ahead of the average or the average ahead of the reference: the nearer one leads, and between the two nothing moves
    function test_the_nearer_of_reference_and_average_leads() public {
        PactolusMathCL c = v.math(); uint160 a = P; uint256 day = 2000; uint160 far = shift(a, 30, false); uint160 near = shift(a, 5, false); uint160 below = shift(a, 5, true);
        (uint160 x, uint160 lo, uint160 hi) = c.followAverage(a, a, a, far, near, 15 minutes, day); assertEq(x, near); assertEq(lo, near); assertEq(hi, far);
        (x, lo, hi) = c.followAverage(a, a, a, near, far, 15 minutes, day); assertEq(x, near); assertEq(lo, near); assertEq(hi, near);
        (x, lo, hi) = c.followAverage(a, a, a, far, below, 15 minutes, day); assertEq(x, a); assertEq(lo, a); assertEq(hi, far);
        (x, lo, hi) = c.followAverage(a, a, a, below, far, 15 minutes, day); assertEq(x, a); assertEq(lo, below); assertEq(hi, a);
        far = shift(a, 1000, false); (x, lo, hi) = c.followAverage(a, a, far, below, shift(a, 9, true), 15 minutes, day); assertEq(x, below); assertEq(lo, below); assertLt(hi, far); assertGt(hi, a);
        (x, lo,) = c.followAverage(a, a, a, far, far, 5 days, 50); assertEq(x, c.leak(a, far, 15 minutes, 50)); assertEq(lo, c.leak(a, far, 15 minutes, 200));
    }
    /// hours without a post are not made up for by the next one
    function test_one_post_counts_for_a_quarter_of_an_hour() public {
        depBalanced(alice, 100e18); keeperFollows(P, 600); uint160 x = shift(P, 45, false); tr.pushTo(x); skip_(40 minutes);
        uint256[4] memory t = [uint256(5 minutes), 15 minutes, 16 minutes, 3 days]; uint160[4] memory a;
        for (uint256 i; i < 4; i++) { uint256 q = vm.snapshotState(); vm.prank(keeper); v.postReferencePrice(x); skip_(t[i]); uint160 b = v.anchorSqrtPriceX96(); vm.prank(keeper); v.postReferencePrice(x); a[i] = v.anchorSqrtPriceX96() - b; vm.revertToState(q); }
        assertGt(a[0], 0); assertGt(a[1], a[0]); assertEq(a[2], a[1]); assertEq(a[3], a[1]);
    }
    /// no way out asks for the average, the reference or the outside check
    function test_every_way_out_without_an_average() public {
        depBalanced(alice, 100e18); depBalanced(bob, 100e18); uint256 s = v.balanceOf(bob);
        vm.mockCallRevert(address(POOL), abi.encodeWithSelector(IRamsesV3Pool.observe.selector), "OLD");
        vm.prank(keeper); vm.expectRevert(); v.postReferencePrice(P); skip_(30 days); tr.pushTo(shift(P, 4000, true));
        vm.startPrank(bob); v.withdraw(s / 4, 0, 0, bob, false); (, uint256 b0) = m.withdrawOne(s / 4, true, 0, bob, false); (, uint256 b1) = m.withdrawOne(s / 4, false, 0, bob, false);
        m.fetchHeld(0, v.lower(), v.upper(), true); m.fetchHeld(0, v.lower(), v.upper(), false);
        assertEq(m.claimHeld(false, bob, false), b0); assertEq(m.claimHeld(true, bob, false), b1); v.withdraw(v.balanceOf(bob), 0, 0, bob, true); vm.stopPrank();
        v.claimFees();
    }
    function test_starting_distance_is_bounded() public {
        PactolusVaultCLBase.Init memory q = init(sp()); vm.startPrank(owner);
        q.maxDeviationBps = 99; vm.expectRevert(PactolusVaultCLBase.BadConfig.selector); fac.createVault(q);
        q.maxDeviationBps = 301; vm.expectRevert(PactolusVaultCLBase.BadConfig.selector); fac.createVault(q);
        q.maxDeviationBps = 300; (, uint16 d,,,,,,) = fac.createVault(q).params(); assertEq(d, 300); vm.stopPrank();
    }
}
