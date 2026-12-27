// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {PactolusVaultV9, PactolusVaultV9Module} from "../../src/PactolusVaultV9.sol";
import {PactolusFactoryV9} from "../../src/PactolusFactoryV9.sol";
import {PactolusMathV9} from "../../src/PactolusMathV9.sol";
import {PactolusCheckV9} from "../../src/PactolusCheckV9.sol";
import {PactolusOracleV9} from "../../src/PactolusOracleV9.sol";
import {PactolusHyperPrice} from "../../src/PactolusHyperPrice.sol";
import {DeployV9} from "../../script/DeployV9.s.sol";
import {PoolKey, IPoolManager, IStateView} from "../../src/interfaces/IUniswapV4.sol";
import {Att} from "../PactolusVaultV3Fork.t.sol";
import {Core, MockClock, MockRead} from "./CoreMocks.sol";

interface IERC20h { function approve(address, uint256) external returns (bool); }

/// A V9 vault on the real HYPE/USDC pool (local copy of mainnet), with the two keys, Hyperliquid's price and the five real
/// feeds behind each other. Only the HyperCore reads are stand-ins: mainnet has none.
contract HyperVaultForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    uint32 constant PERP = 159;

    PoolKey key = PoolKey(address(0), USDC, 3000, 60, address(0));
    PactolusHyperPrice hyper; PactolusCheckV9 chk; PactolusFactoryV9 factory; PactolusVaultV9 vault; Att trader;
    uint160 mkt; uint256 raw; // the pool's price at the start, and the same as Hyperliquid would give it
    address owner = makeAddr("owner"); address keeper = makeAddr("keeper"); address second = makeAddr("second");
    address alice = makeAddr("alice"); address bob = makeAddr("bob");

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"));
        Core.install();
        (mkt,,,) = SV.getSlot0(keccak256(abi.encode(key)));
        PactolusOracleV9 feeds = new DeployV9().hypeOracle();
        hyper = _hyper(address(feeds));
        raw = hyper.assetPrice(mkt) / 1e14; // 4 decimals
        chk = new PactolusCheckV9(owner, second, address(hyper), 1 days, 15 minutes, 100);
        factory = _factory(address(chk));
        vault = PactolusVaultV9(payable(factory.createVault(key, 1200)));
        trader = new Att(PM, SV, key);
        address[3] memory us = [alice, bob, address(trader)];
        for (uint256 i; i < 3; i++) {
            vm.deal(us[i], 1e26);
            deal(USDC, us[i], 1e15);
            vm.prank(us[i]);
            IERC20h(USDC).approve(address(vault), type(uint256).max);
        }
        for (uint256 i; i < 3; i++) { if (i > 0) _wait(61); _refresh(raw); }
        _keys(mkt);
        _deposit(alice, 50 ether, 5_000e6);
    }

    // ---------------------------------------------------------------- helpers
    function _hyper(address next) internal returns (PactolusHyperPrice) {
        return new PactolusHyperPrice(PactolusHyperPrice.Config(PERP, 2, true, 18, 6, 3 minutes, 2 minutes, 200, 100, next));
    }
    function _factory(address c) internal returns (PactolusFactoryV9) {
        return new PactolusFactoryV9(PM, SV, address(new PactolusVaultV9(address(new PactolusVaultV9Module()))), address(new PactolusMathV9()),
            owner, keeper, makeAddr("treasury"), 1000, 2500, type(uint256).max, 1 days, new address[](0), c);
    }
    function _wait(uint256 s) internal { vm.warp(vm.getBlockTimestamp() + s); }
    function _refresh(uint256 r) internal { Core.price(PERP, r, r); hyper.refresh(); }
    function _mark(PactolusCheckV9 c, uint160 p) internal {
        (address[] memory a, uint160[] memory q) = (new address[](1), new uint160[](1));
        (a[0], q[0]) = (address(vault), p);
        vm.prank(second);
        c.post(a, q, uint64(vm.getBlockTimestamp()));
    }
    /// both keys at this price: the reference takes as many steps as it needs, the pool is next to it
    function _keys(uint160 to) internal {
        while (true) {
            uint256 r = vault.refSqrtPriceX96();
            uint160 x = to > r ? (r * 10_024 / 10_000 > to ? to : uint160(r * 10_024 / 10_000)) : (r * 9_976 / 10_000 < to ? to : uint160(r * 9_976 / 10_000));
            _wait(61);
            _refresh(raw); // the honest refresher goes on; the market has not moved
            trader.swapTo(x);
            _mark(chk, x);
            vm.prank(keeper);
            vault.postReferencePrice(x);
            if (x == to) return;
        }
    }
    function _deposit(address who, uint256 a0, uint256 a1) internal { vm.prank(who); vault.deposit{value: a0}(a0, a1, 0, who); }
    function _off(uint160 p, uint256 sqrtBps) internal pure returns (uint160) { return uint160(uint256(p) * sqrtBps / 10_000); }

    function _refused(bytes4 why) internal {
        (uint160 p,) = vault.sqrtPrice();
        (bool ok, bytes4 w) = PactolusCheckV9(vault.oracle()).passes(address(vault), p);
        assertFalse(ok);
        assertEq(w, why, "the app sees why");
        vm.startPrank(keeper);
        vm.expectRevert(why); vault.redeploy();
        vm.expectRevert(why); vault.rebalance();
        vm.stopPrank();
        vm.expectRevert(why); vault.compound();
        vm.prank(bob);
        vm.expectRevert(why); vault.deposit{value: 1 ether}(1 ether, 60e6, 0, bob);
    }
    function _works() internal {
        uint256 id = vm.snapshotState();
        _wait(601 - 1); // the shortest time between moves; everything is refreshed again
        for (uint256 i; i < 3; i++) { _wait(61); _refresh(raw); }
        (uint160 p,) = vault.sqrtPrice();
        _mark(PactolusCheckV9(vault.oracle()), p);
        vm.prank(keeper); vault.postReferencePrice(p);
        vault.compound();
        vm.prank(keeper); vault.redeploy();
        _deposit(bob, 1 ether, 100e6);
        assertGt(vault.balanceOf(bob), 0);
        vm.revertToState(id);
    }
    function _leaves(address who) internal {
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        (uint256 s, uint256 all) = (vault.balanceOf(who), vault.totalSupply());
        assertGt(s, 0);
        vm.prank(who);
        (uint256 o0, uint256 o1) = vault.withdraw(s, 0, 0, who);
        assertApproxEqAbs(o0, t0 * s / all, 1e6);
        assertApproxEqAbs(o1, t1 * s / all, 10);
    }

    // ----------------------------------------------------------------
    /// an ordinary deposit, without an access list, while the reads themselves are refused to everybody
    function test_fork_worksWithAllThreePrices() public {
        _works();
        Core.MARK.setMode(MockRead.Mode.Undeclared);
        Core.ORACLE.setMode(MockRead.Mode.Undeclared);
        _deposit(bob, 1 ether, 100e6);
        _leaves(bob);
    }

    /// Hyperliquid, the reads or the refresher stop: after three minutes deposits and moves wait, withdrawals do not
    function test_fork_outage() public {
        Core.CLOCK.set(3, 100, 0);
        vm.expectRevert(abi.encodeWithSelector(MockClock.NotLive.selector, 3, 100));
        hyper.refresh();
        _wait(3 minutes + 1);
        _refused(PactolusHyperPrice.NoHyperPrice.selector);
        uint160 a = vault.anchorSqrtPriceX96();
        trader.swapTo(_off(mkt, 9_990));
        vm.prank(keeper);
        vault.postReferencePrice(_off(mkt, 9_990)); // the reference goes on, for stop orders and income
        assertEq(vault.anchorSqrtPriceX96(), a, "the slow prices stay");
        uint256 id = vm.snapshotState();
        _leaves(alice);
        vm.revertToState(id);
        // it comes back after 20 minutes: a first refresh, then a second one two minutes later
        _wait(17 minutes);
        _mark(chk, _off(mkt, 9_990));
        vm.prank(keeper);
        vault.postReferencePrice(_off(mkt, 9_990));
        Core.CLOCK.set(0, 100, 0);
        _refresh(raw);
        _refused(PactolusHyperPrice.TooFewMoments.selector);
        _wait(2 minutes);
        _refresh(raw);
        (uint160 p,) = vault.sqrtPrice();
        (bool ok, bytes4 why) = chk.passes(address(vault), p);
        assertEq(why, bytes4(0));
        assertTrue(ok);
    }

    /// withdrawals, whatever the contract does or has become, and far from every price
    function test_fork_withdrawNeverAsks() public {
        _deposit(bob, 5 ether, 500e6);
        vm.expectCall(address(chk), "", 0);
        vm.expectCall(address(hyper), "", 0);
        trader.swapTo(_off(mkt, 8_000));
        _leaves(bob);
        vm.etch(address(hyper), hex"fe"); // burns all gas it gets
        vm.etch(address(0x806), hex"fe");
        vm.etch(address(0x807), hex"fe");
        vm.etch(address(0xE15), hex"fe");
        _wait(30 days);
        _leaves(alice);
        assertEq(vault.totalSupply(), 1000);
    }

    /// Both keys are stolen and walk the vault away from the market together. Without Hyperliquid's price the vault acts there.
    function test_fork_attack_bothKeysLie() public {
        // the same without: only the two keys
        uint256 id = vm.snapshotState();
        PactolusCheckV9 two = new PactolusCheckV9(owner, second, address(0), 1 days, 15 minutes, 100);
        vm.store(address(vault), _oracleSlot(), bytes32(uint256(uint160(address(two)))));
        assertEq(vault.oracle(), address(two));
        chk = two;
        uint160 far = _off(mkt, 9_700); // about 6% under the market
        _keys(far);
        vault.compound();
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        _deposit(bob, t0 / 10, t1 / 10);
        assertGt(vault.balanceOf(bob), 0, "two keys are enough");
        vm.revertToState(id);

        // no feeds behind it, so that only Hyperliquid's price is tried
        hyper = _hyper(address(0));
        chk = new PactolusCheckV9(owner, second, address(hyper), 1 days, 15 minutes, 100);
        vm.store(address(vault), _oracleSlot(), bytes32(uint256(uint160(address(chk)))));
        _refresh(raw);
        _wait(121);
        _keys(mkt);
        _keys(far);
        (uint160 low, uint160 a) = (vault.recentLowSqrtPriceX96(), vault.anchorSqrtPriceX96());
        assertGe(low, _off(mkt, 9_898), "the slow prices stopped at the band"); // 2% in price is 1.005% in its root
        assertGe(a, low);
        _wait(601);
        _refresh(raw); _wait(61); _refresh(raw); _wait(61); _refresh(raw);
        (uint160 p,) = vault.sqrtPrice();
        _mark(chk, p);
        vm.prank(keeper);
        vault.postReferencePrice(p);
        _refused(PactolusHyperPrice.HyperDisagrees.selector);
        // the thieves store true prices as often as they like: that does not help
        for (uint256 i; i < 20; i++) hyper.refresh();
        _refused(PactolusHyperPrice.HyperDisagrees.selector);
        _leaves(alice);
    }

    /// an existing vault, opened with the two keys alone, gets it through its own timelock; nothing in the vault changes
    function test_fork_existingVaultMovesThroughItsTimelock() public {
        PactolusCheckV9 old = new PactolusCheckV9(owner, second, address(0), 1 days, 15 minutes, 100);
        vault = PactolusVaultV9(payable(_factory(address(old)).createVault(key, 1200)));
        vm.prank(alice); IERC20h(USDC).approve(address(vault), type(uint256).max);
        vm.prank(bob); IERC20h(USDC).approve(address(vault), type(uint256).max);
        _mark(old, mkt);
        _deposit(alice, 5 ether, 500e6);
        hyper = _hyper(address(0)); // the feeds would be a day old in this test
        chk = new PactolusCheckV9(owner, second, address(hyper), 1 days, 15 minutes, 100);
        PactolusVaultV9Module m = PactolusVaultV9Module(address(vault));
        vm.expectRevert(); m.proposeOracle(address(chk));
        vm.startPrank(owner);
        m.proposeOracle(address(chk));
        _wait(1 days - 1);
        vm.expectRevert(); m.applyOracle();
        _wait(1);
        m.applyOracle();
        vm.stopPrank();
        vm.prank(keeper); vault.postReferencePrice(mkt);
        _refused(PactolusCheckV9.NoFreshPrice.selector); // waits until the second key and Hyperliquid's price are there
        _mark(chk, mkt);
        _refused(PactolusHyperPrice.NoHyperPrice.selector);
        _works();
        _leaves(alice);
    }

    /// @dev where the vault keeps `oracle`
    function _oracleSlot() internal view returns (bytes32) {
        for (uint256 i; i < 80; i++) if (address(uint160(uint256(vm.load(address(vault), bytes32(i))))) == vault.oracle()) return bytes32(i);
        revert("not found");
    }
}
