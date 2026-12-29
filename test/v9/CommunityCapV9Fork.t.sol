// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OpenCheck} from "./OpenCheck.sol";
import {Test} from "forge-std/Test.sol";
import {PactolusVaultV9, PactolusVaultV9Base, PactolusVaultV9Module} from "../../src/PactolusVaultV9.sol";
import {PactolusCommunityFactoryV9} from "../../src/PactolusCommunityFactoryV9.sol";
import {PactolusFactoryV9} from "../../src/PactolusFactoryV9.sol";
import {PactolusExitsV9} from "../../src/PactolusExitsV9.sol";
import {PactolusMathV9} from "../../src/PactolusMathV9.sol";
import {PoolKey, IPoolManager, IStateView} from "../../src/interfaces/IUniswapV4.sol";
import {IERC20} from "../../src/interfaces/IUniswapV3.sol";

/// A holder that is a contract: moves in and out within one transaction, and looks around while it is paid.
contract Visitor {
    PactolusCommunityFactoryV9 immutable factory;
    PactolusVaultV9 watched;
    PactolusExitsV9 exits;
    uint256 public capSeen;
    uint256 public perShare0;
    uint256 public perShare1;
    bool public lockedSeen;
    bytes public refusal;

    constructor(PactolusCommunityFactoryV9 f) { factory = f; }

    function fill(PactolusVaultV9 v, uint256 a0, uint256 a1) public returns (uint256) {
        if (v.currency0() != address(0)) IERC20(v.currency0()).approve(address(v), type(uint256).max);
        IERC20(v.currency1()).approve(address(v), type(uint256).max);
        (uint256 s,,) = v.deposit{value: v.currency0() == address(0) ? a0 : 0}(a0, a1, 0, address(this));
        return s;
    }

    function leave(PactolusVaultV9 v, uint256 keep, PactolusExitsV9 x) public {
        if (address(x) != address(0)) v.approve(address(x), type(uint256).max);
        (watched, exits) = (v, x);
        v.withdraw(v.balanceOf(address(this)) - keep, 0, 0, address(this));
        watched = PactolusVaultV9(payable(address(0)));
    }

    /// in, a cap update of every vault, and out again
    function pass(PactolusVaultV9 v, uint256 a0, uint256 a1, PactolusVaultV9[] calldata all) external {
        fill(v, a0, a1);
        for (uint256 i; i < all.length; i++) factory.syncCap(address(all[i]));
        leave(v, 0, PactolusExitsV9(payable(address(0))));
    }

    /// as above, with tokens sent straight to the vault, which no cap refuses
    function passThrough(PactolusVaultV9 v, uint256 a0, uint256 a1, PactolusVaultV9[] calldata all) external {
        IERC20(v.currency0()).transfer(address(v), a0);
        IERC20(v.currency1()).transfer(address(v), a1);
        v.compound();
        for (uint256 i; i < all.length; i++) factory.syncCap(address(all[i]));
        leave(v, 0, PactolusExitsV9(payable(address(0))));
    }

    receive() external payable {
        PactolusVaultV9 v = watched;
        if (address(v) == address(0)) return;
        lockedSeen = PactolusVaultV9Module(payable(address(v))).locked();
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        (perShare0, perShare1) = (t0 * 1e18 / v.totalSupply(), t1 * 1e18 / v.totalSupply());
        if (factory.opened(address(v))) {
            factory.syncCap(address(v));
            capSeen = v.maxTotalSupply();
        }
        if (address(exits) == address(0)) return;
        uint256 s = v.balanceOf(address(this));
        try exits.place(address(v), s, uint160(uint256(v.refSqrtPriceX96()) * 97 / 100), 0, true, 100, 0, 0, 5 minutes) {}
        catch (bytes memory why) { refusal = why; }
    }
}

