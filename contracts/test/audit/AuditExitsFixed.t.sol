// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {AuditExitsTest} from "./AuditExits.t.sol";
import {PactolusExits} from "../../src/PactolusExits.sol";

/// Regressions for the Exits audit: F1-F4 refused now.
contract AuditExitsFixedTest is AuditExitsTest {
    function _order(int256 lineBps) internal returns (uint256 id, uint160 p0) {
        uint256 s = vault.balanceOf(bob);
        p0 = _pool();
        vm.prank(bob);
        id = exits.place(address(vault), s, _px(p0, lineBps), 0, true, 300);
    }

    /// F1/F2/F3: outsiders can't arm, disarm or fire (so they can't wrap them in pool pushes)
    function test_fix_outsidersCantArmDisarmFire() public {
        (uint256 id, uint160 p0) = _order(-200);
        trader.swapTo(_px(p0, -300));
        _follow(20);
        vm.expectRevert(PactolusExits.NotKeeper.selector);
        exits.arm(id);
        vm.prank(keeper);
        exits.arm(id);
        vm.expectRevert(PactolusExits.NotKeeper.selector);
        exits.disarm(id);
        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        _follow(1);
        vm.expectRevert(PactolusExits.NotKeeper.selector);
        exits.fire(id);
        vm.prank(keeper);
        exits.fire(id);
    }

    /// F2: a pool push past the line decides nothing; only the reference triggers
    function test_fix_poolPushDoesNotTrigger() public {
        (uint256 id, uint160 p0) = _order(-200);
        trader.swapTo(_px(p0, -300));      // pool past the line, reference not yet
        assertEq(exits.triggered(id), 0);
        vm.prank(keeper);
        vm.expectRevert(PactolusExits.NotTriggered.selector);
        exits.arm(id);
    }

    /// F1: at fire the pool may not be pushed against the order (selling token0 below the reference)
    function test_fix_fireRefusesPoolPushedAgainst() public {
        (uint256 id, uint160 p0) = _order(-200);
        trader.swapTo(_px(p0, -300));
        _follow(20);
        vm.prank(keeper);
        exits.arm(id);
        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        _follow(1);
        trader.swapTo(_px(vault.refSqrtPriceX96(), -60)); // inside the vault band, but against the seller
        vm.prank(keeper);
        vm.expectRevert(PactolusExits.PriceDeviation.selector);
        exits.fire(id);
    }

    /// F4: an old arm expires; it must be armed again and wait ARM_DELAY
    function test_fix_staleArmExpires() public {
        (uint256 id, uint160 p0) = _order(-200);
        trader.swapTo(_px(p0, -300));
        _follow(20);
        vm.prank(keeper);
        exits.arm(id);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _follow(1);
        vm.prank(keeper);
        vm.expectRevert(PactolusExits.NotArmed.selector);
        exits.fire(id);
        vm.prank(keeper);
        exits.arm(id); // re-arm allowed once expired
        vm.prank(keeper);
        vm.expectRevert(PactolusExits.TooSoon.selector);
        exits.fire(id);
    }
}
