// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {PactolusVaultV8, PactolusVaultV8Module} from "../reference/PactolusVaultV8.sol";
import {PactolusFactoryV8} from "../reference/PactolusFactoryV8.sol";
import {PactolusMathV7} from "../reference/PactolusMathV7.sol";
import {PactolusExitsV9} from "../src/PactolusExitsV9.sol";
import {PoolKey, IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";
import {IPoolManagerInit} from "./PactolusVaultFork.t.sol";
import {Att} from "./PactolusVaultV3Fork.t.sol";
import {Ex} from "./PactolusV8Fork.t.sol";
import {PlainToken} from "./v9/V9Handler.sol";

interface IERC20e {
    function approve(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}

/// a V8 factory that also reports a changed hook, like the Nest factories
contract NestLikeFactory {
    address public immutable real;
    bool public changed;
    constructor(address f) { real = f; }
    function set(bool c) external { changed = c; }
    function creatorOf(address v) external view returns (address) { return PactolusFactoryV8(real).creatorOf(v); }
    function keeper() external view returns (address) { return PactolusFactoryV8(real).keeper(); }
    function hookChanged(address) external view returns (bool) { return changed; }
}

/// PactolusExitsV9 on V8 vaults: a fresh USDC/KNTQ 0.25% pool (hookless) and the live HYPE/EQTR pool with Montra's hook.
abstract contract ExitsV9Base is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    address constant EQTR = 0xBf9bbdcCA34FF3EdF640ced2d78Cc1B02b2382a9;
    address constant MONTRA_HOOK = 0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC;
    bytes32 constant HOOKED_ID = 0xc22f862224bc03d2f8c98ab0521571526b9ea5fc2203641faf2301ba9fadfd59;

    PactolusFactoryV8 factory;
    NestLikeFactory nest;
    PactolusVaultV8 vault;
    PactolusExitsV9 exits;
    PoolKey key;
    Att trader;
    address owner = makeAddr("owner");
    address keeper = makeAddr("keeper");
    address confirmer = makeAddr("confirmer");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    uint256 clock;

    function setUp() public virtual {
        vm.createSelectFork(vm.rpcUrl("elysium"), 29_291_515); // pinned: pools move
        clock = vm.getBlockTimestamp();
        address[] memory hooks = new address[](1);
        hooks[0] = MONTRA_HOOK;
        factory = new PactolusFactoryV8(
            PM, SV, address(new PactolusVaultV8(address(new PactolusVaultV8Module()))), address(new PactolusMathV7()), owner, keeper,
            makeAddr("treasury"), 1000, 2500, type(uint256).max, 1 days, hooks
        );
        nest = new NestLikeFactory(address(factory));
        address[] memory f = new address[](1);
        f[0] = address(nest);
        (address[] memory c, uint256[] memory m) = (new address[](2), new uint256[](2));
        (c[0], m[0], c[1], m[1]) = (USDC, 5e6, address(0), 0.08 ether);
        exits = new PactolusExitsV9(PM, SV, f, c, m, confirmer);

        key = PoolKey(USDC, KNTQ, 2500, 50, address(0));
        (uint160 mkt,,,) = SV.getSlot0(HOOKED_ID);
        IPoolManagerInit(address(PM)).initialize(key, mkt);
        vault = PactolusVaultV8(payable(factory.createVault(key, 1200)));
        _outside(address(vault), true);
        trader = new Att(PM, SV, key);
        deal(USDC, address(trader), 10_000_000e6);
        deal(KNTQ, address(trader), 1_000_000_000e18);
        address[2] memory us = [alice, bob];
        for (uint256 i; i < 2; i++) {
            deal(USDC, us[i], 100_000e6);
            deal(KNTQ, us[i], 1_000_000e18);
            vm.startPrank(us[i]);
            IERC20e(USDC).approve(address(vault), type(uint256).max);
            IERC20e(KNTQ).approve(address(vault), type(uint256).max);
            vault.approve(address(exits), type(uint256).max);
            vm.stopPrank();
        }
        vm.prank(alice);
        vault.deposit(5_000e6, 30_000e18, 0, alice);
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        vm.prank(bob);
        vault.deposit(t0, t1, 0, bob);
        (, int24 t) = vault.sqrtPrice(); // a deep pool around the vault
        t = t / 50 * 50;
        trader.liq(t - 6000, t + 6000, int256(uint256(vault.positionLiquidity()) * 20));
    }

    /// the confirmer says whether it has a price for this vault from outside the pool
    function _outside(address v, bool on) internal {
        address[] memory list = new address[](1);
        list[0] = v;
        vm.prank(confirmer);
        exits.setOutsidePrice(list, on);
    }

    function _fwd(uint256 s) internal { clock += s; vm.warp(clock); }

    /// sqrt price for a sqrt-price move of `bps` from the pool price now
    function _line(int256 bps) internal view returns (uint160) {
        (uint160 p,) = vault.sqrtPrice();
        return uint160(uint256(int256(uint256(p)) * (10_000 + bps) / 10_000));
    }

    /// one keeper round: the reference takes one bounded step, the mark follows
    function _round() internal {
        _fwd(121);
        (uint160 pool,) = vault.sqrtPrice();
        uint256 ref = vault.refSqrtPriceX96();
        uint256 lo = ref * 9_976 / 10_000;
        uint256 hi = ref * 10_024 / 10_000;
        vm.prank(keeper);
        vault.postReferencePrice(pool < lo ? uint160(lo) : pool > hi ? uint160(hi) : pool);
        if (exits.openOrders(address(vault)) > 0) exits.follow(address(vault));
    }

    function _rounds(uint256 n) internal { for (uint256 i; i < n; i++) _round(); }

    function _place(address who, uint256 s, int256 lo, int256 hi, bool to1, uint112 minLo, uint112 minHi, uint32 delay) internal returns (uint256 id) {
        (uint160 l, uint160 u) = (lo == 0 ? 0 : _line(lo), hi == 0 ? 0 : _line(hi));
        vm.prank(who);
        id = exits.place(address(vault), s, l, u, to1, 200, minLo, minHi, delay);
    }

    function _arm(uint256 id) internal { vm.prank(keeper); exits.arm(id); }

    function _armNo(uint256 id) internal view returns (uint32 n) { (,,,,,,,,,,, n,,) = exits.orders(id); }

    /// the confirmer's own market is the pool here; its range is 3% each way in sqrt price
    function _sayYes(uint256 id, uint32 armNo) internal { _sayYesFor(id, armNo, _line(-300), _line(300)); }

    function _sayYesFor(uint256 id, uint32 armNo, uint160 lowest, uint160 highest) internal {
        (uint256[] memory ids, uint32[] memory arms) = (new uint256[](1), new uint32[](1));
        (uint160[] memory lo, uint160[] memory hi) = (new uint160[](1), new uint160[](1));
        (ids[0], arms[0], lo[0], hi[0]) = (id, armNo, lowest, highest);
        vm.prank(confirmer);
        exits.confirm(ids, arms, lo, hi);
    }

    function _confirm(uint256 id) internal { _sayYes(id, _armNo(id)); }

    function _fire(uint256 id) internal returns (uint256 a, uint256 b) { _confirm(id); vm.prank(keeper); return exits.fire(id); }

    /// bob's order below the price, the price falls past it, everything follows, armed, delay over
    function _readyStop(uint112 minOut) internal returns (uint256 id) {
        id = _place(bob, vault.balanceOf(bob), -100, 0, false, minOut, 0, 5 minutes);
        trader.swapTo(_line(-150));
        _rounds(30);
        _arm(id);
        _fwd(181);
        _round();
        _confirm(id);
    }

    function _emptyHanded() internal view {
        assertEq(IERC20e(USDC).balanceOf(address(exits)), 0);
        assertEq(IERC20e(KNTQ).balanceOf(address(exits)), 0);
        assertEq(address(exits).balance, 0);
    }
}

contract PactolusExitsV9ForkTest is ExitsV9Base {
    // ================================================================== orders
    function test_stopLossExitsToOneToken() public {
        uint256 id = _place(bob, vault.balanceOf(bob), -100, 0, false, 0, 0, 5 minutes);
        assertEq(vault.balanceOf(bob), 0);
        trader.swapTo(_line(-150));
        assertEq(exits.triggered(id), 0, "one push decides nothing");
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.NotTriggered.selector);
        exits.arm(id);
        _rounds(30);
        assertEq(exits.triggered(id), 1);
        _arm(id);
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.TooSoon.selector);
        exits.fire(id);
        _fwd(181);
        _round();
        (uint256 u0, uint256 k0) = (IERC20e(USDC).balanceOf(bob), IERC20e(KNTQ).balanceOf(bob));
        (uint256 o0, uint256 o1) = _fire(id);
        assertEq(IERC20e(USDC).balanceOf(bob) - u0, o0);
        assertEq(IERC20e(KNTQ).balanceOf(bob) - k0, o1);
        assertGt(o0, 9_000e6 / 2);
        assertLt(o1, 1e18, "everything in USDC");
        _emptyHanded();
        assertEq(exits.openOrders(address(vault)), 0);
    }

    function test_takeProfitDisarmCancel() public {
        uint256 s = vault.balanceOf(bob) / 2;
        uint256 id = _place(bob, s, 0, 100, true, 0, 0, 5 minutes);
        (uint160 p0,) = vault.sqrtPrice();
        trader.swapTo(_line(150));
        _rounds(30);
        assertEq(exits.triggered(id), 2);
        _arm(id);
        trader.swapTo(p0);
        _rounds(8);
        vm.prank(keeper);
        exits.disarm(id);
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.NotArmed.selector);
        exits.fire(id);
        vm.prank(alice);
        vm.expectRevert(PactolusExitsV9.NotOwner.selector);
        exits.cancel(id);
        uint256 b = vault.balanceOf(bob);
        vm.startPrank(bob);
        exits.cancel(id);
        assertEq(vault.balanceOf(bob), b + s);
        vm.expectRevert(PactolusExitsV9.BadOrder.selector);
        exits.cancel(id);
        vm.stopPrank();
    }

    function test_onlyKeeperActs() public {
        uint256 id = _place(bob, vault.balanceOf(bob), -100, 0, false, 0, 0, 5 minutes);
        trader.swapTo(_line(-150));
        _rounds(30);
        vm.expectRevert(PactolusExitsV9.NotKeeper.selector);
        exits.arm(id);
        _arm(id);
        vm.expectRevert(PactolusExitsV9.NotKeeper.selector);
        exits.disarm(id);
        _fwd(181);
        _round();
        vm.expectRevert(PactolusExitsV9.NotKeeper.selector);
        exits.fire(id);
        _fire(id);
    }

    function test_armExpiresAndCanBeRepeated() public {
        uint256 id = _readyStop(0);
        _fwd(1 hours);
        assertEq(exits.triggered(id), 0, "a stale reference never triggers");
        _round();
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.NotArmed.selector);
        exits.fire(id);
        _arm(id);
        _fwd(181);
        _round();
        _fire(id);
    }

    function test_firePoolChecks() public {
        uint256 id = _readyStop(0);
        // exit into token0: token1 is sold, so the pool may not be above the reference
        trader.swapTo(uint160(uint256(vault.refSqrtPriceX96()) * 10_060 / 10_000));
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.PriceDeviation.selector);
        exits.fire(id);
        trader.swapTo(uint160(uint256(vault.refSqrtPriceX96()) * 9_800 / 10_000));
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.PriceDeviation.selector);
        exits.fire(id);
        // half a percent behind the reference, as in a market that keeps moving: fine
        trader.swapTo(uint160(uint256(vault.refSqrtPriceX96()) * 10_025 / 10_000));
        _fire(id);
    }

    // ================================================================== the second key
    function test_fireNeedsAConfirmationOfThisArm() public {
        uint256 id = _place(bob, vault.balanceOf(bob), -100, 0, false, 0, 0, 5 minutes);
        _confirm(id); // not armed: nothing happens
        trader.swapTo(_line(-150));
        _rounds(30);
        _arm(id);
        _fwd(181);
        _round();
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.NotConfirmed.selector);
        exits.fire(id);
        _sayYes(id, _armNo(id) + 1);
        _sayYes(id, _armNo(id) - 1);
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.NotConfirmed.selector);
        exits.fire(id);
        _confirm(id);
        _fwd(uint256(exits.CONFIRM_TTL()) + 1);
        _round();
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.NotConfirmed.selector);
        exits.fire(id);
        _confirm(id); // may be repeated
        vm.prank(keeper);
        exits.fire(id);
        _confirm(id); // over: nothing happens
    }

    /// blocks come faster than seconds: arms are told apart by their number, not by their time
    function test_confirmationEndsWithTheArm() public {
        uint256 id = _readyStop(0); // armed and confirmed
        uint32 old = _armNo(id);
        (uint160 lo, uint160 hi) = (_line(100), 0);
        uint256 snap = vm.snapshotState();

        // the owner changes the order
        trader.swapTo(uint160(uint256(lo) * 10_100 / 10_000));
        _rounds(12);
        lo = _line(-50);
        vm.prank(bob);
        exits.update(id, lo, hi, false, 200, 0, 0, 5 minutes);
        _checkVoid(id);
        trader.swapTo(uint160(uint256(lo) * 9_990 / 10_000));
        _rounds(8);
        _arm(id);
        _checkVoid(id);
        _sayYes(id, old);
        _checkVoid(id);
        vm.revertToState(snap);

        // the arm runs out; the next one starts without a confirmation, also when the old one comes late
        (clock) = vm.getBlockTimestamp();
        _fwd(1201);
        _round();
        _sayYes(id, old);
        _arm(id);
        _checkVoid(id);
        _sayYes(id, old);
        _checkVoid(id);
        assertEq(_armNo(id), old + 1);
        vm.revertToState(snap);

        // cancelled: over for good
        clock = vm.getBlockTimestamp();
        vm.prank(bob);
        exits.cancel(id);
        _checkVoid(id);
        _sayYes(id, old);
        _checkVoid(id);
    }

    function test_twoArmsInOneSecondNeedTwoConfirmations() public {
        uint256 id = _place(bob, vault.balanceOf(bob), -100, 0, false, 0, 0, 5 minutes);
        uint160 line = _line(-100);
        trader.swapTo(_line(-150));
        _rounds(30);
        _arm(id);
        uint32 first = _armNo(id);
        _confirm(id);
        vm.prank(owner);
        PactolusVaultV8Module(payable(address(vault))).setPaused(true);
        vm.prank(keeper);
        exits.disarm(id);
        vm.prank(owner);
        PactolusVaultV8Module(payable(address(vault))).setPaused(false);
        _arm(id); // same timestamp
        assertEq(_armNo(id), first + 1);
        _sayYes(id, first);
        _checkVoid(id);
        line;
    }

    function _checkVoid(uint256 id) internal view {
        (,,,,,,,,,,,,, uint64 c) = exits.orders(id);
        (uint160 lo, uint160 hi) = exits.confirmedRange(id);
        assertEq(uint256(c) + lo + hi, 0);
    }

    /// a yes holds only while the reference is inside the range that came with it, both ends included
    function test_confirmationHoldsForItsRangeOnly() public {
        uint256 id = _readyStop(0);
        uint32 n = _armNo(id);
        uint160 ref = vault.refSqrtPriceX96();
        uint160[2][2] memory off = [[ref + 1, ref * 2], [ref / 2, ref - 1]];
        for (uint256 i; i < 2; i++) {
            _sayYesFor(id, n, off[i][0], off[i][1]);
            vm.prank(keeper);
            vm.expectRevert(PactolusExitsV9.OutsideConfirmed.selector);
            exits.fire(id);
        }
        // the reference moves out of the range after the yes
        _sayYesFor(id, n, ref, ref);
        uint256 snap = vm.snapshotState();
        trader.swapTo(_line(20));
        _round();
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.OutsideConfirmed.selector);
        exits.fire(id);
        vm.revertToState(snap);
        vm.prank(keeper);
        exits.fire(id);
        _checkVoid(id); // over: the range is gone too
    }

    /// a yes to one line is no yes to the other
    function test_confirmationIsForOneLine() public {
        uint256 id = _place(bob, vault.balanceOf(bob), -60, 60, false, 0, 0, 1 hours);
        (uint160 down, uint160 up) = (_line(-70), _line(70));
        trader.swapTo(down);
        _rounds(8);
        _arm(id);
        trader.swapTo(up);
        _rounds(27);
        _confirm(id);
        assertEq(exits.triggered(id), 2);
        _rounds(3);
        _confirm(id);
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.NotTriggered.selector);
        exits.fire(id);
        _arm(id); // the other line: a new arm, with its own delay and confirmation
        _checkVoid(id);
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.TooSoon.selector);
        exits.fire(id);
    }

    function test_confirmerCanOnlyConfirm() public {
        uint256 id = _readyStop(0);
        (uint256[] memory ids, uint32[] memory arms) = (new uint256[](3), new uint32[](3));
        (ids[0], ids[1], ids[2]) = (type(uint256).max, id, 99);
        (arms[0], arms[1], arms[2]) = (1, _armNo(id), 0);
        uint160[] memory p = new uint160[](3);
        (p[0], p[1], p[2]) = (1, 1, 1);
        vm.expectRevert(PactolusExitsV9.NotConfirmer.selector);
        exits.confirm(ids, arms, p, p);
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.NotConfirmer.selector);
        exits.confirm(ids, arms, p, p);
        vm.startPrank(confirmer);
        exits.confirm(ids, arms, p, p); // unknown orders are skipped
        vm.expectRevert(PactolusExitsV9.BadConfig.selector);
        exits.confirm(ids, new uint32[](2), p, p);
        vm.expectRevert(PactolusExitsV9.BadConfig.selector);
        exits.confirm(ids, arms, new uint160[](2), p);
        vm.expectRevert(PactolusExitsV9.BadConfig.selector);
        exits.confirm(ids, arms, p, new uint160[](2));
        vm.expectRevert(PactolusExitsV9.BadConfig.selector); // no lowest price
        exits.confirm(ids, arms, new uint160[](3), p);
        vm.expectRevert(PactolusExitsV9.BadConfig.selector); // the wrong way round
        exits.confirm(ids, arms, p, new uint160[](3));
        vm.expectRevert(PactolusExitsV9.NotKeeper.selector);
        exits.arm(id);
        vm.expectRevert(PactolusExitsV9.NotKeeper.selector);
        exits.disarm(id);
        vm.expectRevert(PactolusExitsV9.NotKeeper.selector);
        exits.fire(id);
        vm.expectRevert(PactolusExitsV9.NotOwner.selector);
        exits.cancel(id);
        vm.expectRevert(PactolusExitsV9.NotOwner.selector);
        exits.update(id, 1, 0, true, 100, 0, 0, 5 minutes);
        vm.stopPrank();
    }

    /// a vault whose owner makes the confirmer its keeper gets no exits; shares still come back
    function test_oneKeyNeverHoldsBothRoles() public {
        uint256 s = vault.balanceOf(bob);
        uint256 id = _readyStop(0);
        vm.startPrank(owner);
        PactolusVaultV8Module(payable(address(vault))).proposeKeeper(confirmer);
        _fwd(1 days);
        PactolusVaultV8Module(payable(address(vault))).applyKeeper();
        vm.stopPrank();
        vm.prank(confirmer);
        vm.expectRevert(PactolusExitsV9.NotKeeper.selector);
        exits.fire(id);
        vm.prank(bob);
        exits.cancel(id);
        assertEq(vault.balanceOf(bob), s);
    }

    /// orders only where the confirmer has a price of its own; what is parked already can always be taken back
    function test_ordersNeedAnOutsidePrice() public {
        address[] memory list = new address[](1);
        list[0] = address(vault);
        address[3] memory no = [owner, keeper, bob];
        for (uint256 i; i < 3; i++) {
            vm.prank(no[i]);
            vm.expectRevert(PactolusExitsV9.NotConfirmer.selector);
            exits.setOutsidePrice(list, true);
        }
        uint256 s = vault.balanceOf(bob);
        uint256 id = _place(bob, s / 2, -100, 0, false, 0, 0, 5 minutes);
        _outside(address(vault), false);
        (uint160 lo, uint160 hi) = (_line(-100), _line(100));
        vm.startPrank(bob);
        vm.expectRevert(PactolusExitsV9.NoOutsidePrice.selector);
        exits.place(address(vault), s / 4, lo, hi, true, 100, 0, 0, 5 minutes);
        vm.expectRevert(PactolusExitsV9.NoOutsidePrice.selector);
        exits.update(id, lo, hi, true, 100, 0, 0, 5 minutes);
        exits.cancel(id);
        vm.stopPrank();
        assertEq(vault.balanceOf(bob), s);
        _outside(address(vault), true);
        _place(bob, s / 2, -100, 0, false, 0, 0, 5 minutes);
    }

    /// with the confirmer gone nothing is sold, and cancelling works
    function test_withoutConfirmerNothingSells_cancelWorks() public {
        uint256 s = vault.balanceOf(bob);
        uint256 id = _place(bob, s, -100, 0, false, 0, 0, 5 minutes);
        trader.swapTo(_line(-150));
        _rounds(30);
        for (uint256 i; i < 5; i++) {
            _arm(id);
            _rounds(4);
            vm.prank(keeper);
            vm.expectRevert(PactolusExitsV9.NotConfirmed.selector);
            exits.fire(id);
            _rounds(6);
        }
        vm.prank(bob);
        exits.cancel(id);
        assertEq(vault.balanceOf(bob), s);
    }

    function test_badOrdersRefused() public {
        (uint160 up, uint160 down, uint160 now_) = (_line(100), _line(-100), _line(0));
        vm.startPrank(bob);
        vm.expectRevert(PactolusExitsV9.BadOrder.selector);
        exits.place(address(vault), 1e18, 0, 0, true, 100, 0, 0, 5 minutes);
        vm.expectRevert(PactolusExitsV9.BadOrder.selector);
        exits.place(address(vault), 1e18, up, down, true, 100, 0, 0, 5 minutes);
        vm.expectRevert(PactolusExitsV9.BadOrder.selector);
        exits.place(address(vault), 1e18, down, 0, true, 1001, 0, 0, 5 minutes);
        vm.expectRevert(PactolusExitsV9.BadOrder.selector);
        exits.place(address(vault), 1e18, down, 0, true, 100, 0, 0, 5 minutes - 1);
        vm.expectRevert(PactolusExitsV9.BadOrder.selector);
        exits.place(address(vault), 1e18, down, 0, true, 100, 0, 0, 1 days + 1);
        vm.expectRevert(PactolusExitsV9.BadOrder.selector);
        exits.place(address(vault), 0, down, 0, true, 100, 0, 0, 5 minutes);
        vm.expectRevert(PactolusExitsV9.CostTooHigh.selector); // below the pool's own fee
        exits.place(address(vault), 1e18, down, 0, true, 25, 0, 0, 5 minutes);
        vm.expectRevert(PactolusExitsV9.AlreadyPast.selector);
        exits.place(address(vault), 1e18, now_, 0, true, 100, 0, 0, 5 minutes);
        vm.expectRevert(PactolusExitsV9.TooSmall.selector);
        exits.place(address(vault), 1e6, down, 0, true, 100, 0, 0, 5 minutes);
        vm.expectRevert(PactolusExitsV9.UnknownVault.selector);
        exits.place(address(this), 1e18, down, 0, true, 100, 0, 0, 5 minutes);
        vm.stopPrank();
        _fwd(1 hours);
        vm.prank(bob);
        vm.expectRevert(PactolusExitsV9.StaleReference.selector);
        exits.place(address(vault), 1e18, down, 0, true, 100, 0, 0, 5 minutes);
    }

    function test_updateChangesAndDisarms() public {
        uint256 id = _readyStop(0);
        (uint160 lo, uint160 hi) = (_line(-100), _line(100));
        vm.prank(alice);
        vm.expectRevert(PactolusExitsV9.NotOwner.selector);
        exits.update(id, lo, hi, true, 300, 1, 2, 1 hours);
        vm.prank(bob);
        exits.update(id, lo, hi, true, 300, 1, 2, 1 hours);
        (address o,,, uint160 l, uint160 u, bool to1, uint16 c, uint64 armed, uint32 d, uint112 m1, uint112 m2,,,) = exits.orders(id);
        assertEq(o, bob);
        assertEq(l, lo);
        assertEq(u, hi);
        assertTrue(to1);
        assertEq(c, 300);
        assertEq(armed, 0);
        assertEq(d, 1 hours);
        assertEq(m1, 1);
        assertEq(m2, 2);
    }

    // ================================================================== payout
    function test_minimumPayoutHoldsAndOrderStaysCancellable() public {
        uint256 s = vault.balanceOf(bob);
        uint256 id = _readyStop(1_000_000e6);
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.BelowMinimum.selector);
        exits.fire(id);
        (,, uint256 parked,,,,,,,,,,,) = exits.orders(id);
        assertEq(parked, s);
        vm.prank(bob);
        exits.cancel(id);
        assertEq(vault.balanceOf(bob), s);
    }

    /// orders of the size of the pool around them: `depth` is the liquidity of others as a part of the vault's, in %
    function _thinPool(uint256 depth) internal returns (uint256 id) {
        (, int24 t) = vault.sqrtPrice();
        t = t / 50 * 50;
        trader.liq(t - 6000, t + 6000, -int256(uint256(vault.positionLiquidity()) * 20));
        uint256 rest = vault.balanceOf(alice);
        vm.prank(alice);
        vault.withdraw(rest, 0, 0, alice);
        uint256 l = uint256(vault.positionLiquidity());
        trader.liq(t - 6000, t + 6000, int256(l * depth / 100));
        uint256 s = vault.balanceOf(bob);
        uint160 line = _line(-100);
        vm.prank(bob);
        id = exits.place(address(vault), s, line, 0, false, 300, 0, 0, 5 minutes);
        trader.swapTo(_line(-150));
        _rounds(30);
        _arm(id);
        _fwd(181);
        _round();
        _confirm(id);
    }

    /// the pool can't take everything within the cost limit: the rest is paid out unsold if at least a fifth was sold
    function test_unsoldRestIsPaidOut() public {
        uint256 id = _thinPool(80);
        (uint256 u0, uint256 k0) = (IERC20e(USDC).balanceOf(bob), IERC20e(KNTQ).balanceOf(bob));
        (uint256 a, uint256 b) = _fire(id);
        assertGt(a, 0);
        assertGt(b, 1e18, "a rest in KNTQ");
        assertEq(IERC20e(USDC).balanceOf(bob) - u0, a);
        assertEq(IERC20e(KNTQ).balanceOf(bob) - k0, b);
        _emptyHanded();
    }

    /// if less than a fifth can be sold nothing happens, and the shares stay parked
    function test_tooLittleSoldStaysParked() public {
        uint256 s = vault.balanceOf(bob);
        uint256 id = _thinPool(1);
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.TooLittleSold.selector);
        exits.fire(id);
        vm.prank(bob);
        exits.cancel(id);
        assertEq(vault.balanceOf(bob), s);
    }

    function testFuzz_soldPartCostsAtMostTheLimit(uint256 cost, uint256 push) public {
        cost = bound(cost, 30, 1000);
        push = bound(push, 105, 300);
        uint256 s = vault.balanceOf(bob);
        uint160 line = _line(-100);
        vm.prank(bob);
        uint256 id = exits.place(address(vault), s, line, 0, false, uint16(cost), 0, 0, 5 minutes);
        trader.swapTo(_line(-int256(push)));
        _rounds(50);
        _arm(id);
        _fwd(181);
        _round();
        _confirm(id);
        uint160 ref = vault.refSqrtPriceX96();
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        uint256 q = 1 << 96;
        (t0, t1) = (t0 * s / vault.totalSupply(), t1 * s / vault.totalSupply());
        vm.prank(keeper);
        (bool ok, bytes memory r) = address(exits).call(abi.encodeCall(exits.fire, (id)));
        if (!ok) {
            assertEq(bytes4(r), PactolusExitsV9.TooLittleSold.selector);
            assertLt(cost, 100, "only when the limit is close to the pool fee");
            return;
        }
        (uint256 o0, uint256 o1) = abi.decode(r, (uint256, uint256));
        assertLe(o1, t1 * 8 / 10 + 1e12, "at least a fifth was sold");
        uint256 fair = t0 + (t1 - o1) * q / ref * q / ref;
        assertGe(o0 + 1e4, fair - (fair - t0) * cost / 10_000);
        _emptyHanded();
    }

    // ================================================================== slow price
    function test_markFollowsAtABoundedRate() public {
        _place(bob, vault.balanceOf(bob), -2000, 0, false, 0, 0, 5 minutes);
        uint256 m0 = exits.markOf(address(vault));
        trader.swapTo(_line(-1500));
        for (uint256 i; i < 30; i++) _round(); // one hour
        uint256 m1 = exits.markOf(address(vault));
        assertGe(m1 * m1 / m0 * 1e6 / m0, 855_000, "at most 15% per hour, half of what the reference can do");
        assertLe(m1 * m1 / m0 * 1e6 / m0, 875_000);
        // hours without an update give no credit
        _fwd(9 hours);
        _fwd(0);
        (uint160 pool,) = vault.sqrtPrice();
        uint256 ref = vault.refSqrtPriceX96();
        vm.prank(keeper);
        vault.postReferencePrice(uint160(ref * 9_976 / 10_000) > pool ? uint160(ref * 9_976 / 10_000) : pool);
        exits.follow(address(vault));
        uint256 m2 = exits.markOf(address(vault));
        assertGe(m2 * m2 / m1 * 1e6 / m1, 974_900, "at most ten minutes' worth");
    }

    /// a new order starts the mark at the reference only when nobody else has one open
    function test_markStartsAtReferenceOnlyWhenIdle() public {
        _place(bob, vault.balanceOf(bob) / 10, -2000, 0, false, 0, 0, 5 minutes);
        trader.swapTo(_line(-300));
        for (uint256 i; i < 14; i++) { // the reference moves on, the mark is not updated
            _fwd(121);
            (uint160 pool,) = vault.sqrtPrice();
            uint256 next = uint256(vault.refSqrtPriceX96()) * 9_976 / 10_000;
            vm.prank(keeper);
            vault.postReferencePrice(pool < next ? uint160(next) : pool);
        }
        uint160 m = exits.markOf(address(vault));
        assertGt(m, vault.refSqrtPriceX96());
        uint256 id = _place(alice, vault.balanceOf(alice) / 10, 0, 1000, false, 0, 0, 5 minutes);
        assertEq(exits.markOf(address(vault)), m, "unchanged by a second order");
        vm.prank(alice);
        exits.cancel(id);
        vm.prank(bob);
        exits.cancel(0);
        _place(bob, vault.balanceOf(bob) / 2, -2000, 0, false, 0, 0, 5 minutes);
        assertEq(exits.markOf(address(vault)), vault.refSqrtPriceX96());
    }

    // ================================================================== pause, changed hook
    function test_pausedVaultAndChangedHookWait_cancelWorks() public {
        uint256 s = vault.balanceOf(bob);
        uint256 id = _readyStop(0);
        nest.set(true);
        assertEq(exits.triggered(id), 0);
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.NotTriggered.selector);
        exits.fire(id);
        nest.set(false);
        assertEq(exits.triggered(id), 1);
        vm.prank(owner);
        PactolusVaultV8Module(payable(address(vault))).setPaused(true);
        assertEq(exits.triggered(id), 0);
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.NotTriggered.selector);
        exits.fire(id);
        _fwd(30 days);
        nest.set(true);
        vm.prank(bob);
        exits.cancel(id);
        assertEq(vault.balanceOf(bob), s);
    }

    function test_callbackOnlyFromOwnSwap() public {
        vm.expectRevert(PactolusExitsV9.BadCallback.selector);
        exits.unlockCallback("");
        vm.prank(address(PM));
        vm.expectRevert(PactolusExitsV9.BadCallback.selector);
        exits.unlockCallback("");
    }

    function test_constructorChecks() public {
        (address[] memory f, address[] memory c, uint256[] memory m) = (new address[](0), new address[](0), new uint256[](0));
        vm.expectRevert(PactolusExitsV9.BadConfig.selector);
        new PactolusExitsV9(PM, SV, f, c, m, confirmer);
        f = new address[](1);
        f[0] = address(factory);
        vm.expectRevert(PactolusExitsV9.BadConfig.selector);
        new PactolusExitsV9(PM, SV, f, c, new uint256[](1), confirmer);
        f[0] = makeAddr("no code");
        vm.expectRevert();
        new PactolusExitsV9(PM, SV, f, c, m, confirmer);
        f[0] = address(factory);
        vm.expectRevert(PactolusExitsV9.BadConfig.selector); // no second key
        new PactolusExitsV9(PM, SV, f, c, m, address(0));
        vm.expectRevert(PactolusExitsV9.BadConfig.selector); // the same key twice
        new PactolusExitsV9(PM, SV, f, c, m, keeper);
        assertEq(exits.confirmer(), confirmer);
        assertEq(exits.allFactories()[0], address(nest));
        assertEq(exits.factoryOf(address(vault)), address(nest));
    }

    // ================================================================== a hooked pool, native token
    function test_exitOnHookedNativePool() public {
        PoolKey memory k = PoolKey(address(0), EQTR, 0x800000, 200, MONTRA_HOOK);
        vault = PactolusVaultV8(payable(factory.createVault(k, 4000)));
        _outside(address(vault), true);
        Ex mover = new Ex(PM, k);
        deal(EQTR, address(mover), 1e30);
        vm.deal(bob, 20 ether);
        deal(EQTR, bob, 10_000_000e18);
        vm.startPrank(bob);
        IERC20e(EQTR).approve(address(vault), type(uint256).max);
        vault.approve(address(exits), type(uint256).max);
        vault.deposit{value: 5 ether}(5 ether, 1_000_000e18, 0, bob);
        vm.stopPrank();
        uint256 s = vault.balanceOf(bob);
        uint160 up = _line(50);
        // a hook takes a fee there and this factory does not say how much: no limit is known to be enough
        vm.prank(bob);
        vm.expectRevert(PactolusExitsV9.CostTooHigh.selector);
        exits.place(address(vault), s, 0, up, false, 500, 0, 1 ether, 5 minutes);
        vm.mockCall(address(nest), abi.encodeWithSignature("swapFeeOf(address)", address(vault)), abi.encode(uint256(20_000)));
        vm.prank(bob);
        uint256 id = exits.place(address(vault), s, 0, up, false, 400, 0, 1 ether, 5 minutes); // into HYPE
        for (uint256 i; i < 40 && _line(0) < up * uint256(101) / 100; i++) mover.swap(false, 200_000e18);
        _rounds(20);
        _arm(id);
        _fwd(181);
        _round();
        uint256 h = bob.balance;
        (uint256 o0,) = _fire(id);
        assertEq(bob.balance - h, o0);
        assertGt(o0, 1 ether);
        assertEq(IERC20e(EQTR).balanceOf(address(exits)), 0);
        assertEq(address(exits).balance, 0);
    }
}

