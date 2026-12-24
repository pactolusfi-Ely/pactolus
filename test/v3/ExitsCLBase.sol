// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import "./CLBase.sol";
import {PactolusExitsCL, IFactoryForExits} from "../../src/cl/PactolusExitsCL.sol";

/// PactolusExitsCL on a vault of the live HYPE/USDC pool. token0 = USDC, token1 = WHYPE, so the pool's
/// price is HYPE per dollar: it RISES when HYPE falls. A stop for HYPE is an upper line with exit to token0.
abstract contract ExitsCLBase is CLBase {
    PactolusExitsCL x;
    address confirmer = makeAddr("confirmer");

    function setUp() public virtual override {
        super.setUp();
        assertEq(POOL.token0(), USDC);
        (address[] memory c, uint256[] memory m) = (new address[](2), new uint256[](2));
        (c[0], m[0], c[1], m[1]) = (USDC, 5e6, WHYPE, 0.08 ether);
        x = new PactolusExitsCL(IFactoryForExits(address(fac)), c, m, confirmer);
        depBalanced(alice, 100e18);
        depBalanced(bob, 50e18);
        vm.prank(alice); v.approve(address(x), type(uint256).max);
        vm.prank(bob); v.approve(address(x), type(uint256).max);
        vm.label(address(x), "exits");
        skip_(30 minutes);
        round(P);
    }

    // ------------------------------------------------------------------ prices: `bps` is a move of the price itself
    function at(int256 bps) internal view returns (uint160) { return shift(P, uint256(bps < 0 ? -bps : bps), bps < 0); }
    function bpsOf(uint160 p, uint160 q) internal pure returns (int256) { return int256(uint256(p) * p / q * 1e6 / q) / 100 - 10_000; }

    /// one keeper round: the reference takes the largest step toward `goal` the vault accepts, the mark follows
    function round(uint160 goal) internal { round_(goal, 121); }
    function round_(uint160 goal, uint256 secs) internal {
        skip_(secs);
        post_(goal);
        if (x.openOrders(address(v)) > 0) x.follow(address(v));
    }
    function post_(uint160 goal) internal {
        uint160 n = next(goal); uint160 r = v.refSqrtPriceX96(); uint160 avg = v.twapSqrtPrice();
        (, uint16 dev,,,,,,) = v.params();
        (uint160 lo, uint160 hi) = (shift(avg, dev - 1, true), shift(avg, dev - 1, false));
        if (n < r && n < lo) n = lo < r ? lo : r;
        if (n > r && n > hi) n = hi > r ? hi : r;
        vm.prank(keeper);
        try v.postReferencePrice(n) {} catch {}
    }
    function rounds(uint256 n, uint160 goal) internal { for (uint256 i; i < n; i++) round(goal); }

    // ------------------------------------------------------------------ orders
    struct Ask { int256 lo; int256 hi; bool to1; uint16 cost; uint112 minLo; uint112 minHi; uint32 delay; bool native; }
    function ask(int256 lo, int256 hi, bool to1) internal pure returns (Ask memory) { return Ask(lo, hi, to1, 200, 0, 0, 5 minutes, false); }
    function place(address who, uint256 s, Ask memory a) internal returns (uint256 id) {
        (uint160 l, uint160 h) = (a.lo == 0 ? 0 : at(a.lo), a.hi == 0 ? 0 : at(a.hi));
        vm.prank(who);
        id = x.place(address(v), s, l, h, a.to1, a.cost, a.minLo, a.minHi, a.delay, a.native);
    }
    function arm(uint256 id) internal { vm.prank(keeper); x.arm(id); }
    function armNo(uint256 id) internal view returns (uint32 n) { (,,,,,,,,,,, n,,,) = x.orders(id); }
    function parked(uint256 id) internal view returns (uint256 s) { (,, s,,,,,,,,,,,,) = x.orders(id); }
    function armedAt(uint256 id) internal view returns (uint64 t) { (,,,,,,, t,,,,,,,) = x.orders(id); }
    function yesAt(uint256 id) internal view returns (uint64 t) { (,,,,,,,,,,,,, t,) = x.orders(id); }
    function sayYes(uint256 id, uint32 n) internal {
        (uint256[] memory ids, uint32[] memory arms) = (new uint256[](1), new uint32[](1));
        (ids[0], arms[0]) = (id, n);
        vm.prank(confirmer); x.confirm(ids, arms);
    }
    function yes(uint256 id) internal { sayYes(id, armNo(id)); }
    function fire(uint256 id) internal returns (uint256, uint256) { yes(id); vm.prank(keeper); return x.fire(id); }
    function noFire(uint256 id, bytes4 e) internal { vm.prank(keeper); vm.expectRevert(e); x.fire(id); }

    /// bob's stop: HYPE 2% down. It falls 3%, everything follows, armed, confirmed, delay over
    function readyStop(Ask memory a) internal returns (uint256 id) {
        a.hi = 200;
        id = place(bob, v.balanceOf(bob), a);
        tr.pushTo(at(300));
        rounds(20, sp());
        arm(id);
        round(sp()); round(sp()); round(sp());
        yes(id);
    }
    function readyStop() internal returns (uint256) { return readyStop(ask(0, 0, false)); }

    function emptyHanded() internal view {
        assertEq(IERC20(USDC).balanceOf(address(x)), 0);
        assertEq(IERC20(WHYPE).balanceOf(address(x)), 0);
        assertEq(address(x).balance, 0);
    }
    /// in USDC at price p
    function usd(uint256 a0, uint256 a1, uint160 p) internal pure returns (uint256) { return a0 + (a1 << 96) / p * (1 << 96) / p; }
    /// everything `u` holds outside the vault
    function wealth(address u, uint160 p) internal view returns (uint256) { return usd(IERC20(USDC).balanceOf(u), IERC20(WHYPE).balanceOf(u) + u.balance, p); }
    function shareUsd(uint256 s, uint160 p) internal view returns (uint256) { (uint256 a, uint256 b) = v.getTotalAmounts(); return usd(a, b, p) * s / v.totalSupply(); }
    /// HYPE `bps` below the start, as a pool price
    function hypeDown(uint256 bps) internal view returns (uint160) { return uint160(uint256(P) * 1e9 / root((10_000 - bps) * 1e14)); }
    function root(uint256 y) internal pure returns (uint256 z) { z = y; uint256 q = y / 2 + 1; while (q < z) { z = q; q = (y / q + q) / 2; } }
}
