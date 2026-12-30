// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {PactolusFeeRouterV3} from "../src/PactolusFeeRouterV3.sol";
import {PactolusBase} from "../src/PactolusBase.sol";
import {PoolKey, IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";
import {Att} from "./PactolusVaultV3Fork.t.sol";
import {Ex} from "./PactolusV8Fork.t.sol";

interface IERC20r {
    function balanceOf(address) external view returns (uint256);
}

/// PactolusFeeRouterV3 on an Elysium mainnet fork, paying the LIVE PactolusStaking (its notifyReward is open to
/// anyone). Routes are added through the public timelock: EQTR on the Montra-hook HYPE/EQTR pool (dynamic fee) and
/// on the hookless HYPE/EQTR 4% pool, HERMES/USDC 4%, HYPE/EQTSLA 0.3%, HYPE/wSPYx 0.3%, MONTRA -> KNTQ -> HYPE.
abstract contract FeeRouterV3ForkBase is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant STAKING = 0xcFBAC9C54005E0A9d548FD5a5F4bBB717c9FAC40;
    address constant HYPE = address(0);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    address constant ICE = 0x49c08C6Bb912f512A467a2973FB93Cb2c91436dE;
    address constant MONTRA = 0x063F7Cc5339f92a5FD7BaF3D22233044FdA1F327;
    address constant HERMES = 0x1de6DC5e51967671Bbc85244A5cE29aeF141B7D9;
    address constant EQTR = 0xBf9bbdcCA34FF3EdF640ced2d78Cc1B02b2382a9;
    address constant EQTSLA = 0x7559191F12413d122493Fe43dE6d0B4544C6579F;
    address constant WSPYX = 0x437c847644ff22Cbcf0eA56896aA25504Aad93b4;
    address constant MONTRA_HOOK = 0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC;
    uint24 constant DYN = 0x800000;
    uint16 constant TIP = 20;
    uint32 constant DELAY = 3 days;
    address constant WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;

    // V1's live routes (same pools)
    PoolKey kntqKey = PoolKey(HYPE, KNTQ, 3000, 60, address(0));
    PoolKey iceKey = PoolKey(ICE, USDC, 10_000, 100, address(0));
    PoolKey montraKey = PoolKey(MONTRA, USDC, 20_000, 200, address(0));
    // new routes
    PoolKey eqtrMontraKey = PoolKey(HYPE, EQTR, DYN, 200, MONTRA_HOOK);
    PoolKey eqtrPlainKey = PoolKey(HYPE, EQTR, 40_000, 800, address(0));
    PoolKey hermesKey = PoolKey(HERMES, USDC, 40_000, 400, address(0));
    PoolKey eqtslaKey = PoolKey(HYPE, EQTSLA, 3000, 60, address(0));
    PoolKey wspyxKey = PoolKey(HYPE, WSPYX, 3000, 60, address(0));
    PoolKey montraKntqKey = PoolKey(MONTRA, KNTQ, DYN, 200, MONTRA_HOOK);

    PactolusFeeRouterV3 router;
    address owner = makeAddr("owner");
    address bob = makeAddr("bob");

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"), 29_291_515); // pinned: pools move
        PactolusFeeRouterV3.RouteInit[] memory rts = new PactolusFeeRouterV3.RouteInit[](3);
        rts[0] = PactolusFeeRouterV3.RouteInit(KNTQ, kntqKey, 1_500e18, 4000, 50, _price(kntqKey), _price(kntqKey));
        rts[1] = PactolusFeeRouterV3.RouteInit(ICE, iceKey, 110_000e18, 11_000, 50, _price(iceKey), _price(iceKey));
        rts[2] = PactolusFeeRouterV3.RouteInit(MONTRA, montraKey, 2_000e18, 21_000, 50, _price(montraKey), _price(montraKey));
        router = new PactolusFeeRouterV3(PM, SV, STAKING, WHYPE, TIP, owner, DELAY, rts);
    }

    receive() external payable {}

    // ------------------------------------------------------------------ helpers
    function _fwd(uint256 secs) internal { vm.warp(vm.getBlockTimestamp() + secs); }

    function _price(PoolKey memory k) internal view returns (uint160 p) {
        (p,,,) = SV.getSlot0(keccak256(abi.encode(k)));
    }

    function _ref(address t) internal view returns (uint160 ref, uint8 agree) {
        (,,,, ref,,, agree,,,,,) = router.routes(t);
    }

    /// enough agreeing pokes for a sale: MIN_AGREE, or FIRST_AGREE before the first one; one more first if the
    /// reference is too old and has to start over
    function _settle(address t) internal {
        _fwd(30 minutes);
        (,,,,, uint64 at,,,,,,,) = router.routes(t);
        if (block.timestamp > uint256(at) + router.MAX_REF_AGE()) {
            router.poke(t);
            _fwd(30 minutes);
        }
        router.poke(t);
        while (!router.proven(t)) {
            _fwd(30 minutes);
            router.poke(t);
        }
        _fwd(30 minutes);
        router.poke(t);
    }

    function _propose(address t, PoolKey memory k, uint256 maxSwap, uint24 maxFee) internal {
        vm.prank(owner);
        router.proposeRoute(t, k, maxSwap, maxFee, 50);
    }

    function _add(address t, PoolKey memory k, uint256 maxSwap, uint24 maxFee) internal {
        _propose(t, k, maxSwap, maxFee);
        _fwd(DELAY);
        vm.prank(owner);
        router.applyRoute(t, 0, type(uint160).max);
    }

    /// value of `amt` of the input token in the output token at sqrt price p
    function _quote(uint256 amt, uint160 p, bool zeroForOne) internal pure returns (uint256) {
        uint256 q = 2 ** 96;
        return zeroForOne ? amt * p / q * p / q : amt * q / p * q / p;
    }

    function _bal(address t, address a) internal view returns (uint256) {
        return t == HYPE ? a.balance : IERC20r(t).balanceOf(a);
    }

    /// settle, convert, check output vs the pool price at settle time; returns (used, got)
    function _convertChecked(address t, PoolKey memory k, uint256 maxLossBps) internal returns (uint256 used, uint256 got) {
        _settle(t);
        uint160 fair = _price(k);
        bool z = t == k.currency0;
        address out = z ? k.currency1 : k.currency0;
        uint256 out0 = _bal(out, address(router));
        vm.prank(bob);
        (used, got) = router.convert(t, type(uint256).max, 0);
        uint256 fairOut = _quote(used, fair, z);
        console2.log("converted in / out / fair out", used, got, fairOut);
        assertGt(got, 0);
        assertGe(got, fairOut * (10_000 - maxLossBps) / 10_000, "output within the expected cost");
        assertLe(got, fairOut * 10_050 / 10_000);
        uint256 tip = got * TIP / 10_000;
        assertEq(_bal(out, address(router)), out0 + got - tip, "output stays in the router (minus the tip)");
    }
}