/// exits on pools of other shapes: many ticks in the way, a token whose smallest unit is worth something, native HYPE
contract PactolusExitsV9PoolsForkTest is ExitsV9Base {
    /// a pool of two plain tokens at sqrt price `p`, a vault on it with alice's deposit, and `depth` of others all around.
    /// `trader` moves it; bob gets a `part` (1e18 = all) of alice's shares
    function _market(uint24 fee, int24 spacing, uint160 p, uint256 a0, uint256 a1, uint256 depth, uint256 part) internal {
        PlainToken x = new PlainToken("X");
        PlainToken y = new PlainToken("Y");
        if (address(x) > address(y)) (x, y) = (y, x);
        key = PoolKey(address(x), address(y), fee, spacing, address(0));
        IPoolManagerInit(address(PM)).initialize(key, p);
        vault = PactolusVaultV8(payable(factory.createVault(key, 1200)));
        _outside(address(vault), true);
        trader = new Att(PM, SV, key);
        x.mint(address(trader), 1e36); y.mint(address(trader), 1e36); x.mint(alice, a0); y.mint(alice, a1);
        (, int24 t) = vault.sqrtPrice();
        t = t / spacing * spacing;
        trader.liq(t - 6000, t + 6000, int256(depth));
        vm.startPrank(alice);
        x.approve(address(vault), type(uint256).max);
        y.approve(address(vault), type(uint256).max);
        vault.deposit(a0, a1, 0, alice);
        vault.transfer(bob, vault.balanceOf(alice) * part / 1e18);
        vm.stopPrank();
        vm.prank(bob);
        vault.approve(address(exits), type(uint256).max);
    }

    /// line at -1% (sqrt price), the price goes to `bps`, both keys are ready
    function _ready(int256 bps, bool to1, uint16 cost) internal returns (uint256 id) {
        (uint256 s, uint160 line, uint160 goal) = (vault.balanceOf(bob), bps < 0 ? _line(-100) : _line(100), _line(bps));
        vm.prank(bob);
        id = exits.place(address(vault), s, bps < 0 ? line : 0, bps < 0 ? 0 : line, to1, cost, 0, 0, 5 minutes);
        trader.swapTo(goal);
        _rounds(50);
        _arm(id);
        _fwd(181);
        _round();
        _confirm(id);
    }

    function _shares(uint256 id) internal view returns (uint256 s) { (,, s,,,,,,,,,,,) = exits.orders(id); }

    /// What is sold must not depend on the gas the keeper gives: with too little the order stays open, it is never sold in part.
    function test_tooLittleGasSellsNothing() public {
        _market(500, 10, uint160(1 << 96), 100e18, 100e18, 1.5e21, 1e18);
        trader.swapTo(_line(-50));
        trader.swapTo(_line(1)); // both fee counters of the pool are above 0
        uint256 id = _ready(160, false, 1000);
        (, int24 t) = vault.sqrtPrice();
        t = (t / 10 + 1) * 10;
        trader.liq(t - 10, t, 1.6e23); // two thirds of the sale fit next to the price
        for (int24 i = t + 10; i < t + 900; i += 20) trader.liq(i, i + 10, 1e6);
        uint256 full = _soldWith(id, 30_000_000);
        assertGt(full, 79e18, "all of it: about 80 of the 200 it began with");
        bool sold;
        for (uint256 g = 1_500_000; g < 7_000_000; g += 125_000) {
            uint256 part = _soldWith(id, g);
            assertTrue(part == 0 || part == full, "sold in part");
            assertTrue(!sold || part == full, "more gas never sells less");
            sold = part != 0;
        }
        assertTrue(sold);
        // the order is still there after a call with too little gas, and can be taken back
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.MoreGas.selector);
        exits.fire{gas: 4_000_000}(id);
        vm.prank(bob);
        exits.cancel(id);
        assertGt(vault.balanceOf(bob), 0);
    }

    /// token1 sold by fire() with this gas; 0 when it reverted
    function _soldWith(uint256 id, uint256 g) internal returns (uint256 sold) {
        uint256 snap = vm.snapshotState();
        (, uint256 t1) = vault.getTotalAmounts();
        t1 = t1 * _shares(id) / vault.totalSupply();
        vm.prank(keeper);
        try exits.fire{gas: g}(id) returns (uint256, uint256 left) { sold = t1 - left; } catch {}
        vm.revertToState(snap);
    }

    /// one unit of token1 costs 20,000,000 units of token0
    uint160 constant DEAR = uint160((1 << 96) / uint256(4_472));

    function test_partWorthLessThanOneUnitIsNotNothing() public {
        _market(500, 10, DEAR, 4_000e6, 200, 1e12, 3e15); // bob: about 12e6 in all, half of it token0
        uint256 id = _ready(-150, true, 500);
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.TooLittleSold.selector);
        exits.fire(id);
        assertGt(_shares(id), 0, "still parked");
    }

    function test_costLimitHoldsForWholeUnits() public {
        _market(500, 10, DEAR, 4_000e6, 200, 1e12, 8e15); // bob: about 32e6
        uint256 id = _ready(-400, true, 500); // past the range: only token0, worth more than one unit and less than two
        vm.prank(keeper);
        vm.expectRevert(PactolusExitsV9.TooLittleSold.selector);
        exits.fire(id);
        // a larger order loses less than its limit to the last unit, and sells
        uint256 half = vault.balanceOf(alice) / 2;
        vm.prank(alice);
        vault.transfer(bob, half);
        uint160 below = _line(-20);
        vm.prank(bob);
        id = exits.place(address(vault), half, below, 0, true, 500, 0, 0, 5 minutes);
        trader.swapTo(_line(-40));
        _rounds(20);
        _arm(id);
        _fwd(181);
        _round();
        (uint256 left, uint256 got) = _fire(id);
        assertGt(got, 50);
        assertEq(left, 0);
    }

    /// native HYPE is sold although another currency was left synced in the same transaction
    function test_sellsNativeAfterAnUnsettledSync() public {
        key = PoolKey(address(0), EQTR, 0x800000, 200, MONTRA_HOOK);
        vault = PactolusVaultV8(payable(factory.createVault(key, 4000)));
        _outside(address(vault), true);
        Ex mover = new Ex(PM, key);
        vm.deal(address(mover), 1e24);
        vm.deal(bob, 20 ether);
        deal(EQTR, bob, 10_000_000e18);
        vm.startPrank(bob);
        IERC20e(EQTR).approve(address(vault), type(uint256).max);
        vault.approve(address(exits), type(uint256).max);
        vault.deposit{value: 5 ether}(5 ether, 1_000_000e18, 0, bob);
        vm.mockCall(address(nest), abi.encodeWithSignature("swapFeeOf(address)", address(vault)), abi.encode(uint256(20_000)));
        uint256 id = exits.place(address(vault), vault.balanceOf(bob), _line(-50), 0, true, 400, 0, 0, 5 minutes);
        vm.stopPrank();
        uint160 goal = _line(-100);
        for (uint256 i; i < 60 && _line(0) > goal; i++) mover.swap(true, 10 ether);
        _rounds(20);
        _arm(id);
        _fwd(181);
        _round();
        PM.sync(EQTR);
        (uint256 left, uint256 got) = _fire(id);
        assertGt(got, 0);
        assertLt(left, 0.01 ether);
    }
}

