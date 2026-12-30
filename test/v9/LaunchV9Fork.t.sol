// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {PactolusVaultV9, PactolusVaultV9Base, PactolusVaultV9Module} from "../../src/PactolusVaultV9.sol";
import {PactolusFactoryV9} from "../../src/PactolusFactoryV9.sol";
import {PactolusCheckV9} from "../../src/PactolusCheckV9.sol";
import {PactolusFactoryNestV9} from "../../src/PactolusFactoryNestV9.sol";
import {PactolusCommunityFactoryV9} from "../../src/PactolusCommunityFactoryV9.sol";
import {PactolusMathV9} from "../../src/PactolusMathV9.sol";
import {PactolusExitsV9} from "../../src/PactolusExitsV9.sol";
import {PactolusFeeRouterV3} from "../../src/PactolusFeeRouterV3.sol";
import {DeployFeeRouterV3} from "../../script/DeployFeeRouterV3.s.sol";
import {DeployV9} from "../../script/DeployV9.s.sol";
import {OpenVaultV9, IFactoryOpen} from "../../script/OpenVaultV9.s.sol";
import {PactolusOracleV9, IPriceFeed} from "../../src/PactolusOracleV9.sol";
import {DeployExitsV9} from "../../script/DeployExitsV9.s.sol";
import {PoolKey, IPoolManager, IStateView} from "../../src/interfaces/IUniswapV4.sol";
import {Ex, IERC20y} from "./PactolusV9Fork.t.sol";

