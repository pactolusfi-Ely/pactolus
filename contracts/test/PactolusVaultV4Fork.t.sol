// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {PactolusVaultV4} from "../src/PactolusVaultV4.sol";
import {PactolusFactoryV4} from "../src/PactolusFactoryV4.sol";
import {PactolusVaultV3} from "../src/PactolusVaultV3.sol";
import {PactolusFactoryV3} from "../src/PactolusFactoryV3.sol";
import {PoolKey, IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";
import {IPoolManagerInit} from "./PactolusVaultFork.t.sol";
import {Att} from "./PactolusVaultV3Fork.t.sol";

interface IERC20y {
    function approve(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}

/// v4 on a mainnet fork (nothing touches mainnet). Main case: the v3 incident — the pool runs away from the
/// anchor, the guarded rebalance swap is skipped — must no longer leave tokens idle.
contract PactolusVaultV4ForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    bytes32 constant HOOKED_ID = 0xc22f862224bc03d2f8c98ab0521571526b9ea5fc2203641faf2301ba9fadfd59;
    address constant TREASURY = 0x4e431A0b9be857419C26bD6fFFC9966b9cB7a639;

    PactolusFactoryV4 factory;
    PoolKey key;
    PactolusVaultV4 vault;
    Att trader;
    address owner = makeAddr("owner");
    address keeper = makeAddr("keeper");
    address creator = makeAddr("creator");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"));
        PactolusVaultV4 impl = new PactolusVaultV4();
        factory = new PactolusFactoryV4(PM, SV, address(impl), owner, keeper, TREASURY, 1000, 2500, type(uint256).max, 1 days);
        // fresh hookless USDC/KNTQ 0.3% pool at the market price; the vault is its only LP (worst case for idle)
        key = PoolKey(USDC, KNTQ, 3000, 60, address(0));
        (uint160 mkt,,,) = SV.getSlot0(HOOKED_ID);
        IPoolManagerInit(address(PM)).initialize(key, mkt);
        vm.prank(creator);
        vault = PactolusVaultV4(payable(factory.createVault(key, 1200)));
        trader = new Att(PM, SV, key);
        deal(USDC, address(trader), 1_000_000e6);
        deal(KNTQ, address(trader), 10_000_000e18);
        for (uint256 i; i < 2; i++) {
            address u = i == 0 ? alice : bob;
            deal(USDC, u, 10_000e6);
            deal(KNTQ, u, 100_000e18);
            vm.startPrank(u);
            IERC20y(USDC).approve(address(vault), type(uint256).max);
            IERC20y(KNTQ).approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
    }

    // ------------------------------------------------------------------ helpers
    function _skip(uint256 s) internal { vm.warp(vm.getBlockTimestamp() + s); vm.roll(block.number + s); }

    /// value in USDC (6 dp)
    function _usd(uint256 a0, uint256 a1) internal view returns (uint256) {
        (uint160 p,) = vault.sqrtPrice();
        return a0 + a1 * (uint256(1) << 96) / p * (uint256(1) << 96) / p;
    }

    function _vaultUsd() internal view returns (uint256) { (uint256 a, uint256 b) = vault.getTotalAmounts(); return _usd(a, b); }

    /// tokens sitting in the vault that are neither in a position nor owed as fees
    function _idleUsd() internal view returns (uint256) {
        uint256 b0 = IERC20y(USDC).balanceOf(address(vault)) - vault.owed0() - vault.creatorOwed0();
        uint256 b1 = IERC20y(KNTQ).balanceOf(address(vault)) - vault.owed1() - vault.creatorOwed1();
        return _usd(b0, b1);
    }

    /// keeper steps the reference to the pool (like the live keeper); the anchor follows at most 5%/day
    function _catchUp() internal {
        for (uint256 i; i < 400; i++) {
            (uint160 pool,) = vault.sqrtPrice();
            uint160 ref = vault.refSqrtPriceX96();
            if (ref == pool) return;
            uint160 next = pool > ref ? uint160(uint256(ref) * 1.00224e18 / 1e18) : uint160(uint256(ref) * 0.99776e18 / 1e18);
            if (pool > ref ? next > pool : next < pool) next = pool;
            _skip(2 minutes);
            vm.prank(keeper);
            vault.postReferencePrice(next);
        }
    }

    /// the price stays put for `halfHours` x 30 min while the keeper keeps posting: the anchor drifts after it
    function _hold(uint256 halfHours) internal {
        for (uint256 i; i < halfHours; i++) {
            _skip(30 minutes);
            (uint160 pool,) = vault.sqrtPrice();
            vm.prank(keeper);
            vault.postReferencePrice(pool);
        }
    }

    /// the live incident: KNTQ moves ~4.5% and stays; after 5h the anchor has followed ~1%, so the pool is still
    /// ~3.4% past it when the range edge forces a rebalance -> the guarded swap is skipped
    function _runaway() internal {
        (uint160 cur,) = vault.sqrtPrice();
        trader.swapTo(uint160(uint256(cur) * 1.0222e18 / 1e18));
        _catchUp();
        _hold(10);
    }

    function _depositAlice() internal returns (uint256 sa, uint256 valueIn) {
        vm.prank(alice);
        (uint256 s, uint256 a0, uint256 a1) = vault.deposit(500e6, 3_000e18, 0, alice);
        return (s, _usd(a0, a1));
    }

    // ------------------------------------------------------------------ the v3 incident
    function test_runawayPriceLeavesNothingIdle() public {
        (uint256 sa, uint256 aliceIn) = _depositAlice();
        uint256 v0 = _vaultUsd();
        assertLt(_idleUsd() * 1000, v0, "after deposit < 0.1% idle");

        _runaway();
        uint160 a = vault.anchorSqrtPriceX96();
        (uint160 pool,) = vault.sqrtPrice();
        console2.log("pool vs anchor (sqrt, 1e18):", uint256(pool) * 1e18 / a);
        assertGt(uint256(pool) * 1e18 / a, 1.0025e18, "pool is past anchor + maxSwapImpact: the swap will be skipped");

        // rebalance now: the anchor is still far behind, so the guarded swap is skipped (this is where v3 went idle)
        vm.prank(keeper);
        vault.rebalance();
        console2.log("base lower", vault.lower()); console2.log("base upper", vault.upper());
        console2.log("limit lower", vault.limitLower()); console2.log("limit upper", vault.limitUpper());
        assertGt(vault.limitLiquidity(), 0, "leftover went into the limit position");
        uint256 v1 = _vaultUsd();
        console2.log("vault usd", v1); console2.log("idle usd", _idleUsd());
        assertLt(_idleUsd() * 200, v1, "< 0.5% idle after a skipped swap");

        // a new deposit follows the vault's ratio; it must not create idle either
        vm.prank(bob);
        vault.deposit(1_000e6, 10_000e18, 0, bob);
        assertLt(_idleUsd() * 200, _vaultUsd(), "< 0.5% idle after deposit");

        // everyone can leave with everything
        vm.prank(alice);
        (uint256 o0, uint256 o1) = vault.withdraw(sa, 0, 0, alice);
        console2.log("alice in usd", aliceIn); console2.log("alice out usd", _usd(o0, o1));
        uint256 sb = vault.balanceOf(bob);
        vm.prank(bob);
        vault.withdraw(sb, 0, 0, bob);
        assertLt(_vaultUsd(), 10_000, "< 1 cent left");
        assertEq(vault.positionLiquidity() + vault.limitLiquidity() > 0, true, "dead shares keep dust liquidity");
        v0;
    }

    /// trades that cross the limit range pay it fees and convert it; redeploy re-places the leftover
    function test_limitEarnsFeesAndRedeploys() public {
        _depositAlice();
        _runaway();
        vm.prank(keeper);
        vault.rebalance();
        (int24 ll, int24 lu) = (vault.limitLower(), vault.limitUpper());
        assertLt(ll, lu);

        // trade back and forth through the limit range
        (uint160 sp,) = vault.sqrtPrice();
        uint256 v0 = _vaultUsd();
        for (uint256 i; i < 6; i++) {
            trader.swapTo(uint160(uint256(sp) * 0.985e18 / 1e18));
            trader.swapTo(sp);
        }
        (uint256 f0, uint256 f1) = vault.pendingFees();
        assertGt(f0 + f1, 0, "fees pending");
        uint256 v1 = _vaultUsd();
        console2.log("vault usd before round trips", v0); console2.log("after", v1);
        assertGt(v1, v0, "round trips earned the vault money");

        // keeper re-places whatever is not in a position; the vault stays fully deployed
        _catchUp();
        _hold(1);
        vm.prank(keeper);
        vault.redeploy();
        assertLt(_idleUsd() * 200, _vaultUsd(), "< 0.5% idle after redeploy");

        // only the keeper, and not too often
        vm.expectRevert(PactolusVaultV4.NotKeeper.selector);
        vault.redeploy();
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV4.TooSoon.selector);
        vault.redeploy();
    }

    function test_creatorAndTreasuryFees() public {
        _depositAlice();
        (uint160 sp,) = vault.sqrtPrice();
        for (uint256 i; i < 10; i++) {
            trader.swapTo(uint160(uint256(sp) * 1.004e18 / 1e18));
            trader.swapTo(uint160(uint256(sp) * 0.996e18 / 1e18));
        }
        trader.swapTo(sp);
        vault.compound();
        uint256 t0 = vault.owed0();
        uint256 t1 = vault.owed1();
        uint256 c0 = vault.creatorOwed0();
        uint256 c1 = vault.creatorOwed1();
        assertGt(t0 + t1, 0);
        // creator gets 25% of the performance fee, treasury 75%
        assertApproxEqRel(c0 * 3, t0, 0.01e18);
        assertApproxEqRel(c1 * 3, t1, 0.01e18);
        uint256 before = IERC20y(KNTQ).balanceOf(TREASURY);
        vault.claimFees();
        assertEq(IERC20y(KNTQ).balanceOf(TREASURY) - before, t1);
        vault.claimCreatorFees();
        assertEq(IERC20y(KNTQ).balanceOf(creator), c1);
        assertEq(IERC20y(USDC).balanceOf(creator), c0);
    }

    // ------------------------------------------------------------------ factory
    function test_factoryIsPermissionlessButSafe() public {
        assertEq(factory.creatorOf(address(vault)), creator);
        assertEq(vault.owner(), owner, "factory owner keeps the safety controls");
        assertEq(vault.keeper(), keeper);
        assertEq(vault.feeRecipient(), TREASURY);
        assertEq(vault.name(), "Pactolus USDC-KNTQ");
        (uint160 sp, int24 t) = vault.sqrtPrice();
        assertEq(vault.refSqrtPriceX96(), sp, "seeded at the pool price");
        assertTrue(vault.lower() <= t && t < vault.upper(), "range around the price");

        vm.expectRevert(PactolusFactoryV4.Exists.selector);
        factory.createVault(key, 1200);
        vm.prank(owner);
        address official2 = factory.createVault(key, 1200); // the owner can't be squatted out
        assertEq(factory.vaultFor(keccak256(abi.encode(key)), 1200), official2);
        // a second width on the same pool is fine
        address v2 = factory.createVault(key, 2400);
        assertTrue(v2 != address(vault));
        vm.expectRevert(PactolusFactoryV4.BadConfig.selector);
        factory.createVault(key, 90); // not a multiple of 2 * tickSpacing
        vm.expectRevert(PactolusFactoryV4.HookedPool.selector);
        factory.createVault(PoolKey(USDC, KNTQ, 3000, 60, address(0xbeef)), 1200);
        vm.expectRevert(PactolusFactoryV4.PoolNotInitialized.selector);
        factory.createVault(PoolKey(USDC, KNTQ, 500, 10, address(0)), 1200);

        // clones and the implementation can't be (re)initialised by anyone
        PactolusVaultV4.Init memory p;
        vm.expectRevert(PactolusVaultV4.BadConfig.selector);
        vault.initialize(p);
        PactolusVaultV4 impl = PactolusVaultV4(payable(factory.implementation()));
        vm.expectRevert(PactolusVaultV4.BadConfig.selector);
        impl.initialize(p);

        // only the owner marks vaults official
        vm.expectRevert(PactolusFactoryV4.NotOwner.selector);
        factory.setOfficial(address(vault), true);
        vm.prank(owner);
        factory.setOfficial(address(vault), true);
        assertTrue(factory.official(address(vault)));
        assertEq(factory.vaultCount(), 3);
    }

    function test_depositGuardsAgainstPushedPrice() public {
        _depositAlice();
        (uint160 cur,) = vault.sqrtPrice();
        trader.swapTo(uint160(uint256(cur) * 1.05e18 / 1e18));
        vm.prank(bob);
        vm.expectRevert(PactolusVaultV4.PriceDeviation.selector);
        vault.deposit(500e6, 3_000e18, 0, bob);
    }

    // ------------------------------------------------------------------ native HYPE on the live hookless pool
    function test_nativeHypeKntqLivePool() public {
        PoolKey memory k = PoolKey(address(0), KNTQ, 3000, 60, address(0));
        vm.prank(creator);
        PactolusVaultV4 v = PactolusVaultV4(payable(factory.createVault(k, 1200)));
        assertEq(v.symbol(), "pHYPE-KNTQ");
        vm.deal(alice, 10 ether);
        vm.startPrank(alice);
        IERC20y(KNTQ).approve(address(v), type(uint256).max);
        uint256 hb = alice.balance;
        (uint256 s, uint256 a0, uint256 a1) = v.deposit{value: 1 ether}(1 ether, 1_000e18, 0, alice);
        assertGt(s, 0);
        assertEq(hb - alice.balance, a0, "unused HYPE refunded");
        assertGt(a1, 0);
        (uint256 o0, uint256 o1) = v.withdraw(v.balanceOf(alice), 0, 0, alice);
        vm.stopPrank();
        assertApproxEqRel(o0, a0, 0.001e18);
        assertApproxEqRel(o1, a1, 0.001e18);
    }

    /// same scenario on a v3 vault (separate fresh pool) for comparison: most of the vault ends up idle
    function test_v3SameScenarioGoesIdle() public {
        PactolusFactoryV3 f3 = new PactolusFactoryV3(PM, SV, owner, keeper, TREASURY, 1 days);
        PoolKey memory k3 = PoolKey(USDC, KNTQ, 2500, 50, address(0));
        (uint160 mkt,,,) = SV.getSlot0(HOOKED_ID);
        IPoolManagerInit(address(PM)).initialize(k3, mkt);
        (, int24 t,,) = SV.getSlot0(keccak256(abi.encode(k3)));
        int24 c = t / 50 * 50;
        vm.prank(owner);
        PactolusVaultV3 v3 = PactolusVaultV3(payable(f3.createVault(k3, c - 600, c + 600, 1000, type(uint256).max, mkt, "v3", "v3")));
        Att tr = new Att(PM, SV, k3);
        deal(USDC, address(tr), 1_000_000e6);
        deal(KNTQ, address(tr), 10_000_000e18);
        vm.startPrank(alice);
        IERC20y(USDC).approve(address(v3), type(uint256).max);
        IERC20y(KNTQ).approve(address(v3), type(uint256).max);
        v3.deposit(500e6, 3_000e18, 0, alice);
        vm.stopPrank();
        (uint160 cur,) = v3.sqrtPrice();
        tr.swapTo(uint160(uint256(cur) * 1.0222e18 / 1e18));
        for (uint256 i; i < 400; i++) {
            (uint160 pool,) = v3.sqrtPrice();
            uint160 ref = v3.refSqrtPriceX96();
            if (ref == pool) break;
            uint160 next = uint160(uint256(ref) * 1.00224e18 / 1e18);
            if (next > pool) next = pool;
            _skip(2 minutes);
            vm.prank(keeper);
            v3.postReferencePrice(next);
        }
        for (uint256 i; i < 10; i++) {
            _skip(30 minutes);
            (uint160 pool,) = v3.sqrtPrice();
            vm.prank(keeper);
            v3.postReferencePrice(pool);
        }
        vm.prank(keeper);
        v3.rebalance();
        (uint256 t0, uint256 t1) = v3.getTotalAmounts();
        (uint160 sp,) = v3.sqrtPrice();
        uint256 tot = t0 + t1 * (uint256(1) << 96) / sp * (uint256(1) << 96) / sp;
        uint256 idle = IERC20y(USDC).balanceOf(address(v3)) - v3.owed0()
            + (IERC20y(KNTQ).balanceOf(address(v3)) - v3.owed1()) * (uint256(1) << 96) / sp * (uint256(1) << 96) / sp;
        console2.log("v3 vault usd", tot);
        console2.log("v3 idle usd", idle);
        assertGt(idle * 10, tot, "v3 leaves > 10% idle in this scenario");
    }
}
