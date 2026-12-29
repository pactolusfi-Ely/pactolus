// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {V9Setup} from "./V9Setup.sol";
import {PactolusVaultV9, PactolusVaultV9Base, PactolusVaultV9Module, CAP_FROM_OWNER} from "../../src/PactolusVaultV9.sol";

/// An owner that knows the present cap, as a factory does.
contract CapOwner {
    uint256 public cap = type(uint128).max;
    function set(uint256 c) external { cap = c; }
    function capFor(address) external view returns (uint256) { return cap; }
    function run(address to, bytes calldata data) external { (bool ok, bytes memory r) = to.call(data); if (!ok) assembly { revert(add(r, 32), mload(r)) } }
}

contract CapSourceV9ForkTest is V9Setup {
    /// a wallet, or a contract that does not know a cap, cannot put the vault into the state that asks for one
    function test_onlyAnOwnerThatAnswersIsAsked() public {
        vm.prank(owner);
        vm.expectRevert();
        m.setCap(CAP_FROM_OWNER);
        assertEq(vault.maxTotalSupply(), type(uint256).max);
        vm.prank(owner);
        m.setCap(CAP_FROM_OWNER - 1); // every other number is a number
        _ratio(bob, 0.1e18);
        vm.prank(owner);
        factory.setDefaultCap(CAP_FROM_OWNER);
        vm.expectRevert(PactolusVaultV9Base.BadConfig.selector);
        factory.createVault(key, 2400);
    }

    function _handTo(address from, address to) internal {
        vm.prank(from);
        m.transferOwnership(to);
        vm.warp(vm.getBlockTimestamp() + 1 days);
    }

    function test_theNextOwnerIsNotAsked() public {
        CapOwner c = new CapOwner();
        _handTo(owner, address(c));
        c.run(address(vault), abi.encodeCall(m.acceptOwnership, ()));
        assertEq(vault.maxTotalSupply(), type(uint256).max, "a plain cap stays with the vault");
        c.run(address(vault), abi.encodeCall(m.setCap, (CAP_FROM_OWNER)));
        assertEq(vault.maxTotalSupply(), type(uint128).max);
        _both(MKT);
        _ratio(bob, 0.1e18);
        c.set(1);
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        vm.prank(bob);
        vm.expectRevert(PactolusVaultV9Base.CapExceeded.selector);
        vault.deposit{value: t0 / 10}(t0 / 10, t1 / 10, 0, bob);

        _handTo(address(c), carol);
        vm.prank(carol);
        m.acceptOwnership();
        assertEq(vault.maxTotalSupply(), 0, "deposits wait for the new owner's cap");
        _both(MKT);
        vm.prank(bob);
        vm.expectRevert(PactolusVaultV9Base.CapExceeded.selector);
        vault.deposit{value: t0 / 10}(t0 / 10, t1 / 10, 0, bob);
        uint256 s = vault.balanceOf(alice);
        vm.prank(alice);
        vault.withdraw(s, 0, 0, alice);
        vm.prank(carol);
        m.setCap(type(uint256).max);
        _ratio(bob, 0.1e18);
    }

    /// withdrawals ask nobody, whatever the owner does
    function test_withdrawalsWithAnOwnerThatStopsAnswering() public {
        CapOwner c = new CapOwner();
        _handTo(owner, address(c));
        c.run(address(vault), abi.encodeCall(m.acceptOwnership, ()));
        c.run(address(vault), abi.encodeCall(m.setCap, (CAP_FROM_OWNER)));
        vm.etch(address(c), hex"fe");
        uint256 s = vault.balanceOf(alice);
        vm.startPrank(alice);
        vault.withdraw(s / 2, 0, 0, alice);
        vault.withdraw(s - s / 2, 0, 0, alice);
        vm.stopPrank();
        assertEq(vault.balanceOf(alice), 0);
    }
}
