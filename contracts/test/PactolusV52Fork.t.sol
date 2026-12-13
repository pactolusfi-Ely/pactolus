// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {PactolusLaunchVaultV52} from "../src/PactolusLaunchVaultV52.sol";
import {PactolusFactoryV52} from "../src/PactolusFactoryV52.sol";
import {PoolKey, IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";
import {MockToken, Router, IPoolManagerInit} from "./PactolusVaultFork.t.sol";

/// V5.2 single-sided modes (FIXED, LOCK, TRAIL, GROW) on a mainnet fork. HYPE (native, currency0) / GOLD (currency1)
/// at price 1; GOLD sell walls are side 1 (GOLD below the tick, sold as GOLD's price rises = tick falls).
contract PactolusV52ForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant TREASURY = 0x4e431A0b9be857419C26bD6fFFC9966b9cB7a639;

    PactolusFactoryV52 factory;
    MockToken gold;
    PoolKey key;
    Router router;
    address owner = makeAddr("owner");
    address team = makeAddr("team");
    address bob = makeAddr("bob");
    address trader = makeAddr("trader");

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"));
        PactolusLaunchVaultV52 impl = new PactolusLaunchVaultV52();
        factory = new PactolusFactoryV52(PM, SV, address(impl), owner, TREASURY, 1000, 2500, 2000, type(uint256).max, 1 days);
        gold = new MockToken();
        key = PoolKey(address(0), address(gold), 3000, 60, address(0));
        IPoolManagerInit(address(PM)).initialize(key, uint160(2 ** 96));
        router = new Router(PM, key);
        gold.mint(address(router), 10_000_000 ether);
        vm.deal(address(router), 20_000_000 ether);
        router.addLiquidity(-60_000, 60_000, 20_000 ether);
        for (uint256 i; i < 3; i++) {
            address u = [team, bob, trader][i];
            vm.deal(u, 1_000_000 ether);
            gold.mint(u, 1_000_000 ether);
        }
    }

    function _open(uint8 mode) internal returns (PactolusLaunchVaultV52 v) {
        vm.prank(team);
        v = PactolusLaunchVaultV52(payable(factory.createLaunchVault(key, 1, 1_200, 0, address(0), mode)));
        for (uint256 i; i < 3; i++) {
            address u = [team, bob, trader][i];
            vm.prank(u);
            gold.approve(address(v), type(uint256).max);
        }
        vm.prank(team);
        v.deposit(0, 100_000 ether, 0, team);
    }

    function _price() internal view returns (uint160 p) { (p,,,) = SV.getSlot0(keccak256(abi.encode(key))); }
    /// HYPE in the vault that belongs to depositors (the balance minus fees owed to the treasury and creator)
    function _idleHype(PactolusLaunchVaultV52 v) internal view returns (uint256) {
        return address(v).balance - v.owed0() - v.creatorOwed0();
    }

    function _buyGold(uint256 hypeIn) internal { vm.prank(trader); router.swap{value: hypeIn}(true, hypeIn); }

    function _sellGold(uint256 goldIn) internal {
        vm.prank(trader);
        gold.transfer(address(router), goldIn);
        router.swap(false, goldIn);
    }

    function _valueHype(uint256 hype, uint256 g, uint160 sp) internal pure returns (uint256) {
        return hype + g * (uint256(1) << 96) / sp * (uint256(1) << 96) / sp;
    }

    // ------------------------------------------------------------------ LOCK
    /// once fully sold, close() takes the proceeds out of the pool: a price coming back cannot buy GOLD back.
    /// FIXED, for comparison, trades back.
    function test_lockKeepsProceedsWhenPriceComesBack() public {
        uint256 snap = vm.snapshotState();
        PactolusLaunchVaultV52 f = _open(0);       // FIXED
        _buyGold(150_000 ether);                   // through the whole wall
        _sellGold(200_000 ether);                  // and back down
        (, uint256 gFixed) = f.getTotalAmounts();
        vm.revertToState(snap);

        PactolusLaunchVaultV52 v = _open(1);       // LOCK
        assertFalse(v.closeDue());
        vm.expectRevert(PactolusLaunchVaultV52.NotDue.selector);
        v.close();
        _buyGold(150_000 ether);
        assertTrue(v.closeDue(), "fully converted");
        vm.prank(bob);                             // anyone
        v.close();
        assertTrue(v.closed());
        assertEq(v.positionLiquidity(), 0);
        (uint256 h0, uint256 g0) = v.getTotalAmounts();
        _sellGold(200_000 ether);
        (uint256 h1, uint256 g1) = v.getTotalAmounts();
        console2.log("GOLD bought back after the price came back: FIXED", gFixed / 1e18, "LOCK", (g1 - g0) / 1e18);
        assertEq(g1, g0, "LOCK keeps the HYPE (only the deposit's rounding dust stays as GOLD)");
        assertEq(h1, h0, "nothing traded after close");
        assertGt(gFixed, 0, "FIXED traded back");
        v.compound();                              // a closed vault never re-enters the pool
        assertEq(v.positionLiquidity(), 0);
        uint256 hb = team.balance;
        uint256 mine = v.balanceOf(team);
        vm.prank(team);
        v.withdraw(mine, 0, 0, team);
        assertApproxEqRel(team.balance - hb, h1, 1e14, "proceeds out");
    }

    // ------------------------------------------------------------------ TRAIL
    function test_trailKeepsProceedsAside() public {
        PactolusLaunchVaultV52 v = _open(2);
        assertTrue(v.trailing());
        _buyGold(40_000 ether);
        assertTrue(v.trailDue());
        v.trail();
        assertEq(v.buyLiquidity(), 0, "TRAIL does not reinvest");
        (uint256 t0,) = v.getTotalAmounts();
        assertGt(t0, 0);
        assertGt(_idleHype(v), 1 ether, "proceeds idle in the vault");
    }

    // ------------------------------------------------------------------ GROW
    /// GROW: on each trail, the proceeds go into a range just below GOLD's price (HYPE above the tick for side 1),
    /// so if GOLD dips the vault buys some back and earns fees both ways: a two-sided pool around the price
    function test_growPutsProceedsToWork() public {
        PactolusLaunchVaultV52 v = _open(3);
        _buyGold(40_000 ether);
        v.trail();
        (, int24 tick) = v.sqrtPrice();
        assertGt(v.buyLiquidity(), 0, "proceeds in the buy range");
        assertGt(v.buyLower(), tick, "buy range on the other side of the price");
        assertLe(v.upper(), tick, "sell range beyond the price");
        assertLt(_idleHype(v), 1 ether, "almost nothing idle");
        (uint256 a0, uint256 a1) = v.getTotalAmounts();
        _sellGold(20_000 ether);                   // GOLD dips into the buy range
        (uint256 b0, uint256 b1) = v.getTotalAmounts();
        assertGt(b1, a1, "bought GOLD back on the dip");
        assertLt(b0, a0);
        // a second depositor joins pro-rata across both ranges and leaves with the same
        vm.prank(bob);
        (uint256 s, uint256 d0, uint256 d1) = v.deposit{value: b0 / 10 + 1 ether}(b0 / 10, b1 / 10, 0, bob);
        vm.prank(bob);
        (uint256 w0, uint256 w1) = v.withdraw(s, 0, 0, bob);
        assertApproxEqRel(w0, d0, 1e15);
        assertApproxEqRel(w1, d1, 1e15);
        // everyone out: both ranges empty
        uint256 mine = v.balanceOf(team);
        vm.prank(team);
        v.withdraw(mine, 0, 0, team);
        // only the 1,000 locked dead shares' dust is left in the ranges
        assertLt(uint256(v.positionLiquidity()) + v.buyLiquidity(), 1e9, "ranges emptied down to dust");
    }

    /// GROW keeps ratcheting with the price and stays fully invested
    function test_growRatchetsUp() public {
        PactolusLaunchVaultV52 v = _open(3);
        int24 u0 = v.upper();
        for (uint256 i; i < 6; i++) {
            _buyGold(25_000 ether);
            if (v.trailDue()) v.trail();
        }
        assertLt(v.upper(), u0, "moved the way GOLD rises");
        (, int24 tick) = v.sqrtPrice();
        assertLe(v.upper(), tick);
        (uint256 h,) = v.getTotalAmounts();
        assertLt(_idleHype(v) * 100, h, "under 1% of the HYPE idle: the proceeds are invested");
        console2.log("buy-range liquidity after the rally:", v.buyLiquidity());
    }

    /// pump to force a trail, then dump into the buy range: the attacker loses; the vault is not hurt at the fair price
    function test_growManipulation() public {
        PactolusLaunchVaultV52 v = _open(3);
        uint160 fair = _price();
        (uint256 a0, uint256 a1) = v.getTotalAmounts();
        uint256 vaultBefore = _valueHype(a0, a1, fair);
        uint256 start = _valueHype(trader.balance, gold.balanceOf(trader), fair);
        _buyGold(40_000 ether);
        v.trail();
        _sellGold(gold.balanceOf(trader) / 2);
        (uint256 b0, uint256 b1) = v.getTotalAmounts();
        uint256 end = _valueHype(trader.balance, gold.balanceOf(trader), fair);
        console2.log("vault value change at fair price (HYPE):", int256(_valueHype(b0, b1, fair)) - int256(vaultBefore));
        assertLt(end, start, "attacker loses");
        assertGe(_valueHype(b0, b1, fair), vaultBefore, "vault not hurt");
    }

    function test_modesGuard() public {
        PactolusLaunchVaultV52 f = _open(0);
        _buyGold(40_000 ether);
        assertFalse(f.trailDue());
        vm.expectRevert(PactolusLaunchVaultV52.NotDue.selector);
        f.trail();
        vm.expectRevert(PactolusLaunchVaultV52.NotDue.selector);
        f.close();
        vm.prank(team);
        vm.expectRevert(PactolusFactoryV52.BadConfig.selector);
        factory.createLaunchVault(key, 1, 1_200, 0, address(0), 4);
    }
}
