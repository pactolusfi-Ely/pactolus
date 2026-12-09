// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {PactolusVaultV2} from "../src/PactolusVaultV2.sol";
import {PactolusFactoryV2} from "../src/PactolusFactoryV2.sol";
import {PoolKey, IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";
import {MockToken, Router, IPoolManagerInit} from "./PactolusVaultFork.t.sol";

contract RevertingRecipient {
    receive() external payable { revert("no"); }
}

/// @dev deposits with excess HYPE and, while receiving the refund, swaps the pool far away (review finding #3)
contract RefundAttacker {
    PactolusVaultV2 v; Router r; bool armed;
    constructor(PactolusVaultV2 _v, Router _r, MockToken g) { v = _v; r = _r; g.approve(address(_v), type(uint256).max); }
    receive() external payable { if (armed) { armed = false; r.swap(true, 400 ether); } }
    function go(uint256 a0, uint256 a1) external payable { armed = true; v.deposit{value: msg.value}(a0, a1, 0, address(this)); }
}

contract PactolusVaultV2ForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    uint32 constant DELAY = 1 days;

    MockToken gold;
    PoolKey key;
    Router router;          // background LPs + ordinary traders
    Router attacker;        // the keeper's accomplice
    PactolusFactoryV2 factory;
    PactolusVaultV2 vault;

    address keeper = makeAddr("keeper");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"));
        gold = new MockToken();
        key = PoolKey(address(0), address(gold), 3000, 60, address(0));
        IPoolManagerInit(address(PM)).initialize(key, uint160(2 ** 96)); // 1 GOLD = 1 HYPE

        router = new Router(PM, key);
        vm.deal(address(router), 1_000_000 ether);
        gold.mint(address(router), 1_000_000 ether);
        router.addLiquidity(-60_000, 60_000, 100_000 ether);
        attacker = new Router(PM, key);
        vm.deal(address(attacker), 100_000 ether);
        gold.mint(address(attacker), 100_000 ether);

        factory = new PactolusFactoryV2(PM, SV, address(this), keeper, treasury, DELAY);
        vault = PactolusVaultV2(payable(factory.createVault(key, -600, 600, 1000, 1_000_000 ether, false, 120, "Pactolus HYPE/GOLD", "pHYPE-GOLD")));

        for (uint256 i; i < 2; i++) {
            address u = i == 0 ? alice : bob;
            vm.deal(u, 1_000 ether);
            gold.mint(u, 1_000 ether);
            vm.prank(u);
            gold.approve(address(vault), type(uint256).max);
        }
        _postRef();
    }

    // ---------------------------------------------------------------- helpers
    function _postRef() internal {
        (uint160 sp,) = vault.sqrtPrice();
        vm.prank(keeper);
        vault.postReferencePrice(sp);
    }

    /// keeper behaviour: step the reference toward the pool by <= ~0.45% every 2 minutes until within band
    function _catchUpRef() internal returns (uint256 posts) {
        for (uint256 i; i < 200; i++) {
            (uint160 pool,) = vault.sqrtPrice();
            uint160 ref = vault.refSqrtPriceX96();
            uint256 r = uint256(pool) * 1e18 / ref;
            if (r > 0.9993e18 && r < 1.0007e18) { _skip(2 minutes); vm.prank(keeper); vault.postReferencePrice(pool); return posts + 1; }
            uint160 next = pool > ref ? uint160(uint256(ref) * 1.00224e18 / 1e18) : uint160(uint256(ref) * 0.99776e18 / 1e18);
            if (pool > ref ? next > pool : next < pool) next = pool;
            _skip(2 minutes);
            vm.prank(keeper);
            vault.postReferencePrice(next);
            posts++;
        }
        revert("ref never caught up");
    }

    /// @dev via_ir can cache block.timestamp inside one test; always read the cheatcode clock
    function _skip(uint256 secs) internal { vm.warp(vm.getBlockTimestamp() + secs); }

    function _value(uint256 a0, uint256 a1) internal pure returns (uint256) { return a0 + a1; } // fair price 1:1
    function _vaultValue() internal view returns (uint256) { (uint256 a, uint256 b) = vault.getTotalAmounts(); return a + b; }
    function _sqrt(uint256 x) internal pure returns (uint256 z) { z = x; uint256 y = (x + 1) / 2; while (y < z) { z = y; y = (x / y + y) / 2; } }

    // ---------------------------------------------------------------- the original behaviour still works
    function test_fullLifecycle() public {
        vm.prank(alice);
        (uint256 sa,,) = vault.deposit{value: 100 ether}(100 ether, 100 ether, 0, alice);
        assertGt(vault.positionLiquidity(), 0, "position minted");
        vm.prank(bob);
        (uint256 sb, uint256 b0,) = vault.deposit{value: 50 ether}(50 ether, 50 ether, 0, bob);
        assertApproxEqRel(sb * 2, sa, 0.001e18, "bob gets half of alice's shares");
        assertEq(bob.balance, 1_000 ether - b0, "unused HYPE refunded");

        for (uint256 i; i < 20; i++) { router.swap(true, 20 ether); router.swap(false, 20 ether); }
        (uint256 f0, uint256 f1) = vault.pendingFees();
        assertGt(f0 + f1, 0, "fees accrued");
        _skip(2 minutes);
        _postRef();
        vault.compound();
        assertGt(vault.owed0() + vault.owed1(), 0, "performance fee set aside, not sent");
        assertEq(gold.balanceOf(treasury) + treasury.balance, 0);
        (uint256 o0, uint256 o1) = (vault.owed0(), vault.owed1());
        vault.claimFees();
        assertEq(treasury.balance, o0, "claimed HYPE");
        assertEq(gold.balanceOf(treasury), o1, "claimed GOLD");

        // heavy selling pushes price below the range; keeper catches the reference up step by step, then re-centres
        router.swap(true, 3_600 ether);
        (, int24 tick) = vault.sqrtPrice();
        assertLt(tick, vault.lower(), "out of range");
        uint256 posts = _catchUpRef();
        console2.log("reference posts to catch up a ~6% move:", posts);
        (, tick) = vault.sqrtPrice();
        int24 c = tick / 60 * 60;
        (uint256 t0,) = vault.getTotalAmounts();
        vm.prank(keeper);
        vault.rebalance(c - 600, c + 600, true, t0 / 2, 0); // swap stops at the 0.5% impact bound
        (, int24 tick2) = vault.sqrtPrice();
        assertTrue(tick2 >= vault.lower() && tick2 < vault.upper(), "back in range");

        vm.prank(alice);
        (uint256 w0, uint256 w1) = vault.withdraw(sa, 0, 0, alice);
        vm.prank(bob);
        (uint256 x0, uint256 x1) = vault.withdraw(sb, 0, 0, bob);
        assertApproxEqRel(_value(w0, w1), 2 * _value(x0, x1), 0.003e18, "pro-rata exits");
        (uint256 e0, uint256 e1) = vault.getTotalAmounts();
        assertLt(e0 + e1, 1e9, "only dead-share dust left");
    }

    function test_withdrawWorksWhilePausedAndStale() public {
        vm.prank(alice);
        (uint256 s,,) = vault.deposit{value: 10 ether}(10 ether, 10 ether, 0, alice);
        vault.setPaused(true);
        _skip(2 days);
        vm.prank(alice);
        (uint256 w0, uint256 w1) = vault.withdraw(s, 0, 0, alice);
        assertGt(w0 + w1, 19 ether);
    }

    function test_depositGuards() public {
        _skip(16 minutes);
        vm.prank(alice);
        vm.expectRevert(PactolusVaultV2.StaleReference.selector);
        vault.deposit{value: 1 ether}(1 ether, 1 ether, 0, alice);
        // empty vault: reference may be reset freely (within band of the pool)
        _postRef();
        router.swap(true, 3_000 ether);
        vm.prank(alice);
        vm.expectRevert(PactolusVaultV2.PriceDeviation.selector);
        vault.deposit{value: 1 ether}(1 ether, 1 ether, 0, alice);
        router.swap(false, 3_000 ether);
        vault.setCap(1 ether);
        vm.prank(alice);
        vm.expectRevert(PactolusVaultV2.CapExceeded.selector);
        vault.deposit{value: 10 ether}(10 ether, 10 ether, 0, alice);
    }

    function test_onlyKeeperRebalancesAndPosts() public {
        vm.prank(alice);
        vm.expectRevert(PactolusVaultV2.NotKeeper.selector);
        vault.rebalance(-1200, 1200, false, 0, 0);
        vm.prank(alice);
        vm.expectRevert(PactolusVaultV2.NotKeeper.selector);
        vault.postReferencePrice(uint160(2 ** 96));
    }

    function test_hookedPoolsRejected() public {
        PoolKey memory k = PoolKey(address(0), address(gold), 3000, 60, address(0x1234));
        vm.expectRevert(PactolusFactoryV2.HookedPool.selector);
        factory.createVault(k, -600, 600, 1000, 1 ether, false, 120, "x", "x");
    }

    // ---------------------------------------------------------------- review H-1: keeper + accomplice theft
    function test_keeperTheftWithManipulationBlocked() public {
        vm.prank(alice);
        vault.deposit{value: 100 ether}(100 ether, 100 ether, 0, alice);
        uint256 v0 = _vaultValue();
        uint128 liq0 = vault.positionLiquidity();

        attacker.swap(false, 30_000 ether); // pump the pool ~ +45%
        (uint160 sp, int24 tick) = vault.sqrtPrice();
        console2.log("manipulated tick", tick);
        _skip(2 minutes);
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV2.ReferenceStep.selector);     // cannot teleport the reference
        vault.postReferencePrice(sp);

        int24 c = tick / 60 * 60;
        _skip(11 minutes);
        _refreshRefInPlace();
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV2.PriceDeviation.selector);    // pool is far from the honest reference
        vault.rebalance(c - 60, c + 120, false, 1 ether, 0);

        attacker.swap(true, 30_000 ether);  // accomplice gives up
        assertEq(vault.positionLiquidity(), liq0, "position untouched");
        assertEq(vault.lower(), int24(-600)); assertEq(vault.upper(), int24(600));
        v0;
    }

    /// posting the same reference again is a valid "refresh" (it moves 0 toward the pool)
    function _refreshRefInPlace() internal {
        uint160 ref = vault.refSqrtPriceX96();
        vm.prank(keeper);
        vault.postReferencePrice(ref);
    }

    // ---------------------------------------------------------------- review H-1: per-call window abuse
    function test_keeperWindowAbuseBounded() public {
        vm.prank(alice);
        vault.deposit{value: 100 ether}(100 ether, 100 ether, 0, alice);
        uint256 v0 = _vaultValue();
        (uint160 sp,) = vault.sqrtPrice();

        // reference may not be placed above the pool price (it can only move toward the pool)
        uint160 above = uint160(uint256(sp) * _sqrt(1.0149e18 * 1e18) / 1e18);
        _skip(2 minutes);
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV2.ReferenceStep.selector);
        vault.postReferencePrice(above);

        // swapping the whole token side is refused; a large swap is cut at the 0.5% impact bound
        (, int24 tick) = vault.sqrtPrice();
        int24 c = tick / 60 * 60;
        (, uint256 t1) = vault.getTotalAmounts();
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV2.SwapTooLarge.selector);
        vault.rebalance(c - 120, c + 120, false, t1, 0);

        uint256 losses;
        for (uint256 k; k < 5; k++) {
            (, tick) = vault.sqrtPrice();
            c = tick / 60 * 60;
            (, t1) = vault.getTotalAmounts();
            vm.prank(keeper);
            vault.rebalance(c - 120, c + 120, false, t1 * 59 / 100, type(uint160).max / 2); // keeper asks for no limit
            (, int24 t2) = vault.sqrtPrice();
            assertLe(t2 - tick, 60, "swap moved price at most ~0.5%");
            for (uint256 i; i < 200; i++) { (, int24 t) = vault.sqrtPrice(); if (t <= 0) break; attacker.swap(true, 0.5 ether); }
            _skip(10 minutes);
            _refreshRefInPlace();
            losses = v0 > _vaultValue() ? v0 - _vaultValue() : 0;
            console2.log("round", k, "cumulative vault loss bps", losses * 10_000 / v0);
        }
        assertLt(losses * 10_000 / v0, 60, "five abusive rebalances cost < 0.6% (v1: unbounded)");

        // rate limit
        (, tick) = vault.sqrtPrice();
        c = tick / 60 * 60;
        vm.prank(keeper);
        vault.rebalance(c - 120, c + 120, false, 0, 0);
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV2.TooSoon.selector);
        vault.rebalance(c - 120, c + 120, false, 0, 0);
    }

    function test_rebalanceRangeRules() public {
        vm.prank(alice);
        vault.deposit{value: 10 ether}(10 ether, 10 ether, 0, alice);
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV2.BadRange.selector);
        vault.rebalance(6000, 7200, false, 0, 0);      // does not contain the current tick
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV2.BadRange.selector);
        vault.rebalance(-60, 0 + 0, false, 0, 0);      // excludes tick 0 (upper is exclusive)
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV2.BadRange.selector);
        vault.rebalance(0, 60, false, 0, 0);           // contains tick 0 but only 60 wide (< 120 minimum)
        vm.prank(keeper);
        vault.rebalance(-60, 60, false, 0, 0);         // 120 wide around the price: allowed
    }

    // ---------------------------------------------------------------- review M-1: owner cannot block withdrawals
    function test_badFeeRecipientCannotBlockWithdrawals() public {
        vm.prank(alice);
        (uint256 s,,) = vault.deposit{value: 100 ether}(100 ether, 100 ether, 0, alice);
        for (uint256 i; i < 5; i++) { router.swap(true, 50 ether); router.swap(false, 50 ether); }
        RevertingRecipient r = new RevertingRecipient();
        vault.setFeeRecipient(address(r));
        vm.prank(alice);
        (uint256 w0, uint256 w1) = vault.withdraw(s, 0, 0, alice);
        assertGt(w0 + w1, 199 ether, "withdrawal goes through");
        assertGt(vault.owed0() + vault.owed1(), 0, "fee kept aside");
        vm.expectRevert(PactolusVaultV2.TransferFailed.selector);
        vault.claimFees();                                       // only the claim fails
        vault.setFeeRecipient(treasury);
        (uint256 o0, uint256 o1) = (vault.owed0(), vault.owed1());
        vault.claimFees();
        assertEq(treasury.balance, o0);
        assertEq(gold.balanceOf(treasury), o1);
        vm.expectRevert(PactolusVaultV2.BadConfig.selector);
        vault.setFeeRecipient(address(0));
    }

    function test_owedFeesNotCountedForDepositors() public {
        vm.prank(alice);
        vault.deposit{value: 100 ether}(100 ether, 100 ether, 0, alice);
        for (uint256 i; i < 10; i++) { router.swap(true, 50 ether); router.swap(false, 50 ether); }
        _skip(2 minutes);
        _postRef();
        vault.compound();
        (uint256 o0, uint256 o1) = (vault.owed0(), vault.owed1());
        assertGt(o0 + o1, 0);
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        // everything the vault holds = depositors' totals + owed (within pool rounding)
        uint256 raw = address(vault).balance + gold.balanceOf(address(vault));
        (uint160 sp,) = vault.sqrtPrice(); sp;
        assertGe(t0 + t1 + o0 + o1, raw, "owed is outside the depositors' totals");
        vm.prank(bob);
        (uint256 sb,,) = vault.deposit{value: 10 ether}(10 ether, 10 ether, 0, bob);
        vm.prank(bob);
        (uint256 b0, uint256 b1) = vault.withdraw(sb, 0, 0, bob);
        assertLe(b0 + b1, 20 ether, "bob cannot take the owed fees");
        assertEq(vault.owed0(), o0);
    }

    // ---------------------------------------------------------------- review finding: refund re-entry
    function test_refundCallbackCannotMovePrice() public {
        vm.prank(alice);
        vault.deposit{value: 100 ether}(100 ether, 100 ether, 0, alice);
        RefundAttacker at = new RefundAttacker(vault, router, gold);
        vm.deal(address(at), 300 ether);
        gold.mint(address(at), 300 ether);
        vm.expectRevert(PactolusVaultV2.PriceMoved.selector);
        at.go{value: 200 ether}(100 ether, 100 ether);
    }

    // ---------------------------------------------------------------- timelocks and ownership
    function test_timelocks() public {
        address k2 = makeAddr("k2");
        vault.proposeKeeper(k2);
        vm.expectRevert(PactolusVaultV2.NotReady.selector);
        vault.applyKeeper();
        _skip(DELAY);
        vault.applyKeeper();
        assertEq(vault.keeper(), k2);
        vault.revokeKeeper();                       // instant
        assertEq(vault.keeper(), address(0));

        vault.proposePerformanceFee(2000);
        vm.expectRevert(PactolusVaultV2.NotReady.selector);
        vault.applyPerformanceFee();
        _skip(DELAY);
        vault.applyPerformanceFee();
        assertEq(vault.performanceFeeBps(), 2000);
        vault.lowerPerformanceFee(500);             // instant
        assertEq(vault.performanceFeeBps(), 500);

        PactolusVaultV2.Params memory p = PactolusVaultV2.Params(10 minutes, 2000, 50, 120, 50, 6000, 600, 1000);
        vm.expectRevert(PactolusVaultV2.BadConfig.selector); // deviation above the 5% ceiling
        vault.proposeParams(p);
        p.maxDeviationBps = 300;
        vault.proposeParams(p);
        vm.expectRevert(PactolusVaultV2.NotReady.selector);
        vault.applyParams();
        _skip(DELAY);
        vault.applyParams();
        assertEq(vault.maxDeviationBps(), 300);
    }

    function test_factoryTwoStepOwnership() public {
        address o2 = makeAddr("o2");
        factory.transferOwnership(o2);
        assertEq(factory.owner(), address(this));
        vm.prank(alice);
        vm.expectRevert(PactolusFactoryV2.NotOwner.selector);
        factory.acceptOwnership();
        vm.prank(o2);
        factory.acceptOwnership();
        assertEq(factory.owner(), o2);
    }

    // ---------------------------------------------------------------- re-review H-1: sandwiched ratchet is capped per day
    function test_ratchetCappedByDailyDrift() public {
        vm.prank(alice);
        vault.deposit{value: 100 ether}(100 ether, 100 ether, 0, alice);
        uint160 start = vault.refSqrtPriceX96();
        uint256 posts; bool capped;
        for (uint256 i; i < 60; i++) {
            _skip(2 minutes);
            uint160 ref = vault.refSqrtPriceX96();
            uint160 target = uint160(uint256(ref) * _sqrt(1.0049e18 * 1e18) / 1e18);
            uint256 pushed;                                  // accomplice pushes the pool just past the target (same block) ...
            for (uint256 k; k < 200; k++) { (uint160 pool,) = vault.sqrtPrice(); if (pool >= target) break; attacker.swap(false, 250 ether); pushed += 250 ether; }
            vm.prank(keeper);
            try vault.postReferencePrice(target) { posts++; } catch (bytes memory err) {
                assertEq(bytes4(err), PactolusVaultV2.DriftLimit.selector, "stopped by the daily drift cap");
                capped = true;
            }
            if (pushed > 0) attacker.swap(true, pushed);     // ... and restores it
            if (capped) break;
        }
        assertTrue(capped, "drift cap reached");
        uint256 moved = uint256(vault.refSqrtPriceX96()) ** 2 / uint256(start) * 1e18 / uint256(start);
        console2.log("ratchet posts before the cap:", posts, "reference moved (1e18 = 0%)", moved);
        assertLt(moved, 1.101e18, "reference moved at most ~10% in the window");
    }

    function test_bigMoveNeedsTimelockedReset() public {
        vm.prank(alice);
        vault.deposit{value: 100 ether}(100 ether, 100 ether, 0, alice);
        router.swap(true, 8_000 ether);                      // ~-20% crash
        uint256 posts;
        for (uint256 i; i < 80; i++) {
            (uint160 pool,) = vault.sqrtPrice();
            uint160 ref = vault.refSqrtPriceX96();
            uint160 next = uint160(uint256(ref) * 0.99776e18 / 1e18);
            if (next < pool) next = pool;
            _skip(2 minutes);
            vm.prank(keeper);
            try vault.postReferencePrice(next) { posts++; } catch (bytes memory err) {
                assertEq(bytes4(err), PactolusVaultV2.DriftLimit.selector);
                break;
            }
        }
        console2.log("posts before the cap:", posts);
        vm.prank(alice);
        vm.expectRevert(PactolusVaultV2.PriceDeviation.selector);
        vault.deposit{value: 1 ether}(1 ether, 1 ether, 0, alice);   // deposits pause visibly
        (uint160 now_,) = vault.sqrtPrice();
        vault.proposeReferenceReset(now_);
        vm.expectRevert(PactolusVaultV2.NotReady.selector);
        vault.applyReferenceReset();
        _skip(DELAY);
        (now_,) = vault.sqrtPrice();
        vault.cancelPending("refReset");
        vault.proposeReferenceReset(now_);
        _skip(DELAY);
        vault.applyReferenceReset();
        _skip(2 minutes);                                    // keeper refreshes, deposits work again
        uint160 r2 = vault.refSqrtPriceX96();
        vm.prank(keeper);
        vault.postReferencePrice(r2);
        vm.prank(alice);
        vault.deposit{value: 1 ether}(1 ether, 1 ether, 0, alice);
    }

    // ---------------------------------------------------------------- re-review M-2: owner is not a keeper; ownership timelocked
    function test_ownerIsNotKeeper() public {
        uint160 ref = vault.refSqrtPriceX96();
        vm.expectRevert(PactolusVaultV2.NotKeeper.selector);
        vault.postReferencePrice(ref);
        vm.expectRevert(PactolusVaultV2.NotKeeper.selector);
        vault.rebalance(-120, 120, false, 0, 0);
        vault.revokeKeeper();
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV2.NotKeeper.selector);   // revoked keeper is out
        vault.postReferencePrice(ref);
    }

    function test_ownershipTransferTimelocked() public {
        address o2 = makeAddr("o2");
        vault.transferOwnership(o2);
        vm.prank(o2);
        vm.expectRevert(PactolusVaultV2.NotReady.selector);
        vault.acceptOwnership();
        _skip(DELAY);
        vm.prank(o2);
        vault.acceptOwnership();
        assertEq(vault.owner(), o2);
    }

    // ---------------------------------------------------------------- re-review M-1 / L-2: parameter floors and ceilings
    function _sane() internal pure returns (PactolusVaultV2.Params memory) {
        return PactolusVaultV2.Params(15 minutes, 150, 50, 2 minutes, 50, 6000, 10 minutes, 1000);
    }

    function test_paramFloors() public {
        PactolusVaultV2.Params memory q;
        q = _sane(); q.minRefInterval = 0;          vm.expectRevert(PactolusVaultV2.BadConfig.selector); vault.proposeParams(q);
        q = _sane(); q.minRebalanceInterval = 0;    vm.expectRevert(PactolusVaultV2.BadConfig.selector); vault.proposeParams(q);
        q = _sane(); q.maxRefStepBps = 500;         vm.expectRevert(PactolusVaultV2.BadConfig.selector); vault.proposeParams(q);
        q = _sane(); q.minRefInterval = 20 minutes; vm.expectRevert(PactolusVaultV2.BadConfig.selector); vault.proposeParams(q);
        q = _sane(); q.maxDailyDriftBps = 9000;     vm.expectRevert(PactolusVaultV2.BadConfig.selector); vault.proposeParams(q);
        vault.proposeParams(_sane());               // sane set accepted
        vm.expectRevert(PactolusFactoryV2.BadConfig.selector);
        new PactolusFactoryV2(PM, SV, address(this), keeper, treasury, 0);   // zero timelock refused
    }

    // ---------------------------------------------------------------- re-review L-1: impact limit exact in both directions
    function test_impactLimitBothDirectionsAtMax() public {
        PactolusVaultV2.Params memory p = PactolusVaultV2.Params(15 minutes, 500, 50, 2 minutes, 200, 9000, 10 minutes, 1000);
        vault.proposeParams(p);
        _skip(DELAY);
        vault.applyParams();
        _postRef();                              // empty vault: reference set freely near the pool
        vm.prank(alice);
        vault.deposit{value: 100 ether}(100 ether, 100 ether, 0, alice);
        for (uint256 d; d < 2; d++) {
            _skip(2 minutes);
            _postRefNear();
            (, int24 tick) = vault.sqrtPrice();
            int24 c = tick / 60 * 60;
            (uint256 t0, uint256 t1) = vault.getTotalAmounts();
            bool z = d == 0;
            vm.prank(keeper);
            vault.rebalance(c - 600, c + 600, z, (z ? t0 : t1) * 85 / 100, 0);   // runs into the 2% auto limit, must not revert
            _skip(10 minutes);
        }
    }

    function _postRefNear() internal {
        (uint160 pool,) = vault.sqrtPrice();
        uint160 ref = vault.refSqrtPriceX96();
        uint160 next = pool > ref ? uint160(uint256(ref) * 1.00224e18 / 1e18) : uint160(uint256(ref) * 0.99776e18 / 1e18);
        if (pool > ref ? next > pool : next < pool) next = pool;
        vm.prank(keeper);
        vault.postReferencePrice(next);
    }
}
