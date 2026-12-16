// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {PactolusStaking} from "../src/PactolusStaking.sol";
import {PactolusFeeRouter} from "../src/PactolusFeeRouter.sol";
import {PactolusBase} from "../src/PactolusBase.sol";
import {PactolusVaultV6} from "../src/PactolusVaultV6.sol";
import {PactolusFactoryV6} from "../src/PactolusFactoryV6.sol";
import {PactolusPricer} from "../src/PactolusPricer.sol";
import {TickMath} from "../src/lib/TickMath.sol";
import {PoolKey, IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";
import {IPoolManagerInit} from "./PactolusVaultFork.t.sol";
import {Att} from "./PactolusVaultV3Fork.t.sol";

interface IERC20s {
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}

/// a staker that tries to re-enter while it is being paid native HYPE
contract ReenteringStaker {
    PactolusStaking s;
    bool public armed;
    constructor(PactolusStaking _s) { s = _s; }
    receive() external payable { if (armed) s.claim(); }
    function arm(bool a) external { armed = a; }
    function stake(address pctls, uint256 a) external { IERC20s(pctls).approve(address(s), a); s.stake(a); }
    function claim() external { s.claim(); }
    function unstake(uint256 a) external { s.unstake(a); }
}

/// a fake "vault" that tries to re-enter the router from claimFees()
contract EvilVault {
    PactolusFeeRouter r;
    bool public blocked;
    bool public blocked2;
    constructor(PactolusFeeRouter _r) { r = _r; }
    function claimFees() external returns (uint256, uint256) {
        try r.distribute(address(0)) {} catch { blocked = true; }
        try r.convert(address(0), 1, 0) {} catch { blocked2 = true; }
        return (0, 0);
    }
}

/// $PCTLS staking + fee router on a mainnet fork: real PCTLS / USDC / KNTQ, a fresh V6 factory + vault whose
/// feeRecipient is the router, a fresh hookless HYPE/PCTLS pool as a second (native-output) route.
/// Both contracts are ownerless: every call below is made by an ordinary address.
contract PactolusStakingForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant PCTLS = 0xdcF07e937fc04aC32CA58d5C580753497451e4c0;
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    address constant HYPE = address(0);
    bytes32 constant HOOKED_ID = 0xc22f862224bc03d2f8c98ab0521571526b9ea5fc2203641faf2301ba9fadfd59;
    uint16 constant TIP = 20;

    PactolusStaking staking;
    PactolusFeeRouter router;
    PactolusFactoryV6 factory;
    PactolusVaultV6 vault;
    PoolKey key;      // USDC/KNTQ 0.3%: the vault's pool, and the KNTQ -> USDC route
    PoolKey hpKey;    // HYPE/PCTLS: the PCTLS -> HYPE route (native output)
    Att trader;
    Att hpTrader;

    address vaultOwner = makeAddr("vaultOwner");
    address keeper = makeAddr("keeper");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"));

        key = PoolKey(USDC, KNTQ, 3000, 60, address(0));
        (uint160 mkt,,,) = SV.getSlot0(HOOKED_ID);
        IPoolManagerInit(address(PM)).initialize(key, mkt);
        hpKey = PoolKey(HYPE, PCTLS, 2500, 50, address(0));
        IPoolManagerInit(address(PM)).initialize(hpKey, TickMath.getSqrtPriceAtTick(69_000));

        staking = new PactolusStaking(PCTLS, USDC);
        PactolusFeeRouter.RouteInit[] memory rts = new PactolusFeeRouter.RouteInit[](2);
        rts[0] = PactolusFeeRouter.RouteInit(KNTQ, key, 100_000e18);
        rts[1] = PactolusFeeRouter.RouteInit(PCTLS, hpKey, 10_000e18);
        router = new PactolusFeeRouter(PM, SV, address(staking), TIP, rts);

        // fresh V6 factory + vault; the performance fees go to the router
        PactolusVaultV6 impl = new PactolusVaultV6();
        PactolusPricer pricer = new PactolusPricer();
        factory = new PactolusFactoryV6(
            PM, SV, address(impl), address(pricer), vaultOwner, keeper, address(router), 1000, 2500, type(uint256).max, 1 days
        );
        vm.prank(carol);
        vault = PactolusVaultV6(payable(factory.createVault(key, 1200)));
        deal(USDC, carol, 1_000_000e6);
        deal(KNTQ, carol, 10_000_000e18);
        vm.startPrank(carol);
        IERC20s(USDC).approve(address(vault), type(uint256).max);
        IERC20s(KNTQ).approve(address(vault), type(uint256).max);
        vault.deposit(50_000e6, 300_000e18, 0, carol);
        vm.stopPrank();

        trader = new Att(PM, SV, key);
        deal(USDC, address(trader), 10_000_000e6);
        deal(KNTQ, address(trader), 100_000_000e18);
        hpTrader = new Att(PM, SV, hpKey);
        vm.deal(address(hpTrader), 1e24);
        deal(PCTLS, address(hpTrader), 1e26);
        hpTrader.liq(66_000, 72_000, 1e24);

        for (uint256 i; i < 2; i++) {
            address u = i == 0 ? alice : bob;
            deal(PCTLS, u, 200_000_000e18);
            vm.prank(u);
            IERC20s(PCTLS).approve(address(staking), type(uint256).max);
        }
        deal(USDC, address(this), 1_000_000e6);
        vm.deal(address(this), 1_000 ether);
        IERC20s(USDC).approve(address(staking), type(uint256).max);
    }

    receive() external payable {}

    // ------------------------------------------------------------------ helpers
    /// (vm.getBlockTimestamp: with via_ir, block.timestamp read twice in one function can be cached across a warp)
    function _fwd(uint256 secs) internal { vm.warp(vm.getBlockTimestamp() + secs); }

    function _poolPrice(PoolKey memory k) internal view returns (uint160 p) {
        (p,,,) = SV.getSlot0(keccak256(abi.encode(k)));
    }

    function _ref(address token) internal view returns (uint160 ref, uint8 agree) {
        (,,,, ref,,, agree,) = router.routes(token);
    }

    /// two pokes, 30 minutes apart, with a quiet pool: the route is ready to swap
    function _settle(address token) internal {
        _fwd(30 minutes);
        router.poke(token);
        _fwd(30 minutes);
        router.poke(token);
    }

    /// swaps back and forth in the vault's pool, then realises the fees in the vault
    function _makeFees(uint256 rounds) internal {
        uint160 fair = _poolPrice(key);
        for (uint256 i; i < rounds; i++) {
            trader.swapTo(uint160(uint256(fair) * 1.004e18 / 1e18));
            trader.swapTo(uint160(uint256(fair) * 0.996e18 / 1e18));
        }
        trader.swapTo(fair);
        vault.compound();
    }

    function _collect() internal {
        address[] memory v = new address[](1);
        v[0] = address(vault);
        router.collect(v);
    }

    /// value of an amount of currency1 in currency0 at sqrt price p
    function _in0(uint256 amt1, uint160 p) internal pure returns (uint256) {
        return amt1 * (uint256(1) << 96) / p * (uint256(1) << 96) / p;
    }

    // ================================================================== staking
    function test_stakeUnstake() public {
        uint256 b0 = IERC20s(PCTLS).balanceOf(alice);
        vm.prank(alice);
        staking.stake(1_000_000e18);
        assertEq(staking.balanceOf(alice), 1_000_000e18);
        assertEq(staking.totalStaked(), 1_000_000e18);
        assertEq(IERC20s(PCTLS).balanceOf(address(staking)), 1_000_000e18);

        // no cooldown: out in the next block, in full
        _fwd(12);
        vm.prank(alice);
        staking.unstake(400_000e18);
        assertEq(staking.balanceOf(alice), 600_000e18);
        vm.prank(alice);
        vm.expectRevert(PactolusStaking.Insufficient.selector);
        staking.unstake(600_000e18 + 1);
        vm.prank(bob);
        vm.expectRevert(PactolusStaking.Insufficient.selector);
        staking.unstake(1); // not his
        vm.prank(alice);
        staking.unstake(600_000e18);
        assertEq(IERC20s(PCTLS).balanceOf(alice), b0, "all PCTLS back");
        assertEq(staking.totalStaked(), 0);

        vm.prank(alice);
        vm.expectRevert(PactolusStaking.ZeroAmount.selector);
        staking.stake(0);
    }

    function test_streamingMath() public {
        vm.prank(alice);
        staking.stake(1_000_000e18);
        staking.notifyReward(USDC, 700e6);
        assertEq(staking.earned(alice, USDC), 0, "nothing at once");
        _fwd(1 days);
        assertApproxEqAbs(staking.earned(alice, USDC), 100e6, 10, "1/7 after a day");
        _fwd(2.5 days);
        assertApproxEqAbs(staking.earned(alice, USDC), 350e6, 10, "half at half time");
        _fwd(10 days);
        assertApproxEqAbs(staking.earned(alice, USDC), 700e6, 10, "all of it, and no more, after 7 days");
        assertLe(staking.earned(alice, USDC), 700e6);
        vm.prank(alice);
        staking.claim();
        assertApproxEqAbs(IERC20s(USDC).balanceOf(alice), 700e6, 10);
        assertEq(staking.earned(alice, USDC), 0);
    }

    /// stake a huge amount right before the rewards arrive, leave right after: earns only the seconds staked
    function test_snipingDoesNotPay() public {
        vm.prank(alice);
        staking.stake(1_000_000e18);
        _fwd(3 days);

        vm.prank(bob);
        staking.stake(100_000_000e18); // 100x alice, same block as the rewards
        staking.notifyReward(USDC, 700e6);
        _fwd(12);
        vm.startPrank(bob);
        staking.unstake(100_000_000e18);
        staking.claim();
        vm.stopPrank();
        uint256 sniped = IERC20s(USDC).balanceOf(bob);
        console2.log("sniper got (USDC 6dp) of 700e6:", sniped);
        assertLe(sniped, uint256(700e6) * 12 / 7 days + 1, "at most 12 seconds of a 7 day stream");

        _fwd(7 days);
        assertGe(staking.earned(alice, USDC), 700e6 - sniped - 10, "the long-term staker gets the rest");
    }

    function test_multipleStakersFair() public {
        vm.prank(alice);
        staking.stake(1_000_000e18);
        staking.notifyReward(USDC, 700e6);
        staking.notifyReward{value: 70 ether}(HYPE, 70 ether);
        _fwd(3.5 days);
        vm.prank(bob);
        staking.stake(1_000_000e18); // same size, second half only
        _fwd(3.5 days);
        assertApproxEqAbs(staking.earned(alice, USDC), 525e6, 10, "alice: 350 alone + half of 350");
        assertApproxEqAbs(staking.earned(bob, USDC), 175e6, 10, "bob: half of the second half");
        assertApproxEqRel(staking.earned(alice, HYPE), 52.5 ether, 1e12);
        assertApproxEqRel(staking.earned(bob, HYPE), 17.5 ether, 1e12);

        // 3:1 from here on a new stream
        vm.prank(bob);
        staking.stake(2_000_000e18);
        staking.notifyReward(USDC, 400e6);
        _fwd(7 days);
        assertApproxEqAbs(staking.earned(alice, USDC), 525e6 + 100e6, 10);
        assertApproxEqAbs(staking.earned(bob, USDC), 175e6 + 300e6, 10);
        // never promises more than it holds
        assertLe(staking.earned(alice, USDC) + staking.earned(bob, USDC), IERC20s(USDC).balanceOf(address(staking)));
        assertLe(staking.earned(alice, HYPE) + staking.earned(bob, HYPE), address(staking).balance);
    }

    function test_nativeHypeRewards() public {
        vm.prank(alice);
        staking.stake(1_000_000e18);
        vm.expectRevert(PactolusStaking.BadValue.selector);
        staking.notifyReward{value: 1 ether}(HYPE, 2 ether);
        vm.expectRevert(PactolusStaking.BadValue.selector);
        staking.notifyReward{value: 1 ether}(USDC, 1e6);
        vm.expectRevert(PactolusStaking.NotRewardToken.selector);
        staking.notifyReward(KNTQ, 1e18); // the reward tokens are fixed: HYPE and USDC
        staking.notifyReward{value: 70 ether}(HYPE, 70 ether);
        _fwd(7 days);
        uint256 b = alice.balance;
        vm.prank(alice);
        staking.claimToken(HYPE);
        assertApproxEqRel(alice.balance - b, 70 ether, 1e12, "paid in native HYPE");
        // plain sends are refused: HYPE comes in only through notifyReward
        (bool ok,) = address(staking).call{value: 1 ether}("");
        assertFalse(ok);
    }

    /// while nobody is staked the stream waits, nothing is lost
    function test_emptyPeriodPausesStream() public {
        staking.notifyReward(USDC, 700e6);
        _fwd(3 days);
        vm.prank(alice);
        staking.stake(1e18);
        _fwd(3.5 days);
        assertApproxEqAbs(staking.earned(alice, USDC), 350e6, 10, "the 7 days start with the first staker");
        vm.prank(alice);
        staking.unstake(1e18);
        _fwd(30 days); // empty again
        vm.prank(bob);
        staking.stake(5e18);
        _fwd(3.5 days + 1);
        assertApproxEqAbs(staking.earned(bob, USDC), 350e6, 10);
        assertApproxEqAbs(staking.earned(alice, USDC), 350e6, 10);
    }

    /// anyone can add rewards, and nobody can use that to slow the stream down
    function test_permissionlessNotifyCannotSlowStream() public {
        vm.prank(alice);
        staking.stake(1_000_000e18);
        staking.notifyReward(USDC, 700e6);
        (,, uint256 rate0,,) = staking.rewards(USDC);

        // a stranger adds dust every day: it only waits in the queue, the rate and the end do not move
        deal(USDC, bob, 1_000e6);
        vm.prank(bob);
        IERC20s(USDC).approve(address(staking), type(uint256).max);
        for (uint256 i; i < 3; i++) {
            _fwd(1 days);
            vm.prank(bob);
            staking.notifyReward(USDC, 1);
        }
        (uint64 finish,, uint256 rate1,, uint256 queued) = staking.rewards(USDC);
        assertEq(rate1, rate0, "rate untouched");
        assertEq(queued, 3, "dust is queued");
        assertApproxEqAbs(staking.earned(alice, USDC), 300e6, 10, "still 100 a day");

        // a real amount (not less than what already streamed out) joins at once: rate goes up, never down
        _fwd(0.5 days);
        vm.prank(bob);
        staking.notifyReward(USDC, 350e6);
        (uint64 finish2,, uint256 rate2,, uint256 queued2) = staking.rewards(USDC);
        assertGe(rate2, rate0);
        assertEq(queued2, 0);
        assertEq(finish2, vm.getBlockTimestamp() + 7 days);
        assertGt(finish2, finish);

        // later, a smaller amount would lower the rate: it waits for the end of the stream, then streams
        _fwd(2 days);
        vm.prank(bob);
        staking.notifyReward(USDC, 100e6);
        (,, uint256 rate3,, uint256 queued3) = staking.rewards(USDC);
        assertEq(rate3, rate2);
        assertEq(queued3, 100e6);
        _fwd(5 days);
        assertApproxEqAbs(staking.earned(alice, USDC), 1050e6 + 3, 10);
        staking.roll(); // anyone; any stake / unstake / claim does it too
        _fwd(7 days);
        assertApproxEqAbs(staking.earned(alice, USDC), 1150e6 + 3, 10, "every unit added was paid to stakers");
        assertLe(staking.earned(alice, USDC), IERC20s(USDC).balanceOf(address(staking)));
    }

    /// rewards follow the share of the stake: no tiers, no discounts
    function test_rewardsProportionalToShare() public {
        vm.prank(alice);
        staking.stake(1_000_000e18);
        vm.prank(bob);
        staking.stake(3_000_000e18);
        assertEq(staking.shareBps(alice), 2500);
        assertEq(staking.shareBps(bob), 7500);
        staking.notifyReward(USDC, 1_000e6);
        _fwd(7 days);
        assertApproxEqAbs(staking.earned(alice, USDC), 250e6, 10, "25% of the stake earns 25%");
        assertApproxEqAbs(staking.earned(bob, USDC), 750e6, 10);
    }

    /// no admin surface at all, and the fixed settings are bounded at construction
    function test_immutableNoAdmin() public {
        string[12] memory sigs = [
            "owner()", "keeper()", "treasury()", "transferOwnership(address)", "setPaused(bool)", "pause()",
            "rescue(address,address,uint256)", "feeDiscountBps(address)", "setNotifier(address,bool)",
            "setRoute(address,(address,address,uint24,int24,address))", "setSplit(uint16,uint16)", "queue(bytes)"
        ];
        for (uint256 i; i < sigs.length; i++) {
            bytes memory data = abi.encodePacked(bytes4(keccak256(bytes(sigs[i]))), new bytes(320));
            (bool a,) = address(staking).call(data);
            (bool b,) = address(router).call(data);
            assertFalse(a || b, sigs[i]);
        }
        assertEq(router.getRoutedTokens().length, 2);

        vm.expectRevert(PactolusBase.BadConfig.selector);
        new PactolusStaking(PCTLS, PCTLS);

        // routes: hookless only, pool must exist, HYPE / USDC are never sold, tip <= 0.5%
        PactolusFeeRouter.RouteInit[] memory r = new PactolusFeeRouter.RouteInit[](1);
        r[0] = PactolusFeeRouter.RouteInit(KNTQ, PoolKey(USDC, KNTQ, 3000, 60, address(1)), 1e18);
        vm.expectRevert(PactolusBase.BadConfig.selector);
        new PactolusFeeRouter(PM, SV, address(staking), TIP, r);
        r[0] = PactolusFeeRouter.RouteInit(KNTQ, PoolKey(USDC, KNTQ, 777, 13, address(0)), 1e18);
        vm.expectRevert(PactolusBase.BadConfig.selector);
        new PactolusFeeRouter(PM, SV, address(staking), TIP, r);
        r[0] = PactolusFeeRouter.RouteInit(USDC, key, 1e18);
        vm.expectRevert(PactolusBase.BadConfig.selector);
        new PactolusFeeRouter(PM, SV, address(staking), TIP, r);
        r[0] = PactolusFeeRouter.RouteInit(KNTQ, key, 1e18);
        vm.expectRevert(PactolusBase.BadConfig.selector);
        new PactolusFeeRouter(PM, SV, address(staking), 51, r);
    }

    function test_stakingReentrancy() public {
        ReenteringStaker evil = new ReenteringStaker(staking);
        deal(PCTLS, address(evil), 1_000_000e18);
        evil.stake(PCTLS, 1_000_000e18);
        staking.notifyReward{value: 7 ether}(HYPE, 7 ether);
        _fwd(7 days);
        evil.arm(true);
        vm.expectRevert(PactolusBase.TransferFailed.selector);
        evil.claim(); // its receive() re-enters claim(): Locked, so the payout to it fails
        // unstaking never pays reward tokens, so it cannot be used (or blocked) this way
        evil.unstake(1_000_000e18);
        assertEq(IERC20s(PCTLS).balanceOf(address(evil)), 1_000_000e18);
        evil.arm(false);
        evil.claim();
        assertApproxEqRel(address(evil).balance, 7 ether, 1e12, "paid once");
    }

    // ================================================================== router
    /// real vault -> router -> staking: 100% of what reaches the router goes to the stakers
    function test_collectAndDistributeAllToStakers() public {
        vm.prank(alice);
        staking.stake(1_000_000e18);
        _makeFees(10);
        (uint256 o0, uint256 o1) = (vault.owed0(), vault.owed1());
        assertGt(o0, 0);
        assertGt(o1, 0);
        vm.prank(bob); // anyone
        _collect();
        assertEq(IERC20s(USDC).balanceOf(address(router)), o0, "USDC fees arrived");
        assertEq(IERC20s(KNTQ).balanceOf(address(router)), o1, "KNTQ fees arrived");
        console2.log("perf fees collected: USDC (6dp)", o0, "KNTQ (18dp)", o1);

        // KNTQ is not a reward token: it has to be converted first
        vm.expectRevert(PactolusFeeRouter.NotPayout.selector);
        router.distribute(KNTQ);

        vm.prank(bob); // anyone
        router.distribute(USDC);
        assertEq(IERC20s(USDC).balanceOf(address(staking)), o0, "100% to staking");
        assertEq(IERC20s(USDC).balanceOf(address(router)), 0);
        assertEq(router.distribute(USDC), 0, "nothing left: no-op");

        // HYPE fees (e.g. from a HYPE vault) go the same way
        vm.deal(address(router), 10 ether);
        router.distribute(HYPE);
        assertEq(address(staking).balance, 10 ether);

        _fwd(7 days);
        assertApproxEqAbs(staking.earned(alice, USDC), o0, 10, "the staker earned all of it over 7 days");
        assertApproxEqRel(staking.earned(alice, HYPE), 10 ether, 1e12);
    }

    /// repeated small distributes cannot stall the stream (they queue in staking until they fit)
    function test_frequentDistributeKeepsStreaming() public {
        vm.prank(alice);
        staking.stake(1_000_000e18);
        vm.deal(address(router), 70 ether);
        router.distribute(HYPE);
        for (uint256 i; i < 6; i++) {
            _fwd(1 days);
            vm.deal(address(router), 1 ether);
            router.distribute(HYPE);
        }
        _fwd(1 days);
        assertGe(staking.earned(alice, HYPE), 70 ether - 1e9, "the first 70 were fully paid in their 7 days");
        staking.roll();
        _fwd(7 days);
        assertApproxEqRel(staking.earned(alice, HYPE), 76 ether, 1e12);
    }

    function test_convertKntqThenDistribute() public {
        _makeFees(10);
        _collect();
        uint256 kntq = IERC20s(KNTQ).balanceOf(address(router));
        uint256 usdc0 = IERC20s(USDC).balanceOf(address(router));
        uint160 fair = _poolPrice(key);

        // a route needs a sustained price first: two pokes, 30 minutes apart, that agree with the reference
        vm.expectRevert(PactolusFeeRouter.NotSettled.selector);
        router.convert(KNTQ, kntq, 0);
        vm.expectRevert(PactolusFeeRouter.TooSoon.selector);
        router.poke(KNTQ);
        _fwd(30 minutes);
        router.poke(KNTQ);
        vm.expectRevert(PactolusFeeRouter.NotSettled.selector);
        router.convert(KNTQ, kntq, 0);
        vm.expectRevert(PactolusFeeRouter.TooSoon.selector);
        router.poke(KNTQ);
        _fwd(30 minutes);
        vm.prank(carol); // anyone
        router.poke(KNTQ);

        vm.prank(bob); // anyone
        (uint256 used, uint256 got) = router.convert(KNTQ, type(uint256).max, 0);
        assertEq(used, kntq, "all of it (below the route's cap)");
        assertEq(IERC20s(KNTQ).balanceOf(address(router)), 0);
        uint256 tip = got * TIP / 10_000;
        assertEq(IERC20s(USDC).balanceOf(bob), tip, "caller tip: 0.2% of the output");
        assertEq(IERC20s(USDC).balanceOf(address(router)), usdc0 + got - tip);
        uint256 fairOut = _in0(kntq, fair);
        console2.log("KNTQ fees converted: USDC out (6dp)", got, "fair value", fairOut);
        assertGe(got, fairOut * 9960 / 10_000, "at the pool price minus the 0.3% LP fee");
        assertLe(got, fairOut);

        router.distribute(USDC);
        assertEq(IERC20s(USDC).balanceOf(address(staking)), usdc0 + got - tip, "everything else to the stakers");

        // the caller's minOut is honoured
        deal(KNTQ, address(router), 100e18);
        _fwd(30 minutes);
        vm.expectRevert(PactolusFeeRouter.Slippage.selector);
        router.convert(KNTQ, 100e18, _in0(100e18, fair));
    }

    function test_convertRejectsManipulatedPrice() public {
        deal(KNTQ, address(router), 1_000e18);
        uint160 fair = _poolPrice(key);
        _settle(KNTQ);

        // someone pushes KNTQ ~4% cheaper right before the swap: refused
        trader.swapTo(uint160(uint256(fair) * 1.02e18 / 1e18));
        vm.expectRevert(PactolusFeeRouter.PriceDeviation.selector);
        router.convert(KNTQ, 1_000e18, 0);
        // pushed the other way (a too-good price is a manipulated price too): refused
        trader.swapTo(uint160(uint256(fair) * 0.98e18 / 1e18));
        vm.expectRevert(PactolusFeeRouter.PriceDeviation.selector);
        router.convert(KNTQ, 1_000e18, 0);

        // pushed inside the band (0.8% worse): it trades, and the loss is bounded by the band + LP fee
        trader.swapTo(uint160(uint256(fair) * 1.004e18 / 1e18));
        (uint256 used, uint256 got) = router.convert(KNTQ, 1_000e18, 0);
        uint256 fairOut = _in0(used, fair);
        console2.log("in-band push: got", got, "fair", fairOut);
        assertGe(got, fairOut * 9860 / 10_000, "never worse than reference - 1% - LP fee");
    }

    /// push the pool, poke in the same block, push back: the reference moves one small step and the route
    /// is locked until the price has been quiet again
    function test_oneBlockManipulationOfReferenceFails() public {
        deal(KNTQ, address(router), 1_000e18);
        uint160 fair = _poolPrice(key);
        _settle(KNTQ);
        (uint160 ref0, uint8 agree0) = _ref(KNTQ);
        assertEq(ref0, fair);
        assertEq(agree0, 2);

        _fwd(30 minutes);
        trader.swapTo(uint160(uint256(fair) * 1.05e18 / 1e18)); // +10% price
        router.poke(KNTQ);
        (uint160 ref1, uint8 agree1) = _ref(KNTQ);
        assertLe(uint256(ref1) * 1e18 / ref0, 1.0025e18, "moved at most 0.5% in price (0.25% in sqrt)");
        assertGt(ref1, ref0);
        assertEq(agree1, 0, "and the agreement count is reset");

        // attacker keeps the pool where the reference is, to sell into the router's swap: not settled
        trader.swapTo(ref1);
        vm.expectRevert(PactolusFeeRouter.NotSettled.selector);
        router.convert(KNTQ, 1_000e18, 0);
        // back at the fair price: the honest pokes walk the reference back, and it needs two agreeing pokes again
        trader.swapTo(fair);
        vm.expectRevert(PactolusFeeRouter.NotSettled.selector);
        router.convert(KNTQ, 1_000e18, 0);
        _fwd(30 minutes);
        router.poke(KNTQ);
        vm.expectRevert(PactolusFeeRouter.NotSettled.selector);
        router.convert(KNTQ, 1_000e18, 0);
        _fwd(30 minutes);
        router.poke(KNTQ);
        (uint160 ref3, uint8 agree3) = _ref(KNTQ);
        assertEq(ref3, fair);
        assertEq(agree3, 2);
        router.convert(KNTQ, 1_000e18, 0);
    }

    /// holding the pool 10% off for hours only drags the reference 0.5% per half hour
    function test_sustainedManipulationIsSlow() public {
        uint160 fair = _poolPrice(key);
        _settle(KNTQ);
        trader.swapTo(uint160(uint256(fair) * 1.05e18 / 1e18));
        for (uint256 i; i < 6; i++) { // 3 hours
            _fwd(30 minutes);
            router.poke(KNTQ);
        }
        (uint160 ref,) = _ref(KNTQ);
        assertLe(uint256(ref) * uint256(ref) / 1e18 * 1e18 / (uint256(fair) * uint256(fair) / 1e18), 1.0305e18, "<= ~3% after 3 hours");
        // and while the pool is that far from the reference nothing can be swapped
        deal(KNTQ, address(router), 1_000e18);
        vm.expectRevert(PactolusFeeRouter.NotSettled.selector);
        router.convert(KNTQ, 1_000e18, 0);
    }

    /// PCTLS -> HYPE route: per-swap size cap, one swap per 30 minutes, native output, stale reference
    function test_sizeCapIntervalAndNativeOutput() public {
        deal(PCTLS, address(router), 25_000e18);
        uint160 fair = _poolPrice(hpKey);
        _settle(PCTLS);

        vm.prank(bob);
        (uint256 used, uint256 got) = router.convert(PCTLS, type(uint256).max, 0);
        assertEq(used, 10_000e18, "capped at the route's maxSwap");
        uint256 tip = got * TIP / 10_000;
        assertEq(bob.balance, tip, "tip paid in HYPE");
        assertEq(address(router).balance, got - tip);
        uint256 fairOut = _in0(used, fair);
        console2.log("PCTLS -> HYPE: got (wei)", got, "fair", fairOut);
        assertGe(got, fairOut * 9960 / 10_000);
        assertLe(got, fairOut);

        vm.expectRevert(PactolusFeeRouter.TooSoon.selector);
        router.convert(PCTLS, 10_000e18, 0);
        _fwd(30 minutes);
        router.convert(PCTLS, 10_000e18, 0);

        // nobody poked for more than 2 hours: swaps stop until someone does
        _fwd(2 hours);
        vm.expectRevert(PactolusFeeRouter.StaleReference.selector);
        router.convert(PCTLS, 10_000e18, 0);
        router.poke(PCTLS);
        (, got) = router.convert(PCTLS, 10_000e18, 0);
        assertEq(IERC20s(PCTLS).balanceOf(address(router)), 0, "5,000 left: all sold");

        uint256 hype = address(router).balance;
        router.distribute(HYPE);
        assertEq(address(staking).balance, hype, "the HYPE goes to the stakers");
    }

    /// a swap bigger than the band allows only fills up to the price limit; the rest stays
    function test_convertStopsAtPriceLimit() public {
        deal(KNTQ, address(router), 90_000e18); // more than the pool can take within 1%
        uint160 fair = _poolPrice(key);
        _settle(KNTQ);
        (uint256 used, uint256 got) = router.convert(KNTQ, 90_000e18, 0);
        assertLt(used, 90_000e18, "partial fill");
        assertEq(IERC20s(KNTQ).balanceOf(address(router)), 90_000e18 - used);
        assertGe(got, _in0(used, fair) * 9860 / 10_000, "average price inside the band");
        uint160 p = _poolPrice(key);
        assertLe(uint256(p) * 1e18 / fair, 1.005e18, "pool moved at most 1% in price");
    }

    /// tokens without a route just stay; routes cannot be added
    function test_noRouteAccumulates() public {
        address ICE = makeAddr("someToken");
        vm.expectRevert(PactolusFeeRouter.NoRoute.selector);
        router.convert(ICE, 1e18, 0);
        vm.expectRevert(PactolusFeeRouter.NoRoute.selector);
        router.poke(ICE);
        vm.expectRevert(PactolusFeeRouter.NoRoute.selector);
        router.convert(USDC, 1e6, 0); // reward tokens are never sold
        vm.expectRevert(PactolusFeeRouter.NotPayout.selector);
        router.distribute(ICE);
        _settle(KNTQ);
        vm.expectRevert(PactolusFeeRouter.ZeroAmount.selector);
        router.convert(KNTQ, 1e18, 0); // nothing to sell
    }

    function test_routerReentrancyAndBadVaults() public {
        EvilVault evil = new EvilVault(router);
        vm.deal(address(router), 10 ether);
        address[] memory v = new address[](3);
        v[0] = address(evil);
        v[1] = address(0xBEEF);   // not a contract
        v[2] = address(vault);
        _makeFees(3);
        uint256 o0 = vault.owed0();
        router.collect(v);
        assertTrue(evil.blocked() && evil.blocked2(), "re-entering from claimFees() is locked out");
        assertEq(address(router).balance, 10 ether, "nothing moved by the re-entry");
        assertEq(IERC20s(USDC).balanceOf(address(router)), o0, "the real vault was still collected");

        // only the PoolManager, and only during the router's own swap, may call the callback
        vm.expectRevert(PactolusFeeRouter.BadCallback.selector);
        router.unlockCallback("");
        vm.prank(address(PM));
        vm.expectRevert(PactolusFeeRouter.BadCallback.selector);
        router.unlockCallback("");
    }
}
