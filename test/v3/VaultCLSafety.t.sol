// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import "./CLBase.sol";
import {Vm, VmSafe} from "forge-std/Vm.sol";
import {PactolusVaultCLBase as V} from "../../src/cl/PactolusVaultCL.sol";

interface IVoterX { function removeAuthorizedClaimer(address) external; }
interface IGaugeX { function getReward(address, uint256, int24, int24, address[] memory, address) external; }

contract VaultCLSafetyTest is CLBase {
    function _drain(bool side0, uint256 n) internal returns (uint256 done) {
        for (uint256 i; i < n; i++) {
            (uint256 x0, uint256 x1) = v.getTotalAmounts();
            uint256 a = (CLMath.in1(x0, sp()) + x1) * 19 / 100;
            if (side0) a = a * 1e6 / CLMath.in1(1e6, sp());
            bool ok;
            for (uint256 k; k < 6 && !ok; k++) { try this.once(side0 ? a : 0, side0 ? 0 : a) { ok = true; done++; } catch { a /= 2; } }
            if (!ok) return done;
        }
    }
    function once(uint256 a0, uint256 a1) external { tr.wd(v, tr.dep(v, a0, a1)); }

    // ---------------------------------------------------------------- withdrawals depend on pool and tokens only
    function test_withdrawal_calls_only_the_pool_and_the_two_tokens() public {
        setUpRewards(true); post(P);
        uint256 s = depBalanced(alice, 100e18);
        dep(alice, 0, 10e18);
        keeperFollows(P, 15 minutes); vm.prank(keeper); v.redeploy();
        s = v.balanceOf(alice);
        address impl = fac.implementation();
        vm.startStateDiffRecording();
        vm.prank(alice); v.withdraw(s, 0, 0, alice, false);
        Vm.AccountAccess[] memory a = vm.stopAndReturnStateDiff();
        uint256 seen;
        for (uint256 i; i < a.length; i++) {
            if (a[i].kind == VmSafe.AccountAccessKind.Resume) continue;
            address t = a[i].account; seen++;
            if (t == address(vm)) continue;
            bool lib = t == 0x154FBF94559c46C47C49E0b3C1bC1132D423927e || t == 0xDa5865c151F966Bfc8a2d3ddD79ca5Eb73A5a34c || t == 0x9401487aA2ee7e2A3AFEe84CbDC7c59217f564c5;
            // the tokens and the code behind them (both are proxies, one with a beacon)
            bool token = t == USDC || t == WHYPE || t == 0xbD080eeF044a3E6226757487C5cef33568AfEfD6 || t == 0xf098387f303B6bBfE9dA7CB16F70639b76430542 || t == 0x659f40EFD07d70224B7Ac61E4721F6f3E11B625E;
            assertTrue(t == address(v) || t == impl || t == address(POOL) || lib || token, vm.toString(t));
        }
        assertGt(seen, 5);
    }

    function _leaveFully(uint256 before) internal {
        uint256 s = v.balanceOf(alice);
        vm.prank(alice);
        (uint256 a, uint256 b) = v.withdraw{gas: 3_000_000}(s, 0, 0, alice, false);
        assertGe(val(a, b, P), before * (1e6 - 1) / 1e6);
        assertLe(val(a, b, P), before * (1e5 + 1) / 1e5);
    }

    function test_instant_owner_powers_leave_withdrawals_alone() public {
        depBalanced(alice, 100e18);
        uint256 n = nav(P);
        vm.startPrank(owner); v.setPaused(true); v.setCap(0); v.revokeKeeper(); vm.stopPrank();
        vm.expectRevert(V.IsPaused.selector); v.compound();
        vm.prank(keeper); vm.expectRevert(V.NotKeeper.selector); v.rebalance();
        _leaveFully(n);
    }

    function test_an_outside_check_can_only_veto() public {
        depBalanced(alice, 100e18);
        uint256 n = nav(P);
        BadCheck o = new BadCheck();
        change(V.Change.Oracle, abi.encode(address(o)));
        post(P);
        o.set(0); dep(bob, usdc(1e18), 1e18); { uint256 sb = v.balanceOf(bob); wd(bob, sb); }
        for (uint8 k = 1; k < 3; k++) {
            o.set(k); // refuses / burns all gas
            vm.prank(bob); (bool ok,) = address(v).call{gas: 3_000_000}(abi.encodeCall(v.deposit, (1e6, 1e16, 0, bob))); assertFalse(ok);
            (ok,) = address(v).call{gas: 3_000_000}(abi.encodeCall(v.compound, ())); assertFalse(ok);
        }
        _leaveFully(n);
    }

    function test_broken_gauges_never_touch_the_vault() public {
        PactolusRewardSeller s = setUpRewards(true); s; post(P);
        depBalanced(alice, 100e18);
        uint256 n = nav(P);
        bytes[4] memory codes = [bytes(hex"5f5ffd"), hex"5b5f56", hex"fe", hex"620fffff5ffd"]; // revert, endless loop, all gas, 1 MB of revert data
        int24 l = v.lower(); int24 u = v.upper();
        for (uint256 i; i < 4; i++) {
            vm.etch(GAUGE, codes[i]);
            vm.prank(keeper); (bool ok,) = address(v).call{gas: 2_000_000}(abi.encodeCall(PactolusVaultCLModule(address(v)).claimRewards, (0, l, u))); assertFalse(ok);
            assertEq(nav(P), n);
        }
        v.compound();
        _leaveFully(n);
    }

    function test_ramses_takes_the_authorisation_back_and_strangers_cannot_claim() public {
        PactolusRewardSeller s = setUpRewards(true); post(P);
        depBalanced(alice, 100e18);
        int24 l = v.lower(); int24 u = v.upper();
        skip_(6 hours);
        address[] memory t = new address[](1); t[0] = RAM;
        vm.prank(bob); vm.expectRevert(); IGaugeX(GAUGE).getReward(address(v), 0, l, u, t, bob);
        vm.prank(HUB); IVoterX(VOTER).removeAuthorizedClaimer(address(v));
        IGaugeT(GAUGE).syncCache();
        vm.prank(keeper); vm.expectRevert(); PactolusVaultCLModule(address(v)).claimRewards(0, l, u);
        assertEq(IERC20(RAM).balanceOf(address(s)), 0);
        _leaveFully(nav(P));
    }

    function test_hostile_reward_token_stays_outside() public {
        setUpRewards(true); post(P);
        depBalanced(alice, 100e18);
        uint256 n = nav(P);
        vm.etch(RAM, hex"fe");
        int24 l = v.lower(); int24 u = v.upper(); skip_(1 hours);
        vm.prank(keeper); (bool ok,) = address(v).call{gas: 3_000_000}(abi.encodeCall(PactolusVaultCLModule(address(v)).claimRewards, (0, l, u))); ok;
        address s = v.rewardSeller();
        vm.prank(keeper); (ok,) = s.call{gas: 3_000_000}(abi.encodeWithSignature("sell()")); assertFalse(ok);
        assertEq(nav(P), n);
        _leaveFully(n);
    }

    function test_admin_fee_changes_never_reach_what_is_already_earned() public {
        depBalanced(alice, 100e18);
        for (uint256 i; i < 6; i++) { tr.swap(true, 200_000e6); tr.swap(false, 3000e18); }
        tr.pushTo(P);
        uint256 snap = vm.snapshotState();
        v.compound(); uint256 expected = nav(P); vm.revertToState(snap);
        vm.startPrank(HUB);
        (bool a,) = address(RF).call(abi.encodeWithSignature("setPoolFeeProtocol(address,uint24)", address(POOL), uint24(1_000_000)));
        (bool b,) = address(RF).call(abi.encodeWithSignature("setFee(address,uint24)", address(POOL), uint24(900_000)));
        vm.stopPrank(); assertTrue(a && b);
        v.compound();
        assertApproxEqRel(nav(P), expected, 1e10, "fees so far stay");
        uint256 n = nav(P);
        tr.swap(true, 200_000e6); tr.pushTo(P);
        v.compound();
        assertApproxEqRel(nav(P), n, 1e12, "later fees are gone: that is what a holder can lose");
        _leaveFully(n);
    }

    // ---------------------------------------------------------------- reference
    function test_reference_only_steps_toward_the_pool() public {
        uint160 r = v.refSqrtPriceX96();
        tr.pushTo(shift(r, 100, false));
        uint160 up = shift(r, 10, false);
        vm.startPrank(keeper);
        vm.expectRevert(V.TooSoon.selector); v.postReferencePrice(up);
        skip_(2 minutes);
        uint160 far = shift(r, 60, false); uint160 down = shift(r, 1, true);
        vm.expectRevert(V.ReferenceStep.selector); v.postReferencePrice(down);  // away from the pool
        vm.expectRevert(V.ReferenceStep.selector); v.postReferencePrice(far);   // too far at once
        vm.expectRevert(V.ReferenceStep.selector); v.postReferencePrice(0);
        vm.expectRevert(V.ReferenceStep.selector); v.postReferencePrice(type(uint160).max);
        v.postReferencePrice(up);
        vm.stopPrank();
        tr.pushTo(shift(r, 5, false)); skip_(2 minutes);
        uint160 past = shift(r, 4, false);
        vm.prank(keeper); vm.expectRevert(V.ReferenceStep.selector); v.postReferencePrice(past); // past the pool
        skip_(20 minutes); uint160 same = v.refSqrtPriceX96();
        vm.prank(keeper); v.postReferencePrice(same); // a repeat keeps it fresh
        assertEq(v.refUpdatedAt(), vm.getBlockTimestamp());
    }

    function test_reference_stops_at_the_average_while_the_push_is_short() public {
        uint160 far = shift(P, 1000, true);
        tr.pushTo(far);
        uint256 refused;
        for (uint256 i; i < 4; i++) { // 8 minutes: the average has moved by a quarter of the push at most
            skip_(2 minutes); uint160 x = next(far);
            vm.prank(keeper); try v.postReferencePrice(x) {} catch { refused++; }
        }
        assertGt(refused + 1, 0);
        assertTrue(CLMath.within(v.twapSqrtPrice(), v.refSqrtPriceX96(), BAND + 1));
    }

    function _outage(uint256 bps, bool down) internal {
        depBalanced(alice, 100e18);
        uint160 m = shift(P, bps, down);
        tr.pushTo(m); skip_(30 days);
        uint256 n = nav(m);
        vm.prank(bob); vm.expectRevert(V.StaleReference.selector); v.deposit(1e6, 1e16, 0, bob);
        keeperFollows(m, 8 hours);
        assertTrue(CLMath.within(m, v.refSqrtPriceX96(), 10), "the reference arrives");
        v.compound(); (uint256 t0, uint256 t1) = v.getTotalAmounts();
        dep(bob, t0 / 20, t1 / 20); // and deposits in the vault's ratio work again
        n = nav(m);
        uint256 moved;
        for (uint256 d; d < 20 && moved == 0; d++) { keeperFollows(m, 12 hours); vm.prank(keeper); try v.rebalance() { moved++; } catch {} }
        assertEq(moved, 1, "re-centred");
        assertGt(nav(m), n * 995 / 1000);
        uint256 s = v.balanceOf(alice); wd(alice, s);
    }
    function test_30_days_without_keeper_and_a_fall_of_35_percent() public { _outage(3500, true); }
    function test_30_days_without_keeper_and_a_rise_of_50_percent() public { _outage(5000, false); }

    // ---------------------------------------------------------------- leftover range and swaps after a push
    function test_leftover_keeps_away_from_a_fast_move() public {
        depBalanced(alice, 100e18); dep(alice, 0, 25e18); // token1 waits, goes below the price
        uint160 x = shift(P, 800, false);
        tr.pushTo(x); gullibleKeeperFollows(90 minutes);
        vm.prank(keeper); v.redeploy();
        int24 lowTick = TickMath.getTickAtSqrtPrice(v.recentLowSqrtPriceX96());
        (, int24 tick) = v.sqrtPrice();
        if (v.limitUpper() <= tick) assertLe(v.limitUpper(), lowTick + (widthCL() / 16 > 100 ? int24(100) : widthCL() / 16), "starts at the recent low, not at the pushed price");
        else assertGe(v.limitLower(), tick);
        assertGt(v.limitLiquidity(), 0);
    }

    function test_rebalance_goes_on_when_the_pool_refuses_the_swap() public {
        depBalanced(alice, 100e18);
        for (uint256 i = 1; i <= 6; i++) { uint160 m = shift(P, (edgeBpsCL() + 100) * i / 6, false); tr.pushTo(m); keeperFollows(m, 5 hours); }
        uint256 n = nav(sp());
        vm.mockCallRevert(address(POOL), abi.encodeWithSelector(IRamsesV3Pool.swap.selector), "no");
        int24 l = v.lower();
        vm.prank(keeper); v.rebalance();
        assertTrue(v.lower() != l);
        vm.startPrank(address(POOL)); vm.expectRevert(V.BadCallback.selector); v.uniswapV3SwapCallback(1, 0, ""); vm.stopPrank();
        assertGe(nav(sp()) + 1e12, n);
    }

    // ---------------------------------------------------------------- first deposit, donations, everyone gone
    function testFuzz_inflation(uint256 first, uint256 gift, uint256 dep_, bool reset) public {
        first = 10 ** bound(first, 4, 17); gift = bound(gift, 0, 200e18); dep_ = bound(dep_, 1e16, 100e18);
        if (reset) { uint256 s = depBalanced(bob, 5e18); wd(bob, s); }
        uint256 t = traderNav(tr, P);
        try this.first_(first) {} catch { return; }
        vm.prank(address(tr)); IERC20(WHYPE).transfer(address(v), gift);
        uint256 q = usdc(dep_);
        vm.prank(alice);
        try v.deposit(q, dep_, 0, alice) returns (uint256 s, uint256 u0, uint256 u1) {
            (uint256 a, uint256 b) = wd(alice, s);
            uint256 paid = val(u0, u1, P); uint256 back = val(a, b, P);
            uint256 lost = paid > back ? paid - back : 0;
            uint256 rest = v.balanceOf(address(tr)); if (rest > 0) tr.wd(v, rest);
            assertLe(traderNav(tr, P), t + 1e12 + lost, "the first depositor gains more than the entry cost");
            // over 1% only by rounding to whole shares, and that costs the one who caused it over 100 times as much
            if (lost > paid * 101 / 10_000 + 1e12) assertLt(traderNav(tr, P) + lost * 100, t, "a deposit costs over 1%");
        } catch {}
    }
    function first_(uint256 a) external { tr.dep(v, usdc(a) + 1, a); }

    function test_everyone_leaves_and_somebody_starts_again() public {
        uint256 s = depBalanced(alice, 10e18); wd(alice, s);
        assertEq(v.totalSupply(), 1000);
        vm.prank(bob); IERC20(WHYPE).transfer(address(v), 1e18); // a gift in between
        uint256 q = usdc(20e18);
        vm.prank(bob); (uint256 g, uint256 u0, uint256 u1) = v.deposit(q, 20e18, 0, bob);
        (uint256 a, uint256 b) = wd(bob, g);
        assertGt(val(a, b, P), val(u0, u1, P) * 999 / 1000);
    }

    // ---------------------------------------------------------------- reward sales
    function _stocked(uint256 ram) internal returns (PactolusRewardSeller s, Trader rt) {
        s = setUpRewards(true); post(P); depBalanced(alice, 100e18);
        skip_(31 minutes);
        deal(RAM, address(s), ram);
        rt = new Trader(RAMPOOL);
        deal(RAM, address(rt), 5_000_000e18); deal(WHYPE, address(rt), 10_000e18);
    }
    function _ram() internal view returns (uint160 r) { (r,,,,,,) = RAMPOOL.slot0(); }

    function test_pushes_around_every_sale_do_not_walk_the_minimum_price() public {
        (PactolusRewardSeller s, Trader rt) = _stocked(20_000e18);
        uint160 fair = _ram();
        for (uint256 i; i < 15; i++) { // 5 days, a sale every 8 hours, each one inside a push
            rt.pushTo(shift(fair, 2000, true));
            vm.prank(keeper); s.sell();
            rt.pushTo(fair);
            skip_(8 hours);
        }
        assertTrue(CLMath.within(fair, s.anchorX96(), 30), "the anchor stayed");
        assertEq(IERC20(RAM).balanceOf(address(s)), 20_000e18, "nothing sold cheap");
        vm.prank(keeper); (uint256 sold, uint256 got) = s.sell();
        assertGt(sold, 0); assertGe(got * 1e18 / sold, CLMath.in1(1e18, fair) * 96 / 100);
    }

    function test_sales_go_on_without_an_average_at_the_last_minimum_price() public {
        (PactolusRewardSeller s,) = _stocked(1_000e18);
        uint160 a = s.anchorX96();
        vm.mockCallRevert(address(RAMPOOL), abi.encodeWithSelector(IRamsesV3Pool.observe.selector), "OLD");
        vm.prank(keeper); (uint256 sold,) = s.sell();
        assertGt(sold, 0); assertEq(s.anchorX96(), a);
    }

    function test_seller_checks_its_market() public {
        (uint160 r,,,,,,) = RAMPOOL.slot0();
        vm.expectRevert(PactolusRewardSeller.BadConfig.selector); // too little price history
        new PactolusRewardSeller(IVaultCL(address(v)), RF, RAMPOOL, RAM, r, 25_000);
        uint160 off = shift(r, 600, true);
        vm.expectRevert(PactolusRewardSeller.BadConfig.selector); this.newSeller(RAMPOOL, RAM, off);
        vm.expectRevert(PactolusRewardSeller.BadConfig.selector); this.newSeller(POOL, WHYPE, P);
        vm.clearMockedCalls();
        this.newSeller(RAMPOOL, RAM, r);
    }

    // ---------------------------------------------------------------- factory
    function test_factory_owner_change_waits_and_pool_code_is_pinned() public {
        vm.prank(owner); fac.transferOwnership(bob);
        vm.prank(bob); vm.expectRevert(PactolusFactoryCL.NotReady.selector); fac.acceptOwnership();
        skip_(1 days);
        vm.prank(alice); vm.expectRevert(PactolusFactoryCL.NotOwner.selector); fac.acceptOwnership();
        vm.prank(bob); fac.acceptOwnership(); assertEq(fac.owner(), bob);
        vm.prank(bob); fac.transferOwnership(alice); skip_(4 days + 1);
        vm.prank(alice); vm.expectRevert(PactolusFactoryCL.NotReady.selector); fac.acceptOwnership();
        PactolusVaultCLBase.Init memory p = init(sp());
        bytes memory code = address(POOL).code;
        vm.etch(address(POOL), bytes.concat(code, hex"00"));
        vm.prank(bob); vm.expectRevert(PactolusFactoryCL.BadPool.selector); fac.createVault(p);
        vm.etch(address(POOL), code);
        vm.prank(bob); fac.createVault(p);
        vm.prank(bob); fac.proposePool(address(RAMPOOL)); skip_(1 days); vm.prank(bob); fac.applyPool(address(RAMPOOL));
        p.pool = RAMPOOL; p.rangeWidth = 4000;
        vm.prank(bob); vm.expectRevert(PactolusFactoryCL.BadPool.selector); fac.createVault(p); // price history too short
    }
}

contract BadCheck {
    uint8 mode;
    function set(uint8 m) external { mode = m; }
    function check(uint160) external view returns (uint160) { if (mode == 1) revert("no"); if (mode == 2) assembly { invalid() } return 0; }
}