/// the happy paths: timelocked route additions, converts on every new pool, distribute to the live staking
contract PactolusFeeRouterV3ForkTest is FeeRouterV3ForkBase {
    // ================================================================== basics
    function test_initialRoutesAndAbi() public view {
        address[] memory ts = router.getRoutedTokens();
        assertEq(ts.length, 3);
        assertEq(ts[0], KNTQ);
        assertEq(router.owner(), owner);
        assertEq(router.timelockDelay(), DELAY);
        assertEq(router.usdc(), USDC);
        assertEq(address(router.staking()), STAKING);
        assertEq(router.tipBps(), TIP);
        (address c0, address c1, uint24 fee, int24 ts_, uint160 ref,,, uint8 agree, uint256 maxSwap, address hooks, uint24 maxFee,,) =
            router.routes(KNTQ);
        assertEq(c0, HYPE);
        assertEq(c1, KNTQ);
        assertEq(fee, 3000);
        assertEq(ts_, 60);
        assertEq(ref, _price(kntqKey));
        assertEq(agree, 0);
        assertEq(maxSwap, 1_500e18);
        assertEq(hooks, address(0));
        assertEq(maxFee, 4000);
    }

    // ================================================================== the new routes, end to end
    function test_addRoutesThroughTimelockConvertDistribute() public {
        _propose(EQTR, eqtrMontraKey, 50_000e18, 25_000);
        _propose(HERMES, hermesKey, 200_000e18, 41_000);
        _propose(EQTSLA, eqtslaKey, 1e8, 4000);
        _propose(WSPYX, wspyxKey, 1e18, 4000);
        (,,,,, uint64 readyAt) = router.pendingRoute(EQTR);
        assertEq(readyAt, vm.getBlockTimestamp() + DELAY);

        // before the timelock: refused, for everyone
        vm.prank(owner);
        vm.expectRevert(PactolusFeeRouterV3.NotReady.selector);
        router.applyRoute(EQTR, 0, type(uint160).max);
        vm.expectRevert(PactolusFeeRouterV3.NoRoute.selector);
        router.poke(EQTR);
        _fwd(DELAY - 1);
        vm.prank(owner);
        vm.expectRevert(PactolusFeeRouterV3.NotReady.selector);
        router.applyRoute(EQTR, 0, type(uint160).max);
        _fwd(1);
        address[4] memory toks = [EQTR, HERMES, EQTSLA, WSPYX];
        vm.startPrank(owner);
        for (uint256 i; i < 4; i++) router.applyRoute(toks[i], 0, type(uint160).max);
        vm.stopPrank();
        assertEq(router.getRoutedTokens().length, 7);
        (,,,,, readyAt) = router.pendingRoute(EQTR);
        assertEq(readyAt, 0, "pending cleared");

        // fee tokens arrive (as from collect())
        deal(EQTR, address(router), 20_000e18);
        deal(HERMES, address(router), 100_000e18);
        deal(EQTSLA, address(router), 5e7);
        deal(WSPYX, address(router), 5e17);

        // a new route needs a sustained price first
        vm.expectRevert(PactolusFeeRouterV3.NotSettled.selector);
        router.convert(EQTR, 1, 0);

        uint256 hype0 = address(router).balance;
        uint256 usdc0 = IERC20r(USDC).balanceOf(address(router));
        // Montra pool: dynamic LP fee (0.3% now) + Montra's swap tax; maxFee 2.5% bounds the total (measured ~2% at 20k EQTR)
        (uint256 used,) = _convertChecked(EQTR, eqtrMontraKey, 260);
        assertEq(used, 20_000e18);
        assertEq(IERC20r(EQTR).balanceOf(address(router)), 0);
        (used,) = _convertChecked(HERMES, hermesKey, 420);       // 4% LP fee
        assertEq(used, 100_000e18);
        (used,) = _convertChecked(EQTSLA, eqtslaKey, 60);        // 0.3%
        assertEq(used, 5e7);
        (used,) = _convertChecked(WSPYX, wspyxKey, 120);         // 0.3% + impact; thin pool: stops at the price limit
        assertLe(used, 5e17);
        assertEq(IERC20r(WSPYX).balanceOf(address(router)), 5e17 - used, "the rest waits for the next slot");

        uint256 hype = address(router).balance;
        uint256 usdc = IERC20r(USDC).balanceOf(address(router));
        assertGt(hype, hype0);
        assertGt(usdc, usdc0);
        console2.log("router HYPE / USDC after converts", hype, usdc);

        // distribute to the live staking contract (open notifyReward)
        uint256 sH = STAKING.balance;
        uint256 sU = IERC20r(USDC).balanceOf(STAKING);
        assertEq(router.distribute(HYPE), hype);
        assertEq(router.distribute(USDC), usdc);
        assertEq(STAKING.balance, sH + hype, "HYPE to the stakers");
        assertEq(IERC20r(USDC).balanceOf(STAKING), sU + usdc, "USDC to the stakers");
        assertEq(address(router).balance, 0);
        assertEq(IERC20r(USDC).balanceOf(address(router)), 0);
    }

    /// EQTR on the hookless HYPE/EQTR 4% pool, then replaced (timelocked) by the Montra pool
    function test_hooklessEqtr4pctThenReplace() public {
        _add(EQTR, eqtrPlainKey, 2_000e18, 41_000);
        deal(EQTR, address(router), 1_500e18);
        (uint256 used,) = _convertChecked(EQTR, eqtrPlainKey, 450);
        assertEq(used, 1_500e18);

        // replace with the deeper Montra pool: the old route keeps working during the timelock
        _propose(EQTR, eqtrMontraKey, 50_000e18, 25_000);
        _fwd(DELAY);
        vm.prank(owner);
        router.applyRoute(EQTR, 0, type(uint160).max);
        assertEq(router.getRoutedTokens().length, 4, "replaced, not duplicated");
        (,,,,,,, uint8 agree,, address hooks,,,) = router.routes(EQTR);
        assertEq(hooks, MONTRA_HOOK);
        assertEq(agree, 0, "the reference starts over");
        deal(EQTR, address(router), 10_000e18);
        _convertChecked(EQTR, eqtrMontraKey, 260);
    }

    /// multi-hop: MONTRA -> KNTQ (Montra hook pool) -> HYPE (V1 route)
    function test_multiHopThroughHookedPool() public {
        _add(MONTRA, montraKntqKey, 2_000e18, 15_000);
        deal(MONTRA, address(router), 2_000e18);
        _convertChecked(MONTRA, montraKntqKey, 160);
        uint256 kntq = IERC20r(KNTQ).balanceOf(address(router));
        assertGt(kntq, 0);
        uint256 h0 = address(router).balance;
        _settle(KNTQ);
        router.convert(KNTQ, 0, 0);
        assertGt(address(router).balance, h0, "ends in HYPE");
    }
}

