// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {PactolusRangeOrders} from "../../src/dip/PactolusRangeOrders.sol";
import {PoolKey, IPoolManager, IStateView, IUnlockCallback, SwapParams} from "../../src/interfaces/IUniswapV4.sol";
import {TickMath} from "../../src/lib/TickMath.sol";
import {FullMath} from "../../src/lib/FullMath.sol";

interface IERC20d {
    function approve(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

/// exact-input swaps with no price limit
contract Trader is IUnlockCallback {
    IPoolManager pm;
    PoolKey key;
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
            else { pm.sync(c); IERC20d(c).transfer(address(pm), owe); pm.settle(); }
        } else if (amt > 0) pm.take(c, address(this), uint256(uint128(amt)));
    }
}

/// swaps up to `amountIn` but stops at a sqrt price limit (review PoC D-1)
contract LimitTrader is IUnlockCallback {
    IPoolManager pm;
    PoolKey key;
    constructor(IPoolManager _pm, PoolKey memory k) { pm = _pm; key = k; }
    receive() external payable {}
    function swapTo(bool zeroForOne, uint256 amountIn, uint160 limit) external {
        pm.unlock(abi.encode(zeroForOne, amountIn, limit));
    }
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (bool z, uint256 a, uint160 lim) = abi.decode(data, (bool, uint256, uint160));
        int256 d = pm.swap(key, SwapParams(z, -int256(a), lim), "");
        _s(key.currency0, int128(d >> 128));
        _s(key.currency1, int128(d));
        return "";
    }
    function _s(address c, int128 amt) internal {
        if (amt < 0) {
            uint256 owe = uint256(uint128(-amt));
            if (c == address(0)) pm.settle{value: owe}();
            else { pm.sync(c); IERC20d(c).transfer(address(pm), owe); pm.settle(); }
        } else if (amt > 0) pm.take(c, address(this), uint256(uint128(amt)));
    }
}

/// order owner that tries to re-enter the vault when it receives native HYPE
contract Reenterer {
    PactolusRangeOrders v;
    uint256 public target;
    bool public revertOnReceive;
    bool public reentryBlocked;
    uint256 public receivedCount;
    constructor(PactolusRangeOrders _v) { v = _v; }
    function setTarget(uint256 id) external { target = id; }
    function setRevert(bool r) external { revertOnReceive = r; }
    function placeTP(int24 l, int24 u) external payable returns (uint256) {
        return v.place{value: msg.value}(true, l, u, msg.value, false, 0);
    }
    function cancel(uint256 id, address to) external returns (uint256, uint256) { return v.cancel(id, to, 0, 0); }
    function claim(uint256 id) external returns (uint256, uint256) { return v.claim(id, address(this)); }
    receive() external payable {
        if (msg.sender != address(v)) return;
        if (revertOnReceive) revert("no");
        receivedCount++;
        try v.cancel(target, address(this), 0, 0) { } catch (bytes memory err) {
            if (bytes4(err) == PactolusRangeOrders.Locked.selector) reentryBlocked = true;
        }
        try v.claim(target, address(this)) { } catch { }
    }
}

