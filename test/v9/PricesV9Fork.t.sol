// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {V9Setup, IERC20s} from "./V9Setup.sol";
import {PactolusVaultV9Base} from "../../src/PactolusVaultV9.sol";
import {PactolusMathV9} from "../../src/PactolusMathV9.sol";
import {TickMath} from "../../src/lib/TickMath.sol";

/// References, deposit prices, swap limits and range edges of a vault with both keys at work.
contract PricesV9ForkTest is V9Setup {
    event ReferencePrice(uint160 sqrtPriceX96, uint160 anchorSqrtPriceX96);

    /// pool, second key and reference go to p together, in steps of at most 0.4%
    function _walkTo(uint160 p, uint256 pause) internal {
        for (uint256 i; i < 400; i++) {
            uint160 r = vault.refSqrtPriceX96();
            if (r == p) return;
            uint160 x = p > r ? _off(r, 40) : _off(r, -40);
            if (p > r ? x > p : x < p) x = p;
            trader.swapTo(x);
            vm.warp(vm.getBlockTimestamp() + pause);
            _mark(x);
            vm.prank(keeper);
            vault.postReferencePrice(x);
        }
        revert("not there");
    }

    // ---------------------------------------------------------------- references
    function test_aReferenceSentBeforeATrade() public {
        trader.swapTo(_off(MKT, -10));
        uint160 sent = _off(MKT, -9); // chosen with the pool 0.10% below
        vm.warp(vm.getBlockTimestamp() + 61);
        uint256 id = vm.snapshotState();

        trader.swapTo(_off(MKT, -5)); // the pool came back: the pool price is taken
        (uint160 pool,) = vault.sqrtPrice();
        vm.prank(keeper);
        vault.postReferencePrice(sent);
        assertEq(vault.refSqrtPriceX96(), pool);
        assertEq(vault.refUpdatedAt(), vm.getBlockTimestamp());

        vm.revertToState(id);
        trader.swapTo(_off(MKT, 5)); // on the other side of the old reference: that one is kept, and is fresh again
        vm.expectEmit(true, true, true, false, address(vault));
        emit ReferencePrice(MKT, 0);
        vm.prank(keeper);
        vault.postReferencePrice(sent);
        assertEq(vault.refSqrtPriceX96(), MKT);
        assertEq(vault.refUpdatedAt(), vm.getBlockTimestamp());
    }

    function testFuzz_referencesStayBetweenOldAndPool(uint256 at, uint256 sent) public {
        uint160 pool = uint160(bound(at, _off(MKT, -300), _off(MKT, 300)));
        trader.swapTo(pool);
        sent = bound(sent, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE);
        vm.warp(vm.getBlockTimestamp() + 61);
        vm.prank(keeper);
        try vault.postReferencePrice(uint160(sent)) {
            uint160 r = vault.refSqrtPriceX96();
            assertTrue(pool < MKT ? r >= pool && r <= MKT : r <= pool && r >= MKT);
            assertGe(r, _off(MKT, -51));
            assertLe(r, _off(MKT, 51));
        } catch (bytes memory e) {
            assertEq(bytes4(e), PactolusVaultV9Base.ReferenceStep.selector);
            assertTrue(pool > _off(MKT, 49) || pool < _off(MKT, -49), "only a step that is too long is refused");
        }
    }

    // ---------------------------------------------------------------- deposits
    /// what the check's price costs a depositor counts toward the refusal like the slow prices do
    function test_theChecksPriceDoesNotLoosenTheRefusal() public {
        (, uint256 t1) = vault.getTotalAmounts();
        _walkTo(_off(MKT, -60), 61); // the recent high is still near the start: costs less than 1%
        vm.prank(bob);
        vault.deposit(0, t1 / 50, 0, bob);
        _walkTo(_off(MKT, -185), 61); // and here more
        (uint160 p,) = vault.sqrtPrice();
        uint256 id = vm.snapshotState();
        for (uint256 i; i < 3; i++) { // the second key at the pool's price, above, below: refused each time
            vm.warp(vm.getBlockTimestamp() + 1);
            _mark(i == 0 ? p : _off(p, i == 1 ? int256(95) : int256(-95)));
            vm.prank(bob);
            vm.expectRevert(PactolusMathV9.ImbalanceTooLarge.selector);
            vault.deposit(0, t1 / 50, 0, bob);
            vm.revertToState(id);
        }
    }

    // ---------------------------------------------------------------- the rebalance swap
    /// reference and anchor may lag behind the check's price; the swap is bound to all of them
    function test_theSwapEndsNearTheChecksPrice() public {
        _walkTo(_off(MKT, -540), 15 minutes);
        uint160 low = vault.refSqrtPriceX96();
        for (uint256 i; i < 130; i++) { // a day and more: the anchor is there as well
            vm.warp(vm.getBlockTimestamp() + 15 minutes);
            _mark(low);
            vm.prank(keeper);
            vault.postReferencePrice(low);
        }
        assertLt(vault.anchorSqrtPriceX96(), _off(low, 20));
        uint160 market = _off(low, 99); // up 1%: the second key follows, the reference is held
        trader.swapTo(market);
        vm.warp(vm.getBlockTimestamp() + 61);
        _mark(market);
        vm.prank(keeper);
        vault.postReferencePrice(low);
        trader.swapTo(_off(market, -95));
        vm.prank(keeper);
        vault.rebalance();
        (uint160 p,) = vault.sqrtPrice();
        assertGe(p, _off(market, -96), "no sale further from the check's price than it was already");
    }

    // ---------------------------------------------------------------- range edges
    function test_aPriceRightAtAnEdge() public {
        for (uint256 side; side < 2; side++) {
            uint256 id = vm.snapshotState();
            // idle tokens of both kinds
            trader.swapTo(MKT);
            deal(USDC, address(vault), IERC20s(USDC).balanceOf(address(vault)) + 20_000e6);
            vm.deal(address(vault), address(vault).balance + 300 ether);
            uint160 edge = side == 0 ? TickMath.getSqrtPriceAtTick(vault.lower()) + 1 : TickMath.getSqrtPriceAtTick(vault.upper()) - 1;
            _walkTo(edge, 61);
            (uint160 p,) = vault.sqrtPrice();
            assertEq(p, edge);
            vault.compound();
            _ratio(bob, 0.1e18);
            vm.warp(vm.getBlockTimestamp() + 11 minutes);
            _mark(edge);
            vm.prank(keeper);
            vault.redeploy();
            _ratio(bob, 0.1e18);
            vm.revertToState(id);
        }
    }

    /// next to an edge the liquidity is what the scarcer token allows, as everywhere else in the range
    function test_edgesDoNotJump() public {
        deal(USDC, address(vault), IERC20s(USDC).balanceOf(address(vault)) + 20_000e6);
        uint160 edge = TickMath.getSqrtPriceAtTick(vault.lower());
        _walkTo(edge + 1e12, 61);
        uint128[2] memory liq;
        for (uint256 i; i < 2; i++) {
            uint256 id = vm.snapshotState();
            if (i == 1) { trader.swapTo(edge + 1); }
            vault.compound();
            liq[i] = vault.positionLiquidity();
            vm.revertToState(id);
        }
        assertApproxEqRel(uint256(liq[0]), liq[1], 1e10);
    }

    // ---------------------------------------------------------------- both ranges
    /// coming and going leaves each range as it was, also with the price inside both of them
    function test_comingAndGoingLeavesBothRanges() public {
        (, uint256 t1) = vault.getTotalAmounts();
        vm.prank(carol);
        vault.deposit(0, t1 / 4, 0, carol);
        vm.warp(vm.getBlockTimestamp() + 11 minutes);
        _mark(MKT);
        vm.prank(keeper);
        vault.redeploy();
        _walkTo(_off(MKT, -100), 61);
        (, int24 tick) = vault.sqrtPrice();
        assertTrue(tick > vault.limitLower() && tick < vault.limitUpper());
        (uint256 base, uint256 limit) = (vault.positionLiquidity(), vault.limitLiquidity());
        assertGt(limit, 0);
        uint256 id = vm.snapshotState();
        for (uint256 i; i < 3; i++) {
            uint256 got = _ratio(bob, 3e18);
            assertApproxEqRel(vault.positionLiquidity(), base * 4, 1e14);
            assertApproxEqRel(vault.limitLiquidity(), limit * 4, 1e14);
            vm.prank(bob);
            vault.withdraw(got, 0, 0, bob);
        }
        assertApproxEqRel(vault.positionLiquidity(), base, 1e14);
        assertApproxEqRel(vault.limitLiquidity(), limit, 1e14);
        vm.revertToState(id);
        // a deposit of one token: what fits into neither range waits for the next compound, which anyone can start
        vm.prank(bob);
        vault.deposit(0, t1 / 20, 0, bob);
        assertLe(vault.positionLiquidity() + vault.limitLiquidity(), (base + limit) * 106 / 100);
        vault.compound();
        assertGe(vault.positionLiquidity(), base);
    }

    // ---------------------------------------------------------------- few shares
    /// a vault with hardly any shares and much in it: a deposit loses next to nothing to rounding
    function test_roundingAtALowSupply() public {
        uint256 s = vault.balanceOf(alice);
        vm.prank(alice); vault.withdraw(s, 0, 0, alice);
        s = vault.balanceOf(bob);
        vm.prank(bob); vault.withdraw(s - 1, 0, 0, bob);
        uint256 supply = vault.totalSupply();
        assertEq(supply, 1_000_001);
        vm.deal(address(vault), 100 ether);
        deal(USDC, address(vault), 7_000e6);
        vault.compound();
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        uint256 worth = _usd(t0, t1) / supply; // of one share: about a cent
        for (uint256 i; i < 2; i++) {
            uint256 id = vm.snapshotState();
            (uint256 d0, uint256 d1) = i == 0 ? (t0 * 199 / 100_000, t1 * 199 / 100_000) : (uint256(0), uint256(42e6));
            vm.startPrank(carol);
            (uint256 got,,) = vault.deposit{value: d0}(d0, d1, 0, carol);
            (uint256 a, uint256 b) = vault.withdraw(got, 0, 0, carol);
            vm.stopPrank();
            assertGe(_usd(a, b) + 2 * worth + 10, i == 0 ? _usd(d0, d1) : d1 * 997 / 1000);
            assertGe(_usd(a, b), _usd(d0, d1) * 995 / 1000);
            vm.revertToState(id);
        }
    }

    function test_theFirstDepositLocksAMillion() public {
        _use(_create(address(this), 2400));
        _fund(alice);
        _mark(MKT);
        vm.prank(alice);
        vm.expectRevert(PactolusVaultV9Base.ZeroShares.selector);
        vault.deposit{value: 1e6}(1e6, 1e6, 0, alice);
        vm.prank(alice);
        vault.deposit{value: 1e12}(1e12, 1e6, 0, alice);
        assertEq(vault.balanceOf(address(0xdead)), 1_000_000);
    }
}
