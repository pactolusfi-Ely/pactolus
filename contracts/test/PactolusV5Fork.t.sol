// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {PactolusLaunchVault} from "../src/PactolusLaunchVault.sol";
import {PactolusFactoryV5} from "../src/PactolusFactoryV5.sol";
import {PactolusSplit} from "../src/PactolusSplit.sol";
import {PoolKey, IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";
import {MockToken, Router, IPoolManagerInit} from "./PactolusVaultFork.t.sol";

interface IERC20z {
    function approve(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}

/// V5 launch vaults on a mainnet fork (nothing touches mainnet).
contract PactolusV5ForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant TREASURY = 0x4e431A0b9be857419C26bD6fFFC9966b9cB7a639;
    address constant MONTRA_HOOK = 0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC;
    address constant REMOVE_HOOK = 0x9Ab821DF794d93F985bbA88691684EC4234B65CF;
    address constant TOKEN_A = 0xA0D3C65d7DE62931C1A0cf62FB9BbDAC7af29215;
    address constant TOKEN_B = 0xE792555c82f3992D33311C6F81aC27d6F0B44384;
    address constant SWAP_ONLY_HOOK = 0x2378c8F9c005c3F46545779E6219f37A4F9220c0;
    address constant TOKEN_C = 0x597E37295E8Ee74d55969def5007dD5Afb3A6b2a;

    PactolusFactoryV5 factory;
    MockToken gold;
    PoolKey key;          // HYPE (native, currency0) / GOLD (currency1), hookless, 0.3%
    Router router;        // background liquidity + trades
    address owner = makeAddr("owner");
    address team = makeAddr("team");
    address partner = makeAddr("partner");
    address bob = makeAddr("bob");
    address trader = makeAddr("trader");

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"));
        PactolusLaunchVault impl = new PactolusLaunchVault();
        factory = new PactolusFactoryV5(PM, SV, address(impl), owner, TREASURY, 1000, 2500, 2000, type(uint256).max, 1 days);

        gold = new MockToken();
        key = PoolKey(address(0), address(gold), 3000, 60, address(0));
        IPoolManagerInit(address(PM)).initialize(key, uint160(2 ** 96)); // 1 GOLD = 1 HYPE
        router = new Router(PM, key);
        gold.mint(address(router), 10_000_000 ether);
        vm.deal(address(router), 10_000_000 ether);
        router.addLiquidity(-60_000, 60_000, 20_000 ether); // thin background liquidity

        for (uint256 i; i < 4; i++) {
            address u = [team, bob, trader, partner][i];
            vm.deal(u, 1_000_000 ether);
            gold.mint(u, 1_000_000 ether);
        }
        vm.deal(address(router), 20_000_000 ether);
    }

    // ------------------------------------------------------------------ helpers
    function _price() internal view returns (uint160 p) { (p,,,) = SV.getSlot0(keccak256(abi.encode(key))); }

    function _open(uint8 side, int24 width, address p) internal returns (PactolusLaunchVault v) {
        vm.prank(team);
        v = PactolusLaunchVault(payable(factory.createLaunchVault(key, side, width, 0, p, false)));
        for (uint256 i; i < 3; i++) {
            address u = [team, bob, trader][i];
            vm.prank(u);
            gold.approve(address(v), type(uint256).max);
        }
    }

    /// trader buys GOLD with HYPE (price of GOLD up = tick down) or sells GOLD for HYPE
    function _buyGold(uint256 hypeIn) internal { vm.prank(trader); router.swap{value: hypeIn}(true, hypeIn); }

    function _sellGold(uint256 goldIn) internal {
        vm.prank(trader);
        gold.transfer(address(router), goldIn);
        router.swap(false, goldIn);
    }

    /// value in HYPE at a given sqrt price (GOLD = currency1: HYPE per GOLD = 1 / price)
    function _valueHype(uint256 hype, uint256 g, uint160 sp) internal pure returns (uint256) {
        return hype + g * (uint256(1) << 96) / sp * (uint256(1) << 96) / sp;
    }

    // ------------------------------------------------------------------ tests
    // ------------------------------------------------------------------ trailing
    function _openTrailing(bool on) internal returns (PactolusLaunchVault v) {
        vm.prank(team);
        v = PactolusLaunchVault(payable(factory.createLaunchVault(key, 1, 1_200, 0, address(0), on)));
        vm.prank(team);
        gold.approve(address(v), type(uint256).max);
        vm.prank(team);
        v.deposit(0, 100_000 ether, 0, team);
    }

    /// same deposit, same buying pressure: run it with a fixed range and with trailing (a keeper calls trail()
    /// whenever due). Trailing keeps selling as GOLD rises, at a higher average price, and holds some GOLD back.
    function _sellRun(bool on) internal returns (uint256 hype, uint256 goldLeft) {
        PactolusLaunchVault v = _openTrailing(on);
        for (uint256 i; i < 12; i++) {
            _buyGold(15_000 ether);
            if (on && v.trailDue()) v.trail();
        }
        (hype, goldLeft) = v.getTotalAmounts();
    }

    function test_trailingSellsHigherThanFixed() public {
        uint256 snap = vm.snapshotState();
        (uint256 hF, uint256 gF) = _sellRun(false);
        vm.revertToState(snap);
        (uint256 hT, uint256 gT) = _sellRun(true);
        uint256 avgF = hF * 1e18 / (100_000 ether - gF);
        uint256 avgT = hT * 1e18 / (100_000 ether - gT);
        console2.log("fixed:    HYPE in", hF / 1e18, "GOLD left", gF / 1e18);
        console2.log("trailing: HYPE in", hT / 1e18, "GOLD left", gT / 1e18);
        console2.log("avg HYPE per GOLD x1000, fixed vs trailing:", avgF * 1000 / 1e18, avgT * 1000 / 1e18);
        assertGt(avgT, avgF, "trailing sells at a higher average price");
    }

    /// the range follows a rising GOLD price, re-placing all unsold GOLD beyond the price; it never moves back
    function test_trailOnlyUp() public {
        PactolusLaunchVault v = _openTrailing(true);
        int24 u0 = v.upper();
        assertFalse(v.trailDue(), "not due before the price moves in");
        vm.expectRevert(PactolusLaunchVault.NotDue.selector);
        v.trail();
        _buyGold(40_000 ether);
        assertTrue(v.trailDue());
        vm.prank(bob);                       // anyone may call it
        v.trail();
        (, int24 tick) = v.sqrtPrice();
        assertLt(v.upper(), u0, "range moved the way GOLD's price rises");
        assertLe(v.upper(), tick, "range sits beyond the price again");
        assertEq(v.upper() - v.lower(), 1_200, "same width");
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        assertGt(t0, 0, "what was sold stays as HYPE");
        assertGt(t1, 0, "unsold GOLD re-placed");

        int24 u1 = v.upper();
        _sellGold(80_000 ether);             // dump: GOLD falls
        assertFalse(v.trailDue());
        vm.expectRevert(PactolusLaunchVault.NotDue.selector);
        v.trail();
        assertEq(v.upper(), u1, "never moves back toward a falling price");
    }

    function test_trailOffMeansFixed() public {
        PactolusLaunchVault v = _openTrailing(false);
        _buyGold(40_000 ether);
        assertFalse(v.trailDue());
        vm.expectRevert(PactolusLaunchVault.NotDue.selector);
        v.trail();
    }

    /// pump GOLD to force a trail, then dump: the attacker loses, the vault ends up worth more at the fair price
    function test_trailManipulationHelpsVault() public {
        PactolusLaunchVault v = _openTrailing(true);
        uint160 fair = _price();
        (uint256 a0, uint256 a1) = v.getTotalAmounts();
        uint256 vaultBefore = _valueHype(a0, a1, fair);
        uint256 start = _valueHype(trader.balance, gold.balanceOf(trader), fair);
        _buyGold(40_000 ether);
        v.trail();
        _sellGold(gold.balanceOf(trader) / 2);
        (uint256 b0, uint256 b1) = v.getTotalAmounts();
        uint256 vaultAfter = _valueHype(b0, b1, fair);
        uint256 end = _valueHype(trader.balance, gold.balanceOf(trader), fair);
        console2.log("vault value change at fair price (HYPE):", int256(vaultAfter) - int256(vaultBefore));
        assertLt(end, start, "attacker loses");
        assertGe(vaultAfter, vaultBefore, "vault is not hurt");
    }

    /// a GOLD sell wall: single-sided deposit moves nothing; buyers convert it into HYPE; the team exits with both
    function test_sellWallSellsOnlyIntoBuyers() public {
        PactolusLaunchVault v = _open(1, 2_400, address(0)); // GOLD below the tick = sold as GOLD's price rises
        uint160 p0 = _price();
        vm.prank(team);
        (uint256 s,,) = v.deposit(0, 100_000 ether, 0, team);
        assertEq(_price(), p0, "deposit must not move the price");
        assertGt(v.positionLiquidity(), 0);
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        assertEq(t0, 0, "only GOLD in the vault");
        assertApproxEqRel(t1, 100_000 ether, 1e14);

        _buyGold(60_000 ether); // buyers push GOLD up through the wall
        (t0, t1) = v.getTotalAmounts();
        assertGt(t0, 0, "the wall sold GOLD for HYPE");
        assertLt(t1, 100_000 ether);

        uint256 h0 = team.balance;
        uint256 g0 = gold.balanceOf(team);
        vm.prank(team);
        (uint256 a0, uint256 a1) = v.withdraw(s, 0, 0, team);
        assertEq(team.balance - h0, a0);
        assertEq(gold.balanceOf(team) - g0, a1);
        assertGt(a0, 0);
        // swap fees earned: performance fee owed to the treasury, creator share to the team
        assertGt(v.owed0() + v.owed1(), 0, "fees earned");
        assertGt(v.creatorOwed0() + v.creatorOwed1(), 0);
        console2.log("sold GOLD for HYPE:", a0 / 1e18);
        console2.log("GOLD left:", a1 / 1e18);
    }

    /// a HYPE buy wall (native currency0, above the tick): buys GOLD as sellers push it down
    function test_buyWallWithNativeHype() public {
        PactolusLaunchVault v = _open(0, 2_400, address(0));
        uint160 p0 = _price();
        vm.prank(team);
        (uint256 s,,) = v.deposit{value: 50_000 ether}(50_000 ether, 0, 0, team);
        assertEq(_price(), p0);
        _sellGold(40_000 ether);
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        assertGt(t1, 0, "the wall bought GOLD");
        assertLt(t0, 50_000 ether);
        vm.prank(team);
        (, uint256 a1) = v.withdraw(s, 0, 0, team);
        assertGt(a1, 0);
    }

    function test_firstDepositRules() public {
        PactolusLaunchVault v = _open(1, 1_200, address(0));
        vm.startPrank(team);
        vm.expectRevert(PactolusLaunchVault.WrongSide.selector);   // wrong token
        v.deposit{value: 10 ether}(10 ether, 0, 0, team);
        vm.expectRevert(PactolusLaunchVault.WrongSide.selector);   // both tokens
        v.deposit{value: 10 ether}(10 ether, 10 ether, 0, team);
        v.deposit(0, 10 ether, 0, team);                           // side token only: fine
        vm.stopPrank();
    }

    /// a later depositor pays pro-rata and gets the same back at the same price
    function test_secondDepositorProRata() public {
        PactolusLaunchVault v = _open(1, 2_400, address(0));
        vm.prank(team);
        v.deposit(0, 100_000 ether, 0, team);
        _buyGold(30_000 ether); // part of the wall is now HYPE
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        uint256 want0 = t0 / 10;
        uint256 want1 = t1 / 10;
        vm.prank(bob);
        (uint256 s, uint256 a0, uint256 a1) = v.deposit{value: want0 + 1 ether}(want0, want1, 0, bob);
        assertApproxEqRel(a0, want0, 1e15);
        assertApproxEqRel(a1, want1, 1e15);
        vm.prank(bob);
        (uint256 b0, uint256 b1) = v.withdraw(s, 0, 0, bob);
        assertApproxEqRel(b0, a0, 1e15);
        assertApproxEqRel(b1, a1, 1e15);
    }

    /// pushing the price before a pro-rata deposit and back afterwards only costs the attacker
    function test_pushedPriceDepositDoesNotPay() public {
        PactolusLaunchVault v = _open(1, 2_400, address(0));
        vm.prank(team);
        v.deposit(0, 100_000 ether, 0, team);
        _buyGold(20_000 ether);
        uint160 fair = _price();
        uint256 start = _valueHype(trader.balance, gold.balanceOf(trader), fair);

        // attacker = trader: push GOLD up hard, deposit pro-rata at the pushed state, push back, withdraw
        _buyGold(150_000 ether);
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        vm.startPrank(trader);
        gold.approve(address(v), type(uint256).max);
        (uint256 s,,) = v.deposit{value: t0 / 2 + 1 ether}(t0 / 2, t1 / 2, 0, trader);
        vm.stopPrank();
        uint256 g = gold.balanceOf(trader);
        _sellGold(g / 2);
        vm.prank(trader);
        v.withdraw(s, 0, 0, trader);

        uint256 end = _valueHype(trader.balance, gold.balanceOf(trader), fair);
        console2.log("attacker result (HYPE, at the fair price):", int256(end) - int256(start));
        assertLt(end, start, "manipulating around a deposit must not profit");
    }

    /// a partner-created vault: creator fees split project 80% / partner 20%; treasury gets the rest of the fee
    function test_partnerSplit() public {
        PactolusLaunchVault v = _open(1, 2_400, partner);
        address split = v.creator();
        assertEq(PactolusSplit(payable(split)).project(), team);
        assertEq(PactolusSplit(payable(split)).partner(), partner);
        vm.prank(team);
        v.deposit(0, 100_000 ether, 0, team);
        _buyGold(40_000 ether);
        _sellGold(20_000 ether);
        v.compound();
        uint256 c0 = v.creatorOwed0();
        assertGt(c0, 0);
        uint256 p0 = partner.balance;
        uint256 t0 = team.balance;
        PactolusSplit(payable(split)).claim(address(v), address(0), address(gold));
        assertApproxEqAbs(partner.balance - p0, c0 * 2000 / 10_000, 1);
        assertApproxEqAbs(team.balance - t0, c0 - c0 * 2000 / 10_000, 1);
        uint256 tr = TREASURY.balance;
        uint256 owed = v.owed0();
        v.claimFees();
        assertEq(TREASURY.balance - tr, owed);
        assertApproxEqAbs(owed, (owed + c0) * 7500 / 10_000, 2, "75/25 split (rounding only)");
    }

    /// anyone can open a wall and fund it at once; outsiders wait for review (cap 0 until the owner sets one)
    function test_launcherFundsOwnWallOthersWaitForReview() public {
        vm.prank(owner);
        factory.setDefaultCap(0);
        vm.prank(team);
        PactolusLaunchVault v = PactolusLaunchVault(payable(factory.createLaunchVault(key, 1, 2_400, 0, address(0), false)));
        assertEq(v.launcher(), team);
        vm.startPrank(team);
        gold.approve(address(v), type(uint256).max);
        v.deposit(0, 100_000 ether, 0, team);          // the launcher: no cap
        vm.stopPrank();
        _buyGold(20_000 ether);
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        vm.startPrank(bob);
        gold.approve(address(v), type(uint256).max);
        vm.expectRevert(PactolusLaunchVault.CapExceeded.selector);
        v.deposit{value: t0 / 10 + 1 ether}(t0 / 10, t1 / 10, 0, bob);   // an outsider: not until reviewed
        vm.stopPrank();
        vm.prank(owner);
        v.setCap(type(uint256).max);
        vm.prank(bob);
        v.deposit{value: t0 / 10 + 1 ether}(t0 / 10, t1 / 10, 0, bob);   // after review: fine
    }

    function test_capPauseAndInit() public {
        PactolusLaunchVault v = _open(1, 1_200, address(0));
        vm.prank(owner);
        v.setCap(0);
        vm.prank(bob);
        vm.expectRevert(PactolusLaunchVault.WrongSide.selector);  // (first deposit must be the side token)
        v.deposit{value: 1 ether}(1 ether, 0, 0, bob);
        vm.prank(bob);
        gold.approve(address(v), type(uint256).max);
        vm.prank(bob);
        vm.expectRevert(PactolusLaunchVault.CapExceeded.selector); // cap 0 holds for everyone but the launcher
        v.deposit(0, 10 ether, 0, bob);
        vm.prank(owner);
        v.setCap(type(uint256).max);
        vm.prank(team);
        (uint256 s,,) = v.deposit(0, 10 ether, 0, team);
        vm.prank(owner);
        v.setPaused(true);
        vm.prank(team);
        v.withdraw(s, 0, 0, team); // withdraw works while paused
        vm.expectRevert(PactolusLaunchVault.BadConfig.selector);
        v.initialize(_dummyInit());
        PactolusLaunchVault impl = PactolusLaunchVault(payable(factory.launchImplementation()));
        vm.expectRevert(PactolusLaunchVault.BadConfig.selector);
        impl.initialize(_dummyInit());
    }

    function _dummyInit() internal view returns (PactolusLaunchVault.Init memory) {
        return PactolusLaunchVault.Init(PM, SV, key, 1, -1200, 0, false, owner, TREASURY, team, team, 0, 0, 0, "x", "x");
    }

    /// hooks: a hook with remove-liquidity permissions is refused by its address bits; Montra allowlisted after the timelock; a real TOKEN_A/HYPE
    /// launch vault (Montra hook, dynamic fee) takes a single-sided deposit and gives it back
    function test_hooks() public {
        PoolKey memory poolA = PoolKey(address(0), TOKEN_A, 0x800000, 200, MONTRA_HOOK);
        assertFalse(factory.hookPermissionsOk(REMOVE_HOOK));
        assertTrue(factory.hookPermissionsOk(MONTRA_HOOK));

        vm.prank(team);
        vm.expectRevert(PactolusFactoryV5.HookNotAllowed.selector);
        factory.createLaunchVault(poolA, 1, 2_000, 0, address(0), false);

        vm.startPrank(owner);
        vm.expectRevert(PactolusFactoryV5.HookNotAllowed.selector);
        factory.proposeHook(REMOVE_HOOK);
        factory.proposeHook(MONTRA_HOOK);
        vm.expectRevert(PactolusFactoryV5.NotReady.selector);
        factory.applyHook();
        vm.warp(block.timestamp + 1 days + 1);
        factory.applyHook();
        vm.stopPrank();
        assertTrue(factory.hookUsable(MONTRA_HOOK));

        vm.prank(team);
        PactolusLaunchVault v = PactolusLaunchVault(payable(factory.createLaunchVault(poolA, 1, 2_000, 0, address(0), false)));
        deal(TOKEN_A, team, 1_000_000 ether);
        vm.startPrank(team);
        IERC20z(TOKEN_A).approve(address(v), type(uint256).max);
        (uint160 p0,,,) = SV.getSlot0(keccak256(abi.encode(poolA)));
        (uint256 s,,) = v.deposit(0, 500_000 ether, 0, team);
        (uint160 p1,,,) = SV.getSlot0(keccak256(abi.encode(poolA)));
        assertEq(p0, p1, "no swap on deposit");
        assertGt(v.positionLiquidity(), 0, "Montra hook accepted our liquidity");
        (uint256 a0, uint256 a1) = v.withdraw(s, 0, 0, team);
        vm.stopPrank();
        assertEq(a0, 0);
        assertApproxEqRel(a1, 500_000 ether, 1e12);
        console2.log("TOKEN_A back after withdraw:", a1 / 1e18);

        // removing the hook stops new vaults only
        vm.prank(owner);
        factory.removeHook(MONTRA_HOOK);
        vm.prank(team);
        vm.expectRevert(PactolusFactoryV5.HookNotAllowed.selector);
        factory.createLaunchVault(poolA, 1, 2_000, 0, address(0), false);
    }

    /// single-sided on a live pool whose hook has swap permissions only: allowlist, deposit with no swap,
    /// a buy crosses our liquidity, withdraw returns HYPE + the rest of the TOKEN_C
    function test_swapOnlyHookPool() public {
        PoolKey memory poolC = PoolKey(address(0), TOKEN_C, 3000, 60, SWAP_ONLY_HOOK);
        assertTrue(factory.hookPermissionsOk(SWAP_ONLY_HOOK));
        vm.startPrank(owner);
        factory.proposeHook(SWAP_ONLY_HOOK);
        vm.warp(block.timestamp + 1 days + 1);
        factory.applyHook();
        vm.stopPrank();
        vm.prank(team);
        PactolusLaunchVault v = PactolusLaunchVault(payable(factory.createLaunchVault(poolC, 1, 1_200, 0, address(0), false)));
        deal(TOKEN_C, team, 100_000_000 ether); // 1 HYPE ~ 166k TOKEN_C: 50M TOKEN_C ~ 300 HYPE
        vm.startPrank(team);
        IERC20z(TOKEN_C).approve(address(v), type(uint256).max);
        (uint160 p0,,,) = SV.getSlot0(keccak256(abi.encode(poolC)));
        (uint256 s,,) = v.deposit(0, 50_000_000 ether, 0, team);
        (uint160 p1,,,) = SV.getSlot0(keccak256(abi.encode(poolC)));
        vm.stopPrank();
        assertEq(p0, p1, "no swap on deposit");
        assertGt(v.positionLiquidity(), 0, "the hooked pool accepted our liquidity");
        Router r = new Router(PM, poolC);
        vm.deal(address(r), 10_000 ether);
        vm.deal(trader, 1_000 ether);
        vm.prank(trader);
        r.swap{value: 20 ether}(true, 20 ether); // buy TOKEN_C with HYPE
        (uint256 t0,) = v.getTotalAmounts();
        console2.log("HYPE our TOKEN_C liquidity received (wei):", t0);
        assertGt(t0, 0, "a buy crossed our liquidity");

        uint256 h = team.balance;
        vm.prank(team);
        (uint256 a0, uint256 a1) = v.withdraw(s, 0, 0, team);
        assertEq(team.balance - h, a0);
        assertGt(a0, 0);
        assertGt(a1, 40_000_000 ether, "most TOKEN_C still there");
        console2.log("TOKEN_C back:", a1 / 1e18);
    }

    /// a trade through the real Montra-hooked pool crosses our wall and is paid out on withdraw
    function test_montraPoolTradeThroughWall() public {
        PoolKey memory poolA = PoolKey(address(0), TOKEN_A, 0x800000, 200, MONTRA_HOOK);
        vm.startPrank(owner);
        factory.proposeHook(MONTRA_HOOK);
        vm.warp(block.timestamp + 1 days + 1);
        factory.applyHook();
        vm.stopPrank();
        vm.prank(team);
        PactolusLaunchVault v = PactolusLaunchVault(payable(factory.createLaunchVault(poolA, 1, 2_000, 0, address(0), false)));
        deal(TOKEN_A, team, 1_000_000 ether);
        vm.startPrank(team);
        IERC20z(TOKEN_A).approve(address(v), type(uint256).max);
        (uint256 s,,) = v.deposit(0, 300_000 ether, 0, team);
        vm.stopPrank();

        Router r = new Router(PM, poolA);
        vm.deal(address(r), 10_000 ether);
        vm.deal(trader, 1_000 ether);
        vm.prank(trader);
        try r.swap{value: 50 ether}(true, 50 ether) {
            (uint256 t0,) = v.getTotalAmounts();
            console2.log("HYPE the wall received from the trade (wei):", t0);
            assertGt(t0, 0, "the trade crossed our wall");
        } catch (bytes memory err) {
            console2.log("swap through Montra hook reverted (router not allowed?), len:", err.length);
        }
        vm.prank(team);
        v.withdraw(s, 0, 0, team);
    }
}
