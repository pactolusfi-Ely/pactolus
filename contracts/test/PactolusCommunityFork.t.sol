// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {PactolusVaultV8, PactolusVaultV8Base, PactolusVaultV8Module} from "../src/PactolusVaultV8.sol";
import {PactolusCommunityFactory} from "../src/PactolusCommunityFactory.sol";
import {PactolusMathV7} from "../src/PactolusMathV7.sol";
import {PoolKey, IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";
import {Ex, IERC20y} from "./PactolusV8Fork.t.sol";

/// Community vaults on the live Montra pools: HYPE/EQTR (base = HYPE, currency0), KORILA/USDC (base = USDC,
/// currency1, a Montra launch paired with USDC) and MONTRA/KNTQ (both allowlisted: base = KNTQ, currency1).
contract PactolusCommunityForkTest is Test {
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

    PactolusCommunityFactory factory;
    address admin = makeAddr("admin");
    address keeper = makeAddr("keeper");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    PoolKey eqtrKey = PoolKey(address(0), EQTR, 0x800000, 200, MONTRA_HOOK);
    PoolKey korilaKey = PoolKey(KORILA, USDC, 0x800000, 200, MONTRA_HOOK);
    PoolKey montraKey = PoolKey(MONTRA, KNTQ, 0x800000, 200, MONTRA_HOOK);

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"));
        PactolusVaultV8 impl = new PactolusVaultV8(address(new PactolusVaultV8Module()));
        address[] memory bases = new address[](4);
        uint256[] memory caps = new uint256[](4);
        (bases[0], caps[0]) = (address(0), 40e18);      // HYPE
        (bases[1], caps[1]) = (USDC, 2_500e6);
        (bases[2], caps[2]) = (KNTQ, 14_000e18);
        (bases[3], caps[3]) = (MONTRA, 80_000e18);
        address[] memory templates = new address[](1);
        templates[0] = TEMPLATE;
        factory = new PactolusCommunityFactory(
            PM, SV, address(impl), address(new PactolusMathV7()), MONTRA_HOOK, admin, keeper, TREASURY, 1000, 2500,
            1 days, bases, caps, templates
        );
    }

    // ---------------------------------------------------------------- helpers
    function _follow(PactolusVaultV8 v, uint256 maxSteps) internal {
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

    /// past the warm-up with a fresh keeper reference (the keeper posts every few minutes in production)
    function _warm(PactolusVaultV8 v) internal {
        vm.warp(vm.getBlockTimestamp() + factory.WARMUP() + 1);
        _follow(v, 1);
    }

    function _create(PoolKey memory k, address who) internal returns (PactolusVaultV8 v) {
        vm.prank(who);
        v = PactolusVaultV8(payable(factory.createVault(k, 4000)));
    }

    function _fund(address who, PactolusVaultV8 v) internal {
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
    function _valueInBase(PactolusVaultV8 v) internal view returns (uint256) {
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        uint256 p = v.refSqrtPriceX96();
        if (factory.baseSideOf(address(v)) == 0) return t0 + t1 * (uint256(1) << 96) / p * (uint256(1) << 96) / p;
        return t1 + t0 * p / (uint256(1) << 96) * p / (uint256(1) << 96);
    }

    /// cap shares match `limit` worth of the base token at today's share value
    function _assertCap(PactolusVaultV8 v, uint256 limit, string memory what) internal view {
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
        PactolusVaultV8 a = _create(eqtrKey, alice);
        PactolusVaultV8 b = _create(korilaKey, bob);
        PactolusVaultV8 c = _create(montraKey, alice);
        assertEq(factory.vaultCount(), 3);
        assertEq(factory.baseSideOf(address(a)), 0, "HYPE side");
        assertEq(factory.baseSideOf(address(b)), 1, "USDC side");
        assertEq(factory.baseSideOf(address(c)), 1, "KNTQ side");
        assertEq(factory.creatorOf(address(b)), bob);
        assertEq(a.symbol(), "pcHYPE-EQTR");
        assertEq(b.name(), "Pactolus Community KORILA-USDC");
        assertEq(a.owner(), address(factory));
        assertEq(a.keeper(), keeper);
        assertEq(a.maxTotalSupply(), 0, "closed until open()");
        // one vault per pool and width; another width is fine
        vm.expectRevert(PactolusCommunityFactory.Exists.selector);
        factory.createVault(eqtrKey, 4000);
        factory.createVault(eqtrKey, 8000);
    }

    function test_refusals() public {
        PoolKey memory k = eqtrKey;
        k.hooks = address(0);
        vm.expectRevert(PactolusCommunityFactory.BadPool.selector);
        factory.createVault(k, 4000);
        // a non-Montra token against a base
        k = PoolKey(address(SV), USDC, 0x800000, 200, MONTRA_HOOK);
        vm.expectRevert(PactolusCommunityFactory.NotMontraToken.selector);
        factory.createVault(k, 4000);
        // a Montra token against a token that is not a base
        k = PoolKey(EQTR, address(SV), 0x800000, 200, MONTRA_HOOK);
        vm.expectRevert(PactolusCommunityFactory.NotMontraToken.selector);
        factory.createVault(k, 4000);
        // uninitialised pool
        k = PoolKey(address(0), EQTR, 0x800000, 60, MONTRA_HOOK);
        vm.expectRevert(PactolusCommunityFactory.PoolNotInitialized.selector);
        factory.createVault(k, 4000);
        // bad widths
        vm.expectRevert(PactolusCommunityFactory.BadConfig.selector);
        factory.createVault(eqtrKey, 600);
        vm.expectRevert(PactolusCommunityFactory.BadConfig.selector);
        factory.createVault(eqtrKey, 4200);
    }

    function test_warmupThenOpenThenCapped() public {
        PactolusVaultV8 v = _create(eqtrKey, alice);
        _fund(alice, v);
        // closed: cap 0
        _follow(v, 1);
        vm.prank(alice);
        vm.expectRevert(PactolusVaultV8Base.CapExceeded.selector);
        v.deposit{value: 1 ether}(1 ether, 1e30, 0, alice);
        vm.expectRevert(PactolusCommunityFactory.TooEarly.selector);
        factory.open(address(v));

        _warm(v);
        factory.open(address(v)); // anyone
        assertTrue(factory.opened(address(v)));
        uint256 cap = v.maxTotalSupply();
        assertGt(cap, 0);

        // ~20 HYPE worth (10 HYPE + the matching EQTR) goes in; the creator is capped like everyone
        vm.prank(alice);
        (uint256 s, uint256 a0, uint256 a1) = v.deposit{value: 10 ether}(10 ether, 1e30, 0, alice);
        assertGt(s, 0);
        console2.log("first deposit HYPE / EQTR", a0, a1);
        console2.log("value in HYPE", _valueInBase(v));
        _assertCap(v, 40e18, "empty-vault cap = 40 HYPE worth");
        factory.syncCap(address(v));
        _assertCap(v, 40e18, "resynced cap = 40 HYPE worth");
        // another ~30 HYPE worth is over the limit
        vm.prank(alice);
        vm.expectRevert(PactolusVaultV8Base.CapExceeded.selector);
        v.deposit{value: 15 ether}(15 ether, a1 * 3 / 2, 0, alice);
        // ~10 HYPE worth more still fits
        vm.prank(alice);
        v.deposit{value: 5 ether}(5 ether, a1 / 2, 0, alice);

        // withdrawals always work
        uint256 bal = v.balanceOf(alice);
        vm.prank(alice);
        v.withdraw(bal, 0, 0, alice);
        assertEq(v.balanceOf(alice), 0);
    }

    function test_usdcAndKntqBases() public {
        PactolusVaultV8 b = _create(korilaKey, bob);
        PactolusVaultV8 c = _create(montraKey, bob);
        _fund(bob, b);
        _fund(bob, c);
        _warm(b);
        _follow(c, 1);
        factory.open(address(b));
        factory.open(address(c));
        // ~1,000 USDC worth in (limit 2,500)
        vm.prank(bob);
        (uint256 sb,,) = b.deposit(1e30, 500e6, 0, bob);
        assertGt(sb, 0);
        _assertCap(b, 2_500e6, "USDC cap 2,500 (empty-vault sizing)");
        factory.syncCap(address(b));
        _assertCap(b, 2_500e6, "USDC cap 2,500");
        // ~5,000 KNTQ worth in (limit 14,000)
        vm.prank(bob);
        (uint256 sc,,) = c.deposit(1e30, 3_000e18, 0, bob);
        assertGt(sc, 0);
        _assertCap(c, 14_000e18, "KNTQ cap 14,000 (empty-vault sizing)");
        factory.syncCap(address(c));
        _assertCap(c, 14_000e18, "KNTQ cap 14,000");
    }

    function test_openRefusedWhilePricePushed() public {
        PactolusVaultV8 v = _create(eqtrKey, alice);
        Ex t = new Ex(PM, eqtrKey);
        vm.deal(address(t), 1_000_000 ether);
        vm.warp(vm.getBlockTimestamp() + factory.WARMUP() + 1);
        t.swap(true, 2_000 ether); // push EQTR up hard
        (uint160 pool,) = v.sqrtPrice();
        console2.log("pool vs anchor bps", uint256(pool) * 10_000 / v.anchorSqrtPriceX96());
        _follow(v, 1);
        vm.expectRevert(PactolusCommunityFactory.PriceOffAnchor.selector);
        factory.open(address(v));
    }

    function test_openNeedsFreshReference() public {
        PactolusVaultV8 v = _create(eqtrKey, alice);
        vm.warp(vm.getBlockTimestamp() + factory.WARMUP() + 1); // no keeper post since creation
        vm.expectRevert(PactolusCommunityFactory.StaleReference.selector);
        factory.open(address(v));
    }

    function test_adminIsTimelockedAndLimited() public {
        PactolusVaultV8 v = _create(eqtrKey, alice);
        vm.expectRevert(PactolusCommunityFactory.NotAdmin.selector);
        factory.proposeBase(PCTLS, 1e24);
        // new base (e.g. a tokenized-stock pair token) after the delay
        vm.prank(admin);
        factory.proposeBase(PCTLS, 1e24);
        vm.prank(admin);
        vm.expectRevert(PactolusCommunityFactory.NotReady.selector);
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
        vm.expectRevert(PactolusVaultV8Base.NotOwner.selector);
        PactolusVaultV8Module(payable(address(v))).setCap(type(uint256).max);
    }
}
