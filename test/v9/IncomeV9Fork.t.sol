// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {V9Setup, IERC20s} from "./V9Setup.sol";
import {PactolusVaultV9Base, PactolusVaultV9Module} from "../../src/PactolusVaultV9.sol";
import {PactolusCheckV9} from "../../src/PactolusCheckV9.sol";

/// What a holder's income credit is after withdrawals, payouts and changes of the mode.
contract IncomeV9ForkTest is V9Setup {
    function _earn(address who) internal returns (uint256) {
        vm.prank(who);
        m.setIncomeMode(true);
        _churn();
        vault.compound();
        return _due(who);
    }

    function test_aWithdrawalTakesItsIncomeAlong() public {
        uint256 due = _earn(alice);
        assertGt(due, 1e6);
        uint256 s = vault.balanceOf(alice);
        vm.prank(alice);
        vault.withdraw(s / 4, 0, 0, alice);
        assertApproxEqAbs(_due(alice), due * 3 / 4, 3, "a quarter of the shares took a quarter along");
        vm.prank(keeper);
        (uint256 a, uint256 b) = m.payIncome(alice);
        assertApproxEqRel(_usd(a, b), due * 3 / 4, 1e15);
        assertEq(_due(alice), 0);
    }

    function test_nothingIsDueAfterLeaving() public {
        _earn(alice);
        uint256 s = vault.balanceOf(alice);
        vm.prank(alice);
        vault.withdraw(s, 0, 0, alice);
        assertEq(_due(alice), 0);
        _ratio(alice, 0.5e18);
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV9Base.ZeroShares.selector);
        m.payIncome(alice);
        assertGt(_earn(alice), 0, "new fees count as ever");
    }

    /// also with the mode off: earlier income is still there to claim, and goes down in the same way
    function test_earlierIncomeGoesDownAsWell() public {
        uint256 due = _earn(alice);
        vm.startPrank(alice);
        m.setIncomeMode(false);
        vault.withdraw(vault.balanceOf(alice) / 2, 0, 0, alice);
        vm.stopPrank();
        assertApproxEqAbs(_due(alice), due / 2, 3);
    }

    function testFuzz_withdrawalsNeverFailOnIncome(uint256 part, uint256 again) public {
        _earn(alice);
        uint256 s = vault.balanceOf(alice);
        part = bound(part, 1, s);
        vm.startPrank(alice);
        vault.withdraw(part, 0, 0, alice);
        s -= part;
        if (s > 0) {
            vault.withdraw(bound(again, 1, s), 0, 0, alice);
            if (vault.balanceOf(alice) > 0) vault.withdraw(vault.balanceOf(alice), 0, 0, alice);
        }
        vm.expectRevert(PactolusVaultV9Base.ZeroShares.selector); vault.withdraw(0, 0, 0, alice);
        vm.expectRevert(); vault.withdraw(1, 0, 0, alice);
        vm.stopPrank();
        assertEq(vault.balanceOf(alice), 0);
        assertEq(_due(alice), 0);
    }

    /// shares elsewhere (parked, or sent on): what the ones that are here cannot pay stays due
    function test_theUnpaidRestStaysDue() public {
        uint256 due = _earn(alice);
        uint256 s = vault.balanceOf(alice);
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        uint256 keep = vault.totalSupply() * (due / 5) / _usd(t0, t1); // worth a fifth of the income
        vm.prank(alice);
        vault.transfer(carol, s);
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV9Base.ZeroShares.selector);
        m.payIncome(alice);
        vm.prank(carol);
        vault.transfer(alice, keep);
        vm.prank(keeper);
        (uint256 a, uint256 b) = m.payIncome(alice);
        assertApproxEqRel(_usd(a, b), due / 5, 1e15);
        assertApproxEqRel(_due(alice), due * 4 / 5, 1e15);
        vm.prank(carol);
        vault.transfer(alice, s - keep);
        vm.prank(alice);
        (a, b) = m.claimIncome(alice, 0, 0);
        assertApproxEqRel(_usd(a, b), due * 4 / 5, 1e15);
        assertEq(_due(alice), 0);
    }

    // ---------------------------------------------------------------- the mode counts from the moment it is set
    function test_feesCountForTheModeTheyWereEarnedIn() public {
        _churn(); // before the mode is on, not collected yet
        vm.prank(alice);
        m.setIncomeMode(true);
        vault.compound();
        assertEq(_due(alice), 0, "earlier fees compound");
        _churn();
        vm.prank(alice);
        m.setIncomeMode(false);
        uint256 due = _due(alice);
        assertGt(due, 1e6, "fees earned with the mode on are due");
        _churn();
        vault.compound();
        assertEq(_due(alice), due);
    }

    function test_theModuleItselfTakesNoCalls() public {
        address[2] memory a = [vault.module(), factory.implementation()];
        for (uint256 i; i < 2; i++) {
            vm.expectRevert(PactolusVaultV9Base.Locked.selector);
            PactolusVaultV9Module(payable(a[i])).setIncomeMode(true);
        }
    }

    // ---------------------------------------------------------------- who may pay out when
    function test_theKeeperPaysOnlyAtAPriceTheCheckAgreesWith() public {
        _earn(alice);
        uint256 id = vm.snapshotState();
        vm.warp(vm.getBlockTimestamp() + 1);
        _mark(_off(MKT, 120));
        vm.prank(keeper);
        vm.expectRevert(PactolusCheckV9.CheckDisagrees.selector);
        m.payIncome(alice);
        vm.prank(alice);
        (uint256 a, uint256 b) = m.claimIncome(alice, 0, 0); // the holder's own claim needs no yes
        assertGt(_usd(a, b), 0);
        vm.revertToState(id);
        vm.prank(owner);
        m.setPaused(true); // the pause is for deposits and moves
        vm.prank(keeper);
        (a, b) = m.payIncome(alice);
        assertGt(_usd(a, b), 0);
    }

    // ---------------------------------------------------------------- creator fees
    function test_theCreatorClaimsOneCurrency() public {
        address creator = address(new NoNative());
        _use(_create(creator, 2400));
        _fund(alice);
        _both(MKT);
        vm.prank(alice);
        vault.deposit{value: 1_000 ether}(1_000 ether, 100_000e6, 0, alice);
        _churn();
        vault.compound();
        (uint256 c0, uint256 c1) = (vault.creatorOwed0(), vault.creatorOwed1());
        assertTrue(c0 > 0 && c1 > 0);
        vm.expectRevert(PactolusVaultV9Base.TransferFailed.selector);
        m.claimCreatorFees();
        vm.expectRevert(PactolusVaultV9Base.TransferFailed.selector);
        m.claimCreatorFeesIn(address(0));
        vm.expectRevert(PactolusVaultV9Base.BadConfig.selector);
        m.claimCreatorFeesIn(bob);
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        vm.prank(bob); // anyone, always to the creator
        assertEq(m.claimCreatorFeesIn(USDC), c1);
        assertEq(IERC20s(USDC).balanceOf(creator), c1);
        assertEq(vault.creatorOwed0(), c0);
        assertEq(vault.creatorOwed1(), 0);
        assertEq(m.claimCreatorFeesIn(USDC), 0);
        (uint256 u0, uint256 u1) = vault.getTotalAmounts();
        assertEq(u0, t0);
        assertEq(u1, t1);
        vm.etch(creator, "");
        assertEq(m.claimCreatorFeesIn(address(0)), c0);
        assertEq(creator.balance, c0);
    }
}

contract NoNative {}
