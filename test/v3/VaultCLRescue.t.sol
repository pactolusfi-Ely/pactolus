// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import "./ExitsCLBase.sol";
import {Vm} from "forge-std/Vm.sol";

/// One of the two tokens cannot be moved any more: withdrawOne() pays the other one and books this one.
contract VaultCLRescueTest is CLBase {
    function setUp() public override { super.setUp(); depBalanced(alice, 100e18); depBalanced(bob, 50e18); }
    function usdcAmount() internal view returns (uint256) { return usdc(10e18); }
    function _t(bool one) internal pure returns (address) { return one ? WHYPE : USDC; }
    function _stop(bool one) internal { vm.mockCallRevert(_t(one), abi.encodeWithSelector(IERC20.transfer.selector), "PAUSED"); vm.mockCallRevert(_t(one), abi.encodeWithSelector(IERC20.transferFrom.selector), "PAUSED"); }
    function _bal(address u, bool one) internal view returns (uint256) { return IERC20(_t(one)).balanceOf(u); }
    function _one(address u, uint256 s, bool pay1) internal returns (uint256 a, uint256 b) { vm.prank(u); return m.withdrawOne(s, pay1, 0, u, false); }
    /// both ranges in use, fees earned and not collected, something idle
    function _busy() internal {
        vm.prank(alice); v.deposit(0, 5e18, 0, alice); keeperFollows(P, 12 minutes); vm.prank(keeper); v.redeploy();
        assertGt(v.limitLiquidity(), 0);
        for (uint256 i; i < 6; i++) { tr.pushTo(shift(P, 60, i % 2 == 0)); } tr.pushTo(P);
        vm.startPrank(alice); IERC20(USDC).transfer(address(v), 30e6); IERC20(WHYPE).transfer(address(v), 1e18); vm.stopPrank();
    }

    function test_normal_withdrawals_fail_then_and_this_one_pays() public {
        for (uint256 k; k < 2; k++) {
            uint256 snap = vm.snapshotState(); bool bad = k == 1; _busy();
            uint256 s = v.balanceOf(bob); uint256 inner = vm.snapshotState(); (uint256 w0, uint256 w1) = wd(bob, s); vm.revertToState(inner);
            _stop(bad); vm.prank(bob); vm.expectRevert(); v.withdraw(s, 0, 0, bob, false);
            uint256 b = _bal(bob, !bad); (uint256 paid, uint256 booked) = _one(bob, s, !bad);
            assertEq(_bal(bob, !bad) - b, paid); assertEq(v.balanceOf(bob), 0);
            assertApproxEqAbs(paid, bad ? w0 : w1, 2, "the working token: as in a normal withdrawal");
            assertEq(m.heldOf(bob, bad), booked);
            assertLe(booked, bad ? w1 : w0); assertGe(booked, (bad ? w1 : w0) * 995 / 1000, "the other one, without uncollected fees");
            vm.prank(bob); vm.expectRevert(); m.claimHeld(bad, bob, false);
            // the token works again
            vm.clearMockedCalls(); m.fetchHeld(0, v.lower(), v.upper(), bad); m.fetchHeld(1, v.limitLower(), v.limitUpper(), bad);
            b = _bal(bob, bad); vm.prank(bob); m.claimHeld(bad, bob, false); assertEq(_bal(bob, bad) - b, booked);
            assertEq(v.held0() + v.held1(), 0);
            vm.prank(bob); vm.expectRevert(PactolusVaultCLBase.NotNeeded.selector); m.claimHeld(bad, bob, false);
            vm.revertToState(snap);
        }
    }
    /// what one holder leaves behind stays his: the others gain no more than their part of its uncollected fees, and lose nothing
    function test_the_others_do_not_get_it() public { _othersGetNothing(false); }
    function test_the_others_do_not_get_it_other_token() public { _othersGetNothing(true); }
    function _othersGetNothing(bool bad) internal {
        _busy(); post(P); v.compound(); uint256 n = nav(P); uint256 t = v.totalSupply(); uint256 s = v.balanceOf(bob);
        _stop(bad); _one(bob, s, !bad);
        assertApproxEqRel(nav(P) * 1e18 / v.totalSupply(), n * 1e18 / t, 1e9);
        vm.clearMockedCalls(); post(P); v.compound(); // collects: not taken for fees
        assertApproxEqRel(nav(P) * 1e18 / v.totalSupply(), n * 1e18 / t, 1e9);
        uint256 h = v.heldOf(bob, bad); assertEq(bad ? v.held1() : v.held0(), h);
        assertLe((bad ? v.owed1() : v.owed0()) + h, _bal(address(v), bad));
        uint256 a = v.balanceOf(alice); wd(alice, a); // she leaves with hers
        uint256 b = _bal(bob, bad); vm.prank(bob); m.claimHeld(bad, bob, false); assertEq(_bal(bob, bad) - b, h);
    }
    function test_newcomer_after_the_pause_gets_nothing_of_it() public {
        _busy(); post(P); v.compound(); uint256 s = v.balanceOf(bob); _stop(false); _one(bob, s, true); vm.clearMockedCalls(); post(P);
        address z = makeAddr("newcomer"); deal(USDC, z, 1e13); deal(WHYPE, z, 1e23);
        vm.startPrank(z); IERC20(USDC).approve(address(v), 1e30); IERC20(WHYPE).approve(address(v), 1e30);
        (uint256 a, uint256 b) = v.getTotalAmounts(); (uint256 g,,) = v.deposit(a * 5, b * 5, 0, z); v.withdraw(g, 0, 0, z, false);
        vm.expectRevert(PactolusVaultCLBase.NotNeeded.selector); m.claimHeld(false, z, false); vm.stopPrank();
        assertLe(val(IERC20(USDC).balanceOf(z), IERC20(WHYPE).balanceOf(z), P), val(1e13, 1e23, P));
    }
    function test_everyone_leaves_this_way_and_is_paid_later() public {
        _busy(); _stop(false); uint256 sa = v.balanceOf(alice); uint256 sb = v.balanceOf(bob);
        (, uint256 x1) = _one(bob, sb / 3, true); (, uint256 y) = _one(alice, sa, true); (, uint256 x2) = _one(bob, sb - sb / 3, true);
        assertEq(v.totalSupply(), 1000); assertEq(v.heldOf(bob, false), x1 + x2);
        int24[4] memory r = [v.lower(), v.upper(), v.limitLower(), v.limitUpper()];
        vm.clearMockedCalls(); m.fetchHeld(0, r[0], r[1], false); m.fetchHeld(1, r[2], r[3], false); m.fetchHeld(0, r[0], r[1], false);
        uint256 a = _bal(alice, false); uint256 b = _bal(bob, false);
        vm.prank(bob); m.claimHeld(false, bob, false); vm.prank(alice); m.claimHeld(false, alice, false);
        assertEq(_bal(bob, false) - b, x1 + x2); assertEq(_bal(alice, false) - a, y); assertEq(v.held0(), 0);
        post(P); uint256 q = usdcAmount(); vm.prank(bob); (uint256 sh, uint256 u0, uint256 u1) = v.deposit(q, 10e18, 0, bob); (uint256 o0, uint256 o1) = wd(bob, sh);
        assertGt(val(o0, o1, P), val(u0, u1, P) * 999 / 1000);
    }
    /// first one token, later the other one; the keeper moves the range in between
    function test_survives_a_new_range_and_a_second_failure() public {
        _busy(); _stop(false); uint256 s = v.balanceOf(bob); _one(bob, s / 2, true); vm.clearMockedCalls();
        uint256 h0 = v.heldOf(bob, false); uint160 far = shift(P, edgeBpsCL() + 260, false);
        for (uint256 i; i < 40; i++) { tr.pushTo(far); keeperFollows(far, 1 hours); }
        int24 l = v.lower(); vm.prank(keeper); v.rebalance(); assertTrue(v.lower() != l);
        assertEq(v.held0(), h0, "collected with the old range");
        _stop(true); s = v.balanceOf(bob); (, uint256 h1) = _one(bob, s, false); vm.clearMockedCalls();
        m.fetchHeld(0, v.lower(), v.upper(), true); m.fetchHeld(1, v.limitLower(), v.limitUpper(), true);
        vm.startPrank(bob); assertEq(m.claimHeld(false, bob, false), h0); assertEq(m.claimHeld(true, bob, false), h1); vm.stopPrank();
        uint256 a = v.balanceOf(alice); wd(alice, a);
    }
    function test_token_that_does_not_even_answer() public {
        _busy(); vm.etch(USDC, hex"60006000fd"); uint256 s = v.balanceOf(bob); uint256 b = _bal(bob, true); (uint256 paid, uint256 booked) = _one(bob, s, true);
        assertEq(_bal(bob, true) - b, paid); assertGt(paid, 0); assertGt(booked, 0);
    }
    /// the failing token burns all gas, answers with a megabyte or with too little: an ordinary gas limit is still enough
    function test_token_that_burns_all_gas_or_answers_nonsense() public {
        bytes[4] memory code = [bytes(hex"fe"), hex"5b5f56", hex"620f42405ff3", hex"601f5ff3"]; _busy();
        for (uint256 k; k < 8; k++) {
            uint256 snap = vm.snapshotState(); bool bad = k % 2 == 1; uint256 s = v.balanceOf(bob); uint256 inner = vm.snapshotState();
            _stop(bad); (uint256 want,) = _one(bob, s, !bad); vm.clearMockedCalls(); vm.revertToState(inner);
            uint256 b = _bal(bob, !bad); uint256 t = v.totalSupply(); vm.etch(_t(bad), code[k / 2]);
            if (k / 2 != 2) { vm.expectEmit(true, false, false, true, address(v)); emit PactolusVaultCLBase.IdleNotBooked(bob, bad, s, t); }
            vm.prank(bob); (uint256 paid, uint256 booked) = m.withdrawOne{gas: 1_000_000}(s, !bad, 0, bob, false);
            assertEq(_bal(bob, !bad) - b, paid); assertEq(paid, want); assertGt(booked, 0); vm.revertToState(snap);
        }
    }
    /// what is not booked because the balance cannot be read stays in the vault and is announced; otherwise nothing is announced
    function test_unread_idle_part_is_announced() public {
        _busy(); uint256 s = v.balanceOf(bob); uint256 snap = vm.snapshotState(); _stop(false); vm.recordLogs(); (, uint256 b1) = _one(bob, s, true); assertEq(_announced(), 0);
        vm.clearMockedCalls(); vm.revertToState(snap); bytes memory c = USDC.code; uint256 idle = _bal(address(v), false) - v.owed0(); uint256 t = v.totalSupply();
        vm.etch(USDC, hex"fe"); vm.recordLogs(); (, uint256 b2) = _one(bob, s, true); assertEq(_announced(), 1); vm.etch(USDC, c);
        assertApproxEqAbs(b1 - b2, idle * s / t, 1); assertEq(_bal(address(v), false) - v.owed0() - v.held0(), idle);
    }
    function _announced() internal returns (uint256 n) {
        Vm.Log[] memory l = vm.getRecordedLogs(); for (uint256 i; i < l.length; i++) if (l[i].topics[0] == PactolusVaultCLBase.IdleNotBooked.selector) n++;
    }
    /// no gas limit makes a readable balance look unreadable
    function test_no_gas_limit_hides_a_good_balance() public {
        _busy(); _stop(false); uint256 s = v.balanceOf(bob); uint256 good;
        for (uint256 g = 100_000; g < 700_000; g += 5_000) {
            uint256 snap = vm.snapshotState(); vm.cool(address(v)); vm.cool(USDC); vm.cool(WHYPE); vm.cool(address(POOL)); vm.recordLogs();
            vm.prank(bob); (bool ok,) = address(v).call{gas: g}(abi.encodeCall(m.withdrawOne, (s, true, 0, bob, false)));
            uint256 n = _announced(); if (ok) { good++; assertEq(n, 0); } vm.revertToState(snap);
        }
        assertGt(good, 20);
    }
    function test_native_minimum_and_strangers() public {
        _stop(false); uint256 s = v.balanceOf(bob); vm.startPrank(bob);
        vm.expectRevert(PactolusVaultCLBase.Slippage.selector); m.withdrawOne(s, true, 1e30, bob, false);
        vm.expectRevert(PactolusVaultCLBase.ZeroShares.selector); m.withdrawOne(0, true, 0, bob, false);
        vm.expectRevert(); m.withdrawOne(s + 1, true, 0, bob, false);
        uint256 e = bob.balance; (uint256 paid,) = m.withdrawOne(s, true, 0, bob, true); assertEq(bob.balance - e, paid); vm.stopPrank();
        vm.prank(keeper); vm.expectRevert(PactolusVaultCLBase.NotNeeded.selector); m.claimHeld(false, keeper, false);
    }
    /// nothing gained by using it while both tokens work, also around a pushed price
    function testFuzz_no_gain_while_both_work(uint256 part, uint16 push, bool down, bool pay1) public {
        _busy(); uint256 s = bound(part, 1e12, v.balanceOf(bob)); uint256 snap = vm.snapshotState();
        tr.pushTo(shift(P, push % 500, down));
        (uint256 a0, uint256 a1) = wd(bob, s); vm.revertToState(snap); tr.pushTo(shift(P, push % 500, down));
        (uint256 paid, uint256 booked) = _one(bob, s, pay1);
        assertLe(pay1 ? booked : paid, a0 + 2); assertLe(pay1 ? paid : booked, a1 + 2);
    }
    /// shares parked for an order: take them back first, that needs neither token
    function test_parked_shares_get_out_too() public {
        address[] memory none; PactolusExitsCL x = new PactolusExitsCL(IFactoryForExits(address(fac)), none, new uint256[](0), makeAddr("second key"));
        uint256 s = v.balanceOf(bob); vm.startPrank(bob); v.approve(address(x), s);
        uint256 id = x.place(address(v), s, 0, shift(P, 500, false), false, 200, 0, 0, 5 minutes, false); vm.stopPrank();
        _stop(false); _stop(true); vm.prank(bob); x.cancel(id); assertEq(v.balanceOf(bob), s);
        vm.clearMockedCalls(); _stop(false); (uint256 paid,) = _one(bob, s, true); assertGt(paid, 0);
    }
}
