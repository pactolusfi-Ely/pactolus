// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import "./ExitsCLBase.sol";

interface IPoolFee { function setFee(uint24) external; }

/// takes the native coin only while `open`; can also burn all gas it gets
contract PickyOwner {
    uint256 public mode; // 0 refuses, 1 takes it, 2 burns gas, 3 calls back
    PactolusExitsCL x; uint256 id;
    function set(uint256 m) external { mode = m; }
    function place(PactolusExitsCL _x, PactolusVaultCL v, uint256 s, uint160 hi) external returns (uint256) {
        v.approve(address(_x), s); x = _x;
        return id = _x.place(address(v), s, 0, hi, true, 200, 0, 0, 5 minutes, true);
    }
    function cancel() external { x.cancel(id); }
    receive() external payable {
        if (mode == 0) revert();
        if (mode == 2) while (true) {}
        if (mode == 3) { try x.cancel(id) { revert("reentered"); } catch {} }
    }
}

contract ExitsCLForkTest is ExitsCLBase {
    // ================================================================== orders
    function test_stopLossExitsToUsdc() public {
        uint256 id = place(bob, v.balanceOf(bob), ask(0, 200, false));
        assertEq(v.balanceOf(bob), 0);
        tr.pushTo(at(300));
        assertEq(x.triggered(id), 0, "one push decides nothing");
        vm.prank(keeper); vm.expectRevert(PactolusExitsCL.NotTriggered.selector); x.arm(id);
        rounds(20, sp());
        assertEq(x.triggered(id), 2);
        arm(id);
        noFire(id, PactolusExitsCL.TooSoon.selector);
        round(sp()); round(sp()); round(sp());
        (uint256 u0, uint256 h0) = (IERC20(USDC).balanceOf(bob), IERC20(WHYPE).balanceOf(bob));
        (uint256 o0, uint256 o1) = fire(id);
        assertEq(IERC20(USDC).balanceOf(bob) - u0, o0);
        assertEq(IERC20(WHYPE).balanceOf(bob) - h0, o1);
        assertGt(o0, usdc(100e18) * 95 / 100);
        assertLt(o1, 1e12, "everything in USDC");
        emptyHanded();
        assertEq(x.openOrders(address(v)), 0); assertEq(parked(id), 0);
    }

    function test_takeProfitBothDirections() public {
        // HYPE up 3%: into USDC, and into HYPE (as native coin)
        uint256 s = v.balanceOf(bob);
        Ask memory a = ask(-200, 0, false);
        uint256 toUsdc = place(bob, s / 2, a);
        (a.to1, a.native) = (true, true);
        uint256 toHype = place(bob, s / 2, a);
        tr.pushTo(at(-300));
        rounds(20, sp());
        assertEq(x.triggered(toUsdc), 1);
        arm(toUsdc); arm(toHype);
        round(sp()); round(sp()); round(sp());
        uint256 worth = shareUsd(s / 2, sp());
        (uint256 u0, uint256 n0, uint256 w0) = (IERC20(USDC).balanceOf(bob), bob.balance, IERC20(WHYPE).balanceOf(bob));
        (uint256 a0, uint256 a1) = fire(toUsdc);
        assertEq(IERC20(USDC).balanceOf(bob) - u0, a0); assertLt(a1, 1e12);
        console2.log("take-profit into USDC, bps of the share value", a0 * 10_000 / worth);
        tr.pushTo(at(-300));
        w0 = IERC20(WHYPE).balanceOf(bob);
        (uint256 b0, uint256 b1) = fire(toHype);
        assertEq(bob.balance - n0, b1, "native coin"); assertEq(IERC20(WHYPE).balanceOf(bob), w0); assertLt(b0, 10);
        console2.log("take-profit into HYPE, bps of the share value", usd(0, b1, sp()) * 10_000 / worth);
        assertGt(a0 * 10_000 / worth, 9_850); assertGt(usd(0, b1, sp()) * 10_000 / worth, 9_850);
        emptyHanded();
    }

    function test_disarmAndCancel() public {
        uint256 s = v.balanceOf(bob) / 2;
        uint256 id = place(bob, s, ask(-200, 0, true));
        tr.pushTo(at(-300)); rounds(20, sp());
        arm(id);
        vm.prank(keeper); vm.expectRevert(PactolusExitsCL.StillTriggered.selector); x.disarm(id);
        tr.pushTo(P); rounds(8, P);
        vm.prank(keeper); x.disarm(id);
        noFire(id, PactolusExitsCL.NotArmed.selector);
        vm.prank(alice); vm.expectRevert(PactolusExitsCL.NotOwner.selector); x.cancel(id);
        uint256 b = v.balanceOf(bob);
        vm.startPrank(bob);
        x.cancel(id);
        assertEq(v.balanceOf(bob), b + s);
        vm.expectRevert(PactolusExitsCL.BadOrder.selector); x.cancel(id);
        vm.stopPrank();
    }

    function test_onlyKeeperActs() public {
        uint256 id = place(bob, v.balanceOf(bob), ask(0, 200, false));
        tr.pushTo(at(300)); rounds(20, sp());
        vm.expectRevert(PactolusExitsCL.NotKeeper.selector); x.arm(id);
        arm(id);
        vm.expectRevert(PactolusExitsCL.NotKeeper.selector); x.disarm(id);
        round(sp()); round(sp()); round(sp());
        vm.expectRevert(PactolusExitsCL.NotKeeper.selector); x.fire(id);
        vm.prank(owner); v.revokeKeeper();
        yes(id); noFire(id, PactolusExitsCL.NotKeeper.selector);
        vm.prank(bob); x.cancel(id);
    }

    function test_armExpiresAndCanBeRepeated() public {
        uint256 id = readyStop();
        skip_(1 hours);
        assertEq(x.triggered(id), 0, "a stale reference never triggers");
        round(sp());
        noFire(id, PactolusExitsCL.NotArmed.selector);
        arm(id);
        round(sp()); round(sp()); round(sp());
        fire(id);
    }

    function test_firePoolChecks() public {
        uint256 id = readyStop();
        uint160 r = v.refSqrtPriceX96();
        // exit into token0: token1 is sold, so the pool may not be above the reference
        tr.pushTo(uint160(uint256(r) * 10_055 / 10_000));
        noFire(id, PactolusExitsCL.PriceDeviation.selector);
        tr.pushTo(uint160(uint256(r) * 9_800 / 10_000));
        noFire(id, PactolusExitsCL.PriceDeviation.selector);
        tr.pushTo(uint160(uint256(r) * 10_025 / 10_000)); // half a percent behind, as in a market that keeps moving
        fire(id);
    }

    /// exit into token1: token0 is sold, so the pool may not be below the reference
    function test_firePoolChecks_otherDirection() public {
        uint256 id = place(bob, v.balanceOf(bob), ask(-200, 0, true));
        tr.pushTo(at(-300)); rounds(20, sp());
        arm(id); round(sp()); round(sp()); round(sp()); yes(id);
        uint160 r = v.refSqrtPriceX96();
        tr.pushTo(uint160(uint256(r) * 9_945 / 10_000));
        noFire(id, PactolusExitsCL.PriceDeviation.selector);
        tr.pushTo(uint160(uint256(r) * 10_055 / 10_000)); // better for the seller, and within the vault's band
        fire(id);
        assertEq(parked(id), 0);
        noFire(id, PactolusExitsCL.NotArmed.selector); // never twice
    }

    function test_badOrdersRefused() public {
        (uint160 hi, uint160 lo) = (at(200), at(-200)); address V = address(v);
        vm.startPrank(bob);
        vm.expectRevert(PactolusExitsCL.BadOrder.selector); x.place(V, 1e18, 0, 0, true, 100, 0, 0, 5 minutes, false);
        vm.expectRevert(PactolusExitsCL.BadOrder.selector); x.place(V, 1e18, hi, lo, true, 100, 0, 0, 5 minutes, false);
        vm.expectRevert(PactolusExitsCL.BadOrder.selector); x.place(V, 1e18, lo, 0, true, 1001, 0, 0, 5 minutes, false);
        vm.expectRevert(PactolusExitsCL.BadOrder.selector); x.place(V, 1e18, lo, 0, true, 100, 0, 0, 5 minutes - 1, false);
        vm.expectRevert(PactolusExitsCL.BadOrder.selector); x.place(V, 1e18, lo, 0, true, 100, 0, 0, 1 days + 1, false);
        vm.expectRevert(PactolusExitsCL.BadOrder.selector); x.place(V, 0, lo, 0, true, 100, 0, 0, 5 minutes, false);
        uint16 fee = uint16(POOL.fee() / 100);
        vm.expectRevert(PactolusExitsCL.CostTooHigh.selector); x.place(V, 1e18, lo, 0, true, fee, 0, 0, 5 minutes, false);
        uint160 r = v.refSqrtPriceX96();
        vm.expectRevert(PactolusExitsCL.AlreadyPast.selector); x.place(V, 1e18, r, 0, true, 100, 0, 0, 5 minutes, false);
        vm.expectRevert(PactolusExitsCL.TooSmall.selector); x.place(V, 1e6, lo, 0, true, 100, 0, 0, 5 minutes, false);
        vm.expectRevert(PactolusExitsCL.UnknownVault.selector); x.place(address(this), 1e18, lo, 0, true, 100, 0, 0, 5 minutes, false);
        vm.stopPrank();
        tr.pushTo(at(400));
        vm.prank(bob); vm.expectRevert(PactolusExitsCL.PriceDeviation.selector); x.place(V, 1e18, lo, 0, true, 100, 0, 0, 5 minutes, false);
        tr.pushTo(P); skip_(1 hours);
        vm.prank(bob); vm.expectRevert(PactolusExitsCL.StaleReference.selector); x.place(V, 1e18, lo, 0, true, 100, 0, 0, 5 minutes, false);
    }

    function test_updateChangesAndDisarms() public {
        uint256 id = readyStop();
        (uint160 lo, uint160 hi) = (at(100), at(600));
        vm.prank(alice); vm.expectRevert(PactolusExitsCL.NotOwner.selector); x.update(id, lo, hi, true, 300, 1, 2, 1 hours, true);
        vm.prank(bob); x.update(id, lo, hi, true, 300, 1, 2, 1 hours, true);
        PactolusExitsCL.Order memory o = _order(id);
        assertEq(o.owner, bob); assertEq(o.lowerSqrtPriceX96, lo); assertEq(o.upperSqrtPriceX96, hi); assertTrue(o.toToken1);
        assertEq(o.maxCostBps, 300); assertEq(o.armedAt, 0); assertEq(o.confirmedAt, 0); assertEq(o.armedSide, 0); assertEq(o.delay, 1 hours);
        assertEq(o.minOutLower, 1); assertEq(o.minOutUpper, 2); assertTrue(o.native); assertEq(o.arms, 1);
    }
    function _order(uint256 id) internal view returns (PactolusExitsCL.Order memory) {
        (bool ok, bytes memory r) = address(x).staticcall(abi.encodeCall(x.orders, (id)));
        assertTrue(ok);
        return abi.decode(r, (PactolusExitsCL.Order));
    }

    // ================================================================== the second key
    function test_fireNeedsAConfirmationOfThisArm() public {
        uint256 id = place(bob, v.balanceOf(bob), ask(0, 200, false));
        yes(id); // not armed: nothing happens
        tr.pushTo(at(300)); rounds(20, sp());
        arm(id);
        round(sp()); round(sp()); round(sp());
        noFire(id, PactolusExitsCL.NotConfirmed.selector);
        sayYes(id, armNo(id) + 1); sayYes(id, armNo(id) - 1);
        noFire(id, PactolusExitsCL.NotConfirmed.selector);
        yes(id);
        round_(sp(), 301);
        noFire(id, PactolusExitsCL.NotConfirmed.selector);
        fire(id); // may be repeated
        yes(id);  // over: nothing happens
        assertEq(yesAt(id), 0);
    }

    function test_confirmationEndsWithTheArm() public {
        uint256 id = readyStop();
        uint32 old = armNo(id);
        uint256 snap = vm.snapshotState();
        // the owner changes the order
        uint160 hi = at(400);
        vm.prank(bob); x.update(id, 0, hi, false, 200, 0, 0, 5 minutes, false);
        assertEq(yesAt(id), 0);
        tr.pushTo(at(500)); rounds(20, sp());
        arm(id); sayYes(id, old);
        assertEq(yesAt(id), 0);
        vm.revertToState(snap);
        // the arm runs out
        round_(sp(), 1201);
        sayYes(id, old); round(sp());
        arm(id);
        assertEq(yesAt(id), 0);
        sayYes(id, old);
        assertEq(yesAt(id), 0); assertEq(armNo(id), old + 1);
        vm.revertToState(snap);
        // cancelled: over for good
        vm.prank(bob); x.cancel(id);
        sayYes(id, old);
        assertEq(yesAt(id), 0);
    }

    function test_twoArmsInOneSecondNeedTwoConfirmations() public {
        uint256 id = readyStop();
        uint32 first = armNo(id);
        vm.prank(owner); v.setPaused(true);
        vm.prank(keeper); x.disarm(id);
        vm.prank(owner); v.setPaused(false);
        arm(id);
        sayYes(id, first);
        assertEq(yesAt(id), 0);
        noFire(id, PactolusExitsCL.TooSoon.selector);
    }

    /// a yes to one line is no yes to the other
    function test_confirmationIsForOneLine() public {
        Ask memory a = ask(-100, 100, false); a.delay = 2 hours;
        uint256 id = place(bob, v.balanceOf(bob), a);
        tr.pushTo(at(-150)); rounds(8, sp());
        arm(id);
        tr.pushTo(at(150)); rounds(50, sp());
        yes(id);
        assertEq(x.triggered(id), 2);
        rounds(10, sp()); yes(id);
        noFire(id, PactolusExitsCL.NotTriggered.selector);
        arm(id); // the other line: a new arm, with its own delay and confirmation
        assertEq(yesAt(id), 0);
        noFire(id, PactolusExitsCL.TooSoon.selector);
    }

    function test_confirmerCanOnlyConfirm() public {
        uint256 id = readyStop();
        (uint256[] memory ids, uint32[] memory arms) = (new uint256[](3), new uint32[](3));
        (ids[0], ids[1], ids[2]) = (type(uint256).max, id, 99);
        (arms[0], arms[1]) = (1, armNo(id));
        vm.expectRevert(PactolusExitsCL.NotConfirmer.selector); x.confirm(ids, arms);
        vm.prank(keeper); vm.expectRevert(PactolusExitsCL.NotConfirmer.selector); x.confirm(ids, arms);
        vm.startPrank(confirmer);
        x.confirm(ids, arms); // unknown orders are skipped
        vm.expectRevert(PactolusExitsCL.BadConfig.selector); x.confirm(ids, new uint32[](2));
        vm.expectRevert(PactolusExitsCL.NotKeeper.selector); x.arm(id);
        vm.expectRevert(PactolusExitsCL.NotKeeper.selector); x.disarm(id);
        vm.expectRevert(PactolusExitsCL.NotKeeper.selector); x.fire(id);
        vm.expectRevert(PactolusExitsCL.NotOwner.selector); x.cancel(id);
        vm.expectRevert(PactolusExitsCL.NotOwner.selector); x.update(id, 1, 0, true, 100, 0, 0, 5 minutes, false);
        vm.stopPrank();
    }

    /// a vault whose owner makes the confirmer its keeper gets no exits; shares still come back
    function test_oneKeyNeverHoldsBothRoles() public {
        uint256 s = v.balanceOf(bob);
        uint256 id = readyStop();
        change(PactolusVaultCLBase.Change.Keeper, abi.encode(confirmer));
        vm.startPrank(confirmer);
        vm.expectRevert(PactolusExitsCL.NotKeeper.selector); x.arm(id);
        vm.expectRevert(PactolusExitsCL.NotKeeper.selector); x.fire(id);
        vm.stopPrank();
        vm.prank(bob); x.cancel(id);
        assertEq(v.balanceOf(bob), s);
    }

    function test_withoutConfirmerNothingSells_cancelWorks() public {
        uint256 s = v.balanceOf(bob);
        uint256 id = place(bob, s, ask(0, 200, false));
        tr.pushTo(at(300)); rounds(20, sp());
        for (uint256 i; i < 5; i++) {
            arm(id); rounds(4, sp());
            noFire(id, PactolusExitsCL.NotConfirmed.selector);
            rounds(7, sp());
        }
        vm.prank(bob); x.cancel(id);
        assertEq(v.balanceOf(bob), s);
    }

    // ================================================================== payout
    function test_minimumPayoutHoldsAndOrderStaysCancellable() public {
        uint256 s = v.balanceOf(bob);
        Ask memory a = ask(0, 0, false); a.minHi = 1_000_000e6;
        uint256 id = readyStop(a);
        noFire(id, PactolusExitsCL.BelowMinimum.selector);
        assertEq(parked(id), s);
        vm.prank(bob); x.cancel(id);
        assertEq(v.balanceOf(bob), s);
    }

    /// an address that refuses the native coin, burns the gas or calls back is still paid, in WHYPE where needed
    function test_nativePayoutFallsBackToWrapped() public {
        PickyOwner o = new PickyOwner();
        uint256 s = v.balanceOf(bob);
        vm.prank(bob); v.transfer(address(o), s);
        uint256 id = o.place(x, v, s, at(200));
        tr.pushTo(at(300)); rounds(20, sp());
        arm(id); round(sp()); round(sp()); round(sp()); yes(id);
        uint256 snap = vm.snapshotState();
        for (uint256 m; m < 4; m++) {
            o.set(m);
            vm.prank(keeper); (, uint256 got) = x.fire(id);
            assertGt(got, 90e18);
            if (m == 1 || m == 3) { assertEq(address(o).balance, got); assertEq(IERC20(WHYPE).balanceOf(address(o)), 0); }
            else { assertEq(IERC20(WHYPE).balanceOf(address(o)), got); assertEq(address(o).balance, 0); }
            emptyHanded();
            vm.revertToState(snap);
        }
    }

    /// bob adds `k` times what the vault holds, in its ratio
    function _grow(uint256 k) internal {
        deal(USDC, bob, 1e18); deal(WHYPE, bob, 1e28);
        vm.prank(owner); v.setCap(type(uint256).max);
        (uint256 a, uint256 b) = v.getTotalAmounts();
        dep(bob, a * k / 10, b * k / 10);
    }
    function _big(uint256 k, uint16 cost) internal returns (uint256 id, uint256 s) {
        _grow(k);
        s = v.balanceOf(bob);
        Ask memory a = ask(0, 0, false); a.cost = cost;
        id = readyStop(a);
    }
    /// far more than the pool can take within the cost limit
    function test_tooLittleSoldStaysParked() public {
        (uint256 id, uint256 s) = _big(3000, 20);
        noFire(id, PactolusExitsCL.TooLittleSold.selector);
        vm.prank(bob); x.cancel(id);
        assertEq(v.balanceOf(bob), s);
    }
    /// at least a fifth goes: the rest is paid out unsold
    function test_unsoldRestIsPaidOut() public {
        uint256 snap = vm.snapshotState();
        for (uint256 k = 50; k <= 1600; k *= 2) { // 5 to 160 times the vault, limit 2%
            (uint256 id,) = _big(k, 200);
            uint256 h0 = IERC20(WHYPE).balanceOf(bob); uint256 all = shareUsd(parked(id), sp());
            vm.prank(keeper);
            try x.fire(id) returns (uint256 a, uint256 b) {
                assertEq(IERC20(WHYPE).balanceOf(bob) - h0, b); emptyHanded();
                console2.log("exit worth USDC / unsold, % of it", all / 1e6, usd(0, b, sp()) * 100 / all);
                if (b > 1e18) return;
            } catch (bytes memory r) { assertEq(bytes4(r), PactolusExitsCL.TooLittleSold.selector); break; }
            vm.revertToState(snap);
        }
        fail("no partial sale seen");
    }

    /// a sale never pushes the pool past the cost limit less the fee, also in its last part
    function _stopsAt(uint256 id, uint24 fee) internal {
        vm.prank(address(RF)); IPoolFee(address(POOL)).setFee(fee);
        uint160 ref = v.refSqrtPriceX96();
        vm.prank(keeper); (, uint256 rest) = x.fire(id);
        assertGt(rest, 1e18, "the limit was reached");
        int256 moved = bpsOf(sp(), ref); int256 want = int256(200 - uint256(fee) / 100);
        assertGe(moved, want - 1); assertLe(moved, want + 1);
    }
    function test_poolStopsBeforeTheLimit() public { (uint256 id,) = _big(50, 200); _stopsAt(id, 1450); }
    function test_poolStopsBeforeTheLimit_higherFee() public { (uint256 id,) = _big(50, 200); _stopsAt(id, 5_000); }

    function testFuzz_soldPartCostsAtMostTheLimit(uint256 cost, uint256 push, uint256 size, uint256 off, uint24 fee) public {
        cost = bound(cost, 15, 1000); push = bound(push, 105, 500); size = bound(size, 1, 300); off = bound(off, 0, 100);
        _grow(size);
        uint256 s = v.balanceOf(bob);
        Ask memory a = ask(0, 100, false); a.cost = uint16(cost);
        uint256 id = place(bob, s, a);
        tr.pushTo(at(int256(push))); rounds(40, sp());
        arm(id); round(sp()); round(sp()); round(sp()); yes(id);
        fee = uint24(bound(fee, 0, 12_000)); // the admin changes the fee after the arm
        vm.prank(address(RF)); IPoolFee(address(POOL)).setFee(fee);
        uint160 ref = v.refSqrtPriceX96();
        tr.pushTo(uint160(uint256(ref) * (9_950 + off) / 10_000));
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        (t0, t1) = (t0 * s / v.totalSupply(), t1 * s / v.totalSupply());
        vm.prank(keeper);
        (bool ok, bytes memory r) = address(x).call(abi.encodeCall(x.fire, (id)));
        if (!ok) {
            assertEq(bytes4(r), PactolusExitsCL.TooLittleSold.selector);
            assertEq(parked(id), s);
            vm.prank(bob); x.cancel(id); assertEq(v.balanceOf(bob), s);
            return;
        }
        (uint256 o0, uint256 o1) = abi.decode(r, (uint256, uint256));
        assertLe(o1, t1 * 81 / 100 + 1e12, "at least a fifth was sold"); // fees of the vault come on top of t1
        uint256 fair = usd(0, t1 - (o1 > t1 ? t1 : o1), ref);
        assertGe(o0 + 1e3, t0 + fair - fair * cost / 10_000);
        emptyHanded();
    }

    // ================================================================== the slow price
    /// the reference alone is not enough: with faster steps allowed by the owner, this contract's own slow price still has to get there
    function test_referencePastTheLineButTheMarkIsNot() public {
        change(PactolusVaultCLBase.Change.Params, abi.encode(PactolusVaultCLBase.Params(15 minutes, 500, 100, 1 minutes, 500, 50, 6000, 10 minutes)));
        tr.pushTo(P); rounds(3, P);
        uint256 id = place(bob, v.balanceOf(bob), ask(0, 250, false));
        uint160 line = at(250); uint256 early;
        tr.pushTo(at(500));
        for (uint256 i; i < 40 && x.triggered(id) == 0; i++) {
            round_(sp(), 61);
            if (v.refSqrtPriceX96() >= line && x.markOf(address(v)) < line) {
                early++;
                assertEq(x.triggered(id), 0);
                vm.prank(keeper); vm.expectRevert(PactolusExitsCL.NotTriggered.selector); x.arm(id);
            }
        }
        assertGt(early, 0); assertEq(x.triggered(id), 2);
        assertGe(x.markOf(address(v)), line);
    }

    function test_markFollowsAtABoundedRate() public {
        Ask memory a = ask(5000, 0, false); (a.lo, a.hi) = (0, 5000);
        place(bob, v.balanceOf(bob), a);
        uint256 m0 = x.markOf(address(v));
        change(PactolusVaultCLBase.Change.Params, abi.encode(PactolusVaultCLBase.Params(15 minutes, 500, 100, 1 minutes, 500, 50, 6000, 10 minutes)));
        tr.pushTo(at(4000));
        round_(sp(), 61);
        m0 = x.markOf(address(v)); uint256 t0 = vm.getBlockTimestamp();
        while (vm.getBlockTimestamp() < t0 + 1 hours) round_(sp(), 61); // the reference may take 1% a minute here
        uint256 m1 = x.markOf(address(v));
        uint256 r = m1 * m1 / m0 * 1e6 / m0;
        assertGt(r, 1_140_000); assertLe(r, 1_166_000, "15% per hour");
        assertGt(v.refSqrtPriceX96(), m1);
        skip_(9 hours); post_(sp()); x.follow(address(v)); // hours without an update give no credit
        uint256 m2 = x.markOf(address(v));
        assertLe(m2 * m2 / m1 * 1e6 / m1, 1_025_100, "at most ten minutes' worth");
    }

    function test_markStartsAtReferenceOnlyWhenIdle() public {
        Ask memory a = ask(0, 2000, false);
        uint256 id0 = place(bob, v.balanceOf(bob) / 10, a);
        tr.pushTo(at(500));
        for (uint256 i; i < 16; i++) { skip_(121); post_(sp()); } // the reference moves on, the mark is not updated
        uint160 m = x.markOf(address(v));
        assertLt(m, v.refSqrtPriceX96());
        a.hi = 3000;
        tr.pushTo(v.refSqrtPriceX96());
        uint256 id = place(alice, v.balanceOf(alice) / 10, a);
        assertEq(x.markOf(address(v)), m, "unchanged by a second order");
        vm.prank(alice); x.cancel(id);
        vm.prank(bob); x.cancel(id0);
        place(bob, v.balanceOf(bob) / 2, a);
        assertEq(x.markOf(address(v)), v.refSqrtPriceX96());
    }

    // ================================================================== pause, factory, set-up
    function test_pausedVaultWaits_cancelWorks() public {
        uint256 s = v.balanceOf(bob);
        uint256 id = readyStop();
        vm.prank(owner); v.setPaused(true);
        assertEq(x.triggered(id), 0);
        noFire(id, PactolusExitsCL.NotTriggered.selector);
        skip_(30 days);
        vm.prank(bob); x.cancel(id);
        assertEq(v.balanceOf(bob), s);
    }

    function test_onlyVaultsOfTheFactory() public {
        // a clone of the same implementation that somebody else set up
        address impl = fac.implementation(); address c;
        assembly {
            mstore(0x00, or(shr(0xe8, shl(0x60, impl)), 0x3d602d80600a3d3981f3363d3d373d3d3d363d73000000))
            mstore(0x20, or(shl(0x78, impl), 0x5af43d82803e903d91602b57fd5bf3))
            c := create(0, 0x09, 0x37)
        }
        PactolusVaultCL(payable(c)).initialize(init(sp()));
        uint160 hi = at(200);
        vm.expectRevert(PactolusExitsCL.UnknownVault.selector); x.place(c, 1e18, 0, hi, false, 200, 0, 0, 5 minutes, false);
        assertEq(x.factoryOf(c), address(0));
        assertEq(x.factoryOf(address(v)), address(fac), "known before the first order");
        assertFalse(x.isVault(address(v)));
        x.learn(0); assertFalse(x.isVault(address(v)));
        x.learn(1); assertTrue(x.isVault(address(v))); assertEq(x.vaultsRead(), 1);
        PactolusVaultCLBase.Init memory p = init(sp());
        vm.startPrank(owner);
        address a = address(fac.createVault(p)); address b = address(fac.createVault(p));
        vm.stopPrank();
        assertEq(x.factoryOf(b), address(fac));
        x.learn(1); assertTrue(x.isVault(a)); assertFalse(x.isVault(b));
        x.learn(5); assertTrue(x.isVault(b)); assertEq(x.vaultsRead(), 3); x.learn(5);
        vm.expectRevert(PactolusExitsCL.BadOrder.selector); x.follow(b);
    }

    function test_constructorChecks() public {
        (address[] memory c, uint256[] memory m) = (new address[](0), new uint256[](0));
        IFactoryForExits f = IFactoryForExits(address(fac));
        vm.expectRevert(PactolusExitsCL.BadConfig.selector); new PactolusExitsCL(f, c, new uint256[](1), confirmer);
        vm.expectRevert(PactolusExitsCL.BadConfig.selector); new PactolusExitsCL(f, c, m, address(0));
        vm.expectRevert(); new PactolusExitsCL(IFactoryForExits(makeAddr("no code")), c, m, confirmer);
        assertEq(x.confirmer(), confirmer); assertEq(address(x.factory()), address(fac)); assertEq(x.wrappedNative(), WHYPE);
    }

    function test_callbackOnlyFromOwnSwap() public {
        vm.expectRevert(PactolusExitsCL.BadCallback.selector); x.uniswapV3SwapCallback(1, -1, "");
        vm.prank(address(POOL)); vm.expectRevert(PactolusExitsCL.BadCallback.selector); x.uniswapV3SwapCallback(1, -1, "");
        vm.prank(alice); (bool ok,) = address(x).call{value: 1}("");
        assertFalse(ok, "native coin only from unwrapping");
    }

    // ================================================================== what parked shares earn
    /// swap fees and sold rewards raise parked shares exactly as shares in a wallet
    function test_parkedSharesEarnLikeAllOthers() public {
        uint256 s = v.balanceOf(bob);
        uint256 half = s / 2;
        uint256 id = place(bob, half, ask(0, 2000, false));
        uint256 before = shareUsd(half, P);
        for (uint256 i; i < 20; i++) { tr.pushTo(at(60)); tr.pushTo(at(-60)); }
        tr.pushTo(P); round(P); v.compound();
        deal(USDC, address(tr), IERC20(USDC).balanceOf(address(tr)));
        vm.prank(address(tr)); IERC20(USDC).transfer(address(v), 500e6); // proceeds of sold rewards arrive like this
        uint256 after_ = shareUsd(half, P);
        assertGt(after_, before);
        console2.log("parked shares gained, bps x100", (after_ - before) * 1e6 / before);
        vm.prank(bob); x.cancel(id);
        assertEq(v.balanceOf(bob), s);
        uint256 snap = vm.snapshotState();
        (uint256 a0, uint256 a1) = wd(bob, half);
        vm.revertToState(snap);
        assertApproxEqRel(usd(a0, a1, P), after_, 1e12);
    }

    function test_gas() public {
        uint256 s = v.balanceOf(bob); uint160 hi = at(200);
        vm.prank(bob); uint256 g = gasleft(); uint256 id = x.place(address(v), s, 0, hi, false, 200, 0, 0, 5 minutes, false); _gas("place", g);
        tr.pushTo(at(300)); rounds(20, sp());
        vm.prank(keeper); g = gasleft(); x.arm(id); _gas("arm", g);
        round(sp()); round(sp()); skip_(121); post_(sp());
        g = gasleft(); x.follow(address(v)); _gas("follow", g);
        (uint256[] memory ids, uint32[] memory arms) = (new uint256[](1), new uint32[](1)); (ids[0], arms[0]) = (id, 1);
        vm.prank(confirmer); g = gasleft(); x.confirm(ids, arms); _gas("confirm", g);
        uint256 snap = vm.snapshotState();
        vm.prank(keeper); g = gasleft(); x.fire(id); _gas("fire", g);
        vm.revertToState(snap);
        vm.prank(bob); g = gasleft(); x.cancel(id); _gas("cancel", g);
    }
    function _gas(string memory what, uint256 g) internal view { g -= gasleft(); console2.log(string.concat("gas ", what), g); }
}