contract PactolusRangeOrdersForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    bytes32 constant POOL_ID = 0xb3032695ffb0a66e6342876dd2386835471466cb2bb70f341947d98a69e265cc;
    int24 constant TS = 60;
    int24 constant W = 480;    // ~5% wide
    uint16 constant DRIFT = 488; // ~5%/day

    PactolusRangeOrders vault;
    PoolKey key;
    Trader trader;
    address owner = makeAddr("owner");
    address keeper = makeAddr("keeper");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        uint256 fb = vm.envOr("FORK_BLOCK", uint256(0));   // pin a block for reproducible runs
        if (fb == 0) vm.createSelectFork(vm.rpcUrl("elysium"));
        else vm.createSelectFork(vm.rpcUrl("elysium"), fb);
        key = PoolKey(address(0), USDC, 3000, TS, address(0));
        vault = new PactolusRangeOrders(PM, SV, key, owner, keeper, treasury, 1000, DRIFT, 0.01 ether, 1e6);
        vm.prank(owner);
        vault.setMaxOpen(type(uint256).max, type(uint256).max); // most tests use large orders; caps: test_launchCaps
        trader = new Trader(PM, key);
        vm.deal(address(trader), 10_000_000 ether);
        deal(USDC, address(trader), 1e15);
        address[2] memory us = [alice, bob];
        for (uint256 i; i < 2; i++) {
            vm.deal(us[i], 1_000 ether);
            deal(USDC, us[i], 1_000_000e6);
            vm.prank(us[i]);
            IERC20d(USDC).approve(address(vault), type(uint256).max);
        }
    }

    // ------------------------------------------------------------------ helpers

    function _tick() internal view returns (int24 t) { (, t) = vault.sqrtPrice(); }

    function _floor(int24 t) internal pure returns (int24) {
        int24 c = t / TS * TS;
        return (t < 0 && t % TS != 0) ? c - TS : c;
    }

    /// sell HYPE until the tick is below `t`
    function _pushDown(int24 t) internal {
        for (uint256 i; i < 400 && _tick() >= t; i++) trader.swap(true, 20 ether);
        assertLt(_tick(), t, "pushed down");
    }

    /// buy HYPE until the tick is at/above `t`
    function _pushUp(int24 t) internal {
        for (uint256 i; i < 400 && _tick() < t; i++) trader.swap(false, 1_000e6);
        assertGe(_tick(), t, "pushed up");
    }

    function _dip(address who, uint256 usdc, int24 offset, bool trail, int24 cap) internal returns (uint256 id, int24 l, int24 u) {
        u = _floor(_tick()) - offset;
        l = u - W;
        vm.prank(who);
        id = vault.place(false, l, u, usdc, trail, cap);
    }

    function _tp(address who, uint256 hype, int24 offset) internal returns (uint256 id, int24 l, int24 u) {
        l = _floor(_tick()) + TS + offset;
        u = l + W;
        vm.prank(who);
        id = vault.place{value: hype}(true, l, u, hype, false, 0);
    }

    /// start a fresh observation window (if the live one is stale) and let it age to minObsAge
    function _readyWindow() internal {
        vm.warp(vm.getBlockTimestamp() + vault.maxObsAge() + 1);
        vault.poke();
        vm.warp(vm.getBlockTimestamp() + vault.minObsAge());
    }

    function _obs() internal view returns (int24 low, int24 high, uint64 start) { (low, high, start) = vault.obs(); }

    /// vault holds at least everything it owes (orders' parked balances + protocol fees)
    function _solvent(uint256[] memory ids) internal view {
        uint256 o0 = vault.protocol0();
        uint256 o1 = vault.protocol1();
        for (uint256 i; i < ids.length; i++) {
            PactolusRangeOrders.Order memory o = vault.getOrder(ids[i]);
            o0 += o.owed0;
            o1 += o.owed1;
        }
        assertGe(address(vault).balance, o0, "HYPE solvent");
        assertGe(IERC20d(USDC).balanceOf(address(vault)), o1, "USDC solvent");
    }

    // ------------------------------------------------------------------ tests

    function test_poolWired() public view {
        assertEq(vault.poolId(), POOL_ID);
        assertEq(vault.currency0(), address(0));
        assertEq(vault.currency1(), USDC);
    }

    function test_dipFillSettleClaim() public {
        (uint160 sp0,) = vault.sqrtPrice();
        (uint256 id, int24 l,) = _dip(alice, 1_000e6, 60, false, 0);
        assertGt(vault.getOrder(id).liquidity, 0);
        assertFalse(vault.isFilled(id));
        vm.expectRevert(PactolusRangeOrders.NotFilled.selector);
        vault.settle(id);

        _pushDown(l);
        assertTrue(vault.isFilled(id));
        vm.prank(bob); // anyone can settle
        vault.settle(id);
        PactolusRangeOrders.Order memory o = vault.getOrder(id);
        assertEq(uint8(o.status), uint8(PactolusRangeOrders.Status.Filled));
        assertEq(o.liquidity, 0);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        _solvent(ids);

        // price bounces back: the settled order no longer un-converts
        trader.swap(false, 50_000e6);
        uint256 h0 = alice.balance;
        uint256 u0 = IERC20d(USDC).balanceOf(alice);
        vm.prank(alice);
        (uint256 a0, uint256 a1) = vault.claim(id, alice);
        assertEq(alice.balance - h0, a0);
        assertEq(IERC20d(USDC).balanceOf(alice) - u0, a1);
        // bought below the start price: more HYPE than 1000 USDC buys at the start
        uint256 hypeAtStart = 1_000e6 * (uint256(1) << 96) / sp0 * (uint256(1) << 96) / sp0;
        console2.log("HYPE bought (wei):", a0);
        console2.log("HYPE at start price:", hypeAtStart);
        assertGt(a0, hypeAtStart, "filled below the start price");
        assertLt(a1, 1e6, "only fee dust left in USDC");
        vm.prank(alice);
        vm.expectRevert(PactolusRangeOrders.BadStatus.selector);
        vault.claim(id, alice);
    }

    function test_takeProfitMirror() public {
        (uint160 sp0,) = vault.sqrtPrice();
        (uint256 id,, int24 u) = _tp(alice, 10 ether, 420); // ~5% above, ~5% wide
        _pushUp(u);
        assertTrue(vault.isFilled(id));
        vm.prank(keeper);
        vault.settle(id);
        uint256 u0 = IERC20d(USDC).balanceOf(alice);
        vm.prank(alice);
        (uint256 a0, uint256 a1) = vault.claim(id, alice);
        assertEq(IERC20d(USDC).balanceOf(alice) - u0, a1);
        uint256 usdcAtStart = 10 ether * uint256(sp0) / (uint256(1) << 96) * uint256(sp0) / (uint256(1) << 96);
        console2.log("USDC received:", a1);
        console2.log("USDC at start price:", usdcAtStart);
        assertGt(a1, usdcAtStart * 105 / 100, "sold >5% above the start price");
        assertLt(a0, 0.01 ether, "only fee dust left in HYPE");
    }

    function test_settleManySkipsUnfilled() public {
        (uint256 a,,) = _dip(alice, 500e6, 0, false, 0);
        (uint256 b, int24 lb,) = _dip(bob, 500e6, 600, false, 0); // deeper band
        (uint256 c,,) = _tp(bob, 1 ether, 0);
        _pushDown(lb + 240); // fills a (lower edge above lb+240), b only half
        uint256[] memory ids = new uint256[](3);
        (ids[0], ids[1], ids[2]) = (a, b, c);
        assertEq(vault.settleMany(ids), 1);
        assertEq(uint8(vault.getOrder(a).status), uint8(PactolusRangeOrders.Status.Filled));
        assertEq(uint8(vault.getOrder(b).status), uint8(PactolusRangeOrders.Status.Open));
        _solvent(ids);
    }

    function test_ordersIsolatedAcrossEntryPrices() public {
        (uint256 a, int24 la,) = _dip(alice, 1_000e6, 0, false, 0);
        trader.swap(false, 20_000e6); // price moves up, bob joins later at a higher band
        (uint256 b,,) = _dip(bob, 2_000e6, 0, false, 0);
        assertGt(vault.getOrder(b).lower, vault.getOrder(a).lower);
        _pushDown(la); // fills both
        vault.settle(a);
        vault.settle(b);
        vm.prank(alice);
        (uint256 ha,) = vault.claim(a, alice);
        vm.prank(bob);
        (uint256 hb,) = vault.claim(b, bob);
        // bob paid 2x but bought at a higher band: less than 2x alice's HYPE
        assertLt(hb, 2 * ha);
        assertGt(hb, ha);
    }

    function test_cancelUnfilledReturnsInput() public {
        uint256 u0 = IERC20d(USDC).balanceOf(alice);
        (uint256 id,,) = _dip(alice, 1_000e6, 120, false, 0);
        (uint256 v0, uint256 v1) = vault.orderValue(id);
        assertEq(v0, 0);
        assertApproxEqAbs(v1, 1_000e6, 2);
        vm.prank(alice);
        (uint256 a0, uint256 a1) = vault.cancel(id, alice, 0, 999_990_000);
        assertEq(a0, 0);
        assertApproxEqAbs(a1, 1_000e6, 2);
        assertApproxEqAbs(IERC20d(USDC).balanceOf(alice), u0, 2);
        vm.prank(alice);
        vm.expectRevert(PactolusRangeOrders.BadStatus.selector);
        vault.cancel(id, alice, 0, 0);
    }

    function test_partialFillCancelReturnsMixed() public {
        (uint256 id, int24 l, int24 u) = _dip(alice, 1_000e6, 0, false, 0);
        _pushDown(u - W / 2); // about halfway into the band
        assertGe(_tick(), l, "still inside the band");
        assertFalse(vault.isFilled(id));
        vm.expectRevert(PactolusRangeOrders.NotFilled.selector);
        vault.settle(id);
        (uint256 v0, uint256 v1) = vault.orderValue(id);
        vm.prank(alice);
        vm.expectRevert(PactolusRangeOrders.Slippage.selector);
        vault.cancel(id, alice, v0 + 1, 0);
        vm.prank(alice);
        (uint256 a0, uint256 a1) = vault.cancel(id, alice, v0, v1);
        console2.log("mixed HYPE / USDC:", a0, a1);
        assertGt(a0, 0);
        assertGt(a1, 100e6);
        assertLt(a1, 900e6);
    }

    function test_feeAccountingPerfFeeOnFeesOnly() public {
        (uint256 id, int24 l, int24 u) = _dip(alice, 5_000e6, 0, false, 0);
        _pushDown(u - 120); // into the band, then chop inside it
        for (uint256 i; i < 10; i++) {
            uint256 got = trader.swap(true, 10 ether);
            trader.swap(false, got);
        }
        assertGe(_tick(), l);
        (uint256 f0, uint256 f1) = vault.pendingFees(id);
        console2.log("pending fees HYPE / USDC:", f0, f1);
        assertGt(f0, 0);
        assertGt(f1, 0);
        (uint256 v0, uint256 v1) = vault.orderValue(id);
        vm.prank(alice);
        (uint256 a0, uint256 a1) = vault.cancel(id, alice, 0, 0);
        assertApproxEqAbs(a0, v0, 1);
        assertApproxEqAbs(a1, v1, 1);
        // perf fee is 10% of the collected fees, nothing of principal
        assertApproxEqAbs(vault.protocol0(), f0 / 10, 1);
        assertApproxEqAbs(vault.protocol1(), f1 / 10, 1);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        _solvent(ids);

        vm.prank(alice);
        vm.expectRevert(PactolusRangeOrders.NotOwner.selector);
        vault.claimProtocolFees(alice);
        uint256 t0 = treasury.balance;
        vm.prank(treasury);
        (uint256 p0, uint256 p1) = vault.claimProtocolFees(treasury);
        assertEq(treasury.balance - t0, p0);
        assertEq(IERC20d(USDC).balanceOf(treasury), p1);
        assertEq(vault.protocol0() + vault.protocol1(), 0);
    }

    function test_perfFeeSnapshotPerOrder() public {
        (uint256 a,,) = _dip(alice, 1_000e6, 0, false, 0);
        vm.prank(owner);
        vault.setPerfFeeBps(2000);
        (uint256 b,,) = _dip(bob, 1_000e6, 0, false, 0);
        assertEq(vault.getOrder(a).perfFeeBps, 1000);
        assertEq(vault.getOrder(b).perfFeeBps, 2000);
        vm.prank(owner);
        vm.expectRevert(PactolusRangeOrders.BadConfig.selector);
        vault.setPerfFeeBps(2001);
    }

    function test_trailing() public {
        int24 f0 = _floor(_tick());
        (uint256 id,,) = _dip(alice, 1_000e6, 840, true, f0); // cap = price at placement
        int24 l = vault.getOrder(id).lower;
        _pushUp(f0 + 1_500); // price rallies ~15%
        // the observation window has not aged yet
        vm.prank(keeper);
        vm.expectRevert(PactolusRangeOrders.ObsNotReady.selector);
        vault.trail(id, l + TS);

        vm.warp(vm.getBlockTimestamp() + 12 hours); // window (6h) expired: trail would only start a new one
        vm.prank(keeper);
        vm.expectRevert(PactolusRangeOrders.ObsNotReady.selector);
        vault.trail(id, l + TS);
        vault.poke(); // anyone
        vm.warp(vm.getBlockTimestamp() + 10 minutes); // 12h10m since placement: 247 ticks allowed
        vm.prank(keeper);
        vm.expectRevert(PactolusRangeOrders.NotTrailable.selector);
        vault.trail(id, l + 300);
        vm.prank(alice);
        vm.expectRevert(PactolusRangeOrders.NotKeeper.selector);
        vault.trail(id, l + 240);
        vm.prank(keeper);
        vault.trail(id, l + 240);
        PactolusRangeOrders.Order memory o = vault.getOrder(id);
        assertEq(o.lower, l + 240);
        assertEq(o.upper - o.lower, W);
        (uint256 v0, uint256 v1) = vault.orderValue(id);
        assertEq(v0, 0);
        assertApproxEqAbs(v1, 1_000e6, 3, "still all USDC");

        vm.warp(vm.getBlockTimestamp() + 10 days); // capped at one day: 488 ticks
        vault.poke();
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        vm.prank(keeper);
        vm.expectRevert(PactolusRangeOrders.NotTrailable.selector);
        vault.trail(id, l + 240 + 540);
        vm.prank(keeper);
        vault.trail(id, l + 240 + 480); // upper = f0 - 120, under the cap
        // the cap (price at placement) stops further trailing even after another day
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vault.poke();
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        vm.prank(keeper);
        vm.expectRevert(PactolusRangeOrders.NotTrailable.selector);
        vault.trail(id, l + 720 + 180);
        vm.prank(keeper);
        vault.trail(id, l + 720 + 120); // upper == cap
        assertEq(vault.getOrder(id).upper, f0);

        // then the dip comes: fill, settle, claim
        _pushDown(vault.getOrder(id).lower);
        vault.settle(id);
        vm.prank(alice);
        (uint256 a0,) = vault.claim(id, alice);
        assertGt(a0, 0);
    }

    function test_trailingLimits() public {
        int24 f = _floor(_tick());
        (uint256 id, int24 l, int24 u) = _dip(alice, 1_000e6, 240, true, f - 240); // cap == upper: never trails
        vm.prank(alice);
        uint256 capped = vault.place(false, l, u, 1_000e6, true, u + 120);
        (uint256 noTrail,,) = _dip(bob, 1_000e6, 240, false, 0);
        assertEq(vault.getOrder(noTrail).capTick, 0);
        _pushUp(f + 1_000);
        _readyWindow();
        vm.startPrank(keeper);
        vm.expectRevert(PactolusRangeOrders.NotTrailable.selector);
        vault.trail(capped, l + 180);
        vault.trail(capped, l + 120);
        vm.expectRevert(PactolusRangeOrders.NotTrailable.selector);
        vault.trail(noTrail, l + 120);
        vm.expectRevert(PactolusRangeOrders.NotTrailable.selector);
        vault.trail(id, l + 60);
        vm.stopPrank();

        // a partly filled order cannot be trailed
        int24 f2 = _floor(_tick());
        (uint256 t2,, int24 u2) = _dip(bob, 1_000e6, 0, true, f2);
        _pushDown(u2 - 120);
        _readyWindow();
        int24 l2 = vault.getOrder(t2).lower;
        vm.prank(keeper);
        vm.expectRevert(PactolusRangeOrders.NotTrailable.selector);
        vault.trail(t2, l2 + 60);

        // the band stays trailBuffer ticks below the window's low, even when spot is pushed far higher
        int24 f3 = _floor(_tick());
        (uint256 t3,,) = _dip(bob, 1_000e6, 540, true, f3);
        assertEq(vault.getOrder(t3).trailBuffer, 100);
        int24 l3 = vault.getOrder(t3).lower;
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _readyWindow(); // honest observation at the real price
        (int24 low,,) = _obs();
        _pushUp(f3 + 2_000); // same-block push: spot is way up, the window's low is not
        int24 maxUpper = _floor(low - 100);
        vm.prank(keeper);
        vm.expectRevert(PactolusRangeOrders.NotTrailable.selector);
        vault.trail(t3, maxUpper + TS - W);
        vm.prank(keeper);
        vault.trail(t3, maxUpper - W);
        assertGt(vault.getOrder(t3).lower, l3);
    }

    /// an honest rally: the dip band trails above the price at placement, up to capTick, respecting the
    /// observation window, the buffer and the drift
    function test_trailAbovePlacementOnRally() public {
        int24 f0 = _floor(_tick());
        int24 cap = f0 + 600;
        (uint256 id, int24 l, int24 u) = _dip(alice, 1_000e6, 60, true, cap);
        _pushUp(f0 + 1_500); // real rally, observed by everyone
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _readyWindow();
        (int24 low,,) = _obs();
        assertGe(low, f0 + 1_500);
        vm.prank(keeper);
        vault.trail(id, l + 480); // full day of drift
        assertEq(vault.getOrder(id).upper, u + 480);
        assertGt(vault.getOrder(id).upper, f0, "band above the price at placement");
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _readyWindow();
        vm.startPrank(keeper);
        vm.expectRevert(PactolusRangeOrders.NotTrailable.selector); // past the cap
        vault.trail(id, l + 960);
        vault.trail(id, cap - W);
        vm.stopPrank();
        assertEq(vault.getOrder(id).upper, cap);
        // buffer: with a rally that only just clears the band, the window low binds
        int24 f1 = _floor(_tick());
        (uint256 id2, int24 l2,) = _dip(bob, 1_000e6, 600, true, f1 + 960);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _readyWindow();
        (low,,) = _obs();
        int24 maxUpper = _floor(low - 100);
        vm.startPrank(keeper);
        vm.expectRevert(PactolusRangeOrders.NotTrailable.selector);
        vault.trail(id2, maxUpper + TS - W);
        vault.trail(id2, maxUpper - W);
        vm.stopPrank();
        assertGt(vault.getOrder(id2).lower, l2);
        // the rally fades: fill above the placement price, settle, claim
        _pushDown(vault.getOrder(id).lower);
        vault.settle(id);
        vm.prank(alice);
        (uint256 a0,) = vault.claim(id, alice);
        assertGt(a0, 0);
    }

    function test_takeProfitTrailing() public {
        int24 f = _floor(_tick());
        int24 l = f + TS + 600;
        vm.prank(alice);
        uint256 id = vault.place{value: 5 ether}(true, l, l + W, 5 ether, true, f + TS);
        _pushDown(f - 1_000);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vault.poke();
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        vm.startPrank(keeper);
        vm.expectRevert(PactolusRangeOrders.NotTrailable.selector); // 540 > 488 drift
        vault.trail(id, l - 540);
        vault.trail(id, l - 480);
        vm.stopPrank();
        assertEq(vault.getOrder(id).lower, f + TS + 120);
        // the cap holds
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vault.poke();
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        vm.prank(keeper);
        vm.expectRevert(PactolusRangeOrders.NotTrailable.selector);
        vault.trail(id, f);
        vm.prank(keeper);
        vault.trail(id, f + TS);
    }

    function test_capTickValidation() public {
        int24 f = _floor(_tick());
        int24 u = f - 120;
        vm.startPrank(alice);
        // dip: upper <= capTick <= current tick + maxCapOffsetTicks (2000), tick-aligned
        vm.expectRevert(PactolusRangeOrders.BadRange.selector);
        vault.place(false, u - W, u, 1_000e6, true, 0); // 0 is not "no limit" (far above the price)
        vm.expectRevert(PactolusRangeOrders.BadRange.selector);
        vault.place(false, u - W, u, 1_000e6, true, type(int24).max);
        vm.expectRevert(PactolusRangeOrders.BadRange.selector);
        vault.place(false, u - W, u, 1_000e6, true, f + 2_100);
        vault.place(false, u - W, u, 1_000e6, true, f + 1_980);
        vm.expectRevert(PactolusRangeOrders.BadRange.selector);
        vault.place(false, u - W, u, 1_000e6, true, u - TS);
        vm.expectRevert(PactolusRangeOrders.BadRange.selector);
        vault.place(false, u - W, u, 1_000e6, true, u + 1);
        vault.place(false, u - W, u, 1_000e6, true, u);
        vault.place(false, u - W, u, 1_000e6, true, f);
        // take profit: current tick - maxCapOffsetTicks <= capTick <= lower
        int24 l = f + TS * 3;
        vm.expectRevert(PactolusRangeOrders.BadRange.selector);
        vault.place{value: 1 ether}(true, l, l + W, 1 ether, true, 0);
        vm.expectRevert(PactolusRangeOrders.BadRange.selector);
        vault.place{value: 1 ether}(true, l, l + W, 1 ether, true, type(int24).min);
        vm.expectRevert(PactolusRangeOrders.BadRange.selector);
        vault.place{value: 1 ether}(true, l, l + W, 1 ether, true, f - 2_100);
        vault.place{value: 1 ether}(true, l, l + W, 1 ether, true, f - 1_920);
        vm.expectRevert(PactolusRangeOrders.BadRange.selector);
        vault.place{value: 1 ether}(true, l, l + W, 1 ether, true, l + TS);
        vault.place{value: 1 ether}(true, l, l + W, 1 ether, true, l);
        uint256 id = vault.place{value: 1 ether}(true, l, l + W, 1 ether, true, f + TS);
        assertEq(vault.getOrder(id).capTick, f + TS);
        // no trailing: capTick ignored, stored as 0
        id = vault.place(false, u - W, u, 1_000e6, false, 12345);
        assertEq(vault.getOrder(id).capTick, 0);
        vm.stopPrank();
        // owner-settable offset, hard max 4000
        vm.prank(alice);
        vm.expectRevert(PactolusRangeOrders.NotOwner.selector);
        vault.setMaxCapOffsetTicks(100);
        vm.startPrank(owner);
        vm.expectRevert(PactolusRangeOrders.BadConfig.selector);
        vault.setMaxCapOffsetTicks(4001);
        vault.setMaxCapOffsetTicks(0);
        vm.stopPrank();
        vm.prank(alice);
        vm.expectRevert(PactolusRangeOrders.BadRange.selector);
        vault.place(false, u - W, u, 1_000e6, true, f + 2 * TS);
    }

    function test_driftSnapshotPerOrder() public {
        int24 f = _floor(_tick());
        (uint256 a,,) = _dip(alice, 1_000e6, 600, true, f);
        vm.prank(owner);
        vault.setMaxDriftTicksPerDay(1000);
        vm.prank(owner);
        vault.setTrailGuard(200, 10 minutes, 6 hours);
        (uint256 b,,) = _dip(bob, 1_000e6, 600, true, f);
        assertEq(vault.getOrder(a).drift, DRIFT);
        assertEq(vault.getOrder(b).drift, 1000);
        assertEq(vault.getOrder(a).trailBuffer, 100);
        assertEq(vault.getOrder(b).trailBuffer, 200);
        _pushUp(f + 1_000);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _readyWindow();
        int24 l = vault.getOrder(a).lower;
        vm.prank(keeper);
        vm.expectRevert(PactolusRangeOrders.NotTrailable.selector); // a keeps its 488/day
        vault.trail(a, l + 540);
        vm.prank(keeper);
        vault.trail(b, l + 540);
    }

    function test_observationWindow() public {
        (int24 low0, int24 high0, uint64 s0) = _obs();
        assertEq(s0, uint64(block.timestamp));
        int24 t = _tick();
        assertEq(low0, t);
        assertEq(high0, t);
        // inside a live window: observations widen it, never restart it
        _pushUp(t + 300);
        vault.poke();
        _pushDown(t - 300);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vault.poke();
        (int24 low, int24 high, uint64 s) = _obs();
        assertEq(s, s0);
        assertLe(low, t - 300);
        assertGe(high, t + 300);
        // stale window: the next observation starts a new one
        vm.warp(vm.getBlockTimestamp() + 6 hours);
        vault.poke();
        (low, high, s) = _obs();
        assertEq(s, uint64(vm.getBlockTimestamp()));
        assertEq(low, _tick());
        assertEq(high, _tick());

        // guard config bounds
        vm.startPrank(owner);
        vm.expectRevert(PactolusRangeOrders.BadConfig.selector);
        vault.setTrailGuard(9, 10 minutes, 6 hours);
        vm.expectRevert(PactolusRangeOrders.BadConfig.selector);
        vault.setTrailGuard(2001, 10 minutes, 6 hours);
        vm.expectRevert(PactolusRangeOrders.BadConfig.selector);
        vault.setTrailGuard(100, 59, 6 hours);
        vm.expectRevert(PactolusRangeOrders.BadConfig.selector);
        vault.setTrailGuard(100, 10 minutes, 10 minutes);
        vm.expectRevert(PactolusRangeOrders.BadConfig.selector);
        vault.setTrailGuard(100, 10 minutes, 7 days + 1);
        vault.setTrailGuard(150, 5 minutes, 1 days);
        vm.stopPrank();
        assertEq(vault.trailBufferTicks(), 150);
        assertEq(vault.minObsAge(), 5 minutes);
        assertEq(vault.maxObsAge(), 1 days);
    }

    /// Regression for review finding D-1 (PoC DipKeeperPumpTrail): a keeper pumps the spot price, trails a dip
    /// order above the real market and dumps HYPE into it. Now: capTick 0 is rejected, the cap can't be above the
    /// price at placement, a same-block trail needs an aged observation window, and even a keeper that seeds the
    /// window with a pushed price can't move the band past the price at placement: alice buys at or below the
    /// start price and the keeper loses money.
    function test_regression_keeperPumpTrailDump() public {
        LimitTrader kt = new LimitTrader(PM, key);
        vm.deal(address(kt), 10_000_000 ether);
        deal(USDC, address(kt), 1e15);
        uint256 order = 100_000e6;
        deal(USDC, alice, order);

        (uint160 sp0, int24 t0) = vault.sqrtPrice();
        int24 u = _floor(t0) - 60;
        int24 l = u - W;
        // 1. the PoC's capTick = 0 ("no limit" for a negative-tick dip) is refused
        vm.prank(alice);
        vm.expectRevert(PactolusRangeOrders.BadRange.selector);
        vault.place(false, l, u, order, true, 0);
        // the loosest cap allowed is the price at placement
        vm.prank(alice);
        uint256 id = vault.place(false, l, u, order, true, _floor(t0));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 snap = vm.snapshotState();

        // honest baseline: the market dips through the band where alice placed it
        kt.swapTo(true, 1e30, TickMath.getSqrtPriceAtTick(l) - 1);
        vault.settle(id);
        uint256 hypeHonest = vault.getOrder(id).owed0;
        vm.revertToState(snap);

        // 2. the PoC verbatim (one block: pump, trail +480, dump) now reverts
        int24 nl = l + 480;
        kt.swapTo(false, 1e30, TickMath.getSqrtPriceAtTick(nl + W));
        vm.prank(keeper);
        vm.expectRevert(PactolusRangeOrders.ObsNotReady.selector); // stale window: no aged reference price
        vault.trail(id, nl);
        vm.revertToState(snap);

        // 3. strongest variant: the keeper seeds a fresh window with a pushed price (pump, poke, dump back in one
        //    block), waits minObsAge with no honest poke, then pumps again and trails as far as it can
        uint256 h0 = address(kt).balance;
        uint256 u0 = IERC20d(USDC).balanceOf(address(kt));
        kt.swapTo(false, 1e30, TickMath.getSqrtPriceAtTick(nl + W));
        vault.poke();
        kt.swapTo(true, 1e30, sp0);
        vm.warp(vm.getBlockTimestamp() + vault.minObsAge());
        kt.swapTo(false, 1e30, TickMath.getSqrtPriceAtTick(nl + W));
        vm.startPrank(keeper);
        vm.expectRevert(PactolusRangeOrders.NotTrailable.selector); // above capTick
        vault.trail(id, nl);
        vault.trail(id, _floor(t0) - W); // best the keeper can do: band top at the price at placement
        vm.stopPrank();
        kt.swapTo(true, 1e30, TickMath.getSqrtPriceAtTick(vault.getOrder(id).lower) - 1);
        vault.settle(id);
        uint256 hypeAttack = vault.getOrder(id).owed0;
        uint256 keeperBefore = _value(sp0, h0, u0);
        uint256 keeperAfter = _value(sp0, address(kt).balance, IERC20d(USDC).balanceOf(address(kt)));
        uint256 hypeAtMarket = FullMath.mulDiv(FullMath.mulDiv(order, 1 << 96, sp0), 1 << 96, sp0);
        console2.log("HYPE alice gets, honest dip  :", hypeHonest);
        console2.log("HYPE 100k USDC buys at start :", hypeAtMarket);
        console2.log("HYPE alice gets, attacked    :", hypeAttack);
        console2.log("keeper PnL in USDC (6dp, at start price)", int256(keeperAfter) - int256(keeperBefore));
        assertLe(vault.getOrder(id).upper, t0, "band never above the price at placement");
        assertGe(hypeAttack, hypeAtMarket, "alice buys at or below the start price");
        assertLt(keeperAfter, keeperBefore, "keeper loses money");
        // and with one honest poke during the window, the pumped spot gives the keeper nothing
        vm.revertToState(snap);
        vault.poke(); // honest, at the real price (new window)
        vm.warp(vm.getBlockTimestamp() + vault.minObsAge());
        kt.swapTo(false, 1e30, TickMath.getSqrtPriceAtTick(nl + W));
        vm.prank(keeper);
        vm.expectRevert(PactolusRangeOrders.NotTrailable.selector); // within trailBuffer of the window low
        vault.trail(id, l + 60);
    }

    /// D-1 RESIDUAL (documented, not fixed) with a loose cap (price at placement + ~2000 ticks): a malicious
    /// keeper that is the ONLY observer seeds a window with a pushed price (pump, poke, dump back), waits
    /// minObsAge, pumps again, trails a full day of drift above the market and dumps into the band. Without an
    /// oracle this can't be prevented; it is bounded by the per-order drift (one day max per trail) and defeated
    /// by any honest observation in the window (see test_regression_keeperPumpTrailDump). Measured on a 100k
    /// order: keeper about +600 USDC, alice about 1% under spot. Profit grows with order size, the pump cost does not.
    function test_residual_looseCapSoleObserver() public {
        LimitTrader kt = new LimitTrader(PM, key);
        vm.deal(address(kt), 10_000_000 ether);
        deal(USDC, address(kt), 1e15);
        uint256 order = 100_000e6;
        deal(USDC, alice, order);
        (uint160 sp0, int24 t0) = vault.sqrtPrice();
        int24 u = _floor(t0) - 60;
        int24 l = u - W;
        vm.prank(alice);
        uint256 id = vault.place(false, l, u, order, true, _floor(t0) + 1_980);
        vm.warp(vm.getBlockTimestamp() + 1 days);

        uint256 h0 = address(kt).balance;
        uint256 u0 = IERC20d(USDC).balanceOf(address(kt));
        int24 nl = l + 480;
        uint160 pump = TickMath.getSqrtPriceAtTick(nl + W + 100); // clears the buffer
        kt.swapTo(false, 1e30, pump);
        vault.poke();
        kt.swapTo(true, 1e30, sp0);
        vm.warp(vm.getBlockTimestamp() + vault.minObsAge());
        kt.swapTo(false, 1e30, pump);
        vm.prank(keeper);
        vault.trail(id, nl);
        kt.swapTo(true, 1e30, TickMath.getSqrtPriceAtTick(nl) - 1);
        vault.settle(id);
        uint256 hypeAttack = vault.getOrder(id).owed0;
        uint256 hypeAtMarket = FullMath.mulDiv(FullMath.mulDiv(order, 1 << 96, sp0), 1 << 96, sp0);
        int256 pnl = int256(_value(sp0, address(kt).balance, IERC20d(USDC).balanceOf(address(kt))))
            - int256(_value(sp0, h0, u0));
        console2.log("HYPE 100k USDC buys at start :", hypeAtMarket);
        console2.log("HYPE alice gets, attacked    :", hypeAttack);
        console2.log("keeper PnL in USDC (6dp, at start price)", pnl);
        console2.log("alice shortfall vs spot (bps)", (hypeAtMarket - hypeAttack) * 10_000 / hypeAtMarket);
        // bounded: one trail of at most a day's drift, so the band is at most ~5% above the real price
        assertEq(vault.getOrder(id).upper - u, 480);
        assertGt(hypeAttack, hypeAtMarket * 97 / 100, "bounded by one day of drift");
        assertLt(pnl, int256(order / 100), "keeper takes under 1% of the order");
    }

    function _value(uint160 sp, uint256 h, uint256 usd) internal pure returns (uint256) {
        return usd + FullMath.mulDiv(FullMath.mulDiv(h, sp, 1 << 96), sp, 1 << 96);
    }

    function test_accessControlAndPause() public {
        (uint256 id,,) = _dip(alice, 1_000e6, 0, false, 0);
        vm.prank(bob);
        vm.expectRevert(PactolusRangeOrders.NotOrderOwner.selector);
        vault.cancel(id, bob, 0, 0);
        vm.prank(bob);
        vm.expectRevert(PactolusRangeOrders.NotOrderOwner.selector);
        vault.claim(id, bob);

        // keeper can pause, not unpause; others neither
        vm.prank(bob);
        vm.expectRevert(PactolusRangeOrders.NotOwner.selector);
        vault.setPaused(true);
        vm.prank(keeper);
        vault.setPaused(true);
        vm.prank(keeper);
        vm.expectRevert(PactolusRangeOrders.NotOwner.selector);
        vault.setPaused(false);
        int24 u = _floor(_tick());
        vm.prank(bob);
        vm.expectRevert(PactolusRangeOrders.IsPaused.selector);
        vault.place(false, u - W, u, 1_000e6, false, 0);
        // cancel still works while paused
        vm.prank(alice);
        vault.cancel(id, alice, 0, 0);
        vm.prank(owner);
        vault.setPaused(false);

        // admin setters
        vm.startPrank(bob);
        vm.expectRevert(PactolusRangeOrders.NotOwner.selector);
        vault.setKeeper(bob);
        vm.expectRevert(PactolusRangeOrders.NotOwner.selector);
        vault.setPerfFeeBps(0);
        vm.expectRevert(PactolusRangeOrders.NotOwner.selector);
        vault.setMaxDriftTicksPerDay(1);
        vm.expectRevert(PactolusRangeOrders.NotOwner.selector);
        vault.setFeeRecipient(bob);
        vm.expectRevert(PactolusRangeOrders.NotOwner.selector);
        vault.transferOwnership(bob);
        vm.expectRevert(PactolusRangeOrders.NotOwner.selector);
        vault.setTrailGuard(100, 10 minutes, 6 hours);
        vm.stopPrank();
        vm.prank(owner);
        vm.expectRevert(PactolusRangeOrders.BadConfig.selector);
        vault.setMaxDriftTicksPerDay(1001);
        vm.expectEmit(true, true, false, false, address(vault));
        emit PactolusRangeOrders.OwnershipTransferStarted(owner, bob);
        vm.prank(owner);
        vault.transferOwnership(bob);
        vm.expectEmit(true, true, false, false, address(vault));
        emit PactolusRangeOrders.OwnershipTransferred(owner, bob);
        vm.prank(bob);
        vault.acceptOwnership();
        assertEq(vault.owner(), bob);

        // pool callback and stray HYPE
        vm.expectRevert(PactolusRangeOrders.BadCallback.selector);
        vault.unlockCallback("");
        vm.prank(address(PM));
        vm.expectRevert(PactolusRangeOrders.BadCallback.selector);
        vault.unlockCallback("");
        vm.prank(alice);
        (bool ok,) = address(vault).call{value: 1 ether}("");
        assertFalse(ok);
    }

    /// launch caps: total input of open orders per token; settling or cancelling frees room; owner-only setter
    function test_launchCaps() public {
        PactolusRangeOrders v = new PactolusRangeOrders(PM, SV, key, owner, keeper, treasury, 1000, DRIFT, 0.01 ether, 1e6);
        assertEq(v.maxOpen0(), 75 ether);
        assertEq(v.maxOpen1(), 5_000e6);
        int24 f = _floor(_tick());
        vm.startPrank(alice);
        IERC20d(USDC).approve(address(v), type(uint256).max);
        uint256 a = v.place(false, f - W, f, 3_000e6, false, 0);
        v.place(false, f - 2 * W, f - W, 2_000e6, false, 0);
        assertEq(v.open1(), 5_000e6);
        vm.expectRevert(PactolusRangeOrders.CapReached.selector);
        v.place(false, f - W, f, 1e6, false, 0);
        v.cancel(a, alice, 0, 0);                       // frees 3,000
        assertEq(v.open1(), 2_000e6);
        v.place(false, f - W, f, 3_000e6, false, 0);
        vm.expectRevert(PactolusRangeOrders.CapReached.selector);
        v.place{value: 76 ether}(true, f + TS, f + TS + W, 76 ether, false, 0);
        uint256 t = v.place{value: 75 ether}(true, f + TS, f + TS + W, 75 ether, false, 0);
        assertEq(v.open0(), 75 ether);
        vm.stopPrank();
        // the take-profit fills: settling frees its room
        for (uint256 i; i < 40 && !v.isFilled(t); i++) trader.swap(false, 200_000e6);
        assertTrue(v.isFilled(t), "take-profit filled");
        v.settle(t);
        assertEq(v.open0(), 0);
        vm.prank(bob);
        vm.expectRevert(PactolusRangeOrders.NotOwner.selector);
        v.setMaxOpen(0, 0);
        vm.prank(owner);
        v.setMaxOpen(0, 0);                             // closing new orders never blocks cancel
        vm.prank(alice);
        vm.expectRevert(PactolusRangeOrders.CapReached.selector);
        v.place(false, f - W, f, 1e6, false, 0);
    }

    function test_placeValidation() public {
        int24 f = _floor(_tick());
        vm.startPrank(alice);
        vm.expectRevert(PactolusRangeOrders.BadRange.selector); // dip band straddling the price
        vault.place(false, f - W, f + TS, 1_000e6, false, 0);
        vm.expectRevert(PactolusRangeOrders.BadRange.selector); // take-profit band below the price
        vault.place{value: 1 ether}(true, f - W, f, 1 ether, false, 0);
        vm.expectRevert(PactolusRangeOrders.BadRange.selector); // unaligned
        vault.place(false, f - W - 1, f, 1_000e6, false, 0);
        vm.expectRevert(PactolusRangeOrders.BadValue.selector); // value mismatch
        vault.place{value: 1 ether}(true, f + TS, f + TS + W, 2 ether, false, 0);
        vm.expectRevert(PactolusRangeOrders.BadValue.selector); // HYPE sent with a USDC order
        vault.place{value: 1}(false, f - W, f, 1_000e6, false, 0);
        vm.expectRevert(PactolusRangeOrders.TooSmall.selector);
        vault.place(false, f - W, f, 1e6 - 1, false, 0);
        vm.expectRevert(PactolusRangeOrders.TooSmall.selector);
        vault.place{value: 0.01 ether - 1}(true, f + TS, f + TS + W, 0.01 ether - 1, false, 0);
        vm.stopPrank();
        vm.prank(bob);
        vm.expectRevert(PactolusRangeOrders.NotOwner.selector);
        vault.setMinAmounts(0, 0);
        // hooked pool refused
        PoolKey memory k = key;
        k.hooks = address(0x1234);
        vm.expectRevert(PactolusRangeOrders.BadConfig.selector);
        new PactolusRangeOrders(PM, SV, k, owner, keeper, treasury, 1000, DRIFT, 0.01 ether, 1e6);
    }

    function test_reentrancyOnNativeHype() public {
        Reenterer r = new Reenterer(vault);
        vm.deal(address(r), 10 ether);
        int24 l = _floor(_tick()) + TS * 3;
        uint256 id = r.placeTP{value: 5 ether}(l, l + W);
        r.setTarget(id);

        // a receiver that reverts makes its own cancel revert; the order stays open and intact
        r.setRevert(true);
        vm.expectRevert(PactolusRangeOrders.TransferFailed.selector);
        r.cancel(id, address(r));
        assertEq(uint8(vault.getOrder(id).status), uint8(PactolusRangeOrders.Status.Open));

        // re-entering cancel/claim from the HYPE transfer is blocked; paid exactly once
        r.setRevert(false);
        uint256 vb = address(vault).balance;
        uint256 dust = vault.getOrder(id).owed0; // rounding margin kept idle at placement
        uint256 b0 = address(r).balance;
        (uint256 a0,) = r.cancel(id, address(r));
        assertTrue(r.reentryBlocked(), "re-entry hit the lock");
        assertEq(r.receivedCount(), 1);
        assertApproxEqAbs(a0, 5 ether, 2);
        assertEq(address(r).balance - b0, a0);
        assertEq(vb - address(vault).balance, dust, "only the order's own idle dust left the vault's balance");
        assertEq(uint8(vault.getOrder(id).status), uint8(PactolusRangeOrders.Status.Closed));

        // a filled dip owned by the contract: claim pays HYPE once, re-entry blocked
        deal(USDC, address(r), 1_000e6);
        vm.prank(address(r));
        IERC20d(USDC).approve(address(vault), type(uint256).max);
        int24 u = _floor(_tick());
        vm.prank(address(r));
        uint256 d = vault.place(false, u - W, u, 1_000e6, false, 0);
        r.setTarget(d);
        _pushDown(u - W);
        vault.settle(d);
        uint256 before = address(r).balance;
        (uint256 c0,) = r.claim(d);
        assertGt(c0, 0);
        assertEq(address(r).balance - before, c0);
        assertEq(r.receivedCount(), 2);
        PactolusRangeOrders.Order memory o = vault.getOrder(d);
        assertEq(o.owed0 + o.owed1, 0);
    }
}
