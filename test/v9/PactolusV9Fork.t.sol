// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OpenCheck} from "./OpenCheck.sol";
import {Test, console2} from "forge-std/Test.sol";
import {PactolusVaultV9, PactolusVaultV9Module} from "../../src/PactolusVaultV9.sol";
import {PactolusFactoryV9} from "../../src/PactolusFactoryV9.sol";
import {PactolusMathV9} from "../../src/PactolusMathV9.sol";
import {PactolusExitsV8} from "../../reference/PactolusExitsV8.sol";
import {PoolKey, IPoolManager, IStateView} from "../../src/interfaces/IUniswapV4.sol";
import {IUnlockCallback, SwapParams} from "../../src/interfaces/IUniswapV4.sol";
import {TickMath} from "../../src/lib/TickMath.sol";

/// exact-input swaps with no price limit (Montra's hook rejects partial fills)
contract Ex is IUnlockCallback {
    IPoolManager pm; PoolKey key;
    constructor(IPoolManager _pm, PoolKey memory k) { pm = _pm; key = k; }
    receive() external payable {}
    function swap(bool zeroForOne, uint256 amountIn) external returns (uint256 out) {
        out = abi.decode(pm.unlock(abi.encode(zeroForOne, amountIn)), (uint256));
    }
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (bool z, uint256 a) = abi.decode(data, (bool, uint256));
        int256 d = pm.swap(key, SwapParams(z, -int256(a), z ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1), "");
        int128 d0 = int128(d >> 128);
        int128 d1 = int128(d);
        _s(key.currency0, d0);
        _s(key.currency1, d1);
        return abi.encode(uint256(uint128(z ? d1 : d0)));
    }
    function _s(address c, int128 amt) internal {
        if (amt < 0) {
            uint256 owe = uint256(uint128(-amt));
            if (c == address(0)) pm.settle{value: owe}();
            else { pm.sync(c); IERC20z(c).transfer(address(pm), owe); pm.settle(); }
        } else if (amt > 0) pm.take(c, address(this), uint256(uint128(amt)));
    }
}

interface IERC20z { function transfer(address, uint256) external returns (bool); }

interface IERC20y {
    function approve(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}

/// V8 = V7 on a hooked pool: the live EQTR/HYPE Uniswap v4 pool with Montra's hook (dynamic fee, tick spacing 200).
contract PactolusV9ForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant EQTR = 0xBf9bbdcCA34FF3EdF640ced2d78Cc1B02b2382a9;
    address constant MONTRA_HOOK = 0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC;
    address constant TREASURY = 0x4e431A0b9be857419C26bD6fFFC9966b9cB7a639;

    PactolusFactoryV9 factory;
    PactolusVaultV9 vault;
    PactolusExitsV8 exits;
    PoolKey key;
    Ex trader;
    address owner = makeAddr("owner");
    address keeper = makeAddr("keeper");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"));
        PactolusVaultV9 impl = new PactolusVaultV9(address(new PactolusVaultV9Module()));
        address[] memory hooks = new address[](1);
        hooks[0] = MONTRA_HOOK;
        factory = new PactolusFactoryV9(
            PM, SV, address(impl), address(new PactolusMathV9(30)), owner, keeper, TREASURY, 1000, 2500,
            type(uint256).max, 1 days, hooks, address(new OpenCheck())
        );
        exits = new PactolusExitsV8(PM, SV);
        key = PoolKey(address(0), EQTR, 0x800000, 200, MONTRA_HOOK);
        vm.prank(alice);
        vault = PactolusVaultV9(payable(factory.createVault(key, 2000)));
        trader = new Ex(PM, key);
        vm.deal(address(trader), 1_000_000 ether);
        deal(EQTR, address(trader), 1e30);
        address[2] memory us = [alice, bob];
        for (uint256 i; i < 2; i++) {
            vm.deal(us[i], 1_000 ether);
            deal(EQTR, us[i], 100_000_000e18);
            vm.startPrank(us[i]);
            IERC20y(EQTR).approve(address(vault), type(uint256).max);
            vault.approve(address(exits), type(uint256).max);
            vm.stopPrank();
        }
        vm.prank(alice);
        vault.deposit{value: 20 ether}(20 ether, 1_000_000e18, 0, alice);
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

    function _value(uint256 a0, uint256 a1) internal view returns (uint256) {
        (uint160 p,) = vault.sqrtPrice();
        return a0 + a1 * (uint256(1) << 96) / p * (uint256(1) << 96) / p; // in HYPE wei
    }

    function test_hookStoredAndKeyMatches() public view {
        assertEq(vault.hooks(), MONTRA_HOOK);
        assertEq(vault.poolId(), keccak256(abi.encode(key)));
        assertEq(vault.poolId(), 0x898996f6eee8c3eb91b597e5eff8566316d3746df59c38cec72856aece1e5795);
        assertGt(vault.positionLiquidity(), 0, "liquidity added through the hook");
    }

    function test_unlistedOrForbiddenHooksRefused() public {
        PoolKey memory k = key;
        k.hooks = address(0x1234000000000000000000000000000000000080); // a swap-only hook, not allowlisted
        vm.expectRevert(PactolusFactoryV9.HookNotAllowed.selector);
        factory.createVault(k, 2000);
        // a hook with afterRemoveLiquidity (bit 8) can never be proposed
        address bad = address(0x1234000000000000000000000000000000000100);
        vm.etch(bad, hex"00");
        vm.prank(owner);
        vm.expectRevert(PactolusFactoryV9.HookNotAllowed.selector);
        factory.proposeHook(bad);
        // removing the hook stops new vaults (a second width), the existing one keeps working
        vm.prank(owner);
        factory.removeHook(MONTRA_HOOK);
        vm.expectRevert(PactolusFactoryV9.HookNotAllowed.selector);
        factory.createVault(key, 4000);
        uint256 half = vault.balanceOf(alice) / 2;
        vm.prank(alice);
        vault.withdraw(half, 0, 0, alice);
    }