/// random users, prices and keeper actions
contract ExitsV9Handler is Test {
    PactolusExitsV9 public exits;
    PactolusVaultV8 public vault;
    Att trader;
    address keeper;
    address[2] users;
    uint256 public clock;
    uint160 immutable p0;
    uint256 public fired;
    uint256 public placed;
    mapping(uint256 => uint256) public parked; // what each order should hold
    uint256 public markBreaches;
    uint256 public unconfirmed;               // sold without the second key

    constructor(PactolusExitsV9 e, PactolusVaultV8 v, Att t, address k, address a, address b, uint256 c) {
        (exits, vault, trader, keeper, users, clock) = (e, v, t, k, [a, b], c);
        (p0,) = v.sqrtPrice();
    }

    function place(uint256 who, uint256 s, uint256 off, bool lower, bool to1, uint256 cost) external {
        address u = users[who % 2];
        uint256 b = vault.balanceOf(u);
        if (b < 1e15) return;
        s = bound(s, b / 20 + 1, b);
        off = bound(off, 2, 200);
        uint256 ref = vault.refSqrtPriceX96();
        uint160 l = uint160(ref * (lower ? 10_000 - off : 10_000 + off) / 10_000);
        vm.prank(u);
        try exits.place(address(vault), s, lower ? l : 0, lower ? 0 : l, to1, uint16(bound(cost, 26, 1000)), 0, 0, 5 minutes) returns (uint256 id) {
            parked[id] = s;
            placed++;
        } catch {}
    }

    function cancel(uint256 id) external {
        uint256 n = exits.orderCount();
        if (n == 0) return;
        id %= n;
        (address o,,,,,,,,,,,,,) = exits.orders(id);
        uint256 b = vault.balanceOf(o);
        vm.prank(o);
        try exits.cancel(id) {
            assertEq(vault.balanceOf(o), b + parked[id]);
            parked[id] = 0;
        } catch { assertEq(parked[id], 0, "an open order can always be cancelled"); }
    }

    function movePrice(uint256 to) external { trader.swapTo(uint160(uint256(p0) * bound(to, 9_600, 10_400) / 10_000)); }

    /// take one open order all the way: price past its line, keeper rounds until it fires
    function drive(uint256 id) external {
        uint256 n = exits.orderCount();
        if (n == 0) return;
        id %= n;
        (,,, uint160 lo, uint160 hi,,,,,,,,,) = exits.orders(id);
        if (parked[id] == 0) return;
        trader.swapTo(lo != 0 ? uint160(uint256(lo) * 9_990 / 10_000) : uint160(uint256(hi) * 10_010 / 10_000));
        for (uint256 i; i < 6 && parked[id] != 0; i++) this.rounds(12);
    }

    function rounds(uint256 n) external {
        n = bound(n, 1, 12);
        for (uint256 i; i < n; i++) {
            clock += 121;
            vm.warp(clock);
            (uint160 pool,) = vault.sqrtPrice();
            uint256 ref = vault.refSqrtPriceX96();
            (uint256 lo, uint256 hi) = (ref * 9_976 / 10_000, ref * 10_024 / 10_000);
            vm.prank(keeper);
            vault.postReferencePrice(pool < lo ? uint160(lo) : pool > hi ? uint160(hi) : pool);
            if (exits.openOrders(address(vault)) == 0) continue;
            (uint160 m0, uint64 at) = exits.marks(address(vault));
            uint256 m1 = exits.follow(address(vault));
            uint256 dt = clock - at > 600 ? 600 : clock - at;
            uint256 r = m1 > m0 ? m1 * 1e18 / m0 : uint256(m0) * 1e18 / m1;
            if (r > 1e18 + dt * 0.0766e18 / 3600 + 1e10) markBreaches++;
            _act();
        }
    }

    function _all(uint160 p) internal pure returns (uint160[] memory a) { a = new uint160[](1); a[0] = p; }

    function _act() internal {
        for (uint256 id; id < exits.orderCount(); id++) {
            if (parked[id] == 0) continue;
            vm.startPrank(keeper);
            try exits.arm(id) {} catch {}
            (,,,,,,,,,,, uint32 n,, uint64 yes) = exits.orders(id);
            if (yes == 0) try exits.fire(id) { unconfirmed++; } catch {}
            vm.stopPrank();
            (uint256[] memory ids, uint32[] memory arms) = (new uint256[](1), new uint32[](1));
            (ids[0], arms[0]) = (id, n);
            address yesKey = exits.confirmer();
            vm.prank(yesKey);
            exits.confirm(ids, arms, _all(1), _all(type(uint160).max));
            vm.prank(keeper);
            try exits.fire(id) { fired++; parked[id] = 0; } catch {}
        }
    }
}

