// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {V9Setup, IERC20s} from "./V9Setup.sol";
import {PactolusVaultV9Base, PactolusVaultV9} from "../../src/PactolusVaultV9.sol";

/// Vault calls that share a transaction with others, and calls that go through to the module.
contract SharedCallsV9ForkTest is V9Setup {
    function setUp() public override {
        super.setUp();
        vm.deal(address(this), 1e6 ether);
        deal(USDC, address(this), 1e14);
        IERC20s(USDC).approve(address(vault), type(uint256).max);
    }
    receive() external payable {}

    /// a call before it left the PoolManager waiting for a token (kept until the end of the transaction)
    function test_aNativeDepositAfterAnotherSync() public {
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        PM.sync(USDC);
        (uint256 s,,) = vault.deposit{value: t0 / 10}(t0 / 10, t1 / 10, 0, address(this));
        assertGt(s, 0);
        trader.swapTo(_off(MKT, 30));
        trader.swapTo(MKT);
        PM.sync(USDC);
        vault.compound();
        PM.sync(USDC);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(keeper);
        vault.redeploy();
        PM.sync(USDC);
        vault.withdraw(s, 0, 0, address(this));
    }

    /// calldata and answers of any length pass through the vault unchanged
    function test_longCallsGoThrough() public {
        bytes memory data = abi.encodePacked(abi.encodeCall(m.incomeOf, (alice)), new bytes(5_000));
        (bool ok, bytes memory r) = address(vault).staticcall(data);
        assertTrue(ok);
        assertEq(r, abi.encode(uint256(0), uint256(0)));
        (ok, r) = address(vault).staticcall(abi.encodeWithSignature("pendingParams()"));
        assertTrue(ok);
        assertEq(r.length, 256);
        (ok, r) = address(vault).call(abi.encodeCall(m.setCap, (1)));
        assertFalse(ok);
        assertEq(r, abi.encodePacked(PactolusVaultV9Base.NotOwner.selector));
        (ok, r) = address(vault).call(new bytes(5_000));
        assertFalse(ok);
        assertEq(r.length, 0);
    }
}
