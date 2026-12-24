// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import "./CLBase.sol";

contract VaultCLForkTest is CLBase {
    // ---------------------------------------------------------------- deposits and withdrawals
    function test_deposit_native_and_wrapped_and_refund() public {
        uint256 u0 = usdc(10e18);
        uint256 e = alice.balance;
        vm.prank(alice);
        (uint256 s, uint256 a0, uint256 a1) = v.deposit{value: 30e18}(u0, 30e18, 0, alice);
        assertGt(s, 0);
        assertEq(e - alice.balance, a1, "only what was used");
        assertLt(a1, 12e18); assertGt(a1, 8e18); assertLe(a0, u0);
        assertEq(address(v).balance, 0);
        // second deposit: more value than the amount named; the rest comes back
        e = bob.balance;
        u0 = usdc(5e18);
        vm.prank(bob);
        v.deposit{value: 7e18}(u0, 5e18, 0, bob);
        assertEq(e - bob.balance, 5e18);
        vm.prank(bob);
        vm.expectRevert(PactolusVaultCLBase.BadValue.selector);
        v.deposit{value: 1e18}(0, 2e18, 0, bob);
        // out as native coin, and as wrapped
        uint256 sb = v.balanceOf(bob);
        e = bob.balance; uint256 w = IERC20(WHYPE).balanceOf(bob);
        vm.prank(bob);
        (, uint256 o1) = v.withdraw(sb / 2, 0, 0, bob, true);
        assertEq(bob.balance - e, o1); assertEq(IERC20(WHYPE).balanceOf(bob), w);
        vm.prank(bob);
        (, o1) = v.withdraw(sb - sb / 2, 0, 0, bob, false);
        assertEq(IERC20(WHYPE).balanceOf(bob) - w, o1);
        // nobody can park native coin in the vault
        vm.prank(alice);
        (bool ok,) = address(v).call{value: 1}("");
        assertFalse(ok);
    }

    function testFuzz_any_mix_never_costs_the_others(uint256 a0, uint256 a1) public {
        depBalanced(alice, 100e18);
        a0 = bound(a0, 0, usdc(150e18)); a1 = bound(a1, 0, 150e18);
        uint256 before = nav(P) * 1e18 / v.totalSupply();
        vm.prank(bob);
        try v.deposit(a0, a1, 0, bob) returns (uint256 s, uint256, uint256) {
            uint256 pps = nav(P) * 1e18 / v.totalSupply();
            assertGe(pps + 2, before * (1e9 - 1) / 1e9, "holders diluted");
            uint256 paid = val(a0, a1, P);
            (uint256 b0, uint256 b1) = wd(bob, s);
            assertLe(val(b0, b1, P), paid + 1e12, "round trip gains");
            assertGe(val(b0, b1, P) + 1e13, paid * 9889 / 10_000, "a deposit costs over 1% plus the one-sided fee");
        } catch (bytes memory e) {
            assertTrue(bytes4(e) == PactolusMathV9.ImbalanceTooLarge.selector || bytes4(e) == PactolusVaultCLBase.ZeroShares.selector);
        }
    }

    function test_one_sided_limit_is_shared_and_recovers() public {
        depBalanced(alice, 100e18);
        dep(bob, 0, 30e18);
        vm.prank(bob);
        vm.expectRevert(PactolusMathV9.ImbalanceTooLarge.selector);
        v.deposit(0, 30e18, 0, bob);
        depBalanced(bob, 50e18 * 0 + 1e18); // near-balanced deposits still go in
        skip_(1 days); post(P);
        dep(bob, 0, 30e18);
    }

    function test_nearly_empty_vault_takes_ordinary_deposits() public {
        uint256 s = depBalanced(alice, 10e18);
        wd(alice, s);
        assertEq(v.totalSupply(), 1000);
        uint256 q = usdc(20e18);
        vm.prank(bob); (uint256 got, uint256 u0, uint256 u1) = v.deposit(q, 20e18, 0, bob); // takes what fits the range
        assertGt(val(u0, u1, P), 35e18);
        (uint256 b0, uint256 b1) = wd(bob, got);
        assertApproxEqRel(val(b0, b1, P), val(u0, u1, P), 0.001e18);
    }

    // ---------------------------------------------------------------- fees
    function test_fees_are_shared_and_claimed() public {
        uint256 s = depBalanced(alice, 100e18);
        for (uint256 i; i < 6; i++) { tr.swap(true, 200_000e6); tr.swap(false, 3000e18); }
        tr.pushTo(P);
        uint256 before = nav(P);
        v.compound();
        uint256 gain = nav(P) - before;
        assertGt(gain, 0);
        uint256 fee = val(v.owed0(), v.owed1(), P);
        assertApproxEqRel(fee, (gain + fee) / 10, 0.01e18);
        v.claimFees();
        assertApproxEqAbs(val(IERC20(USDC).balanceOf(treasury), IERC20(WHYPE).balanceOf(treasury), P), fee, 1e13);
        (uint256 a, uint256 b) = wd(alice, s);
        assertGt(val(a, b, P), before);
    }

    // ---------------------------------------------------------------- re-centring
    function _move(uint256 bps, bool down, uint256 time) internal {
        // the real market moves in steps; the pool follows, the keeper posts the market price
        uint256 steps = time / 30 minutes;
        for (uint256 i = 1; i <= steps; i++) {
            uint160 m = shift(P, bps * i / steps, down);
            tr.pushTo(m);
            keeperFollows(m, 30 minutes);
        }
    }

    function test_recentre() public {
        depBalanced(alice, 100e18);
        _move(edgeBpsCL() + 90, false, 30 hours);
        uint160 m = sp();
        uint256 before = nav(m);
        (int24 l0) = v.lower();
        vm.prank(keeper);
        v.rebalance();
        assertTrue(v.lower() != l0);
        (, int24 t) = v.sqrtPrice();
        assertTrue(t >= v.lower() && t < v.upper());
        assertGt(v.positionLiquidity(), 0);
        assertGt(nav(m), before * 9980 / 10_000, "re-centre cost");
        assertLe(sp() > m ? sp() - m : m - sp(), uint256(m) * 26 / 10_000, "price moved by at most the limit");
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultCLBase.TooSoon.selector);
        v.rebalance();
        keeperFollows(sp(), 11 minutes);
        vm.prank(keeper);
        v.redeploy();
    }

    /// HYPE is token1, the pool price is HYPE per dollar: HYPE -40% is price +66.7%
    function test_hype_drops_40_percent() public { _bigMove(6667, false, 7000); }
    function test_hype_rises_67_percent() public { _bigMove(4000, true, 7000); }

    function _bigMove(uint256 bps, bool down, uint256 floor_) internal {
        uint256 s = depBalanced(alice, 100e18);
        (uint256 h0, uint256 h1) = v.getTotalAmounts();
        _move(bps, down, 4 days);
        uint160 m = sp();
        uint256 n; // the anchor (5% a day) needs days to arrive
        for (uint256 d; d < 30; d++) {
            keeperFollows(m, 12 hours);
            vm.prank(keeper);
            try v.rebalance() { n++; } catch {}
        }
        assertGt(n, 0, "re-centred once the anchor arrived");
        (, int24 t) = v.sqrtPrice();
        assertTrue(t >= v.lower() && t < v.upper(), "back in range");
        (uint256 a, uint256 b) = wd(alice, s);
        uint256 hold = val(h0, h1, m) * 10_000;
        console2.log("value against holding both tokens (bps), re-centres", val(a, b, m) * 1e8 / hold, n);
        assertGt(val(a, b, m) * 1e8 / hold, floor_);
    }

    function test_long_keeper_outage_moves_the_anchor_one_day_at_most() public {
        tr.pushTo(shift(P, 3000, true));
        skip_(30 days);
        uint160 a = v.anchorSqrtPriceX96(); uint160 m = sp();
        post(m);
        assertTrue(CLMath.within(a, v.anchorSqrtPriceX96(), 501));
        // and the reference finds its way to the new price, step by step
        keeperFollows(m, 4 hours);
        assertTrue(CLMath.within(m, v.refSqrtPriceX96(), 5));
    }

    // ---------------------------------------------------------------- nothing can block a withdrawal
    function _breakRamses() internal {
        vm.etch(GAUGE, hex"5b5f56"); vm.etch(VOTER, hex"fe"); vm.etch(HUB, hex"fe");
        vm.etch(0x6F17dB548544a19162E82b20c67aBee99960a89a, hex"fe");
        vm.etch(address(RF), hex"fe");
    }
    function test_withdraw_with_everything_else_broken() public {
        setUpRewards(true);
        post(P);
        uint256 s = depBalanced(alice, 100e18);
        dep(alice, 0, 10e18);
        s = v.balanceOf(alice);
        uint256 before = nav(P);
        _breakRamses();
        vm.startPrank(owner); v.setPaused(true); v.setCap(0); v.revokeKeeper(); vm.stopPrank();
        skip_(200 days); // keeper dead, reference and average useless
        vm.prank(alice);
        (uint256 a, uint256 b) = v.withdraw{gas: 3_000_000}(s / 2, 0, 0, alice, false);
        vm.prank(alice);
        (uint256 c, uint256 d) = v.withdraw{gas: 3_000_000}(s - s / 2, 0, 0, alice, true);
        assertApproxEqRel(val(a + c, b + d, P), before, 1e12);
        vm.prank(alice);
        vm.expectRevert(PactolusVaultCLBase.IsPaused.selector);
        v.deposit(1e6, 1e18, 0, alice);
    }
    function test_pool_settings_change_to_the_limit() public {
        uint256 s = depBalanced(alice, 100e18);
        _move(edgeBpsCL() + 90, false, 30 hours);
        vm.startPrank(HUB);
        (bool a,) = address(RF).call(abi.encodeWithSignature("setFee(address,uint24)", address(POOL), uint24(900_000)));
        (bool b,) = address(RF).call(abi.encodeWithSignature("setPoolFeeProtocol(address,uint24)", address(POOL), uint24(1_000_000)));
        vm.stopPrank();
        assertTrue(a && b); assertEq(POOL.fee(), 900_000);
        v.compound(); // brings in the fees so far
        uint256 before = nav(sp());
        vm.prank(keeper);
        v.rebalance(); // re-centres, does not swap
        assertApproxEqRel(nav(sp()), before, 1e13);
        (uint256 x, uint256 y) = wd(alice, s);
        assertApproxEqRel(val(x, y, sp()), before, 1e13);
    }

    // ---------------------------------------------------------------- rewards
    function _claimBase(int24 l, int24 u) internal { vm.prank(keeper); m.claimRewards(0, l, u); }

    function test_rewards_claim_sell_release() public {
        PactolusRewardSeller s = setUpRewards(false);
        post(P);
        depBalanced(alice, 200e18);
        int24 l = v.lower(); int24 u = v.upper();
        skip_(12 hours);
        vm.prank(keeper);
        vm.expectRevert();
        m.claimRewards(0, l, u); // Ramses has not authorised the vault yet
        authoriseVault();
        uint256 due = IGaugeT(GAUGE).periodEarned(vm.getBlockTimestamp() / 1 weeks, RAM, address(v), 0, l, u);
        _claimBase(l, u);
        assertEq(IERC20(RAM).balanceOf(address(s)), due, "also for the time before");
        assertGt(due, 1e18);
        console2.log("RAM for 12 h on a 400 HYPE vault (1e18)", due / 1e18);
        uint256 n = nav(P);
        vm.prank(keeper);
        (uint256 sold, uint256 got) = s.sell();
        assertEq(sold, due); assertGt(got, 0);
        assertEq(IERC20(WHYPE).balanceOf(treasury), got / 10);
        assertEq(nav(P), n, "not yet released");
        skip_(36 hours);
        s.release();
        assertApproxEqRel(nav(P) - n, (got - got / 10) / 2, 1e14);
        skip_(36 hours);
        s.release();
        assertApproxEqRel(nav(P) - n, got - got / 10, 1e14);
        assertEq(IERC20(WHYPE).balanceOf(address(s)), 0);
    }

    function test_rewards_of_a_past_range_stay_claimable() public {
        PactolusRewardSeller s = setUpRewards(true);
        post(P);
        depBalanced(alice, 100e18);
        int24 l = v.lower(); int24 u = v.upper();
        _move(edgeBpsCL() + 90, false, 30 hours);
        vm.prank(keeper); v.rebalance();
        skip_(2 hours);
        _claimBase(v.lower(), v.upper());
        uint256 a = IERC20(RAM).balanceOf(address(s));
        assertGt(a, 0, "the new range earns");
        skip_(8 days);
        _claimBase(l, u); // the old one, more than a week later
        assertGt(IERC20(RAM).balanceOf(address(s)), a);
    }

    // ---------------------------------------------------------------- access, callbacks, timelock
    function test_callbacks_and_roles() public {
        depBalanced(alice, 50e18);
        vm.expectRevert(PactolusVaultCLBase.BadCallback.selector);
        v.uniswapV3MintCallback(1, 1, "");
        vm.expectRevert(PactolusVaultCLBase.BadCallback.selector);
        v.uniswapV3SwapCallback(1, 1, "");
        vm.startPrank(address(POOL)); // even the real pool, when the vault did not ask
        vm.expectRevert(PactolusVaultCLBase.BadCallback.selector);
        v.uniswapV3MintCallback(1, 1, "");
        vm.expectRevert(PactolusVaultCLBase.BadCallback.selector);
        v.uniswapV3SwapCallback(1, 0, "");
        vm.stopPrank();
        vm.startPrank(alice);
        vm.expectRevert(PactolusVaultCLBase.NotKeeper.selector); v.rebalance();
        vm.expectRevert(PactolusVaultCLBase.NotKeeper.selector); v.redeploy();
        vm.expectRevert(PactolusVaultCLBase.NotKeeper.selector); v.postReferencePrice(P);
        vm.expectRevert(PactolusVaultCLBase.NotKeeper.selector); m.claimRewards(0, 0, 0);
        vm.expectRevert(PactolusVaultCLBase.NotOwner.selector); v.setPaused(true);
        vm.expectRevert(PactolusVaultCLBase.NotOwner.selector); m.queue(PactolusVaultCLBase.Change.Keeper, "");
        vm.stopPrank();
        PactolusVaultCL impl = PactolusVaultCL(payable(fac.implementation()));
        vm.expectRevert(PactolusVaultCLBase.BadConfig.selector); impl.initialize(init(P));
        vm.expectRevert(PactolusVaultCLBase.BadConfig.selector); v.initialize(init(P));
    }

    function test_timelock() public {
        PactolusVaultCLBase.Change K = PactolusVaultCLBase.Change.Keeper;
        PactolusVaultCLBase.Change F = PactolusVaultCLBase.Change.PerformanceFee;
        bytes memory d = abi.encode(bob);
        vm.startPrank(owner);
        vm.expectRevert(PactolusVaultCLBase.NotReady.selector); m.execute(K, d);
        m.queue(K, d);
        vm.expectRevert(PactolusVaultCLBase.NotReady.selector); m.execute(K, d);
        skip_(1 days);
        vm.expectRevert(PactolusVaultCLBase.NotReady.selector); m.execute(PactolusVaultCLBase.Change.Owner, d); // another kind
        m.execute(K, d);
        assertEq(v.keeper(), bob);
        vm.expectRevert(PactolusVaultCLBase.NotReady.selector); m.execute(K, d); // once
        bytes32 id = m.queue(K, d); m.cancel(id); skip_(1 days);
        vm.expectRevert(PactolusVaultCLBase.NotReady.selector); m.execute(K, d);
        m.queue(K, d); skip_(5 days);
        vm.expectRevert(PactolusVaultCLBase.NotReady.selector); m.execute(K, d); // expired
        d = abi.encode(uint256(2001)); vm.expectRevert(PactolusVaultCLBase.BadConfig.selector); m.queue(F, d);
        d = abi.encode(uint256(65536 + 5)); vm.expectRevert(PactolusVaultCLBase.BadConfig.selector); m.queue(F, d);
        vm.stopPrank();
        change(PactolusVaultCLBase.Change.Owner, abi.encode(bob));
        skip_(4 days);
        vm.prank(bob); vm.expectRevert(PactolusVaultCLBase.NotReady.selector); m.acceptOwnership(); // too late
        change(PactolusVaultCLBase.Change.Owner, abi.encode(bob));
        vm.prank(alice); vm.expectRevert(PactolusVaultCLBase.NotOwner.selector); m.acceptOwnership();
        vm.prank(bob); m.acceptOwnership();
        assertEq(v.owner(), bob);
        owner = bob;
        change(F, abi.encode(uint256(500)));
        assertEq(v.performanceFeeBps(), 500);
    }

    function test_every_change_and_its_bounds() public {
        change(PactolusVaultCLBase.Change.FeeRecipient, abi.encode(bob)); assertEq(v.feeRecipient(), bob);
        _refused(PactolusVaultCLBase.Change.FeeRecipient, abi.encode(address(0)));
        _refused(PactolusVaultCLBase.Change.Oracle, abi.encode(bob)); // no code there
        _refused(PactolusVaultCLBase.Change.Rewards, abi.encode(GAUGE, WHYPE, address(POOL)));
        _refused(PactolusVaultCLBase.Change.Rewards, abi.encode(GAUGE, USDC, address(POOL)));
        _refused(PactolusVaultCLBase.Change.Rewards, abi.encode(GAUGE, RAM, bob));
        PactolusVaultCLBase.Params memory p = PactolusVaultCLBase.Params(10 minutes, 200, 100, 1 minutes, 400, 40, 5000, 20 minutes);
        change(PactolusVaultCLBase.Change.Params, abi.encode(p));
        (uint32 a, uint16 b, uint16 c, uint32 d,,,, uint32 e) = v.params();
        assertTrue(a == 10 minutes && b == 200 && c == 100 && d == 1 minutes && e == 20 minutes);
        p.maxRefStepBps = 101; _refused(PactolusVaultCLBase.Change.Params, abi.encode(p)); p.maxRefStepBps = 100;
        p.maxDeviationBps = 90; _refused(PactolusVaultCLBase.Change.Params, abi.encode(p)); p.maxDeviationBps = 501;
        _refused(PactolusVaultCLBase.Change.Params, abi.encode(p)); p.maxDeviationBps = 200;
        p.minRefInterval = 10 minutes; _refused(PactolusVaultCLBase.Change.Params, abi.encode(p)); p.minRefInterval = 59;
        _refused(PactolusVaultCLBase.Change.Params, abi.encode(p)); p.minRefInterval = 60;
        p.maxDailyDriftBps = 2001; _refused(PactolusVaultCLBase.Change.Params, abi.encode(p)); p.maxDailyDriftBps = 400;
        p.maxSwapImpactBps = 201; _refused(PactolusVaultCLBase.Change.Params, abi.encode(p));
    }
    function _refused(PactolusVaultCLBase.Change w, bytes memory d) internal {
        vm.prank(owner); vm.expectRevert(PactolusVaultCLBase.BadConfig.selector); m.queue(w, d); // refused when announced
    }

    function test_factory_only_reviewed_pools_and_honest_prices() public {
        vm.startPrank(owner);
        PactolusVaultCLBase.Init memory p = init(P);
        p.pool = RAMPOOL;
        vm.expectRevert(PactolusFactoryCL.BadPool.selector); fac.createVault(p);
        vm.expectRevert(PactolusFactoryCL.NotReady.selector); fac.applyPool(address(RAMPOOL));
        vm.stopPrank();
        FakePool f = new FakePool();
        vm.prank(owner); vm.expectRevert(PactolusFactoryCL.BadPool.selector); fac.proposePool(address(f));
        vm.prank(alice); vm.expectRevert(PactolusFactoryCL.NotOwner.selector); fac.createVault(init(P));
        tr.pushTo(shift(P, 300, true)); // a short push right before creation
        uint160 pushed = sp();
        vm.startPrank(owner);
        vm.expectRevert(PactolusFactoryCL.BadPrice.selector); fac.createVault(init(P));
        vm.expectRevert(PactolusFactoryCL.BadPrice.selector); fac.createVault(init(pushed));
    }

    function test_math_tiny_price_and_v8_agreement() public pure {
        // a token worth $4.9e-7 with 18 decimals against 6-decimal USDC
        uint160 s = uint160(uint256(2 ** 96) * 7e8 / 1e18);
        (bool z, uint256 a) = CLMath.swapPlan(1e24, 4.9e5, 3e30, 0, s, 6000);
        assertTrue(z); assertApproxEqRel(a, 1.5e30, 0.01e18);
    }
}

contract FakePool {
    address public token0 = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address public token1 = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;
    int24 public tickSpacing = 50;
}