    function test_feesCompoundAndWithdraw() public {
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        vm.prank(bob);
        vault.deposit{value: t0}(t0, t1, 0, bob);
        uint256 bobShares = vault.balanceOf(bob);
        assertGt(bobShares, 0);
        for (uint256 i; i < 15; i++) {
            uint256 got = trader.swap(true, 20 ether);    // buy EQTR with HYPE
            trader.swap(false, got);                       // and sell it back
        }
        _follow(10);
        (uint256 f0, uint256 f1) = vault.pendingFees();
        console2.log("pending fees HYPE wei / EQTR wei:", f0, f1);
        assertGt(f0 + f1, 0, "LP fees earned on the hooked pool");
        vault.compound();
        uint256 h0 = bob.balance;
        uint256 e0 = IERC20y(EQTR).balanceOf(bob);
        vm.prank(bob);
        (uint256 o0, uint256 o1) = vault.withdraw(bobShares, 0, 0, bob);
        assertEq(bob.balance - h0, o0);
        assertEq(IERC20y(EQTR).balanceOf(bob) - e0, o1);
        console2.log("bob in  (HYPE wei value):", _value(t0, t1));
        console2.log("bob out (HYPE wei value):", _value(o0, o1));
        assertGt(_value(o0, o1), _value(t0, t1), "bob got back more than he put in");
    }

    /// this hook keeps 1.7% of a swap, outside of the pool's price: the vault does without the swap
    function test_noSwapWhereTheHookKeepsTooMuch() public {
        int24 up = vault.upper();
        for (uint256 i; i < 200; i++) {
            (, int24 tw) = vault.sqrtPrice();
            if (tw > up - vault.edgeTicks() + 40) break;
            trader.swap(false, 100_000e18);
        }
        for (uint256 d; d < 200; d++) {
            _follow(40);
            vm.warp(vm.getBlockTimestamp() + 7 minutes);
        }
        _follow(40);
        (uint256 a0, uint256 a1) = vault.getTotalAmounts();
        (uint160 p,) = vault.sqrtPrice();
        uint256 hook0 = MONTRA_HOOK.balance;
        uint256 before = _value(a0, a1);
        vm.prank(keeper);
        vault.rebalance();
        (uint160 q,) = vault.sqrtPrice();
        assertEq(q, p, "no swap");
        assertEq(MONTRA_HOOK.balance, hook0);
        (a0, a1) = vault.getTotalAmounts();
        assertApproxEqRel(_value(a0, a1), before, 1e12);
        assertGt(vault.upper(), up);
        assertGt(vault.limitLiquidity(), 0, "the surplus waits in the limit range");
    }

    function test_rebalanceSwapsThroughHook() public {
        (, int24 t0) = vault.sqrtPrice();
        int24 up = vault.upper();
        // price walks up past the edge (EQTR sold for HYPE) and stays; the reference and anchor follow over a day
        for (uint256 i; i < 200; i++) {
            (, int24 tw) = vault.sqrtPrice();
            if (tw > up - vault.edgeTicks() + 40) break;
            trader.swap(false, 100_000e18);
        }
        // one post an hour is not enough: a post counts for 15 minutes at most, so the keeper posts every 9, as it does live
        for (uint256 d; d < 200; d++) {
            _follow(40);
            vm.warp(vm.getBlockTimestamp() + 7 minutes);
        }
        _follow(40);
        (, int24 tNow) = vault.sqrtPrice();
        console2.log("tick before:", int256(t0));
        console2.log("tick now:", int256(tNow));
        console2.log("old upper:", int256(up));
        vm.prank(keeper);
        vault.rebalance();
        assertGt(vault.upper(), up, "range moved up");
        (, int24 tk) = vault.sqrtPrice();
        assertTrue(tk >= vault.lower() && tk < vault.upper(), "price inside the new range");
        uint256 all = vault.balanceOf(alice);
        vm.prank(alice);
        (uint256 o0, uint256 o1) = vault.withdraw(all, 0, 0, alice);
        assertEq(vault.totalSupply(), 1_000_000, "everyone out (1,000,000 locked starter shares)");
        assertGt(o0 + o1, 0);
    }

    function test_stopLossOnHookedPool() public {
        (, int24 t) = vault.sqrtPrice();
        int24 c = t / 200 * 200;
        uint256 s = vault.balanceOf(alice) / 2;
        (uint160 p,) = vault.sqrtPrice();
        uint160 line = uint160(uint256(p) * 9_900 / 10_000); // ~2% lower HYPE price in EQTR
        vm.prank(alice);
        uint256 id = exits.place(address(vault), s, line, 0, false, 200); // exit into HYPE
        for (uint256 i; i < 200; i++) {
            (uint160 q,) = vault.sqrtPrice();
            if (q < uint160(uint256(p) * 9_850 / 10_000)) break;
            trader.swap(true, 5 ether);
        }
        _follow(10);
        vm.prank(keeper);
        exits.arm(id);
        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        _follow(1);
        uint256 h0 = alice.balance;
        vm.prank(keeper);
        (uint256 o0,) = exits.fire(id);
        assertEq(alice.balance - h0, o0);
        assertGt(o0, 0, "paid out in HYPE through the hooked pool");
        c; // silence
    }
}