contract PactolusExitsV9Invariants is ExitsV9Base {
    ExitsV9Handler h;

    function setUp() public override {
        super.setUp();
        h = new ExitsV9Handler(exits, vault, trader, keeper, alice, bob, clock);
        targetContract(address(h));
    }

    /// parked shares are always all there, counters match, nothing else stays in the contract
    /// forge-config: default.invariant.runs = 8
    /// forge-config: default.invariant.depth = 40
    function invariant_custody() public view {
        uint256 sum;
        uint256 open;
        for (uint256 i; i < exits.orderCount(); i++) {
            (,, uint256 s,,,,,,,,,,,) = exits.orders(i);
            assertEq(s, h.parked(i));
            sum += s;
            if (s > 0) open++;
        }
        assertEq(vault.balanceOf(address(exits)), sum);
        assertEq(exits.openOrders(address(vault)), open);
        assertEq(h.markBreaches(), 0);
        assertEq(h.unconfirmed(), 0);
        _emptyHanded();
    }

    /// the invariant must have seen orders that fire: what is still open at the end is taken to its line
    function afterInvariant() public {
        uint256 n = exits.orderCount();
        uint256 open;
        for (uint256 i; i < n; i++) if (h.parked(i) > 0) open++;
        for (uint256 i; i < n && h.fired() == 0; i++) h.drive(i);
        if (open > 3) assertGt(h.fired(), 0);
        invariant_custody();
        emit log_named_uint("fired", h.fired());
    }
}
