// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OpenCheck} from "./OpenCheck.sol";
import {Test, console2} from "forge-std/Test.sol";
import {PactolusVaultV9, PactolusVaultV9Module, PactolusVaultV9Base} from "../../src/PactolusVaultV9.sol";
import {PactolusFactoryV9} from "../../src/PactolusFactoryV9.sol";
import {TickMath} from "../../src/lib/TickMath.sol";
import {PactolusMathV9} from "../../src/PactolusMathV9.sol";
import {PactolusExits} from "../../reference/PactolusExits.sol";
import {PoolKey, IPoolManager, IStateView} from "../../src/interfaces/IUniswapV4.sol";
import {IPoolManagerInit} from "../PactolusVaultFork.t.sol";
import {Att} from "../PactolusVaultV3Fork.t.sol";

interface IERC20x {
    function approve(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

/// Income mode and PactolusExits (stop-loss / take-profit), on a mainnet fork.
/// Fresh hookless USDC/KNTQ pool (0.25%) at the market price.
contract PactolusV9CoreForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    bytes32 constant HOOKED_ID = 0xc22f862224bc03d2f8c98ab0521571526b9ea5fc2203641faf2301ba9fadfd59;
    address constant TREASURY = 0x4e431A0b9be857419C26bD6fFFC9966b9cB7a639;

    PactolusFactoryV9 factory;
    PactolusVaultV9 vault;
    PactolusVaultV9Module m; // the module functions, called on the vault address
    PactolusExits exits;
    PoolKey key;
    Att trader;
    address owner = makeAddr("owner");
    address keeper = makeAddr("keeper");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    uint160 mkt;

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"));
        PactolusVaultV9 impl = new PactolusVaultV9(address(new PactolusVaultV9Module()));
        PactolusMathV9 math = new PactolusMathV9(30);
        factory = new PactolusFactoryV9(PM, SV, address(impl), address(math), owner, keeper, TREASURY, 1000, 2500, type(uint256).max, 1 days, new address[](0), address(new OpenCheck()));
        exits = new PactolusExits(PM, SV);
        key = PoolKey(USDC, KNTQ, 2500, 50, address(0));
        (mkt,,,) = SV.getSlot0(HOOKED_ID);
        IPoolManagerInit(address(PM)).initialize(key, mkt);
        vm.prank(alice);
        vault = PactolusVaultV9(payable(factory.createVault(key, 1200)));
        m = PactolusVaultV9Module(address(vault));
        trader = new Att(PM, SV, key);
        deal(USDC, address(trader), 10_000_000e6);
        deal(KNTQ, address(trader), 100_000_000e18);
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
        (uint160 p,,,) = SV.getSlot0(keccak256(abi.encode(key)));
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
        vm.expectRevert(PactolusVaultV9Base.NotKeeper.selector);
        m.payIncome(alice);
        uint256 u0 = IERC20x(USDC).balanceOf(alice);
        vm.prank(keeper);
        m.payIncome(alice);
        assertGt(IERC20x(USDC).balanceOf(alice), u0);
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV9Base.NotNeeded.selector);
        m.payIncome(bob); // bob compounds
    }

    // ------------------------------------------------------------------ fixed pool
    /// the V7/V8 functions for moving a vault to another pool, which V9 does not have
    function _calls() internal pure returns (bytes[] memory c) {
        c = new bytes[](21);
        c[0] = abi.encodeWithSignature("startTrial(uint24,int24)", uint24(7500), int24(150));
        c[1] = abi.encodeWithSignature("trialYields()");
        c[2] = abi.encodeWithSignature("migrate()");
        c[3] = abi.encodeWithSignature("proposePool(uint24,int24)", uint24(7500), int24(150));
        c[4] = abi.encodeWithSignature("applyPool()");
        string[16] memory views = ["trialFee()", "trialTickSpacing()", "trialAt()", "trialCur0()", "trialCur1()", "trialCand0()",
            "trialCand1()", "trialLiq()", "approvedFee()", "approvedTickSpacing()", "pendingPoolFee()", "pendingPoolTickSpacing()",
            "poolReadyAt()", "MIN_TRIAL()", "MAX_TRIAL()", "MIGRATE_MARGIN_BPS()"];
        for (uint256 i; i < 16; i++) c[5 + i] = abi.encodeWithSignature(views[i]);
    }

    function _pool() internal view returns (bytes32) {
        return keccak256(abi.encode(vault.poolId(), vault.fee(), vault.tickSpacing(), vault.rangeWidth(), vault.edgeTicks(),
            vault.currency0(), vault.currency1(), vault.hooks()));
    }

    function test_oldPoolSwitchCallsRevertForEveryone() public {
        // a live pool on another tier, so nothing here fails just because there is nowhere to go
        IPoolManagerInit(address(PM)).initialize(PoolKey(USDC, KNTQ, 7500, 150, address(0)), mkt);
        address[4] memory who = [owner, keeper, bob, address(factory)];
        bytes[] memory c = _calls();
        bytes32 before = _pool();
        for (uint256 r; r < 2; r++) { // again after every timelock and trial period would have passed
            for (uint256 i; i < who.length; i++) for (uint256 k; k < c.length; k++) {
                vm.prank(who[i]);
                (bool ok, bytes memory out) = address(vault).call(c[k]);
                assertFalse(ok, "call went through");
                assertEq(out.length, 0, "unknown selector, not a permission error");
            }
            vm.warp(vm.getBlockTimestamp() + 3 days + 1 hours);
            _follow(1);
        }
        vm.prank(owner);
        vm.expectRevert(PactolusVaultV9Base.BadConfig.selector);
        m.cancelPending("pool");
        assertEq(_pool(), before);
    }

    /// everything the owner and keeper can still do leaves the pool and the width alone
    function test_poolStaysTheSame() public {
        bytes32 before = _pool();
        vm.startPrank(owner);
        m.proposeParams(PactolusVaultV9Base.Params(20 minutes, 200, 60, 3 minutes, 600, 60, 5000, 15 minutes));
        m.proposeKeeper(keeper);
        m.proposePerformanceFee(1500);
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        m.applyParams();
        m.applyKeeper();
        m.applyPerformanceFee();
        m.setCap(type(uint256).max);
        m.setPaused(true);
        m.setPaused(false);
        vm.stopPrank();
        for (uint256 i; i < 3; i++) { vm.warp(vm.getBlockTimestamp() + 3 minutes + 1); (uint160 p,) = vault.sqrtPrice(); vm.prank(keeper); vault.postReferencePrice(p); }
        vm.warp(vm.getBlockTimestamp() + 13 minutes);
        vm.prank(keeper);
        vault.redeploy();
        vault.compound();
        vm.expectRevert(PactolusVaultV9Base.BadConfig.selector);
        vault.initialize(_init());
        assertEq(_pool(), before);
        assertEq(vault.poolId(), keccak256(abi.encode(key)));
        uint256 s = vault.balanceOf(bob);
        vm.prank(bob);
        vault.withdraw(s, 0, 0, bob);
    }

    function _init() internal pure returns (PactolusVaultV9Base.Init memory p) {}

    // ------------------------------------------------------------------ stop-loss / take-profit
    function _line(int256 bps) internal view returns (uint160) {
        (uint160 p,) = vault.sqrtPrice();
        return uint160(uint256(int256(uint256(p)) * (10_000 + bps) / 10_000));
    }

    /// after a fast move the leftover waits near the recent high / low of the reference, not at the new price
    function test_leftoverStaysNearTheRecentPrices() public {
        for (uint256 side; side < 2; side++) {
            uint256 id = vm.snapshotState();
            (uint256 t0, uint256 t1) = vault.getTotalAmounts();
            uint256 one = _value(t0, t1) / 10;                               // in USDC
            vm.startPrank(carol);
            if (side == 0) vault.deposit(0, t1 / 10, 0, carol);              // KNTQ only
            else vault.deposit(one, 0, 0, carol);                            // USDC only
            vm.stopPrank();
            (uint160 p,) = vault.sqrtPrice();
            trader.swapTo(uint160(uint256(p) * (side == 0 ? 10_150 : 9_850) / 10_000)); // 3% in price
            _follow(40);
            vm.warp(vm.getBlockTimestamp() + 10 minutes);
            _follow(2);
            vm.prank(keeper);
            vault.redeploy();
            assertGt(vault.limitLiquidity(), 0);
            int24 slack = vault.rangeWidth() / 16;
            (, int24 tick) = vault.sqrtPrice();
            if (side == 0) {
                int24 low = TickMath.getTickAtSqrtPrice(vault.recentLowSqrtPriceX96());
                assertLe(vault.limitUpper(), low + slack);
                assertGt(tick, vault.limitUpper() + 100);
            } else {
                int24 high = TickMath.getTickAtSqrtPrice(vault.recentHighSqrtPriceX96());
                assertGe(vault.limitLower(), high - slack);
                assertLt(tick, vault.limitLower() - 100);
            }
            vm.revertToState(id);
        }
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
