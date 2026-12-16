// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {PactolusVaultV7, PactolusVaultV7Module, PactolusVaultV7Base} from "../src/PactolusVaultV7.sol";
import {PactolusFactoryV7} from "../src/PactolusFactoryV7.sol";
import {PactolusMathV7} from "../src/PactolusMathV7.sol";
import {PactolusExits} from "../src/PactolusExits.sol";
import {PoolKey, IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";
import {IPoolManagerInit} from "./PactolusVaultFork.t.sol";
import {Att} from "./PactolusVaultV3Fork.t.sol";

interface IERC20x {
    function approve(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

/// V7 (income mode, pool switch) and PactolusExits (stop-loss / take-profit), on a mainnet fork.
/// Fresh hookless USDC/KNTQ pools (0.25% and 0.75%) at the market price.
contract PactolusV7ForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    bytes32 constant HOOKED_ID = 0xc22f862224bc03d2f8c98ab0521571526b9ea5fc2203641faf2301ba9fadfd59;
    address constant TREASURY = 0x4e431A0b9be857419C26bD6fFFC9966b9cB7a639;

    PactolusFactoryV7 factory;
    PactolusVaultV7 vault;
    PactolusVaultV7Module m; // the module functions, called on the vault address
    PactolusExits exits;
    PoolKey key;
    PoolKey key2; // 0.75% tier, candidate for the pool switch
    Att trader;
    Att trader2;
    address owner = makeAddr("owner");
    address keeper = makeAddr("keeper");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    uint160 mkt;

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"));
        PactolusVaultV7 impl = new PactolusVaultV7(address(new PactolusVaultV7Module()));
        PactolusMathV7 math = new PactolusMathV7();
        factory = new PactolusFactoryV7(PM, SV, address(impl), address(math), owner, keeper, TREASURY, 1000, 2500, type(uint256).max, 1 days);
        exits = new PactolusExits(PM, SV);
        key = PoolKey(USDC, KNTQ, 2500, 50, address(0));
        key2 = PoolKey(USDC, KNTQ, 7500, 150, address(0));
        (mkt,,,) = SV.getSlot0(HOOKED_ID);
        IPoolManagerInit(address(PM)).initialize(key, mkt);
        IPoolManagerInit(address(PM)).initialize(key2, mkt);
        vm.prank(alice);
        vault = PactolusVaultV7(payable(factory.createVault(key, 1200)));
        m = PactolusVaultV7Module(address(vault));
        trader = new Att(PM, SV, key);
        trader2 = new Att(PM, SV, key2);
        for (uint256 i; i < 2; i++) {
            address t = i == 0 ? address(trader) : address(trader2);
            deal(USDC, t, 10_000_000e6);
            deal(KNTQ, t, 100_000_000e18);
        }
        address[3] memory us = [alice, bob, carol];
        for (uint256 i; i < 3; i++) {
            deal(USDC, us[i], 100_000e6);
            deal(KNTQ, us[i], 1_000_000e18);
            vm.startPrank(us[i]);
            IERC20x(USDC).approve(address(vault), type(uint256).max);
            IERC20x(KNTQ).approve(address(vault), type(uint256).max);
            vault.approve(address(exits), type(uint256).max);
            vm.stopPrank();
        }
        vm.prank(alice);
        vault.deposit(5_000e6, 30_000e18, 0, alice);
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        vm.prank(bob);
        vault.deposit(t0, t1, 0, bob); // same size as alice, in the vault's ratio
    }

    // ------------------------------------------------------------------ helpers
    function _value(uint256 a0, uint256 a1) internal view returns (uint256) {
        return a0 + a1 * (uint256(1) << 96) / mkt * (uint256(1) << 96) / mkt; // USDC (6 dp) at the start price
    }

    function _shareValue() internal view returns (uint256) {
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        return _value(t0, t1) * 1e18 / vault.totalSupply();
    }

    /// back-and-forth trades inside the range: fees, price ends where it started
    function _churn(Att t, uint256 rounds, uint256 bps) internal {
        (uint160 p,,,) = SV.getSlot0(keccak256(abi.encode(t == trader ? key : key2)));
        for (uint256 i; i < rounds; i++) {
            t.swapTo(uint160(uint256(p) * (10_000 + bps) / 10_000));
            t.swapTo(uint160(uint256(p) * (10_000 - bps) / 10_000));
        }
        t.swapTo(p);
    }

    /// keeper walks the reference toward the pool price (steps of < 0.5%, every 2 minutes)
    function _follow(uint256 maxSteps) internal {
        for (uint256 i; i < maxSteps; i++) {
            vm.warp(vm.getBlockTimestamp() + 2 minutes + 1);
            (uint160 pool,) = vault.sqrtPrice();
            uint160 ref = vault.refSqrtPriceX96();
            uint160 next;
            if (pool >= ref) next = uint160(uint256(ref) * 10_024 / 10_000) < pool ? uint160(uint256(ref) * 10_024 / 10_000) : pool;
            else next = uint160(uint256(ref) * 9_976 / 10_000) > pool ? uint160(uint256(ref) * 9_976 / 10_000) : pool;
            vm.prank(keeper);
            vault.postReferencePrice(next);
            if (next == pool) return;
        }
    }

    // ------------------------------------------------------------------ income mode
    function test_incomeModePaysFeesAndLeavesOthersAlone() public {
        vm.prank(alice);
        m.setIncomeMode(true);
        uint256 aliceShares0 = vault.balanceOf(alice);
        _churn(trader, 20, 30);
        _follow(3);
        vault.compound();
        (uint256 e0, uint256 e1) = m.incomeOf(alice);
        assertGt(e0 + e1, 0, "alice earned fees");
        uint256 bobBefore = vault.balanceOf(bob) * _shareValue() / 1e18;
        uint256 spBefore = _shareValue();

        uint256 u0 = IERC20x(USDC).balanceOf(alice);
        uint256 k0 = IERC20x(KNTQ).balanceOf(alice);
        vm.prank(alice);
        (uint256 o0, uint256 o1) = m.claimIncome(alice, 0, 0);
        assertEq(IERC20x(USDC).balanceOf(alice) - u0, o0);
        assertEq(IERC20x(KNTQ).balanceOf(alice) - k0, o1);
        uint256 paid = _value(o0, o1);
        uint256 earned = _value(e0, e1);
        console2.log("earned (USDC 6dp):", earned, "paid:", paid);
        assertApproxEqRel(paid, earned, 0.02e18, "paid ~ what the shares earned");
        assertLt(vault.balanceOf(alice), aliceShares0, "paid by burning alice's own shares");
        assertApproxEqRel(_shareValue(), spBefore, 1e14, "share price unchanged by the claim");
        assertApproxEqRel(vault.balanceOf(bob) * _shareValue() / 1e18, bobBefore, 1e14, "bob untouched");
        (e0, e1) = m.incomeOf(alice);
        assertEq(e0 + e1, 0, "nothing left to claim");
    }

    function test_incomeAccruesOnlyWhileOnAndSurvivesTransfers() public {
        _churn(trader, 10, 30);
        _follow(3);
        vault.compound();
        vm.prank(alice);
        m.setIncomeMode(true);
        (uint256 e0, uint256 e1) = m.incomeOf(alice);
        assertEq(e0 + e1, 0, "fees before switching on compound as usual");

        _churn(trader, 10, 30);
        _follow(3);
        vault.compound();
        (e0, e1) = m.incomeOf(alice);
        assertGt(e0 + e1, 0);
        uint256 half = vault.balanceOf(alice) / 2;
        vm.prank(alice);
        vault.transfer(carol, half);
        (uint256 f0, uint256 f1) = m.incomeOf(alice);
        assertEq(f0, e0, "earned income stays with alice after a transfer");
        assertEq(f1, e1);
        (uint256 c0, uint256 c1) = m.incomeOf(carol);
        assertEq(c0 + c1, 0, "carol is not in income mode");
    }

    function test_keeperPaysIncomeOnlyToHolder() public {
        vm.prank(alice);
        m.setIncomeMode(true);
        _churn(trader, 10, 30);
        _follow(3);
        vm.prank(bob);
        vm.expectRevert(PactolusVaultV7Base.NotKeeper.selector);
        m.payIncome(alice);
        uint256 u0 = IERC20x(USDC).balanceOf(alice);
        vm.prank(keeper);
        m.payIncome(alice);
        assertGt(IERC20x(USDC).balanceOf(alice), u0);
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV7Base.NotNeeded.selector);
        m.payIncome(bob); // bob compounds
    }

    // ------------------------------------------------------------------ pool switch
    function _approvePool() internal {
        vm.prank(owner);
        m.proposePool(7500, 150);
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        vm.prank(owner);
        m.applyPool();
        _follow(1);
    }

    function _seedCandidate(uint256 usdc) internal {
        // an outside LP in the 1% pool, around the price
        (, int24 t,,) = SV.getSlot0(keccak256(abi.encode(key2)));
        int24 c = t / 150 * 150;
        if (t < 0 && c != t) c -= 150;
        uint256 l = uint256(vault.positionLiquidity() + vault.limitLiquidity()) * 2 + usdc * 0; // at least the vault's
        trader2.liq(c - 1950, c + 1950, int256(l));
    }

    function test_migrateToBusierTier() public {
        _seedCandidate(50_000e6);
        _approvePool();
        vm.prank(keeper);
        m.startTrial(7500, 150);
        // 3 days: the 1% pool trades a lot, the 0.3% pool a little
        for (uint256 d; d < 3; d++) {
            _churn(trader2, 15, 40);
            _churn(trader, 2, 20);
            vm.warp(vm.getBlockTimestamp() + 1 days);
            _follow(1);
        }
        (uint256 cur, uint256 cand) = m.trialYields();
        console2.log("yield per L, current vs candidate:", cur, cand);
        assertGt(cand, cur);
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        uint256 before = _value(t0, t1);
        vm.prank(keeper);
        m.migrate();
        assertEq(vault.fee(), 7500);
        assertEq(vault.tickSpacing(), 150);
        assertEq(vault.poolId(), keccak256(abi.encode(key2)));
        assertEq(vault.rangeWidth(), 1200, "1200 is already a multiple of 300");
        assertGt(vault.positionLiquidity(), 0, "liquidity now in the 1% pool");
        (t0, t1) = vault.getTotalAmounts();
        assertApproxEqRel(_value(t0, t1), before, 0.001e18, "nothing lost moving (no swap)");
        // everyone can still leave
        uint256 s = vault.balanceOf(bob);
        vm.prank(bob);
        vault.withdraw(s, 0, 0, bob);
    }

    function test_migrateRefusedWhenNotBetterOrTooEarly() public {
        _seedCandidate(50_000e6);
        _approvePool();
        vm.prank(keeper);
        m.startTrial(7500, 150);
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV7Base.NotReady.selector);
        m.migrate();
        for (uint256 d; d < 3; d++) {
            _churn(trader, 10, 30); // only the current pool trades
            vm.warp(vm.getBlockTimestamp() + 1 days);
            _follow(1);
        }
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV7Base.NotBetter.selector);
        m.migrate();
        vm.prank(bob);
        vm.expectRevert(PactolusVaultV7Base.NotKeeper.selector);
        m.startTrial(7500, 150);
    }

    function test_migrateRefusedWhenCandidatePriceOff() public {
        _seedCandidate(50_000e6);
        _approvePool();
        vm.prank(keeper);
        m.startTrial(7500, 150);
        for (uint256 d; d < 3; d++) {
            _churn(trader2, 15, 40);
            vm.warp(vm.getBlockTimestamp() + 1 days);
            _follow(1);
        }
        (uint160 p2,,,) = SV.getSlot0(keccak256(abi.encode(key2)));
        trader2.swapTo(uint160(uint256(p2) * 1.03e18 / 1e18)); // candidate 6% off
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV7Base.PriceDeviation.selector);
        m.migrate();
    }

    // ------------------------------------------------------------------ stop-loss / take-profit
    function _line(int256 bps) internal view returns (uint160) {
        (uint160 p,) = vault.sqrtPrice();
        return uint160(uint256(int256(uint256(p)) * (10_000 + bps) / 10_000));
    }

    function test_stopLossExitsToOneToken() public {
        (, int24 t) = vault.sqrtPrice();
        int24 c = t / 50 * 50;
        trader.liq(c - 3000, c + 3000, int256(uint256(vault.positionLiquidity()) * 20)); // a deep pool, as on mainnet
        uint256 s = vault.balanceOf(bob);
        uint160 line = _line(-100); // ~2% lower price
        vm.prank(bob);
        uint256 id = exits.place(address(vault), s, line, 0, false, 100); // exit into token0 (USDC)
        assertEq(vault.balanceOf(bob), 0);
        trader.swapTo(_line(-150));
        assertEq(exits.triggered(id), 0, "one push: the reference has not followed");
        vm.expectRevert(PactolusExits.NotTriggered.selector);
        vm.prank(keeper);
        exits.arm(id);
        _follow(10); // the price stays there; the keeper reference follows
        assertEq(exits.triggered(id), 1);
        vm.prank(keeper);
        exits.arm(id);
        vm.expectRevert(PactolusExits.TooSoon.selector);
        vm.prank(keeper);
        exits.fire(id);
        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        _follow(1);
        uint256 u0 = IERC20x(USDC).balanceOf(bob);
        uint256 k0 = IERC20x(KNTQ).balanceOf(bob);
        vm.prank(keeper);
        (uint256 o0, uint256 o1) = exits.fire(id);
        assertEq(IERC20x(USDC).balanceOf(bob) - u0, o0);
        assertEq(IERC20x(KNTQ).balanceOf(bob) - k0, o1);
        console2.log("USDC out:", o0 / 1e6, "KNTQ left over:", o1);
        assertGt(o0, 0);
        assertLt(o1, 1e18, "(almost) everything in USDC");
        assertEq(IERC20x(USDC).balanceOf(address(exits)), 0, "exits keeps nothing");
        assertEq(IERC20x(KNTQ).balanceOf(address(exits)), 0);
    }

    function test_takeProfitAndDisarm() public {
        uint256 s = vault.balanceOf(bob) / 2;
        uint160 up = _line(100);
        vm.prank(bob);
        uint256 id = exits.place(address(vault), s, 0, up, true, 100); // exit into token1
        (uint160 p0,) = vault.sqrtPrice();
        trader.swapTo(_line(150));
        _follow(10);
        vm.prank(keeper);
        exits.arm(id);
        // price comes back before the delay: the keeper disarms
        trader.swapTo(p0);
        _follow(10);
        vm.prank(keeper);
        exits.disarm(id);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        vm.expectRevert(PactolusExits.NotArmed.selector);
        vm.prank(keeper);
        exits.fire(id);
        // owner cancels and gets the shares back
        vm.prank(alice);
        vm.expectRevert(PactolusExits.NotOwner.selector);
        exits.cancel(id);
        uint256 b = vault.balanceOf(bob);
        vm.prank(bob);
        exits.cancel(id);
        assertEq(vault.balanceOf(bob), b + s);
    }

    function test_stopLossRefusesStaleReferenceAndDeviation() public {
        uint256 s = vault.balanceOf(bob);
        uint160 down = _line(-100);
        vm.prank(bob);
        uint256 id = exits.place(address(vault), s, down, 0, false, 100);
        trader.swapTo(_line(-150));
        _follow(10);
        vm.prank(keeper);
        exits.arm(id);
        vm.warp(vm.getBlockTimestamp() + 1 hours); // keeper gone: reference stale
        assertEq(exits.triggered(id), 0, "stale reference never triggers");
        vm.expectRevert(PactolusExits.NotArmed.selector); // and the old arm has expired
        vm.prank(keeper);
        exits.fire(id);
        _follow(2);
        vm.prank(keeper);
        exits.arm(id);
        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        _follow(1);
        // a one-block push far past the line at fire time: pool outside the band around the reference
        trader.swapTo(_line(-200));
        vm.expectRevert(PactolusExits.PriceDeviation.selector);
        vm.prank(keeper);
        exits.fire(id);
    }

    function test_badOrdersRefused() public {
        uint160 up = _line(100);
        uint160 down = _line(-100);
        vm.startPrank(bob);
        vm.expectRevert(PactolusExits.BadOrder.selector);
        exits.place(address(vault), 1e18, 0, 0, true, 100);
        vm.expectRevert(PactolusExits.BadOrder.selector);
        exits.place(address(vault), 1e18, up, down, true, 100);
        vm.expectRevert(PactolusExits.BadOrder.selector);
        exits.place(address(vault), 1e18, down, 0, true, 501);
        vm.stopPrank();
    }
}

