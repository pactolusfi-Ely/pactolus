// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {PactolusVaultV8, PactolusVaultV8Module, PactolusVaultV8Base} from "../src/PactolusVaultV8.sol";
import {PactolusFactoryNest} from "../src/PactolusFactoryNest.sol";
import {PactolusMathV7} from "../src/PactolusMathV7.sol";
import {PoolKey, IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";
import {Ex, IERC20y} from "./PactolusV8Fork.t.sol";

/// Pactolus V8 vaults on Nest's live Uniswap v4 pools (Elysium fork): USDC/WHYPE (tick spacing 10) and
/// WHYPE/KNTQ (tick spacing 50), both with Nest's per-pool upgradeable hook.
contract PactolusNestForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    address constant HOOK_USDC = 0xBA9D1F542E82289aA658049Aaa8C575340D43DE3;
    address constant HOOK_KNTQ = 0xd47020285b80Bb3f4a4BcbDf4f4D2891ba24BDe3;
    address constant TREASURY = 0x4e431A0b9be857419C26bD6fFFC9966b9cB7a639;
    bytes32 constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    PactolusFactoryNest factory;
    PactolusVaultV8 vault;
    PoolKey key;
    Ex trader;
    address owner = makeAddr("owner");
    address keeper = makeAddr("keeper");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"));
        PactolusVaultV8 impl = new PactolusVaultV8(address(new PactolusVaultV8Module()));
        factory = new PactolusFactoryNest(
            PM, SV, address(impl), address(new PactolusMathV7()), owner, keeper, TREASURY, 1000, 2500,
            type(uint256).max, 1 days, HOOK_USDC
        );
        key = PoolKey(USDC, WHYPE, 0x800000, 10, HOOK_USDC);
        vm.prank(alice);
        vault = PactolusVaultV8(payable(factory.createVault(key, 400)));
        trader = new Ex(PM, key);
        deal(USDC, address(trader), 1e15);
        deal(WHYPE, address(trader), 1e27);
        address[2] memory us = [alice, bob];
        for (uint256 i; i < 2; i++) {
            deal(USDC, us[i], 1_000_000e6);
            deal(WHYPE, us[i], 100_000e18);
            vm.startPrank(us[i]);
            IERC20y(USDC).approve(address(vault), type(uint256).max);
            IERC20y(WHYPE).approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
        vm.prank(alice);
        vault.deposit(20_000e6, 400e18, 0, alice);
    }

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

    /// value in USDC units (token0)
    function _value(uint256 a0, uint256 a1) internal view returns (uint256) {
        (uint160 p,) = vault.sqrtPrice();
        return a0 + a1 * (uint256(1) << 96) / p * (uint256(1) << 96) / p; // price = WHYPE per USDC
    }

    function test_setupAndChecks() public view {
        assertEq(vault.hooks(), HOOK_USDC);
        assertEq(vault.owner(), address(factory));
        assertGt(vault.positionLiquidity(), 0, "liquidity added through Nest's hook");
        assertEq(factory.hookImpl(), 0xbb1776161aADf73702cA1d2B5dFd44332B5E2DDF);
        assertTrue(factory.hookUsable(HOOK_KNTQ, keccak256(abi.encode(PoolKey(WHYPE, KNTQ, 0x800000, 50, HOOK_KNTQ)))));
        assertEq(vault.symbol(), "pNUSDC-WHYPE");
    }

    function test_refusals() public {
        // a Nest hook used with a key of another pool (hook bound to USDC/WHYPE)
        vm.expectRevert(PactolusFactoryNest.HookNotAllowed.selector);
        factory.createVault(PoolKey(WHYPE, KNTQ, 0x800000, 50, HOOK_USDC), 1000);
        // hookless pool: not this factory's job
        vm.expectRevert(PactolusFactoryNest.HookNotAllowed.selector);
        factory.createVault(PoolKey(USDC, WHYPE, 3000, 60, address(0)), 600);
        // same address bits, different code
        address fake = address(uint160(0x1234) << 16 | uint160(HOOK_USDC) & 0x3fff);
        vm.etch(fake, HOOK_USDC.code);
        vm.store(fake, IMPL_SLOT, vm.load(HOOK_USDC, IMPL_SLOT));
        // same proxy code + impl, but its poolId points at the real pool, not this key
        vm.expectRevert(PactolusFactoryNest.HookNotAllowed.selector);
        factory.createVault(PoolKey(USDC, WHYPE, 0x800000, 10, fake), 400);
        // duplicate (pool, width)
        vm.expectRevert(PactolusFactoryNest.Exists.selector);
        factory.createVault(key, 400);
        // only the owner manages vaults
        vm.expectRevert(PactolusFactoryNest.NotOwner.selector);
        factory.ownerCall(address(vault), abi.encodeCall(PactolusVaultV8Module.setCap, (1)));
        vm.prank(owner);
        factory.ownerCall(address(vault), abi.encodeCall(PactolusVaultV8Module.setCap, (1)));
        assertEq(vault.maxTotalSupply(), 1);
    }

    function test_feesCompoundAndWithdraw() public {
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        vm.prank(bob);
        vault.deposit(t0, t1, 0, bob);
        uint256 bobShares = vault.balanceOf(bob);
        (uint256 in0, uint256 in1) = (1_000_000e6 - IERC20y(USDC).balanceOf(bob), 100_000e18 - IERC20y(WHYPE).balanceOf(bob));
        for (uint256 i; i < 15; i++) {
            uint256 got = trader.swap(true, 30_000e6);  // buy WHYPE with USDC
            trader.swap(false, got);                    // and sell it back
        }
        _follow(10);
        (uint256 f0, uint256 f1) = vault.pendingFees();
        console2.log("pending fees USDC / WHYPE wei:", f0, f1);
        assertGt(f0 + f1, 0, "LP fees earned on the Nest pool");
        vault.compound();
        vm.prank(bob);
        (uint256 o0, uint256 o1) = vault.withdraw(bobShares, 0, 0, bob);
        console2.log("bob in  (USDC units):", _value(in0, in1));
        console2.log("bob out (USDC units):", _value(o0, o1));
        assertGt(_value(o0, o1), _value(in0, in1), "bob got back more than he put in");
    }

    function test_rebalanceThroughNestHook() public {
        int24 up = vault.upper();
        for (uint256 i; i < 200; i++) {
            (, int24 tw) = vault.sqrtPrice();
            if (tw > up - vault.edgeTicks() + 10) break;
            trader.swap(false, 50e18); // sell WHYPE: price (WHYPE per USDC) goes up
        }
        for (uint256 d; d < 24; d++) {
            _follow(40);
            vm.warp(vm.getBlockTimestamp() + 1 hours);
        }
        _follow(40);
        vm.prank(keeper);
        vault.rebalance();
        assertGt(vault.upper(), up, "range moved");
        (, int24 tk) = vault.sqrtPrice();
        assertTrue(tk >= vault.lower() && tk < vault.upper(), "price inside the new range");
        uint256 all = vault.balanceOf(alice);
        vm.prank(alice);
        (uint256 o0, uint256 o1) = vault.withdraw(all, 0, 0, alice);
        assertEq(vault.totalSupply(), 1000, "everyone out (1000 locked starter shares)");
        assertGt(o0 + o1, 0);
    }

    function test_hookUpgradePausesButWithdrawWorks() public {
        vm.expectRevert(PactolusFactoryNest.HookUnchanged.selector);
        factory.pauseIfHookChanged(address(vault));
        // Nest upgrades the hook (simulated: same code behind a new address)
        address newImpl = makeAddr("nestHookV2");
        vm.etch(newImpl, factory.hookImpl().code);
        vm.store(HOOK_USDC, IMPL_SLOT, bytes32(uint256(uint160(newImpl))));
        assertTrue(factory.hookChanged(address(vault)));
        factory.pauseIfHookChanged(address(vault)); // anyone
        assertTrue(vault.paused());
        vm.prank(bob);
        vm.expectRevert(PactolusVaultV8Base.IsPaused.selector);
        vault.deposit(1000e6, 10e18, 0, bob);
        // no new vaults on the upgraded hook, and no unpause until it is approved
        vm.expectRevert(PactolusFactoryNest.HookNotAllowed.selector);
        factory.createVault(key, 800);
        vm.prank(owner);
        vm.expectRevert(PactolusFactoryNest.HookNotAllowed.selector);
        factory.ownerCall(address(vault), abi.encodeCall(PactolusVaultV8Module.setPaused, (false)));
        // withdrawals keep working
        uint256 half = vault.balanceOf(alice) / 2;
        vm.prank(alice);
        (uint256 o0, uint256 o1) = vault.withdraw(half, 0, 0, alice);
        assertGt(o0 + o1, 0);
        // Pactolus re-tests, approves through the timelock, unpauses
        vm.prank(owner);
        factory.proposeHookImpl(newImpl);
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        vm.startPrank(owner);
        factory.applyHookImpl();
        factory.ownerCall(address(vault), abi.encodeCall(PactolusVaultV8Module.setPaused, (false)));
        vm.stopPrank();
        assertFalse(vault.paused());
    }

    function test_kntqPool() public {
        PoolKey memory k = PoolKey(WHYPE, KNTQ, 0x800000, 50, HOOK_KNTQ);
        vm.prank(bob);
        PactolusVaultV8 v = PactolusVaultV8(payable(factory.createVault(k, 2000)));
        deal(KNTQ, bob, 10_000_000e18);
        vm.startPrank(bob);
        IERC20y(WHYPE).approve(address(v), type(uint256).max);
        IERC20y(KNTQ).approve(address(v), type(uint256).max);
        v.deposit(100e18, 1_000_000e18, 0, bob);
        uint256 s = v.balanceOf(bob);
        (uint256 o0, uint256 o1) = v.withdraw(s, 0, 0, bob);
        vm.stopPrank();
        assertGt(o0 + o1, 0);
        assertEq(v.symbol(), "pNWHYPE-KNTQ");
    }
}