/// refusals: owner limits, bad routes, hook code pinning, sandwiches, fee caps, size / rate limits
contract PactolusFeeRouterV3RefusalsForkTest is FeeRouterV3ForkBase {
    // ================================================================== refusals
    function test_onlyOwnerAddsRemovesTransfers() public {
        vm.startPrank(bob);
        vm.expectRevert(PactolusFeeRouterV3.NotOwner.selector);
        router.proposeRoute(EQTSLA, eqtslaKey, 1e8, 4000, 50);
        vm.expectRevert(PactolusFeeRouterV3.NotOwner.selector);
        router.applyRoute(EQTSLA, 0, type(uint160).max);
        vm.expectRevert(PactolusFeeRouterV3.NotOwner.selector);
        router.removeRoute(KNTQ);
        vm.expectRevert(PactolusFeeRouterV3.NotOwner.selector);
        router.transferOwnership(bob);
        vm.stopPrank();
        // the proposal is public and can't be applied by anyone else either
        _propose(EQTSLA, eqtslaKey, 1e8, 4000);
        _fwd(DELAY);
        vm.prank(bob);
        vm.expectRevert(PactolusFeeRouterV3.NotOwner.selector);
        router.applyRoute(EQTSLA, 0, type(uint160).max);
        // after the grace window it expires
        _fwd(router.GRACE() + 1);
        vm.prank(owner);
        vm.expectRevert(PactolusFeeRouterV3.NotReady.selector);
        router.applyRoute(EQTSLA, 0, type(uint160).max);
    }

    function test_badRoutesRefused() public {
        vm.startPrank(owner);
        // a hook with a forbidden permission (beforeRemoveLiquidity, bit 9)
        address evilHook = address((uint160(0xBADBAD) << 136) | (1 << 9) | (1 << 7));
        vm.etch(evilHook, hex"00");
        vm.expectRevert(PactolusFeeRouterV3.HookNotAllowed.selector);
        router.proposeRoute(EQTR, PoolKey(HYPE, EQTR, DYN, 200, evilHook), 1e18, 10_000, 50);
        // a hook address without code
        address noCode = address((uint160(0xBADBAD) << 136) | (1 << 7));
        vm.expectRevert(PactolusFeeRouterV3.HookNotAllowed.selector);
        router.proposeRoute(EQTR, PoolKey(HYPE, EQTR, DYN, 200, noCode), 1e18, 10_000, 50);
        // static fee above maxFee; maxFee above 5%
        vm.expectRevert(PactolusFeeRouterV3.FeeTooHigh.selector);
        router.proposeRoute(WSPYX, wspyxKey, 1e18, 3_999, 50); // no room for a protocol fee
        vm.expectRevert(PactolusFeeRouterV3.FeeTooHigh.selector);
        router.proposeRoute(EQTR, eqtrPlainKey, 1e18, 30_000, 50);
        vm.expectRevert(PactolusFeeRouterV3.BadRoute.selector);
        router.proposeRoute(EQTR, eqtrPlainKey, 1e18, 60_000, 50);
        // dynamic fee without a hook; pool that doesn't exist; payout token; token not in the pool; zero maxSwap
        vm.expectRevert(PactolusFeeRouterV3.BadRoute.selector);
        router.proposeRoute(EQTR, PoolKey(HYPE, EQTR, DYN, 200, address(0)), 1e18, 10_000, 50);
        vm.expectRevert(PactolusFeeRouterV3.BadRoute.selector);
        router.proposeRoute(EQTR, PoolKey(HYPE, EQTR, 1234, 60, address(0)), 1e18, 10_000, 50);
        vm.expectRevert(PactolusFeeRouterV3.BadRoute.selector);
        router.proposeRoute(USDC, hermesKey, 1e18, 40_000, 50);
        vm.expectRevert(PactolusFeeRouterV3.BadRoute.selector);
        router.proposeRoute(EQTR, hermesKey, 1e18, 40_000, 50);
        vm.expectRevert(PactolusFeeRouterV3.BadRoute.selector);
        router.proposeRoute(EQTR, eqtrPlainKey, 0, 40_000, 50);
        vm.stopPrank();

        // cycles: MONTRA -> KNTQ is fine (KNTQ -> HYPE); KNTQ -> MONTRA would come back
        _add(MONTRA, montraKntqKey, 2_000e18, 15_000);
        vm.prank(owner);
        vm.expectRevert(PactolusFeeRouterV3.BadRoute.selector);
        router.proposeRoute(KNTQ, montraKntqKey, 1e18, 15_000, 50);
    }

    /// the hook's code is pinned: changed during the timelock -> apply refused; changed after -> poke/convert refused
    function test_hookCodehashPinned() public {
        bytes memory code = MONTRA_HOOK.code;
        _propose(EQTR, eqtrMontraKey, 50_000e18, 25_000);
        vm.etch(MONTRA_HOOK, bytes.concat(code, hex"00"));
        _fwd(DELAY);
        vm.prank(owner);
        vm.expectRevert(PactolusFeeRouterV3.HookChanged.selector);
        router.applyRoute(EQTR, 0, type(uint160).max);

        vm.etch(MONTRA_HOOK, code);
        vm.prank(owner);
        router.applyRoute(EQTR, 0, type(uint160).max);
        deal(EQTR, address(router), 10_000e18);
        _settle(EQTR);
        vm.etch(MONTRA_HOOK, bytes.concat(code, hex"00"));
        vm.expectRevert(PactolusFeeRouterV3.HookChanged.selector);
        router.convert(EQTR, 0, 0);
        _fwd(30 minutes);
        vm.expectRevert(PactolusFeeRouterV3.HookChanged.selector);
        router.poke(EQTR);
        // back to the pinned code: works again
        vm.etch(MONTRA_HOOK, code);
        router.poke(EQTR);
        router.convert(EQTR, 0, 0);
    }

    /// pushing the Montra pool (dynamic fee) beyond the band right before convert: refused, both directions
    function test_sandwichOnHookedPoolRefused() public {
        _add(EQTR, eqtrMontraKey, 50_000e18, 25_000);
        deal(EQTR, address(router), 10_000e18);
        _settle(EQTR);
        Ex trader = new Ex(PM, eqtrMontraKey);
        vm.deal(address(trader), 10_000 ether);
        deal(EQTR, address(trader), 1e27);
        uint160 fair = _price(eqtrMontraKey);

        // buy EQTR with HYPE: EQTR gets dearer (price token1/token0 falls), push > 1%
        trader.swap(true, 30 ether);
        uint160 pushed = _price(eqtrMontraKey);
        assertLt(uint256(pushed) * 1e18 / fair, 0.995e18, "pushed > 1% in price");
        vm.expectRevert(PactolusFeeRouterV3.PriceDeviation.selector);
        router.convert(EQTR, 0, 0);
        // the other way: dump EQTR far below
        for (uint256 i; i < 20 && uint256(_price(eqtrMontraKey)) * 1e18 / fair <= 1.0052e18; i++) trader.swap(false, 500_000e18);
        assertGt(uint256(_price(eqtrMontraKey)) * 1e18 / fair, 1.005e18);
        vm.expectRevert(PactolusFeeRouterV3.PriceDeviation.selector);
        router.convert(EQTR, 0, 0);
        assertEq(IERC20r(EQTR).balanceOf(address(router)), 10_000e18, "nothing sold");
    }

    /// pushing a hookless pool beyond the band: refused; inside the band: the loss stays bounded
    function test_sandwichOnHooklessPool() public {
        _add(WSPYX, wspyxKey, 1e18, 4000);
        deal(WSPYX, address(router), 1e18);
        _settle(WSPYX);
        Att trader = new Att(PM, SV, wspyxKey);
        vm.deal(address(trader), 1e24);
        deal(WSPYX, address(trader), 1e24);
        uint160 fair = _price(wspyxKey);
        // wSPYx is currency1: selling it lowers... push the price up 2% (wSPYx cheaper): refused
        trader.swapTo(uint160(uint256(fair) * 1.01e18 / 1e18));
        vm.expectRevert(PactolusFeeRouterV3.PriceDeviation.selector);
        router.convert(WSPYX, 0, 0);
        // inside the band (0.8% worse)
        trader.swapTo(uint160(uint256(fair) * 1.004e18 / 1e18));
        (uint256 used, uint256 got) = router.convert(WSPYX, 0, 0);
        uint256 fairOut = _quote(used, fair, false);
        assertGe(got, fairOut * 9_760 / 10_000, "never worse than reference - band - impact - LP fee");
    }

    /// a dynamic lpFee above the route's maxFee: refused before swapping
    function test_dynamicFeeAboveMaxFeeRefused() public {
        (,,, uint24 lpFee) = SV.getSlot0(keccak256(abi.encode(eqtrMontraKey)));
        assertGt(lpFee, 0);
        _add(EQTR, eqtrMontraKey, 50_000e18, lpFee - 1);
        deal(EQTR, address(router), 10_000e18);
        _settle(EQTR);
        vm.expectRevert(PactolusFeeRouterV3.FeeTooHigh.selector);
        router.convert(EQTR, 0, 0);
    }

    /// the output floor holds whatever the hook charges: a Montra route whose maxFee (0.5%) is below what the
    /// swap really costs there (LP fee + Montra tax, ~2%) can never trade
    function test_hookCostAboveMaxFeeRefusedByFloor() public {
        _add(EQTR, eqtrMontraKey, 50_000e18, 5_000);
        deal(EQTR, address(router), 20_000e18);
        _settle(EQTR);
        vm.expectRevert(PactolusFeeRouterV3.Slippage.selector);
        router.convert(EQTR, 0, 0);
        assertEq(IERC20r(EQTR).balanceOf(address(router)), 20_000e18);
    }

    /// Montra refuses partial fills: a slot bigger than the pool can take within the price limit reverts whole
    /// (nothing sold); maxSwap must fit the depth
    function test_hookedPoolOversizedSlot() public {
        _add(EQTR, eqtrMontraKey, 5_000_000e18, 25_000);
        deal(EQTR, address(router), 5_000_000e18);
        _settle(EQTR);
        (bool ok, bytes memory ret) = address(router).call(abi.encodeCall(router.convert, (EQTR, 0, 0)));
        if (ok) {
            (uint256 used, uint256 got) = abi.decode(ret, (uint256, uint256));
            console2.log("oversized Montra slot filled partially: used / got", used, got);
            assertLt(used, 5_000_000e18);
        } else {
            console2.log("oversized Montra slot reverted (hook refuses the partial fill)");
            assertEq(IERC20r(EQTR).balanceOf(address(router)), 5_000_000e18);
        }
    }

    /// maxSwap per swap, one swap per 30 minutes, the caller's minOut honoured
    function test_maxSwapAndInterval() public {
        _add(HERMES, hermesKey, 200_000e18, 41_000);
        deal(HERMES, address(router), 500_000e18);
        _settle(HERMES);
        uint256 u0 = IERC20r(USDC).balanceOf(bob);
        vm.prank(bob);
        (uint256 used, uint256 got) = router.convert(HERMES, type(uint256).max, 0);
        assertEq(used, 200_000e18, "capped at maxSwap");
        assertEq(IERC20r(HERMES).balanceOf(address(router)), 300_000e18);
        assertEq(IERC20r(USDC).balanceOf(bob) - u0, got * TIP / 10_000, "tip");
        vm.expectRevert(PactolusFeeRouterV3.TooSoon.selector);
        router.convert(HERMES, 1, 0);
        _fwd(30 minutes);
        vm.expectRevert(PactolusFeeRouterV3.Slippage.selector);
        router.convert(HERMES, 0, type(uint256).max);
        (used,) = router.convert(HERMES, 0, 0);
        assertLe(used, 200_000e18);
    }

    /// a sale of less than maxSwap uses up only its part of the interval
    function test_smallSaleLeavesTheRestOfTheInterval() public {
        _add(HERMES, hermesKey, 200_000e18, 41_000);
        _settle(HERMES);
        deal(HERMES, address(router), 100e18); // 1/2000 of maxSwap: a second of 30 minutes
        (uint256 used,) = router.convert(HERMES, 0, 0);
        assertEq(used, 100e18);
        deal(HERMES, address(router), 50_000e18);
        vm.expectRevert(PactolusFeeRouterV3.TooSoon.selector);
        router.convert(HERMES, 0, 0);
        _fwd(1);
        (used,) = router.convert(HERMES, 0, 0);
        assertEq(used, 50_000e18);
        // a quarter of maxSwap: a quarter of the interval
        deal(HERMES, address(router), 500_000e18);
        _fwd(450 - 1);
        vm.expectRevert(PactolusFeeRouterV3.TooSoon.selector);
        router.convert(HERMES, 0, 0);
        _fwd(1);
        (used,) = router.convert(HERMES, 0, 0);
        assertEq(used, 200_000e18);
        _fwd(30 minutes - 1);
        vm.expectRevert(PactolusFeeRouterV3.TooSoon.selector);
        router.convert(HERMES, 0, 0);
    }

    /// nothing is sold into a token that has lost its own route
    function test_brokenChainStopsTheSalesBeforeIt() public {
        _add(MONTRA, montraKntqKey, 2_000e18, 15_000);
        deal(MONTRA, address(router), 1_000e18);
        _settle(MONTRA);
        vm.prank(owner);
        router.removeRoute(KNTQ);
        vm.expectRevert(PactolusFeeRouterV3.BadRoute.selector);
        router.convert(MONTRA, 0, 0);
        assertEq(IERC20r(MONTRA).balanceOf(address(router)), 1_000e18, "waits here");
        _add(KNTQ, kntqKey, 1_500e18, 4000);
        _settle(MONTRA);
        (uint256 used,) = router.convert(MONTRA, 0, 0);
        assertGt(used, 0);
    }

    /// remove is instant and only stops selling; the balance stays
    function test_removeRouteInstant() public {
        deal(KNTQ, address(router), 100e18);
        _propose(EQTSLA, eqtslaKey, 1e8, 4000);
        vm.startPrank(owner);
        router.removeRoute(KNTQ);
        router.removeRoute(EQTSLA); // drops the pending proposal too
        vm.stopPrank();
        address[] memory ts = router.getRoutedTokens();
        assertEq(ts.length, 2);
        for (uint256 i; i < ts.length; i++) assertTrue(ts[i] != KNTQ);
        vm.expectRevert(PactolusFeeRouterV3.NoRoute.selector);
        router.convert(KNTQ, 0, 0);
        vm.expectRevert(PactolusFeeRouterV3.NoRoute.selector);
        router.poke(KNTQ);
        assertEq(IERC20r(KNTQ).balanceOf(address(router)), 100e18);
        _fwd(DELAY);
        vm.prank(owner);
        vm.expectRevert(PactolusFeeRouterV3.NotReady.selector);
        router.applyRoute(EQTSLA, 0, type(uint160).max);
    }

    function test_ownershipTwoStepTimelocked() public {
        vm.prank(owner);
        router.transferOwnership(bob);
        vm.prank(bob);
        vm.expectRevert(PactolusFeeRouterV3.NotReady.selector);
        router.acceptOwnership();
        _fwd(DELAY);
        vm.expectRevert(PactolusFeeRouterV3.NotOwner.selector);
        router.acceptOwnership();
        vm.prank(bob);
        router.acceptOwnership();
        assertEq(router.owner(), bob);
        vm.prank(owner);
        vm.expectRevert(PactolusFeeRouterV3.NotOwner.selector);
        router.proposeRoute(EQTSLA, eqtslaKey, 1e8, 4000, 50);
    }

    function test_callbackAndNoPayoutSale() public {
        vm.expectRevert(PactolusFeeRouterV3.BadCallback.selector);
        router.unlockCallback("");
        vm.prank(address(PM));
        vm.expectRevert(PactolusFeeRouterV3.BadCallback.selector);
        router.unlockCallback("");
        vm.expectRevert(PactolusFeeRouterV3.NoRoute.selector);
        router.convert(USDC, 1, 0);
        vm.expectRevert(PactolusFeeRouterV3.NotPayout.selector);
        router.distribute(EQTR);
    }
}