// thin pool: the swap stops at the price limit and the rest is paid out unswapped (see test above for deep pools)

contract PactolusV7SwitchGuardsTest is PactolusV7ForkTest {
    /// only the owner-approved tier (timelocked) can be trialled
    function test_unapprovedTierRefused() public {
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV7Base.BadConfig.selector);
        m.startTrial(7500, 150);
        vm.prank(bob);
        vm.expectRevert(PactolusVaultV7Base.NotOwner.selector);
        m.proposePool(7500, 150);
        vm.prank(owner);
        m.proposePool(7500, 150);
        vm.prank(owner);
        vm.expectRevert(PactolusVaultV7Base.NotReady.selector);
        m.applyPool();
    }

    /// the candidate must hold at least the vault's liquidity from outside, at the start and at the end
    function test_thinCandidateRefused() public {
        (, int24 t,,) = SV.getSlot0(keccak256(abi.encode(key2)));
        int24 c = t / 150 * 150;
        if (t < 0 && c != t) c -= 150;
        trader2.liq(c - 1950, c + 1950, int256(uint256(vault.positionLiquidity()) / 10)); // thin
        _approvePool();
        vm.prank(keeper);
        m.startTrial(7500, 150);
        for (uint256 d; d < 3; d++) {
            _churn(trader2, 15, 40);
            vm.warp(vm.getBlockTimestamp() + 1 days);
            _follow(1);
        }
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV7Base.NotBetter.selector);
        m.migrate();
    }
}
