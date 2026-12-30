// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OpenCheck} from "./OpenCheck.sol";
import {Test, console2} from "forge-std/Test.sol";
import {PactolusVaultV9, PactolusVaultV9Base, PactolusVaultV9Module} from "../../src/PactolusVaultV9.sol";
import {PactolusCommunityFactoryV9} from "../../src/PactolusCommunityFactoryV9.sol";
import {PactolusFactoryV9} from "../../src/PactolusFactoryV9.sol";
import {PactolusMathV9} from "../../src/PactolusMathV9.sol";
import {TickMath} from "../../src/lib/TickMath.sol";
import {PoolKey, IPoolManager, IStateView} from "../../src/interfaces/IUniswapV4.sol";
import {Ex, IERC20y} from "./PactolusV9Fork.t.sol";

/// Community vaults on the live Montra pools: HYPE/EQTR (base = HYPE, currency0), KORILA/USDC (base = USDC,
/// currency1, a Montra launch paired with USDC) and MONTRA/KNTQ (both allowlisted: base = KNTQ, currency1).
contract PactolusCommunityV9ForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant MONTRA_HOOK = 0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC;
    address constant TEMPLATE = 0x10B0292Fb853966d3039D80BbEF98B1A9507F55F;
    address constant EQTR = 0xBf9bbdcCA34FF3EdF640ced2d78Cc1B02b2382a9;
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    address constant MONTRA = 0x063F7Cc5339f92a5FD7BaF3D22233044FdA1F327;
    address constant KORILA = 0x0EA8F55e5F45028DC4aCD3b4b1452f2f61AE07c6;
    address constant PCTLS = 0xdcF07e937fc04aC32CA58d5C580753497451e4c0;
    address constant TREASURY = 0x4e431A0b9be857419C26bD6fFFC9966b9cB7a639;

    PactolusCommunityFactoryV9 factory;
    address admin = makeAddr("admin");
    address keeper = makeAddr("keeper");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    PoolKey eqtrKey = PoolKey(address(0), EQTR, 0x800000, 200, MONTRA_HOOK);
    PoolKey korilaKey = PoolKey(KORILA, USDC, 0x800000, 200, MONTRA_HOOK);
    PoolKey montraKey = PoolKey(MONTRA, KNTQ, 0x800000, 200, MONTRA_HOOK);

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"), 33_145_000); // pinned: the liquidity that sets the limits moves
        PactolusVaultV9 impl = new PactolusVaultV9(address(new PactolusVaultV9Module()));
        address[] memory bases = new address[](4);
        uint256[] memory caps = new uint256[](4);
        (bases[0], caps[0]) = (address(0), 40e18);      // HYPE
        (bases[1], caps[1]) = (USDC, 2_500e6);
        (bases[2], caps[2]) = (KNTQ, 14_000e18);
        (bases[3], caps[3]) = (MONTRA, 80_000e18);
        address[] memory templates = new address[](1);
        templates[0] = TEMPLATE;
        factory = new PactolusCommunityFactoryV9(
            PM, SV, address(impl), address(new PactolusMathV9(30)), MONTRA_HOOK, admin, keeper, TREASURY, 1000, 2500,
            1 days, bases, caps, templates, address(new OpenCheck())
        );
    }

    // ---------------------------------------------------------------- helpers
    function _follow(PactolusVaultV9 v, uint256 maxSteps) internal {
        for (uint256 i; i < maxSteps; i++) {
            vm.warp(vm.getBlockTimestamp() + 2 minutes + 1);
            (uint160 pool,) = v.sqrtPrice();
            uint160 ref = v.refSqrtPriceX96();
            uint160 next;
            if (pool >= ref) next = uint160(uint256(ref) * 10_024 / 10_000) < pool ? uint160(uint256(ref) * 10_024 / 10_000) : pool;
            else next = uint160(uint256(ref) * 9_976 / 10_000) > pool ? uint160(uint256(ref) * 9_976 / 10_000) : pool;
            vm.prank(keeper);
            v.postReferencePrice(next);
            if (next == pool) return;
        }
    }

    function _one(address a) internal pure returns (address[] memory l) { l = new address[](1); l[0] = a; }

    /// the checks before opening, with a fresh keeper reference each time (production: posted every few minutes)
    function _warm(PactolusVaultV9 v) internal {
        for (uint256 i; i < factory.CHECKS(); i++) {
            vm.warp(vm.getBlockTimestamp() + factory.CHECK_INTERVAL() + 1);
            _follow(v, 1);
            vm.prank(keeper);
            factory.check(address(v));
        }
    }

    /// the most the pool's own liquidity allows this vault, in base tokens (0 below the settle time)
    function _capValue(PactolusVaultV9 v) internal view returns (uint256) {
        return v.totalSupply() == 0 ? 0 : _valueInBase(v) * factory.capFor(address(v)) / v.totalSupply();
    }

    function _create(PoolKey memory k, address who) internal returns (PactolusVaultV9 v) {
        vm.prank(who);
        v = PactolusVaultV9(payable(factory.createVault(k, 4000)));
    }

    function _fund(address who, PactolusVaultV9 v) internal {
        vm.deal(who, 10_000 ether);
        address[4] memory ts = [EQTR, USDC, KNTQ, MONTRA];
        for (uint256 i; i < 4; i++) deal(ts[i], who, 1e30);
        deal(KORILA, who, 1e30);
        vm.startPrank(who);
        if (v.currency0() != address(0)) IERC20y(v.currency0()).approve(address(v), type(uint256).max);
        IERC20y(v.currency1()).approve(address(v), type(uint256).max);
        vm.stopPrank();
    }

    /// vault holdings in base-token units at the keeper reference price
    function _valueInBase(PactolusVaultV9 v) internal view returns (uint256) {
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        uint256 p = v.refSqrtPriceX96();
        if (factory.baseSideOf(address(v)) == 0) return t0 + t1 * (uint256(1) << 96) / p * (uint256(1) << 96) / p;
        return t1 + t0 * p / (uint256(1) << 96) * p / (uint256(1) << 96);
    }

    /// cap shares match `limit` worth of the base token at today's share value
    function _assertCap(PactolusVaultV9 v, uint256 limit, string memory what) internal view {
        uint256 expected = v.totalSupply() * limit / _valueInBase(v);
        assertApproxEqRel(v.maxTotalSupply(), expected, 0.02e18, what);
    }

    // ---------------------------------------------------------------- tests
    function test_montraDetection() public view {
        assertTrue(factory.isMontraToken(EQTR), "EQTR is a Montra launch");
        assertTrue(factory.isMontraToken(KORILA), "KORILA is a Montra launch");
        assertTrue(factory.isMontraToken(MONTRA), "MONTRA itself is a clone of the template");
        assertFalse(factory.isMontraToken(KNTQ), "KNTQ is not");
        assertTrue(factory.isMontraToken(PCTLS), "PCTLS launched on Montra too");
        assertFalse(factory.isMontraToken(address(SV)), "a non-clone contract");
        assertFalse(factory.isMontraToken(USDC));
        assertFalse(factory.isMontraToken(address(0)));
    }

    function test_anyoneCreatesOnLiveMontraPools() public {
        PactolusVaultV9 a = _create(eqtrKey, alice);
        PactolusVaultV9 b = _create(korilaKey, bob);
        PactolusVaultV9 c = _create(montraKey, alice);
        assertEq(factory.vaultCount(), 3);
        assertEq(factory.baseSideOf(address(a)), 0, "HYPE side");
        assertEq(factory.baseSideOf(address(b)), 1, "USDC side");
        assertEq(factory.baseSideOf(address(c)), 1, "KNTQ side");
        assertEq(factory.creatorOf(address(b)), bob);
        assertEq(factory.swapFeeOf(address(a)), 20_000);
        assertEq(factory.swapFeeOf(address(b)), 10_000);
        assertEq(factory.swapFeeOf(address(c)), 10_000, "both are base tokens: the one launched in this pool counts");
        assertEq(a.symbol(), "pcHYPE-EQTR");
        assertEq(b.name(), "Pactolus Community KORILA-USDC");
        assertEq(a.owner(), address(factory));
        assertEq(a.keeper(), keeper);
        assertEq(a.maxTotalSupply(), 0, "closed until open()");
        // one vault per pool and width; another width is fine
        vm.expectRevert(PactolusCommunityFactoryV9.Exists.selector);
        factory.createVault(eqtrKey, 4000);
        factory.createVault(eqtrKey, 8000);
    }

    function test_noFactoryWithoutACheck() public {
        address impl = factory.implementation(); address math = factory.pricer();
        vm.expectRevert(PactolusCommunityFactoryV9.BadConfig.selector);
        new PactolusCommunityFactoryV9(PM, SV, impl, math, MONTRA_HOOK, admin, keeper, TREASURY, 1000, 2500, 1 days,
            new address[](0), new uint256[](0), new address[](0), address(0));
    }

    function test_refusals() public {
        PoolKey memory k = eqtrKey;
        k.hooks = address(0);
        vm.expectRevert(PactolusCommunityFactoryV9.BadPool.selector);
        factory.createVault(k, 4000);
        // a non-Montra token against a base
        k = PoolKey(address(SV), USDC, 0x800000, 200, MONTRA_HOOK);
        vm.expectRevert(PactolusCommunityFactoryV9.NotMontraToken.selector);
        factory.createVault(k, 4000);
        // a Montra token against a token that is not a base
        k = PoolKey(EQTR, address(SV), 0x800000, 200, MONTRA_HOOK);
        vm.expectRevert(PactolusCommunityFactoryV9.NotMontraToken.selector);
        factory.createVault(k, 4000);
        // uninitialised pool
        k = PoolKey(address(0), EQTR, 0x800000, 60, MONTRA_HOOK);
        vm.expectRevert(PactolusCommunityFactoryV9.PoolNotInitialized.selector);
        factory.createVault(k, 4000);
        // bad widths
        vm.expectRevert(PactolusCommunityFactoryV9.BadConfig.selector);
        factory.createVault(eqtrKey, 600);
        vm.expectRevert(PactolusCommunityFactoryV9.BadConfig.selector);
        factory.createVault(eqtrKey, 4200);
    }

    function test_warmupThenOpenThenCapped() public {
        PactolusVaultV9 v = _create(eqtrKey, alice);
        _fund(alice, v);
        // closed: cap 0
        _follow(v, 1);
        vm.prank(alice);
        vm.expectRevert(PactolusVaultV9Base.CapExceeded.selector);
        v.deposit{value: 1 ether}(1 ether, 1e30, 0, alice);
        vm.expectRevert(PactolusCommunityFactoryV9.TooEarly.selector);
        factory.open(address(v));

        _warm(v);
        factory.open(address(v)); // anyone
        assertTrue(factory.opened(address(v)));
        uint256 cap = v.maxTotalSupply();
        assertGt(cap, 0);

        // ~20 HYPE worth (10 HYPE + the matching EQTR) goes in; the creator is capped like everyone
        vm.prank(alice);
        (uint256 s, uint256 a0, uint256 a1) = v.deposit{value: 2 ether}(2 ether, 1e30, 0, alice);
        assertGt(s, 0);
        console2.log("first deposit HYPE / EQTR", a0, a1);
        uint256 sized = _valueInBase(v) * cap / v.totalSupply();
        factory.syncCap(address(v));
        uint256 lim = _capValue(v);
        console2.log("cap in HYPE, sized when empty / now", sized, lim);
        assertLe(lim, 40e18 + 0.4e18, "never over the per-base limit");
        assertApproxEqRel(lim, sized, 0.02e18, "same limit before and after the first deposit");
        // more than the limit is refused, a part of it is not
        vm.prank(alice);
        vm.expectRevert(PactolusVaultV9Base.CapExceeded.selector);
        v.deposit{value: 100 ether}(100 ether, 1e29, 0, alice);

        // withdrawals always work
        uint256 bal = v.balanceOf(alice);
        vm.prank(alice);
        v.withdraw(bal, 0, 0, alice);
        assertEq(v.balanceOf(alice), 0);
    }

    function test_usdcAndKntqBases() public {
        PactolusVaultV9 b = _create(korilaKey, bob);
        PactolusVaultV9 c = _create(montraKey, bob);
        _fund(bob, b);
        _fund(bob, c);
        _warm(b);
        factory.open(address(b));
        _warm(c);
        factory.open(address(c));
        _follow(b, 1);
        vm.prank(bob);
        (uint256 sb,,) = b.deposit(1e30, 20e6, 0, bob);
        assertGt(sb, 0);
        vm.prank(bob);
        (uint256 sc,,) = c.deposit(1e30, 500e18, 0, bob);
        assertGt(sc, 0);
        factory.syncCap(address(b));
        factory.syncCap(address(c));
        console2.log("KORILA cap USDC, MONTRA cap KNTQ", _capValue(b), _capValue(c));
        assertGt(_capValue(b), 0);
        assertGt(_capValue(c), 0);
        assertLe(_capValue(b), 2_525e6);
        assertLe(_capValue(c), 14_140e18);
    }

    function test_checksNeedSettledPrice() public {
        PactolusVaultV9 v = _create(eqtrKey, alice);
        Ex t = new Ex(PM, eqtrKey);
        vm.deal(address(t), 1_000_000 ether);
        vm.warp(vm.getBlockTimestamp() + factory.CHECK_INTERVAL() + 1);
        _follow(v, 1);
        t.swap(true, 2_000 ether);
        vm.expectRevert(PactolusCommunityFactoryV9.NotSettled.selector);
        factory.check(address(v));
        assertFalse(factory.replaceable(address(v)), "a short move does not cost the vault its place");
        vm.expectRevert(PactolusCommunityFactoryV9.Exists.selector);
        factory.createVault(eqtrKey, 4000);
    }

    function test_checksNeedFreshReference() public {
        PactolusVaultV9 v = _create(eqtrKey, alice);
        vm.warp(vm.getBlockTimestamp() + factory.WARMUP() + 1); // no keeper post since creation
        vm.expectRevert(PactolusCommunityFactoryV9.StaleReference.selector);
        factory.check(address(v));
        vm.expectRevert(PactolusCommunityFactoryV9.TooEarly.selector);
        factory.open(address(v));
    }

    function test_checksAreSpacedAndExpire() public {
        PactolusVaultV9 v = _create(eqtrKey, alice);
        vm.warp(vm.getBlockTimestamp() + factory.CHECK_INTERVAL() + 1);
        _follow(v, 1);
        factory.check(address(v));
        vm.expectRevert(PactolusCommunityFactoryV9.TooEarly.selector);
        factory.check(address(v));
        vm.warp(vm.getBlockTimestamp() + factory.CHECK_GAP() + 1);
        _follow(v, 1);
        factory.check(address(v));
        (,, uint8 good,) = factory.warmup(address(v));
        assertEq(good, 1, "a gap starts the count again");
        // seven more, then a long pause before opening: refused until counted again
        for (uint256 i; i < 7; i++) {
            vm.warp(vm.getBlockTimestamp() + factory.CHECK_INTERVAL() + 1);
            _follow(v, 1);
            factory.check(address(v));
        }
        vm.warp(vm.getBlockTimestamp() + factory.CHECK_GAP() + 1);
        _follow(v, 1);
        vm.expectRevert(PactolusCommunityFactoryV9.TooEarly.selector);
        factory.open(address(v));
    }

    function test_movedOrAbandonedVaultIsReplaced() public {
        PactolusVaultV9 v = _create(eqtrKey, alice);
        Ex t = new Ex(PM, eqtrKey);
        vm.deal(address(t), 1_000_000 ether);
        t.swap(true, 300 ether);
        _follow(v, 400); // the reference follows the new market price out of the band
        assertTrue(factory.replaceable(address(v)));
        factory.check(address(v));
        PactolusVaultV9 w = _create(eqtrKey, bob);
        assertEq(factory.vaultFor(v.poolId(), 4000), address(w));
        vm.expectRevert(PactolusCommunityFactoryV9.BadConfig.selector);
        factory.check(address(v));
        vm.expectRevert(PactolusCommunityFactoryV9.BadConfig.selector);
        factory.open(address(v));
        assertEq(v.maxTotalSupply(), 0);
        // nobody opens the new one for a day
        vm.warp(vm.getBlockTimestamp() + factory.STALE_AFTER() + 1);
        PactolusVaultV9 x = _create(eqtrKey, alice);
        assertEq(factory.vaultFor(v.poolId(), 4000), address(x));
        // an open vault keeps its place
        _warm(x);
        factory.open(address(x));
        vm.warp(vm.getBlockTimestamp() + 30 days);
        assertFalse(factory.replaceable(address(x)));
    }

    function test_vaultsOfOnePoolShareTheLimit() public {
        PactolusVaultV9 a = _create(eqtrKey, alice);
        vm.prank(alice);
        PactolusVaultV9 b = PactolusVaultV9(payable(factory.createVault(eqtrKey, 8000)));
        _fund(alice, a);
        _fund(alice, b);
        for (uint256 i; i < 8; i++) {
            vm.warp(vm.getBlockTimestamp() + factory.CHECK_INTERVAL() + 1);
            _follow(a, 1);
            uint160 p = a.refSqrtPriceX96();
            vm.prank(keeper);
            b.postReferencePrice(p);
            vm.prank(keeper);
            factory.check(address(a));
            vm.prank(keeper);
            factory.check(address(b));
        }
        factory.open(address(a));
        factory.open(address(b));
        uint256 before = factory.capFor(address(b));
        // fill the first one close to its cap
        vm.prank(alice);
        a.deposit{value: 10 ether}(10 ether, 1e30, 0, alice);
        factory.syncCap(address(b));
        assertLt(b.maxTotalSupply(), before * 9 / 10, "the second vault has less room");
        assertEq(factory.openVaults(a.poolId()).length, 2);
        assertGt(b.maxTotalSupply(), 0);
        vm.prank(admin);
        vm.expectRevert(PactolusCommunityFactoryV9.BadConfig.selector);
        factory.track(address(a)); // already counted
        // an official vault on the pool counts too
        address[] memory hooks = new address[](1);
        hooks[0] = MONTRA_HOOK;
        PactolusFactoryV9 off = new PactolusFactoryV9(
            PM, SV, factory.implementation(), factory.pricer(), admin, keeper, TREASURY, 1000, 2500, type(uint256).max, 1 days, hooks, address(new OpenCheck())
        );
        PactolusVaultV9 o = PactolusVaultV9(payable(off.createVault(eqtrKey, 4000)));
        _fund(bob, o);
        vm.prank(bob);
        o.deposit{value: 5 ether}(5 ether, 1e30, 0, bob);
        vm.expectRevert(PactolusCommunityFactoryV9.NotAdmin.selector);
        factory.track(address(o));
        before = b.maxTotalSupply();
        vm.prank(admin);
        factory.track(address(o));
        factory.syncCap(address(b));
        assertLt(b.maxTotalSupply(), before, "tracked vault takes room");
    }

    function test_liquidityAddedForAMomentDoesNotRaiseTheCap() public {
        PactolusVaultV9 v = _create(eqtrKey, alice);
        _warm(v);
        factory.open(address(v));
        (uint128 d0,,) = factory.depthOf(v.poolId());
        uint256 cap = v.maxTotalSupply();
        // ten times the liquidity appears
        vm.mockCall(address(SV), abi.encodeWithSelector(IStateView.getLiquidity.selector, v.poolId()), abi.encode(uint128(d0) * 20));
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        _follow(v, 1);
        factory.syncCap(address(v));
        (uint128 d1,,) = factory.depthOf(v.poolId());
        assertEq(d1, d0);
        assertApproxEqRel(v.maxTotalSupply(), cap, 0.02e18);
        vm.prank(keeper);
        factory.syncCap(address(v));
        (d1,,) = factory.depthOf(v.poolId());
        assertEq(d1, d0, "the keeper's first look at it neither");
        assertApproxEqRel(v.maxTotalSupply(), cap, 0.02e18);
        vm.clearMockedCalls();
        // liquidity that leaves counts at once
        vm.mockCall(address(SV), abi.encodeWithSelector(IStateView.getLiquidity.selector, v.poolId()), abi.encode(uint128(0)));
        assertEq(v.maxTotalSupply(), 0);
    }

    function test_openingWithoutTheKeepersMeasurementLeavesTheCapAtZero() public {
        PactolusVaultV9 v = _create(eqtrKey, alice);
        for (uint256 i; i < 8; i++) {
            vm.warp(vm.getBlockTimestamp() + factory.CHECK_INTERVAL() + 1);
            _follow(v, 1);
            factory.check(address(v)); // anyone
        }
        factory.open(address(v));
        assertEq(v.maxTotalSupply(), 0);
        vm.prank(keeper);
        factory.syncCap(address(v));
        assertEq(v.maxTotalSupply(), 0, "seen once");
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _follow(v, 1);
        vm.prank(keeper);
        factory.syncCap(address(v));
        assertGt(v.maxTotalSupply(), 0, "seen again after an hour");
    }

    /// the cap can be brought down wherever the vault takes deposits, also with the pool a little off the reference
    function test_capFollowsWhereverDepositsWork() public {
        PactolusVaultV9 v = _create(eqtrKey, alice);
        _fund(alice, v);
        _warm(v);
        factory.open(address(v));
        uint256 cap = v.maxTotalSupply();
        (uint128 d0,,) = factory.depthOf(v.poolId());
        (uint160 p, int24 tick) = v.sqrtPrice();
        uint160 off = uint160(uint256(p) * 10_060 / 10_000); // 1.2% in price
        vm.mockCall(address(SV), abi.encodeWithSelector(IStateView.getSlot0.selector, v.poolId()), abi.encode(off, tick + 120, uint24(0), uint24(0)));
        vm.mockCall(address(SV), abi.encodeWithSelector(IStateView.getLiquidity.selector, v.poolId()), abi.encode(d0 / 4));
        factory.syncCap(address(v));
        assertLt(v.maxTotalSupply(), cap / 2);
        off = uint160(uint256(p) * 10_100 / 10_000);         // 2%: no deposits, no sync
        vm.mockCall(address(SV), abi.encodeWithSelector(IStateView.getSlot0.selector, v.poolId()), abi.encode(off, tick + 200, uint24(0), uint24(0)));
        vm.expectRevert(PactolusCommunityFactoryV9.NotSettled.selector);
        factory.syncCap(address(v));
        vm.prank(alice);
        vm.expectRevert(PactolusVaultV9Base.PriceDeviation.selector);
        v.deposit{value: 1 ether}(1 ether, 1e30, 0, alice);
    }

    function test_stopClosesDepositsOnly() public {
        PactolusVaultV9 v = _create(eqtrKey, alice);
        _fund(alice, v);
        _warm(v);
        factory.open(address(v));
        vm.prank(alice);
        v.deposit{value: 1 ether}(1 ether, 1e29, 0, alice);
        address[] memory list = new address[](1);
        list[0] = address(v);
        vm.prank(bob);
        vm.expectRevert(PactolusCommunityFactoryV9.NotAdmin.selector);
        factory.stop(list, true);
        vm.prank(keeper);
        factory.stop(list, true);
        assertEq(v.maxTotalSupply(), 0);
        factory.syncCap(address(v)); // anyone, but it stays closed
        assertEq(v.maxTotalSupply(), 0);
        vm.prank(alice);
        vm.expectRevert(PactolusVaultV9Base.CapExceeded.selector);
        v.deposit{value: 1 ether}(1 ether, 1e29, 0, alice);
        // half out while stopped
        uint256 half = v.balanceOf(alice) / 2;
        vm.prank(alice);
        v.withdraw(half, 0, 0, alice);
        // the keeper can stop but not resume
        vm.prank(keeper);
        vm.expectRevert(PactolusCommunityFactoryV9.NotAdmin.selector);
        factory.stop(list, false);
        vm.prank(admin);
        factory.stop(list, false);
        factory.syncCap(address(v));
        assertGt(v.maxTotalSupply(), 0);
        // everything
        vm.prank(keeper);
        factory.stopAll(true);
        assertEq(v.maxTotalSupply(), 0);
        vm.expectRevert(PactolusCommunityFactoryV9.IsStopped.selector);
        factory.createVault(eqtrKey, 8000);
        uint256 rest = v.balanceOf(alice);
        vm.prank(alice);
        v.withdraw(rest, 0, 0, alice);
        assertEq(v.balanceOf(alice), 0);
    }

    /// the post that a vault starts with is the pool's own price, not the keeper's
    function test_checksNeedAPostOfTheKeeper() public {
        PactolusVaultV9 v = _create(eqtrKey, alice);
        vm.warp(vm.getBlockTimestamp() + factory.CHECK_INTERVAL());
        vm.expectRevert(PactolusCommunityFactoryV9.StaleReference.selector);
        factory.check(address(v));
        _follow(v, 1);
        factory.check(address(v));
        (,, uint8 good,) = factory.warmup(address(v));
        assertEq(good, 1);
    }

    /// without the second key's price at the reference nothing counts and nothing opens
    function test_checksNeedTheSecondKey() public {
        PactolusVaultV9 v = _create(eqtrKey, alice);
        vm.warp(vm.getBlockTimestamp() + factory.CHECK_INTERVAL() + 1);
        _follow(v, 1);
        bytes memory ask = abi.encodeCall(OpenCheck.checkFor, (address(v), v.refSqrtPriceX96()));
        vm.mockCallRevert(factory.priceCheck(), ask, "no");
        vm.expectRevert(bytes("no"));
        factory.check(address(v));
        vm.clearMockedCalls();
        _warm(v);
        ask = abi.encodeCall(OpenCheck.checkFor, (address(v), v.refSqrtPriceX96()));
        vm.mockCallRevert(factory.priceCheck(), ask, "no");
        vm.expectRevert(bytes("no"));
        factory.open(address(v));
        vm.clearMockedCalls();
        factory.open(address(v));
        assertTrue(factory.opened(address(v)));
    }

    /// more good checks than needed do not run over
    function test_manyChecksStayGood() public {
        PactolusVaultV9 v = _create(eqtrKey, alice);
        for (uint256 i; i < 300; i++) {
            vm.warp(vm.getBlockTimestamp() + factory.CHECK_INTERVAL() + 1);
            _follow(v, 1);
            if (block.timestamp > factory.createdAt(address(v)) + factory.STALE_AFTER()) break;
            factory.check(address(v));
        }
        (,, uint8 good,) = factory.warmup(address(v));
        assertEq(good, factory.CHECKS());
        assertEq(factory.vaultFor(v.poolId(), 4000), address(v));
    }

    /// a reference outside the band is recorded at once, also while the pool is away from it
    function test_leftBandIsRecordedWhilePoolMoves() public {
        PactolusVaultV9 v = _create(eqtrKey, alice);
        Ex t = new Ex(PM, eqtrKey);
        vm.deal(address(t), 1_000_000 ether);
        t.swap(true, 300 ether);
        _follow(v, 400);
        assertTrue(factory.replaceable(address(v)));
        t.swap(true, 300 ether);
        factory.check(address(v));
        (,,, bool rejected) = factory.warmup(address(v));
        assertTrue(rejected);
    }

    /// near its edges a vault cannot place its liquidity: it neither counts nor opens there, and can be replaced
    function test_referenceMustLieInsideTheRange() public {
        vm.prank(alice);
        PactolusVaultV9 v = PactolusVaultV9(payable(factory.createVault(eqtrKey, 2000)));
        _warm(v);
        assertFalse(factory.replaceable(address(v)));
        (, int24 at) = v.sqrtPrice();
        int24 edge = v.lower() + v.edgeTicks();
        for (uint256 i; i < 2; i++) {
            // the keeper's price a tick to either side of the edge; the band around the start is wider than this range
            uint160 p = TickMath.getSqrtPriceAtTick(i == 0 ? edge : edge - 1);
            vm.mockCall(address(v), abi.encodeWithSelector(v.refSqrtPriceX96.selector), abi.encode(p));
            assertEq(factory.replaceable(address(v)), i == 1);
        }
        vm.expectRevert(PactolusCommunityFactoryV9.NotSettled.selector);
        factory.open(address(v));
        factory.check(address(v));
        vm.clearMockedCalls();
        vm.expectRevert(PactolusCommunityFactoryV9.BadConfig.selector);
        factory.open(address(v));
        assertGt(at, edge);
        vm.prank(bob);
        assertTrue(factory.createVault(eqtrKey, 2000) != address(v));
    }

    function test_trackedVaultCanBeTakenOff() public {
        PactolusVaultV9 v = _create(eqtrKey, alice);
        PactolusFactoryV9 f = new PactolusFactoryV9(PM, SV, factory.implementation(), factory.pricer(), admin, keeper, TREASURY, 1000, 2500, 0,
            1 days, _one(MONTRA_HOOK), factory.priceCheck());
        address w = f.createVault(eqtrKey, 4000);
        bytes32 id = v.poolId();
        vm.prank(alice);
        vm.expectRevert(PactolusCommunityFactoryV9.NotAdmin.selector);
        factory.proposeUntrack(id, address(v));
        vm.startPrank(admin);
        factory.track(w);
        assertEq(factory.trackedVaults(id).length, 1);
        factory.proposeUntrack(id, w);
        vm.expectRevert(PactolusCommunityFactoryV9.NotReady.selector);
        factory.applyUntrack();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        factory.applyUntrack();
        assertEq(factory.trackedVaults(id).length, 0);
        vm.expectRevert(PactolusCommunityFactoryV9.NotReady.selector);
        factory.applyUntrack();
        factory.proposeUntrack(id, w);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.expectRevert(PactolusCommunityFactoryV9.BadConfig.selector); // not on the list any more
        factory.applyUntrack();
        vm.stopPrank();
    }

    function test_keeperOfTheFactoryIsReplacedInOrder() public {
        PactolusVaultV9 v = _create(eqtrKey, alice);
        vm.prank(bob);
        vm.expectRevert(PactolusCommunityFactoryV9.NotAdmin.selector);
        factory.removeKeeper();
        vm.prank(admin);
        factory.proposeVaultKeeper(address(v)); // the old one, before anything was noticed
        vm.prank(admin);
        factory.removeKeeper();
        vm.prank(keeper);
        vm.expectRevert(PactolusCommunityFactoryV9.NotAdmin.selector);
        factory.stopAll(true);
        vm.expectRevert(PactolusCommunityFactoryV9.BadConfig.selector);
        factory.createVault(eqtrKey, 8000);
        address next = makeAddr("next keeper");
        vm.startPrank(admin);
        vm.expectRevert(PactolusCommunityFactoryV9.BadConfig.selector);
        factory.proposeVaultKeeper(address(v));
        factory.proposeKeeper(next);
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        vm.expectRevert(PactolusCommunityFactoryV9.BadConfig.selector); // it would bring the old one back
        factory.applyVaultKeeper(address(v));
        factory.applyKeeper();
        vm.expectRevert(PactolusCommunityFactoryV9.BadConfig.selector);
        factory.applyVaultKeeper(address(v));
        factory.proposeVaultKeeper(address(v));
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        factory.applyVaultKeeper(address(v));
        vm.stopPrank();
        assertEq(v.keeper(), next);
        assertEq(PactolusVaultV9(payable(factory.createVault(eqtrKey, 8000))).keeper(), next);
    }

    function test_adminIsTimelockedAndLimited() public {
        PactolusVaultV9 v = _create(eqtrKey, alice);
        vm.expectRevert(PactolusCommunityFactoryV9.NotAdmin.selector);
        factory.proposeBase(PCTLS, 1e24);
        // new base (e.g. a tokenized-stock pair token) after the delay
        vm.prank(admin);
        factory.proposeBase(PCTLS, 1e24);
        vm.prank(admin);
        vm.expectRevert(PactolusCommunityFactoryV9.NotReady.selector);
        factory.applyBase();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(admin);
        factory.applyBase();
        assertEq(factory.baseCap(PCTLS), 1e24);
        // safety: keeper revoked at once, withdrawals keep working
        vm.prank(admin);
        factory.revokeKeeper(address(v));
        assertEq(v.keeper(), address(0));
        // the factory itself cannot be called as owner by anyone else
        vm.prank(alice);
        vm.expectRevert(PactolusVaultV9Base.NotOwner.selector);
        PactolusVaultV9Module(payable(address(v))).setCap(type(uint256).max);
    }
}