interface IWhype {
    function deposit() external payable;
    function transfer(address, uint256) external returns (bool);
}

/// a source that pays only through claimProtocolFees, like PactolusRangeOrders
contract OrdersLike {
    address public feeRecipient;
    constructor(address r) payable { feeRecipient = r; }
    function claimProtocolFees(address to) external returns (uint256 a, uint256 b) {
        require(msg.sender == feeRecipient);
        a = address(this).balance;
        (bool ok,) = to.call{value: a}("");
        require(ok);
        b = 0;
    }
}

contract Spender { fallback() external { while (true) {} } }
contract LongAnswer {
    bool ok;
    constructor(bool _ok) { ok = _ok; }
    fallback() external { bool o = ok; assembly { if o { return(0, 800000) } revert(0, 800000) } }
}

/// rules that are new in V3
contract PactolusFeeRouterV3RulesForkTest is FeeRouterV3ForkBase {
    Att mover;

    function _mover(PoolKey memory k) internal {
        mover = new Att(PM, SV, k);
        vm.deal(address(mover), 1e26);
        if (k.currency0 != HYPE) deal(k.currency0, address(mover), 1e33);
        deal(k.currency1, address(mover), 1e33);
    }

    function _move(uint160 p, uint256 sqrtX) internal { mover.swapTo(uint160(uint256(p) * sqrtX / 1e18)); }

    function test_agreementStartsOverAfterAGap() public {
        deal(ICE, address(router), 1_000e18);
        _settle(ICE);
        _fwd(3 hours);
        vm.expectRevert(PactolusFeeRouterV3.StaleReference.selector);
        router.convert(ICE, 0, 0);
        router.poke(ICE);
        (, uint8 agree) = _ref(ICE);
        assertEq(agree, 0);
        vm.expectRevert(PactolusFeeRouterV3.NotSettled.selector);
        router.convert(ICE, 0, 0);
        _settle(ICE);
        router.convert(ICE, 0, 0);
    }

    /// a new or replaced route needs FIRST_AGREE agreeing pokes in total; a dispute takes two of them off
    function test_firstSaleNeedsHalfADay() public {
        deal(ICE, address(router), 1_000e18);
        for (uint256 i; i < 23; i++) {
            _fwd(30 minutes);
            router.poke(ICE);
            vm.expectRevert(PactolusFeeRouterV3.NotSettled.selector);
            router.convert(ICE, 0, 0);
        }
        uint256 snap = vm.snapshotState();
        _mover(iceKey);
        uint160 p = _price(iceKey);
        _move(p, 1.02e18);
        router.dispute(ICE);
        _move(p, 1e18);
        _fwd(30 minutes);
        router.poke(ICE);
        assertFalse(router.proven(ICE));
        assertEq(router.agreedInTotal(ICE), 22);
        for (uint256 i; i < 2; i++) { _fwd(30 minutes); router.poke(ICE); }
        assertTrue(router.proven(ICE), "one dispute costs an hour");
        vm.revertToState(snap);
        _fwd(30 minutes);
        router.poke(ICE);
        assertTrue(router.proven(ICE));
        router.convert(ICE, 0, 0);
        // from then on MIN_AGREE is enough
        deal(ICE, address(router), 1_000e18);
        _fwd(3 hours);
        for (uint256 i; i < 3; i++) { router.poke(ICE); _fwd(30 minutes); }
        router.convert(ICE, 0, 0);
        // a replaced route starts over, a removed one too
        _propose(ICE, iceKey, 1_000e18, 11_000);
        _fwd(DELAY);
        vm.startPrank(owner);
        router.applyRoute(ICE, 0, type(uint160).max);
        assertFalse(router.proven(ICE));
        router.removeRoute(KNTQ);
        assertFalse(router.proven(KNTQ));
        vm.stopPrank();
    }

    /// pokes that find the pool elsewhere, and long pauses, do not take back what was counted before
    function test_agreementIsCountedInTotal() public {
        _mover(iceKey);
        uint160 p = _price(iceKey);
        for (uint256 i; i < 12; i++) { _fwd(30 minutes); router.poke(ICE); }
        assertEq(router.agreedInTotal(ICE), 12);
        _move(p, 0.97e18);
        _fwd(30 minutes);
        router.poke(ICE);
        (, uint8 agree) = _ref(ICE);
        assertEq(agree, 0);
        assertEq(router.agreedInTotal(ICE), 12);
        _move(p, 1e18);
        _fwd(5 hours);
        router.poke(ICE);
        assertEq(router.agreedInTotal(ICE), 12);
        for (uint256 i; i < 13; i++) { _fwd(30 minutes); router.poke(ICE); }
        assertTrue(router.proven(ICE));
        // it stays proven; a dispute then only stops sales until two more pokes agree
        _move(p, 1.02e18);
        router.dispute(ICE);
        assertTrue(router.proven(ICE));
        deal(ICE, address(router), 1_000e18);
        _move(p, 1e18);
        for (uint256 i; i < 2; i++) {
            vm.expectRevert(PactolusFeeRouterV3.NotSettled.selector);
            router.convert(ICE, 0, 0);
            _fwd(30 minutes);
            router.poke(ICE);
        }
        router.convert(ICE, 0, 0);
    }

    /// every route has its own pace: step, band, dispute line and daily bound go with it
    function test_paceOfARoute() public {
        assertEq(router.slackBps(50), 500);
        assertEq(router.slackBps(100), 1000);
        assertEq(router.slackBps(200), 1500);
        assertEq(router.slackBps(300), 1500);
        vm.startPrank(owner);
        vm.expectRevert(PactolusFeeRouterV3.BadRoute.selector);
        router.proposeRoute(ICE, iceKey, 1_000e18, 10_000, 49);
        vm.expectRevert(PactolusFeeRouterV3.BadRoute.selector);
        router.proposeRoute(ICE, iceKey, 1_000e18, 10_000, 301);
        router.proposeRoute(ICE, iceKey, 1_000e18, 11_000, 200);
        _fwd(DELAY);
        router.applyRoute(ICE, 0, type(uint160).max);
        vm.stopPrank();
        (,,,,,,,,,,,, uint16 step) = router.routes(ICE);
        assertEq(step, 200);
        _mover(iceKey);
        uint160 p = _price(iceKey);
        for (uint256 i; i < 2; i++) { _fwd(30 minutes); router.poke(ICE); }
        _move(p, 1.024e18); // +4.9%: in the band plus 1%
        vm.expectRevert(PactolusFeeRouterV3.NothingToDispute.selector);
        router.dispute(ICE);
        _move(p, 1.026e18); // +5.3%
        router.dispute(ICE);
        (uint160 ref,) = _ref(ICE);
        _fwd(30 minutes);
        router.poke(ICE);
        (uint160 next,) = _ref(ICE);
        assertApproxEqRel(uint256(next) * next, uint256(ref) * ref * 102 / 100, 1e12);
    }

    function test_disputeNeedsABetterMarket() public {
        deal(ICE, address(router), 1_000e18);
        _settle(ICE);
        vm.expectRevert(PactolusFeeRouterV3.NothingToDispute.selector);
        router.dispute(ICE);
        _mover(iceKey);
        uint160 p = _price(iceKey);
        _move(p, 0.95e18); // worse for the seller: not a reason to dispute
        vm.expectRevert(PactolusFeeRouterV3.NothingToDispute.selector);
        router.dispute(ICE);
        _move(p, 1.02e18);
        vm.prank(bob);
        router.dispute(ICE);
        (, uint8 agree) = _ref(ICE);
        assertEq(agree, 0);
        vm.expectRevert(PactolusFeeRouterV3.NothingToDispute.selector);
        router.dispute(ICE);
        vm.expectRevert(); // no route
        router.dispute(EQTR);
    }

    /// currency1 sold: "better" is a lower pool price
    function test_disputeOtherDirection() public {
        _settle(KNTQ);
        _mover(kntqKey);
        uint160 p = _price(kntqKey);
        _move(p, 1.05e18);
        vm.expectRevert(PactolusFeeRouterV3.NothingToDispute.selector);
        router.dispute(KNTQ);
        _move(p, 0.98e18);
        router.dispute(KNTQ);
    }

    /// a price that fell a lot waits until the recent best has faded, then sells
    function test_dailyBound() public {
        _settle(KNTQ);
        _mover(kntqKey);
        _move(_price(kntqKey), 1.12e18); // KNTQ ~20% cheaper, and stays there
        uint256 waited;
        bool refused;
        for (; waited < 200; waited++) {
            _fwd(30 minutes);
            router.poke(KNTQ);
            deal(KNTQ, address(router), 1_000e18);
            try router.convert(KNTQ, 0, 0) { break; }
            catch (bytes memory e) { if (bytes4(e) == PactolusFeeRouterV3.BelowRecentPrice.selector) refused = true; }
        }
        assertTrue(refused);
        assertGt(waited, 48, "more than a day");
        assertLt(waited, 120, "less than two and a half days");
    }

    function testFuzz_peakNeverBelowReferenceForTheSeller(uint256 seed) public {
        _mover(iceKey);
        uint160 p = _price(iceKey);
        for (uint256 i; i < 20; i++) {
            seed = uint256(keccak256(abi.encode(seed)));
            _move(p, 0.9e18 + seed % 0.2e18);
            _fwd(30 minutes + (seed >> 128) % 5 hours);
            uint160 before = router.peakSqrtPriceX96(ICE);
            router.poke(ICE);
            (uint160 ref,) = _ref(ICE);
            uint160 peak = router.peakSqrtPriceX96(ICE);
            assertGe(peak, ref);
            assertLe(peak, before > ref ? before : ref);
        }
    }

    function test_whypeUnwrappedAndNeverRouted() public {
        vm.deal(address(this), 3 ether);
        IWhype(WHYPE).deposit{value: 3 ether}();
        IWhype(WHYPE).transfer(address(router), 3 ether);
        uint256 s = STAKING.balance;
        assertTrue(router.isPayout(WHYPE));
        router.distribute(WHYPE);
        assertEq(STAKING.balance, s + 3 ether);
        assertEq(IERC20r(WHYPE).balanceOf(address(router)), 0);
        assertEq(router.distribute(WHYPE), 0);
        vm.prank(owner);
        vm.expectRevert(PactolusFeeRouterV3.BadRoute.selector);
        router.proposeRoute(WHYPE, PoolKey(USDC, WHYPE, 3000, 60, address(0)), 1e18, 3000, 50);
    }

    function test_collectBothKindsOfSource() public {
        address[] memory v = new address[](3);
        v[0] = address(new OrdersLike{value: 1 ether}(address(router)));
        v[1] = address(new OrdersLike{value: 1 ether}(bob)); // someone else's: skipped
        v[2] = address(this);                                // neither function: skipped
        router.collect(v);
        assertEq(address(router).balance, 1 ether);
    }

    /// sources that use all the gas they get do not keep the others from paying
    function test_collectGasPerSource() public {
        address[] memory v = new address[](4);
        for (uint256 i; i < 3; i++) v[i] = address(new Spender());
        v[3] = address(new OrdersLike{value: 1 ether}(address(router)));
        router.collect{gas: 14_000_000}(v);
        assertEq(address(router).balance, 1 ether);
    }

    /// what a source answers costs nothing but its own gas, however long it is, and it is asked once
    function test_collectLongAnswers() public {
        address[] memory v = new address[](2);
        v[1] = address(new OrdersLike{value: 1 ether}(address(router)));
        for (uint256 i; i < 2; i++) {
            v[0] = address(new LongAnswer(i == 0));
            uint256 g = gasleft();
            router.collect(v);
            assertLt(g - gasleft(), router.SOURCE_GAS() + 200_000);
        }
        assertEq(address(router).balance, 1 ether);
    }

    function test_timelockAtLeastThreeDays() public {
        PactolusFeeRouterV3.RouteInit[] memory none = new PactolusFeeRouterV3.RouteInit[](0);
        vm.expectRevert(PactolusBase.BadConfig.selector);
        new PactolusFeeRouterV3(PM, SV, STAKING, WHYPE, 0, owner, 3 days - 1, none);
        new PactolusFeeRouterV3(PM, SV, STAKING, address(0), 0, owner, 3 days, none);
    }

    // ================================================================== the price a route starts from
    /// EQTSLA proposed and past its timelock; the range is 3% around the market price
    function _readyRoute() internal returns (uint160 p, uint160 lo, uint160 hi) {
        _propose(EQTSLA, eqtslaKey, 0.1e8, 4000);
        _fwd(DELAY);
        _mover(eqtslaKey);
        p = _price(eqtslaKey);
        (lo, hi) = (uint160(uint256(p) * 0.985e18 / 1e18), uint160(uint256(p) * 1.015e18 / 1e18));
    }

    function _apply(address t, uint160 lo, uint160 hi) internal { vm.prank(owner); router.applyRoute(t, lo, hi); }

    /// hours of honest pokes until the first sale
    function _hoursToFirstSale(address t) internal returns (uint256) {
        deal(t, address(router), 0.1e8);
        uint256 t0 = vm.getBlockTimestamp();
        for (uint256 i; i < 48 * 30; i++) {
            _fwd(30 minutes);
            router.poke(t);
            try router.convert(t, 0, 0) { return (vm.getBlockTimestamp() - t0) / 1 hours; } catch {}
        }
        revert("no sale");
    }

    function test_applyRouteInRange() public {
        (uint160 p, uint160 lo, uint160 hi) = _readyRoute();
        _apply(EQTSLA, lo, hi);
        (uint160 ref,) = _ref(EQTSLA);
        assertEq(ref, p);
        assertEq(router.peakSqrtPriceX96(EQTSLA), p);
        assertEq(_hoursToFirstSale(EQTSLA), 12);
    }

    /// a push right before applyRoute, undone right after: without a range it stops honest sales for two weeks
    function test_applyRouteRefusesAPushedPool() public {
        (uint160 p, uint160 lo, uint160 hi) = _readyRoute();
        uint256 snap = vm.snapshotState();
        _move(p, 0.5e18); // currency1 is sold: a lower price is the better one
        _apply(EQTSLA, 0, type(uint160).max);
        _move(p, 1e18);
        assertGt(_hoursToFirstSale(EQTSLA), 13 * 24);
        vm.revertToState(snap);

        for (uint256 i; i < 2; i++) { // in either direction
            _move(p, i == 0 ? 0.5e18 : 2e18);
            vm.prank(owner);
            vm.expectRevert(PactolusFeeRouterV3.PriceOutOfRange.selector);
            router.applyRoute(EQTSLA, lo, hi);
        }
        assertEq(router.getRoutedTokens().length, 3);
        _move(p, 1e18);
        _apply(EQTSLA, lo, hi); // the same proposal, no new timelock
        assertEq(_hoursToFirstSale(EQTSLA), 12);
    }

    /// the market moved since the owner looked: another range is enough, as long as GRACE lasts
    function test_applyRouteAgainWithAnotherRange() public {
        (uint160 p, uint160 lo, uint160 hi) = _readyRoute();
        _move(p, 1.2e18);
        uint160 q = _price(eqtslaKey);
        vm.startPrank(owner);
        vm.expectRevert(PactolusFeeRouterV3.PriceOutOfRange.selector);
        router.applyRoute(EQTSLA, lo, hi);
        vm.expectRevert(PactolusFeeRouterV3.PriceOutOfRange.selector);
        router.applyRoute(EQTSLA, q + 1, type(uint160).max);
        vm.expectRevert(PactolusFeeRouterV3.PriceOutOfRange.selector);
        router.applyRoute(EQTSLA, 0, q - 1);
        vm.expectRevert(PactolusFeeRouterV3.PriceOutOfRange.selector);
        router.applyRoute(EQTSLA, 0, 0);
        vm.warp(vm.getBlockTimestamp() + router.GRACE());
        router.applyRoute(EQTSLA, q, q); // both ends belong to the range
        vm.stopPrank();
        (uint160 ref,) = _ref(EQTSLA);
        assertEq(ref, q);
    }

    /// a refused replacement leaves the route that is active as it was
    function test_refusedReplacementChangesNothing() public {
        _settle(ICE);
        _propose(ICE, iceKey, 1_000e18, 11_000);
        _fwd(DELAY);
        bytes32 was = _routeHash(ICE);
        vm.prank(owner);
        vm.expectRevert(PactolusFeeRouterV3.PriceOutOfRange.selector);
        router.applyRoute(ICE, 1, 2);
        assertEq(_routeHash(ICE), was);
        assertTrue(router.proven(ICE));
        (,,,,, uint64 readyAt) = router.pendingRoute(ICE);
        assertGt(readyAt, 0);
    }

    function _routeHash(address t) internal view returns (bytes32) {
        (bool ok, bytes memory r) = address(router).staticcall(abi.encodeCall(router.routes, (t)));
        require(ok);
        return keccak256(abi.encode(r, router.peakSqrtPriceX96(t)));
    }

    /// the first routes, in the constructor
    function test_firstRoutesHaveARangeToo() public {
        PactolusFeeRouterV3.RouteInit[] memory r = new PactolusFeeRouterV3.RouteInit[](1);
        uint160 p = _price(eqtslaKey);
        r[0] = PactolusFeeRouterV3.RouteInit(EQTSLA, eqtslaKey, 0.1e8, 4000, 50, 0, 0); // forgotten
        vm.expectRevert(PactolusFeeRouterV3.PriceOutOfRange.selector);
        new PactolusFeeRouterV3(PM, SV, STAKING, WHYPE, TIP, owner, DELAY, r);
        (r[0].minSqrtPriceX96, r[0].maxSqrtPriceX96) = (uint160(uint256(p) * 985 / 1000), uint160(uint256(p) * 1015 / 1000));
        new PactolusFeeRouterV3(PM, SV, STAKING, WHYPE, TIP, owner, DELAY, r);
        _mover(eqtslaKey);
        _move(p, 0.5e18);
        vm.expectRevert(PactolusFeeRouterV3.PriceOutOfRange.selector);
        new PactolusFeeRouterV3(PM, SV, STAKING, WHYPE, TIP, owner, DELAY, r);
    }

    /// what a sale delivers is never below reference - price limit - maxFee, wherever the pool is pushed
    function testFuzz_outputFloor(uint256 off) public {
        _settle(ICE);
        deal(ICE, address(router), 110_000e18);
        _mover(iceKey);
        (uint160 ref,) = _ref(ICE);
        _move(ref, bound(off, 0.98e18, 1.02e18));
        try router.convert(ICE, 0, 0) returns (uint256 used, uint256 got) {
            assertGe(got * 10_000, _quote(used, ref, true) * 9_798);
        } catch {}
    }
}