/// Everything of the launch in one place, in the order of deployment: fee router (it is the vaults' fee recipient), V9
/// factories, stop orders (the factories are fixed there).
contract LaunchV9ForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;
    address constant EQTR = 0xBf9bbdcCA34FF3EdF640ced2d78Cc1B02b2382a9;
    address constant MONTRA_HOOK = 0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC;
    address constant TEMPLATE = 0x10B0292Fb853966d3039D80BbEF98B1A9507F55F;
    address constant NEST_HOOK = 0xBA9D1F542E82289aA658049Aaa8C575340D43DE3;
    address constant NEST_HOOK_FACTORY = 0x24c1E5076230a496083a23D7c00482D982A06171;
    address constant STAKING = 0xcFBAC9C54005E0A9d548FD5a5F4bBB717c9FAC40;
    address constant OWNER = 0x597FB5287704F05Fe9A658382E06C75233483054;

    PactolusFeeRouterV3 router;
    PactolusFactoryV9 factory;
    PactolusFactoryNestV9 nest;
    PactolusCommunityFactoryV9 community;
    PactolusExitsV9 exits;
    PactolusCheckV9 chk;
    bool silent; // the second key posts no prices
    address signer = makeAddr("signer");
    address keeper = makeAddr("keeper");
    address communityKeeper = makeAddr("community keeper");
    address confirmer = makeAddr("confirmer");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"), 29_291_515); // pinned: pools move
        DeployFeeRouterV3 dr = new DeployFeeRouterV3();
        // prices at the pinned block, with HYPE at $64
        dr.setPrices("64", ["0.1962437131", "0.0001936716", "0.0136038105", "0.0005581315", "0.0007510808", "383.2401509458", "725.6104207191"]);
        bool[7] memory none;
        router = new PactolusFeeRouterV3(PM, SV, STAKING, WHYPE, 0, OWNER, 3 days, dr.bounded(none));
        address impl = address(new PactolusVaultV9(address(new PactolusVaultV9Module())));
        address math = address(new PactolusMathV9(30));
        (address[] memory hooks, address[] memory bases, uint256[] memory caps, address[] memory templates) =
            (new address[](1), new address[](2), new uint256[](2), new address[](1));
        (hooks[0], bases[1], caps[0], caps[1], templates[0]) = (MONTRA_HOOK, USDC, 40e18, 2_500e6, TEMPLATE);
        chk = new PactolusCheckV9(OWNER, signer, address(0), 1 days, 15 minutes, 100);
        factory = new PactolusFactoryV9(PM, SV, impl, math, OWNER, keeper, address(router), 1000, 2500, type(uint256).max, 1 days, hooks, address(chk));
        nest = new PactolusFactoryNestV9(PM, SV, impl, math, OWNER, keeper, address(router), 1000, 2500, type(uint256).max, 1 days, NEST_HOOK, address(chk), NEST_HOOK_FACTORY);
        community = new PactolusCommunityFactoryV9(
            PM, SV, impl, math, MONTRA_HOOK, OWNER, communityKeeper, address(router), 1000, 2500, 1 days, bases, caps, templates, address(chk));

        address[] memory f = _factories();
        DeployExitsV9 d = new DeployExitsV9();
        d.checkFactories(f, OWNER);
        d.checkConfirmer(f, confirmer);
        vm.expectRevert("confirmer: also posts prices");
        d.checkConfirmer(f, signer);
        exits = new PactolusExitsV9(PM, SV, f, new address[](0), new uint256[](0), confirmer);
    }

    function _factories() internal view returns (address[] memory f) {
        f = new address[](3);
        (f[0], f[1], f[2]) = (address(factory), address(nest), address(community));
    }

    // ---------------------------------------------------------------- helpers
    function _fund(address who, PactolusVaultV9 v) internal {
        vm.deal(who, 1e26);
        (address c0, address c1) = (v.currency0(), v.currency1());
        if (c0 != address(0)) deal(c0, who, 1e32);
        deal(c1, who, 1e32);
        vm.startPrank(who);
        if (c0 != address(0)) IERC20y(c0).approve(address(v), type(uint256).max);
        IERC20y(c1).approve(address(v), type(uint256).max);
        v.approve(address(exits), type(uint256).max);
        vm.stopPrank();
    }

    function _post(PactolusVaultV9 v) internal {
        vm.warp(vm.getBlockTimestamp() + 121);
        (uint160 pool,) = v.sqrtPrice();
        (uint256 lo, uint256 hi) = (uint256(v.refSqrtPriceX96()) * 9_976 / 10_000, uint256(v.refSqrtPriceX96()) * 10_024 / 10_000);
        address k = v.keeper();
        vm.prank(k);
        v.postReferencePrice(pool < lo ? uint160(lo) : pool > hi ? uint160(hi) : pool);
        if (!silent) _mark(v, pool);
        if (exits.openOrders(address(v)) > 0) exits.follow(address(v));
    }

    function _mark(PactolusVaultV9 v, uint160 p) internal {
        (address[] memory a, uint160[] memory q) = (new address[](1), new uint160[](1));
        (a[0], q[0]) = (address(v), p);
        if (!chk.outsidePrice(address(v))) { vm.prank(OWNER); chk.setOutsidePrice(a, true); }
        vm.prank(signer);
        chk.post(a, q, uint64(vm.getBlockTimestamp()));
    }

    function _confirm(PactolusVaultV9 v, uint256 id) internal {
        (uint256[] memory ids, uint32[] memory arms) = (new uint256[](1), new uint32[](1));
        ids[0] = id;
        (,,,,,,,,,,, arms[0],,) = exits.orders(id);
        (uint160[] memory lo, uint160[] memory hi) = (new uint160[](1), new uint160[](1));
        (uint160 p,) = v.sqrtPrice();
        (lo[0], hi[0]) = (uint160(uint256(p) * 98 / 100), uint160(uint256(p) * 102 / 100));
        vm.prank(confirmer);
        exits.confirm(ids, arms, lo, hi);
    }

    /// sells currency0 in small steps until the sqrt price is `bps` of what it was
    function _drop(PoolKey memory k, uint256 bps) internal {
        Ex t = new Ex(PM, k);
        bytes32 id = keccak256(abi.encode(k));
        (uint160 p,,,) = SV.getSlot0(id);
        uint256 goal = uint256(p) * bps / 10_000;
        vm.deal(address(t), 1e26);
        if (k.currency0 != address(0)) deal(k.currency0, address(t), 1e33);
        while (p > goal) {
            t.swap(true, uint256(SV.getLiquidity(id)) * (1 << 96) / p / 2_000); // about 5 bps
            (p,,,) = SV.getSlot0(id);
        }
    }

    /// two orders on a vault: one is cancelled, the other one sells after the price fell past its line
    function _lifeOfAnOrder(PactolusVaultV9 v, uint256 amount0, uint256 amount1, uint16 costBps) internal {
        _fund(alice, v);
        _fund(bob, v);
        _post(v);
        bool native = v.currency0() == address(0);
        vm.prank(alice);
        v.deposit{value: native ? amount0 : 0}(amount0, amount1, 0, alice);
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        vm.prank(bob);
        v.deposit{value: native ? t0 / 4 : 0}(t0 / 4, t1 / 4, 0, bob);
        uint256 half = v.balanceOf(bob) / 2;
        uint256 rest = v.balanceOf(bob) - 2 * half;
        (uint160 p,) = v.sqrtPrice();
        uint160 line = uint160(uint256(p) * 9_900 / 10_000);
        address[] memory list = new address[](1);
        list[0] = address(v);
        vm.prank(confirmer);
        exits.setOutsidePrice(list, true);
        vm.startPrank(bob);
        uint256 a = exits.place(address(v), half, line, 0, true, costBps, 0, 0, 5 minutes);
        uint256 b = exits.place(address(v), half, line, 0, true, costBps, 0, 0, 5 minutes);
        vm.stopPrank();

        silent = true; // orders and the rest sell without the price check
        _drop(PoolKey(v.currency0(), v.currency1(), v.fee(), v.tickSpacing(), v.hooks()), 9_860);
        for (uint256 i; i < 12; i++) _post(v);
        assertEq(exits.triggered(b), 1, "past the line");
        address k = v.keeper();
        vm.startPrank(k);
        exits.arm(a);
        exits.arm(b);
        vm.stopPrank();
        vm.prank(bob);
        exits.cancel(a);
        assertEq(v.balanceOf(bob), half + rest, "cancelled: the shares are back");
        for (uint256 i; i < 3; i++) _post(v);
        vm.prank(k);
        vm.expectRevert(PactolusExitsV9.NotConfirmed.selector);
        exits.fire(b);
        _confirm(v, b);
        uint256 had = IERC20y(v.currency1()).balanceOf(bob);
        (t0, t1) = v.getTotalAmounts();
        (uint160 now_,) = v.sqrtPrice();
        uint256 fair = (t1 + t0 * now_ / (1 << 96) * now_ / (1 << 96)) * half / v.totalSupply();
        vm.prank(k);
        (uint256 o0, uint256 o1) = exits.fire(b);
        assertEq(o0, 0, "sold into one token");
        assertEq(IERC20y(v.currency1()).balanceOf(bob) - had, o1);
        assertGe(o1, fair * (10_000 - costBps) / 10_000, "at most the order's cost below its value");
        assertEq(v.balanceOf(address(exits)), 0);
        assertEq(address(exits).balance, 0);

        vm.warp(vm.getBlockTimestamp() + 601); // half an hour without a price: moves wait
        vm.prank(k);
        vm.expectRevert(PactolusCheckV9.NoFreshPrice.selector);
        v.redeploy();
        (now_,) = v.sqrtPrice();
        _mark(v, now_);
        vm.prank(k);
        v.redeploy();
        silent = false;

        // the fees of the vault reach the router
        address[] memory src = new address[](1);
        src[0] = address(v);
        assertEq(v.feeRecipient(), address(router));
        (uint256 owed0, uint256 owed1) = (v.owed0(), v.owed1());
        assertGt(owed0 + owed1, 0, "fees were earned");
        router.collect(src);
        assertEq(v.owed0() + v.owed1(), 0, "collected");
    }

    // ---------------------------------------------------------------- tests
    function test_officialVault() public {
        PoolKey memory key = PoolKey(address(0), USDC, 3000, 60, address(0));
        PactolusVaultV9 v = PactolusVaultV9(payable(factory.createVault(key, 3000)));
        vm.prank(OWNER);
        factory.setOfficial(address(v), true);
        _lifeOfAnOrder(v, 20 ether, 1_300e6, 200);
    }

    /// HYPE/USDC as DeployV9 and OpenVaultV9 set it up, with the real feeds: a vault that only opens with them behind its
    /// check, two of them gone or wrong change nothing, three stop deposits, and nothing of it stops a withdrawal
    function test_hypeUsdcAsksTheFeeds() public {
        PoolKey memory key = PoolKey(address(0), USDC, 3000, 60, address(0));
        PactolusOracleV9 o = new DeployV9().hypeOracle();
        (uint160 p,,,) = SV.getSlot0(keccak256(abi.encode(key)));
        (uint256 agree,) = o.votes(p);
        assertEq(agree, 5, "all feeds agree with the pool at the pinned block");
        assertEq(o.check(p), 0);
        OpenVaultV9 s = new OpenVaultV9();
        OpenVaultV9.Want memory w = OpenVaultV9.Want(key, 3000, OWNER, keeper, signer);

        vm.prank(OWNER); PactolusVaultV9 v = PactolusVaultV9(payable(factory.createOfficial(key, 3000)));
        _mark(v, p);
        vm.expectRevert(bytes("HYPE/USDC without its outside feeds")); s.checkOpen(IFactoryOpen(address(factory)), w);
        chk = new PactolusCheckV9(OWNER, signer, address(o), 1 days, 15 minutes, 100);
        vm.startPrank(OWNER);
        factory.proposeOracle(address(0), USDC, address(chk));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        factory.applyOracle();
        address other = makeAddr("other signer"); // a pair's own check may have another second key
        factory.proposeOracle(address(0), USDC, address(new PactolusCheckV9(OWNER, other, address(o), 1 days, 15 minutes, 100)));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        factory.applyOracle();
        DeployExitsV9 x = new DeployExitsV9();
        vm.expectRevert("confirmer: also posts prices"); x.checkConfirmer(_factories(), other);
        factory.createOfficial(key, 3600);
        factory.proposeOracle(address(0), USDC, address(chk));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        factory.applyOracle();
        vm.expectRevert("confirmer: also posts prices"); x.checkConfirmer(_factories(), other); // still that of a vault
        x.checkConfirmer(_factories(), confirmer);
        v = PactolusVaultV9(payable(factory.createOfficial(key, 3000)));
        vm.stopPrank();
        (PactolusOracleV9.Feed[] memory f) = o.feeds();
        for (uint256 i; i < 5; i++) _feed(f[i].feed, int256(o.assetPrice(p)), vm.getBlockTimestamp());
        _mark(v, p);
        assertEq(s.checkOpen(IFactoryOpen(address(factory)), w), address(v));

        _fund(alice, v);
        _in(v);
        _feed(f[4].feed, 1e8, vm.getBlockTimestamp());
        vm.mockCallRevert(f[3].feed, abi.encodeCall(IPriceFeed.latestRoundData, ()), "");
        _in(v);
        _feed(f[0].feed, int256(o.assetPrice(p)) * 102 / 100, vm.getBlockTimestamp());
        vm.expectRevert(PactolusOracleV9.OracleDisagrees.selector);
        vm.prank(alice); v.deposit{value: 1 ether}(1 ether, 70e6, 0, alice);
        uint256 all = v.balanceOf(alice);
        vm.prank(alice); v.withdraw(all, 0, 0, alice);
        assertEq(v.balanceOf(alice), 0);
    }

    function _in(PactolusVaultV9 v) internal { vm.prank(alice); v.deposit{value: 1 ether}(1 ether, 70e6, 0, alice); }
    function _feed(address f, int256 a, uint256 t) internal { vm.mockCall(f, abi.encodeCall(IPriceFeed.latestRoundData, ()), abi.encode(1, a, t, t, 1)); }

    function test_nestVault() public {
        PactolusVaultV9 v = PactolusVaultV9(payable(nest.createVault(PoolKey(USDC, WHYPE, 0x800000, 10, NEST_HOOK), 460)));
        _lifeOfAnOrder(v, 1_300e6, 20 ether, 300);
    }

    function test_communityVault() public {
        PoolKey memory key = PoolKey(address(0), EQTR, 0x800000, 200, MONTRA_HOOK);
        _drop(key, 9_400); // away from the end of the pool's liquidity, where the cap of a community vault is 0
        PactolusVaultV9 v = PactolusVaultV9(payable(community.createVault(key, 4000)));
        for (uint256 i; i < community.CHECKS(); i++) {
            vm.warp(vm.getBlockTimestamp() + community.CHECK_INTERVAL() + 1);
            _post(v);
            vm.prank(communityKeeper);
            community.check(address(v));
        }
        community.open(address(v));
        _lifeOfAnOrder(v, 0.05 ether, 25_000e18, 500);
    }

    /// the hook's fee counts when an order is accepted: `least` bps is the lowest limit above it
    function _limits(PactolusVaultV9 v, uint256 a0, uint256 a1, uint16 least) internal {
        _fund(bob, v);
        _post(v);
        bool native = v.currency0() == address(0);
        vm.prank(bob);
        v.deposit{value: native ? a0 : 0}(a0, a1, 0, bob);
        uint256 s = v.balanceOf(bob);
        address[] memory list = new address[](1);
        list[0] = address(v);
        vm.prank(confirmer);
        exits.setOutsidePrice(list, true);
        (uint160 p,) = v.sqrtPrice();
        (uint160 lo, uint160 hi) = (uint160(uint256(p) * 99 / 100), uint160(uint256(p) * 101 / 100));
        vm.startPrank(bob);
        for (uint256 i; i < 2; i++) { // out of either token
            vm.expectRevert(PactolusExitsV9.CostTooHigh.selector);
            exits.place(address(v), s, lo, hi, i == 0, least - 1, 0, 0, 5 minutes);
        }
        uint256 id = exits.place(address(v), s, lo, hi, true, least, 0, 0, 5 minutes);
        vm.expectRevert(PactolusExitsV9.CostTooHigh.selector);
        exits.update(id, lo, hi, true, least - 1, 0, 0, 5 minutes);
        exits.update(id, lo, hi, false, least, 0, 0, 5 minutes);
        exits.cancel(id);
        vm.stopPrank();
        assertEq(v.balanceOf(bob), s);
    }

    function test_nestOrdersLeaveRoomForTheHookFee() public {
        PoolKey memory k = PoolKey(USDC, WHYPE, 0x800000, 10, NEST_HOOK);
        PactolusVaultV9 v = PactolusVaultV9(payable(nest.createVault(k, 460)));
        assertEq(nest.swapFeeOf(address(v)), 10_000, "the hook's highest fee");
        vm.expectRevert(PactolusFactoryNestV9.BadConfig.selector);
        nest.swapFeeOf(address(1));
        _limits(v, 1_300e6, 20 ether, 101);
        vm.mockCallRevert(NEST_HOOK, abi.encodeWithSignature("extsload(bytes32)", bytes32(uint256(keccak256("nest.avr.elysium-hook.storage.v4")) + 5)), "");
        assertEq(nest.swapFeeOf(address(v)), 1e6, "unknown: no new orders");
        vm.mockCall(NEST_HOOK, abi.encodeWithSignature("extsload(bytes32)", bytes32(uint256(keccak256("nest.avr.elysium-hook.storage.v4")) + 5)), abi.encode(uint256(1)));
        assertEq(nest.swapFeeOf(address(v)), 0, "a highest fee of 0 is known");
    }

    function test_communityOrdersLeaveRoomForTheHookFee() public {
        PoolKey memory key = PoolKey(address(0), EQTR, 0x800000, 200, MONTRA_HOOK);
        _drop(key, 9_400);
        PactolusVaultV9 v = PactolusVaultV9(payable(community.createVault(key, 4000)));
        assertEq(community.swapFeeOf(address(v)), 20_000, "2% in all, 0.3% of it the pool's own");
        vm.expectRevert(PactolusCommunityFactoryV9.BadConfig.selector);
        community.swapFeeOf(address(1));
        for (uint256 i; i < community.CHECKS(); i++) {
            vm.warp(vm.getBlockTimestamp() + community.CHECK_INTERVAL() + 1);
            _post(v);
            vm.prank(communityKeeper);
            community.check(address(v));
        }
        community.open(address(v));
        _limits(v, 0.05 ether, 25_000e18, 201);
        vm.mockCallRevert(EQTR, abi.encodeWithSignature("taxRatePips()"), "");
        assertEq(community.swapFeeOf(address(v)), 1e6, "unknown: no new orders");
    }

    /// an exits contract takes the vaults of exactly the factories it was made with
    function test_factoryList() public {
        PoolKey memory key = PoolKey(address(0), USDC, 3000, 60, address(0));
        address v9 = factory.createVault(key, 3000);
        assertEq(exits.factoryOf(v9), address(factory));
        assertEq(exits.factoryOf(address(new PactolusMathV9(30))), address(0));
        address[] memory onlyNest = new address[](1);
        onlyNest[0] = address(nest);
        PactolusExitsV9 other = new PactolusExitsV9(PM, SV, onlyNest, new address[](0), new uint256[](0), confirmer);
        assertEq(other.factoryOf(v9), address(0));
        // the second key must not be the keeper of any of them, the community one included
        address[] memory f = _factories();
        vm.expectRevert(PactolusExitsV9.BadConfig.selector);
        new PactolusExitsV9(PM, SV, f, new address[](0), new uint256[](0), communityKeeper);
    }
}
