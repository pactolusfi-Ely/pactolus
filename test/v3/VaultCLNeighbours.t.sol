// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import "./ExitsCLBase.sol";

/// Several vaults on the same pool, some with the same ranges.
contract VaultCLNeighboursTest is CLBase {
    PactolusVaultCL[4] w; uint256[4] s;
    function setUp() public override {
        super.setUp(); w[0] = v;
        for (uint256 i = 1; i < 4; i++) { PactolusVaultCLBase.Init memory q = init(sp()); if (i == 3) q.rangeWidth = 2400; vm.prank(owner); w[i] = fac.createVault(q); }
        for (uint256 i; i < 4; i++) {
            (uint256 q, uint256 h) = (usdc((i + 1) * 20e18), (i + 1) * 20e18);
            vm.startPrank(alice); IERC20(USDC).approve(address(w[i]), 1e30); IERC20(WHYPE).approve(address(w[i]), 1e30); (s[i],,) = w[i].deposit(q, h, 0, alice); vm.stopPrank();
        }
        assertEq(w[0].lower(), w[1].lower());
    }
    function _nav(uint256 i) internal view returns (uint256) { (uint256 a, uint256 b) = w[i].getTotalAmounts(); return val(a, b, P); }
    function _others(uint256 skip) internal view returns (uint256[4] memory n) { for (uint256 i; i < 4; i++) if (i != skip) n[i] = _nav(i); }
    function _same(uint256[4] memory a, uint256[4] memory b) internal pure { for (uint256 i; i < 4; i++) assertEq(a[i], b[i]); }

    function test_what_one_vault_does_leaves_the_others_alone() public {
        uint256[4] memory n = _others(1);
        vm.prank(alice); w[1].withdraw(s[1] / 2, 0, 0, alice, false); w[1].compound(); w[1].claimFees();
        vm.prank(alice); PactolusVaultCLModule(address(w[1])).withdrawOne(s[1] / 4, true, 0, alice, false);
        _same(n, _others(1)); assertGt(w[1].heldOf(alice, false), 0);
        for (uint256 i; i < 4; i++) if (i != 1) { assertEq(w[i].heldOf(alice, false), 0); assertEq(w[i].held0(), 0); }
        vm.prank(address(w[0])); vm.expectRevert(PactolusVaultCLBase.BadCallback.selector); w[1].uniswapV3MintCallback(1, 1, "");
        vm.prank(address(POOL)); vm.expectRevert(PactolusVaultCLBase.BadCallback.selector); w[1].uniswapV3SwapCallback(1, 1, "");
        for (uint256 i; i < 4; i++) { uint256 b = w[i].balanceOf(alice); vm.prank(alice); w[i].withdraw(b, 0, 0, alice, false); }
    }
    /// all follow a 7% move and take a new range one after the other in the same block; nobody loses more than the usual swap
    function test_all_move_together() public {
        uint160 far = shift(P, edgeBpsCL() + 260, false);
        for (uint256 k; k < 500; k++) {
            tr.pushTo(far); skip_(150);
            for (uint256 i; i < 4; i++) { v = w[i]; uint160 x = next(far); vm.prank(keeper); try v.postReferencePrice(x) {} catch {} }
        }
        uint256 moved;
        for (uint256 i; i < 4; i++) {
            (uint256 a, uint256 b) = w[i].getTotalAmounts(); uint256 n = val(a, b, far); int24 l = w[i].lower();
            vm.prank(keeper); try w[i].rebalance() { moved++; assertTrue(w[i].lower() != l); } catch {}
            (a, b) = w[i].getTotalAmounts(); assertGe(val(a, b, far), n * 995 / 1000);
        }
        assertGe(moved, 3); assertEq(w[0].lower(), w[1].lower());
        for (uint256 i; i < 4; i++) { vm.prank(alice); w[i].withdraw(s[i], 0, 0, alice, false); }
    }
    /// orders of all vaults in one contract: each fires for its own vault only
    function test_orders_side_by_side() public {
        address sk = makeAddr("second key"); address[] memory none; PactolusExitsCL x = new PactolusExitsCL(IFactoryForExits(address(fac)), none, new uint256[](0), sk);
        for (uint256 i; i < 4; i++) { vm.startPrank(alice); w[i].approve(address(x), 1e40); x.place(address(w[i]), s[i], 0, shift(P, 250, false), false, 200, 0, 0, 5 minutes, false); vm.stopPrank(); }
        uint160 to = shift(P, 350, false); tr.pushTo(to);
        for (uint256 k; k < 40; k++) { skip_(150); for (uint256 i; i < 4; i++) { v = w[i]; uint160 y = next(to); vm.prank(keeper); try v.postReferencePrice(y) {} catch {} x.follow(address(v)); } }
        uint256[] memory ids = new uint256[](4); uint32[] memory arms = new uint32[](4);
        for (uint256 i; i < 4; i++) { vm.prank(keeper); x.arm(i); (ids[i], arms[i]) = (i, 1); }
        for (uint256 k; k < 2; k++) { skip_(150); for (uint256 i; i < 4; i++) { v = w[i]; uint160 y = next(to); vm.prank(keeper); v.postReferencePrice(y); } }
        vm.prank(sk); x.confirm(ids, arms);
        for (uint256 i; i < 4; i++) {
            tr.pushTo(to); // the market evens out what the sale before it moved
            uint256 b = IERC20(USDC).balanceOf(alice); (uint256 a0, uint256 a1) = w[i].getTotalAmounts();
            vm.prank(keeper); x.fire(i); assertGe(CLMath.in1(IERC20(USDC).balanceOf(alice) - b, to) * 1000, val(a0, a1, to) * 980);
            assertEq(w[i].balanceOf(address(x)), 0);
        }
    }
}