/// The deposit limit of community vaults: shared between the vaults of a pool, asked for at each deposit, and resting on
/// readings that only the keeper makes. KORILA/USDC (its seed is the only liquidity of others) and HYPE/EQTR.
contract CommunityCapV9ForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant MONTRA_HOOK = 0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC;
    address constant TEMPLATE = 0x10B0292Fb853966d3039D80BbEF98B1A9507F55F;
    address constant EQTR = 0xBf9bbdcCA34FF3EdF640ced2d78Cc1B02b2382a9;
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant KORILA = 0x0EA8F55e5F45028DC4aCD3b4b1452f2f61AE07c6;

    PactolusCommunityFactoryV9 factory;
    PactolusVaultV9[] vaults;
    Visitor visitor;
    address admin = makeAddr("admin");
    address keeper = makeAddr("keeper");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    PoolKey hype = PoolKey(address(0), EQTR, 0x800000, 200, MONTRA_HOOK);
    PoolKey korila = PoolKey(KORILA, USDC, 0x800000, 200, MONTRA_HOOK);

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"), 29_291_515); // pinned: pools move
    }

    // ---------------------------------------------------------------- helpers
    function _start(uint256 hypeCap, uint256 usdcCap) internal {
        (address[] memory bases, uint256[] memory caps, address[] memory templates) = (new address[](2), new uint256[](2), new address[](1));
        (bases[1], caps[0], caps[1], templates[0]) = (USDC, hypeCap, usdcCap, TEMPLATE);
        factory = new PactolusCommunityFactoryV9(PM, SV, address(new PactolusVaultV9(address(new PactolusVaultV9Module()))),
            address(new PactolusMathV9(30)), MONTRA_HOOK, admin, keeper, makeAddr("treasury"), 1000, 2500, 1 days, bases, caps, templates,
            address(new OpenCheck()));
        visitor = new Visitor(factory);
        _fund(address(visitor));
    }

    /// vaults of these widths, opened through the keeper's checks
    function _open(PoolKey memory k, int24 w0, int24 w1, int24 w2) internal {
        int24[3] memory w = [w0, w1, w2];
        for (uint256 i; i < 3; i++) if (w[i] != 0) vaults.push(PactolusVaultV9(payable(factory.createVault(k, w[i]))));
        for (uint256 n; n < 8; n++) {
            _pass(15 minutes + 1);
            for (uint256 i; i < vaults.length; i++) { vm.prank(keeper); factory.check(address(vaults[i])); }
        }
        for (uint256 i; i < vaults.length; i++) { factory.open(address(vaults[i])); _approve(alice, vaults[i]); _approve(bob, vaults[i]); }
    }

    function _fund(address who) internal {
        vm.deal(who, 1e24);
        deal(EQTR, who, 1e30);
        deal(KORILA, who, 1e32);
        deal(USDC, who, 1e15);
    }

    function _approve(address who, PactolusVaultV9 v) internal {
        _fund(who);
        vm.startPrank(who);
        if (v.currency0() != address(0)) IERC20(v.currency0()).approve(address(v), type(uint256).max);
        IERC20(v.currency1()).approve(address(v), type(uint256).max);
        vm.stopPrank();
    }

    /// time passes and the keeper posts the pool price
    function _pass(uint256 time) internal {
        vm.warp(vm.getBlockTimestamp() + time);
        for (uint256 i; i < vaults.length; i++) {
            (uint160 p,) = vaults[i].sqrtPrice();
            vm.prank(keeper);
            vaults[i].postReferencePrice(p);
        }
    }

    function _read() internal { vm.prank(keeper); factory.syncCap(address(vaults[0])); }

    /// `n` readings of the keeper, one each half hour
    function _readings(uint256 n) internal { for (uint256 i; i < n; i++) { _pass(30 minutes); _read(); } }

    function _depth() internal view returns (uint256 d) { (d,,) = factory.depthOf(vaults[0].poolId()); }

    function _seen() internal view returns (uint256) { return factory.outsideLiquidity(vaults[0].poolId(), 200); }

    /// others hold this much around the price
    function _others(uint256 liquidity) internal {
        for (uint256 i; i < vaults.length; i++) liquidity += vaults[i].positionLiquidity();
        vm.mockCall(address(SV), abi.encodeCall(IStateView.getLiquidity, (vaults[0].poolId())), abi.encode(uint128(liquidity)));
    }

    /// first deposit of about `part` hundredths of what the vault may hold
    function _first(address who, PactolusVaultV9 v, uint256 part) internal returns (uint256 s) {
        uint256 cap = v.maxTotalSupply() * part / 100;
        bool native = v.currency0() == address(0);
        vm.prank(who);
        if (native) (s,,) = v.deposit{value: 1_000 ether}(1_000 ether, cap, 0, who);
        else (s,,) = v.deposit(cap, 1e12, 0, who);
    }

    function _more(PactolusVaultV9 v, uint256 part, bool passes) internal {
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        (t0, t1) = (t0 * part / 100, t1 * part / 100);
        uint256 value = v.currency0() == address(0) ? t0 : 0;
        uint256 snap = vm.snapshotState();
        vm.prank(bob);
        if (!passes) vm.expectRevert(PactolusVaultV9Base.CapExceeded.selector);
        v.deposit{value: value}(t0, t1, 0, bob);
        vm.revertToState(snap);
    }

    function _value(PactolusVaultV9 v) internal view returns (uint256) {
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        uint256 p = v.refSqrtPriceX96();
        return v.currency0() == address(0) ? t0 + t1 * (1 << 96) / p * (1 << 96) / p : t1 + t0 * p / (1 << 96) * p / (1 << 96);
    }

    function _room(PactolusVaultV9 v) internal view returns (uint256) {
        (uint256 cap, uint256 s) = (v.maxTotalSupply(), v.totalSupply());
        return cap > s ? (cap - s) * 1e18 / s : 0;
    }

    // ---------------------------------------------------------------- one limit for all vaults of a pool
    function test_vaultsOfAPoolShareOneLimitWithoutUpdates() public {
        _start(10 ether, 1);
        _open(hype, 2000, 4000, 8000);
        uint256 cap2 = vaults[1].maxTotalSupply();
        _first(alice, vaults[0], 60);
        vm.prank(bob);
        vm.expectRevert(PactolusVaultV9Base.CapExceeded.selector);
        vaults[1].deposit{value: 1_000 ether}(1_000 ether, cap2 * 45 / 100, 0, bob); // fitted before the other deposit
        _first(bob, vaults[1], 50);
        _first(bob, vaults[2], 99);
        uint256 sum = _value(vaults[0]) + _value(vaults[1]) + _value(vaults[2]);
        assertLe(sum, 10 ether);
        assertGt(sum, 9.9 ether, "and the limit can be used");
        // what leaves one vault is free for the others at once
        uint256 all = vaults[0].balanceOf(alice);
        vm.prank(alice);
        vaults[0].withdraw(all, 0, 0, alice);
        _more(vaults[1], 100, true);
        _more(vaults[1], 400, false);
    }

    /// tokens that wait in one vault for its next move are taken off what the others may add
    function test_idleTokensCountAgainstTheSharedDepth() public {
        _start(100_000 ether, 1);
        _open(hype, 4000, 8000, 0);
        (PactolusVaultV9 a, PactolusVaultV9 b) = (vaults[0], vaults[1]);
        _first(alice, a, 70);
        uint256 p = a.refSqrtPriceX96();
        uint256 part = _value(a) * p / (1 << 96) * p / (1 << 96) * 19 / 100;
        vm.prank(alice);
        a.deposit(0, part, 0, alice);
        assertGt(IERC20(EQTR).balanceOf(address(a)), part / 2, "idle");
        uint256 limit = _depth() / 5; // POOL_SHARE_BPS
        uint256 cap = b.maxTotalSupply();
        _pass(10 minutes + 1);
        uint256 snap = vm.snapshotState();
        vm.prank(keeper);
        a.redeploy();
        assertApproxEqRel(b.maxTotalSupply(), cap, 0.05e18, "nearly the same before and after the move");
        vm.revertToState(snap);
        _first(bob, b, 97);
        vm.prank(keeper);
        a.redeploy();
        uint256 sum = uint256(a.positionLiquidity()) + a.limitLiquidity() + b.positionLiquidity() + b.limitLiquidity();
        assertLe(sum, limit * 101 / 100);
        assertGt(sum, limit * 9 / 10);
    }

    function test_aLowerBaseLimitHoldsAtOnce() public {
        _start(40 ether, 1);
        _open(hype, 0, 4000, 0);
        _first(alice, vaults[0], 50);
        _more(vaults[0], 10, true);
        vm.prank(admin);
        factory.proposeBase(address(0), 10 ether);
        _readings(49);
        vm.prank(admin);
        factory.applyBase();
        _more(vaults[0], 1, false);
        uint256 all = vaults[0].balanceOf(alice);
        vm.prank(alice);
        vaults[0].withdraw(all, 0, 0, alice);
        _first(alice, vaults[0], 99);
        assertLe(_value(vaults[0]), 10 ether);
    }

    /// in and out in one transaction changes nothing for anybody
    function test_aVisitLeavesTheVaultsOpen() public {
        _start(40 ether, 1);
        _open(hype, 0, 4000, 8000);
        _first(alice, vaults[0], 10);
        _first(alice, vaults[1], 10);
        (uint256 r0, uint256 r1) = (_room(vaults[0]), _room(vaults[1]));
        (uint256 t0, uint256 t1) = vaults[0].getTotalAmounts();
        uint256 times = r0 / 1e18 * 9 / 10;
        assertGt(times, 3);
        visitor.pass(vaults[0], t0 * times, t1 * times, vaults);
        assertTrue(visitor.lockedSeen(), "a vault says when it is in the middle of something");
        assertFalse(PactolusVaultV9Module(payable(address(vaults[0]))).locked());
        assertApproxEqRel(_room(vaults[0]), r0, 1e12);
        assertApproxEqRel(_room(vaults[1]), r1, 1e12);
        _more(vaults[0], 100 * times, true);
        _more(vaults[1], 100, true);
    }

    // ---------------------------------------------------------------- what others read during a payout
    function test_holdingsFitTheSupplyDuringAPayout() public {
        _start(40 ether, 1);
        _open(hype, 0, 4000, 0);
        PactolusVaultV9 v = vaults[0];
        _first(alice, v, 10);
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        visitor.fill(v, t0 * 4, t1 * 4);
        visitor.leave(v, 0, PactolusExitsV9(payable(address(0))));
        (t0, t1) = v.getTotalAmounts();
        assertEq(visitor.perShare0(), t0 * 1e18 / v.totalSupply());
        assertEq(visitor.perShare1(), t1 * 1e18 / v.totalSupply());
        assertEq(visitor.capSeen(), v.maxTotalSupply());
    }

    function test_noOrderFromInsideAPayout() public {
        _start(40 ether, 1);
        PactolusFactoryV9 f = new PactolusFactoryV9(PM, SV, factory.implementation(), factory.pricer(), admin, keeper, address(7), 1000, 2500,
            type(uint256).max, 1 days, new address[](0), address(new OpenCheck()));
        vaults.push(PactolusVaultV9(payable(f.createVault(PoolKey(address(0), USDC, 3000, 60, address(0)), 1200))));
        PactolusVaultV9 v = vaults[0];
        (address[] memory fs, address[] memory c, uint256[] memory m) = (new address[](1), new address[](1), new uint256[](1));
        (fs[0], c[0], m[0]) = (address(f), USDC, 5e6);
        PactolusExitsV9 exits = new PactolusExitsV9(PM, SV, fs, c, m, bob);
        address[] memory list = new address[](1);
        list[0] = address(v);
        vm.prank(bob);
        exits.setOutsidePrice(list, true);
        _pass(2 minutes);
        uint256 s = visitor.fill(v, 1 ether, 1_000e6);
        visitor.leave(v, s / 2, exits);
        assertEq(bytes4(visitor.refusal()), PactolusExitsV9.VaultBusy.selector);
        assertEq(exits.orderCount(), 0);
        uint160 line = uint160(uint256(v.refSqrtPriceX96()) * 97 / 100);
        vm.prank(address(visitor));
        exits.place(address(v), s / 2, line, 0, true, 100, 0, 0, 5 minutes); // afterwards it can
        assertEq(exits.orderCount(), 1);
    }

    // ---------------------------------------------------------------- liquidity of others
    /// what a vault holds comes off where it is active only: a deposit does not change what others have
    function test_vaultLiquidityCountsWhereItIsActive() public {
        _start(1, 1e12);
        _open(korila, 2000, 4000, 8000);
        uint256 before = _seen();
        assertGt(before, 1e18);
        for (uint256 i; i < 3; i++) {
            _first(alice, vaults[i], 30);
            assertEq(_seen(), before);
        }
        // a one-sided range next to the price too
        uint256 b1 = IERC20(USDC).balanceOf(address(vaults[1]));
        deal(USDC, address(vaults[1]), b1 + 100e6);
        _pass(15 minutes);
        vm.prank(keeper);
        vaults[1].redeploy();
        assertGt(vaults[1].limitLiquidity(), 0);
        assertEq(_seen(), before);
    }

    function test_tokensSentThroughAVaultLeaveTheDepthAlone() public {
        _start(1, 2_500e6);
        _open(korila, 2000, 0, 8000);
        _first(alice, vaults[1], 20);
        visitor.fill(vaults[0], vaults[0].maxTotalSupply() / 5, 1e12);
        (uint256 seen, uint256 kept, uint256 room) = (_seen(), _depth(), _room(vaults[1]));
        (uint256 t0, uint256 t1) = vaults[0].getTotalAmounts();
        visitor.passThrough(vaults[0], t0 * 20, t1 * 20, vaults);
        assertEq(_seen(), seen);
        assertEq(_depth(), kept);
        assertGe(_room(vaults[1]), room);
        _more(vaults[1], 1, true);
    }

    /// nobody but the keeper leaves a reading behind, neither a low one nor a high one
    function test_onlyTheKeepersReadingsAreKept() public {
        _start(1, 2_500e6);
        _open(korila, 0, 4000, 0);
        _first(alice, vaults[0], 20);
        uint256 kept = _depth();
        (,uint64 at,) = factory.depthOf(vaults[0].poolId());
        uint256[4] memory odd = [uint256(0), 1, kept / 2, kept * 10];
        for (uint256 i; i < 4; i++) {
            _pass(5 minutes);
            _others(odd[i]);
            vm.prank(bob);
            factory.syncCap(address(vaults[0]));
            _more(vaults[0], 1, i == 3 || i == 2); // what is there at the moment of a deposit always counts
            vm.clearMockedCalls();
            (uint256 d, uint64 t,) = factory.depthOf(vaults[0].poolId());
            assertEq(d, kept);
            assertEq(t, at);
            _more(vaults[0], 1, true);
        }
    }

    function test_oneOddReadingIsOverWithTheNext() public {
        _start(1, 2_500e6);
        _open(korila, 0, 4000, 0);
        _first(alice, vaults[0], 20);
        (uint256 kept, uint256 cap) = (_depth(), vaults[0].maxTotalSupply());
        uint256[3] memory odd = [uint256(0), 1, 48];
        for (uint256 i; i < 3; i++) {
            _others(odd[i]);
            _readings(1);
            vm.clearMockedCalls();
            _more(vaults[0], 1, false);
            _readings(1);
            assertEq(_depth(), kept);
            assertApproxEqRel(vaults[0].maxTotalSupply(), cap, 1e12);
            _more(vaults[0], 1, true);
        }
    }

    /// more liquidity counts after a day of readings that all saw it, and then only as much as the lowest of them saw
    function test_depthRisesAfterADay() public {
        _start(1, 1e15);
        _open(korila, 0, 4000, 0);
        _first(alice, vaults[0], 20);
        (uint256 kept, uint256 cap) = (_depth(), vaults[0].maxTotalSupply());
        _others(kept * 10);
        _readings(47);
        assertEq(_depth(), kept);
        assertApproxEqRel(vaults[0].maxTotalSupply(), cap, 1e12);
        // it was gone once: the day starts again
        vm.clearMockedCalls();
        _readings(1);
        _others(kept * 10);
        _readings(20);
        _others(kept * 3);
        _readings(1);
        _others(kept * 10);
        _readings(27);
        assertEq(_depth(), kept);
        _readings(1);
        assertEq(_depth(), kept * 3);
        assertApproxEqRel(vaults[0].maxTotalSupply(), cap * 3, 1e12);
        // and it has to be there still
        vm.clearMockedCalls();
        assertApproxEqRel(vaults[0].maxTotalSupply(), cap, 1e12);
        // readings too far apart are no series
        _others(kept * 10);
        for (uint256 i; i < 8; i++) { _pass(6 hours + 1); _read(); }
        assertEq(_depth(), kept * 3);
    }

    /// less liquidity counts at once, and for good after a day
    function test_depthFallsForGoodAfterADay() public {
        _start(1, 1e15);
        _open(korila, 0, 4000, 0);
        _first(alice, vaults[0], 2);
        (uint256 kept, uint256 cap) = (_depth(), vaults[0].maxTotalSupply());
        _others(kept / 4);
        assertApproxEqRel(vaults[0].maxTotalSupply(), cap / 4, 1e12, "before anybody has read it");
        _readings(1);
        vm.clearMockedCalls();
        assertApproxEqRel(vaults[0].maxTotalSupply(), cap / 4, 1e12, "back for a moment: the last reading counts");
        _others(kept / 4);
        _readings(47);
        assertEq(_depth(), kept);
        _readings(1);
        assertEq(_depth(), kept / 4);
        // without any for a day: like a new pool, an hour is enough
        _others(0);
        _readings(49);
        assertEq(_depth(), 0);
        vm.clearMockedCalls();
        _readings(2);
        assertEq(vaults[0].maxTotalSupply(), 0);
        _readings(1);
        assertApproxEqRel(vaults[0].maxTotalSupply(), cap, 1e12);
    }

    /// a pool that starts with next to nothing: no record is too small to grow
    function test_aTinyFirstReadingIsOverAfterADay() public {
        _start(1, 2_500e6);
        vaults.push(PactolusVaultV9(payable(factory.createVault(korila, 4000))));
        _others(1);
        for (uint256 n; n < 8; n++) { _pass(15 minutes + 1); vm.prank(keeper); factory.check(address(vaults[0])); }
        factory.open(address(vaults[0]));
        assertEq(_depth(), 1);
        assertEq(vaults[0].maxTotalSupply(), 0);
        vm.clearMockedCalls();
        _readings(48);
        assertEq(vaults[0].maxTotalSupply(), 0);
        _readings(1);
        assertEq(_depth(), _seen());
        assertGt(vaults[0].maxTotalSupply(), 0);
    }

    /// a keeper that stops reading closes deposits after a while, and nothing else
    function test_oldReadingsDoNotCount() public {
        _start(1, 2_500e6);
        _open(korila, 0, 4000, 0);
        _first(alice, vaults[0], 20);
        _pass(5 hours);
        _more(vaults[0], 1, true);
        _pass(1 hours + 1);
        _more(vaults[0], 1, false);
        uint256 all = vaults[0].balanceOf(alice);
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        vaults[0].withdraw(all, 0, 0, alice);
        vm.revertToState(snap);
        _readings(1);
        _more(vaults[0], 1, true);
        // the keeper goes on reading while deposits are stopped
        vm.prank(keeper);
        factory.stopAll(true);
        _readings(13);
        _more(vaults[0], 1, false);
        vm.prank(admin);
        factory.stopAll(false);
        _more(vaults[0], 1, true);
    }

    /// withdrawals ask nobody: not the factory, not the pool's depth, not the keeper
    function test_withdrawalsAskForNoCap() public {
        _start(1, 2_500e6);
        _open(korila, 0, 4000, 0);
        _first(alice, vaults[0], 20);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        vm.etch(address(factory), hex"fe");
        uint256 all = vaults[0].balanceOf(alice);
        vm.prank(alice);
        vaults[0].withdraw(all, 0, 0, alice);
        assertEq(vaults[0].balanceOf(alice), 0);
    }

    /// tokens given to an open vault without holders do not close the others of the pool
    function test_aGiftToAnEmptyVaultLeavesTheOthersOpen() public {
        _start(10 ether, 1);
        _open(hype, 2000, 4000, 8000);
        _first(alice, vaults[0], 50);
        uint256 room = 10 ether - _value(vaults[0]);
        vm.deal(address(this), room);
        (bool ok,) = address(vaults[1]).call{value: room}("");
        assertTrue(ok);
        _readings(3);
        _more(vaults[0], 1, true);
        // the one that got them stays closed: they count in its own limit once it has holders
        vm.prank(bob);
        vm.expectRevert(PactolusVaultV9Base.CapExceeded.selector);
        vaults[1].deposit{value: 1 ether}(1 ether, 1e30, 0, bob);
    }
}
