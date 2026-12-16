// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {AuditV7Test} from "./AuditV7.t.sol";
import {PactolusVaultV7Base} from "../../src/PactolusVaultV7.sol";
import {IPoolManagerInit} from "../PactolusVaultFork.t.sol";

/// Regressions for the V7 audit findings F1-F3: the same attacks, now refused.
contract AuditV7FixedTest is AuditV7Test {
    function _approve() internal {
        vm.prank(owner);
        m.proposePool(400, 8);
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        vm.prank(owner);
        m.applyPool();
        _follow(10);
    }

    /// F1: wash trading by a self-LP who only shows up at the end no longer counts (liquidity at trial start = 0)
    function test_fix_F1_lateWashRefused() public {
        _approve();
        _trialWithOrganicFlow();
        _washCandidate(vault.refSqrtPriceX96());
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV7Base.NotBetter.selector);
        m.migrate();
    }

    /// F2: same with the candidate parked 1.4% off market
    function test_fix_F2_parkedCandidateRefused() public {
        _approve();
        _trialWithOrganicFlow();
        _washCandidate(uint160(uint256(vault.refSqrtPriceX96()) * 9_930 / 10_000));
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV7Base.NotBetter.selector);
        m.migrate();
    }

    /// F2 with real outside liquidity there from the start: parking the price off market still fails
    /// (new pool must match the old one within maxSwapImpactBps in the same transaction)
    function test_fix_F2_priceMustMatchOldPool() public {
        _approve();
        IPoolManagerInit(address(PM)).initialize(keyC, mkt);
        (, int24 t,,) = SV.getSlot0(keccak256(abi.encode(keyC)));
        int24 c = _floor(t, 8);
        atk.liq(c - 4000, c + 4000, int256(uint256(vault.positionLiquidity()) * 3)); // deep, from the start
        vm.prank(keeper);
        m.startTrial(400, 8);
        for (uint256 d; d < 3; d++) { _churn(5, 30); vm.warp(vm.getBlockTimestamp() + 1 days); _follow(1); }
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _follow(1);
        _washCandidate(uint160(uint256(vault.refSqrtPriceX96()) * 9_930 / 10_000));
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV7Base.PriceDeviation.selector);
        m.migrate();
    }

    /// only the tier the owner approved (timelocked) can be trialled
    function test_fix_unapprovedTier() public {
        IPoolManagerInit(address(PM)).initialize(keyC, mkt);
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV7Base.BadConfig.selector);
        m.startTrial(400, 8);
    }
}
