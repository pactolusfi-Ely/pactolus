// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {PactolusVaultV6} from "../src/PactolusVaultV6.sol";
import {PactolusFactoryV6} from "../src/PactolusFactoryV6.sol";
import {PactolusPricer} from "../src/PactolusPricer.sol";
import {PactolusSplit} from "../src/PactolusSplit.sol";
import {PoolKey, IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";
import {IPoolManagerInit} from "./PactolusVaultFork.t.sol";
import {Att} from "./PactolusVaultV3Fork.t.sol";

interface IERC20v {
    function approve(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}

/// V6: any-ratio (incl. single-sided) deposits into an active two-sided vault, on a mainnet fork.
/// Fresh hookless USDC/KNTQ 0.3% pool at the market price; the vault is its only LP.
contract PactolusVaultV6ForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    bytes32 constant HOOKED_ID = 0xc22f862224bc03d2f8c98ab0521571526b9ea5fc2203641faf2301ba9fadfd59;
    address constant TREASURY = 0x4e431A0b9be857419C26bD6fFFC9966b9cB7a639;

    PactolusFactoryV6 factory;
    PoolKey key;
    PactolusVaultV6 vault;
    Att trader;
    address owner = makeAddr("owner");
    address keeper = makeAddr("keeper");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address partner = makeAddr("partner");

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"));
        PactolusVaultV6 impl = new PactolusVaultV6();
        PactolusPricer pricer = new PactolusPricer();
        factory = new PactolusFactoryV6(PM, SV, address(impl), address(pricer), owner, keeper, TREASURY, 1000, 2500, type(uint256).max, 1 days);
        key = PoolKey(USDC, KNTQ, 3000, 60, address(0));
        (uint160 mkt,,,) = SV.getSlot0(HOOKED_ID);
        IPoolManagerInit(address(PM)).initialize(key, mkt);
        vm.prank(alice);
        vault = PactolusVaultV6(payable(factory.createVault(key, 1200)));
        trader = new Att(PM, SV, key);
        deal(USDC, address(trader), 10_000_000e6);
        deal(KNTQ, address(trader), 100_000_000e18);
        for (uint256 i; i < 2; i++) {
            address u = i == 0 ? alice : bob;
            deal(USDC, u, 100_000e6);
            deal(KNTQ, u, 1_000_000e18);
            vm.startPrank(u);
            IERC20v(USDC).approve(address(vault), type(uint256).max);
            IERC20v(KNTQ).approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
        vm.prank(alice);
        vault.deposit(5_000e6, 30_000e18, 0, alice); // ~ $10k, the vault's ratio
    }

    // ------------------------------------------------------------------ helpers
    function _usd(uint256 a0, uint256 a1) internal view returns (uint256) {
        (uint160 p,) = vault.sqrtPrice();
        return a0 + a1 * (uint256(1) << 96) / p * (uint256(1) << 96) / p;
    }

    function _usdAt(uint256 a0, uint256 a1, uint160 p) internal pure returns (uint256) {
        return a0 + a1 * (uint256(1) << 96) / p * (uint256(1) << 96) / p;
    }

    /// value of `shares` at today's pool price, in USDC (6 dp)
    function _shareUsd(uint256 shares) internal view returns (uint256) {
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        return _usd(t0, t1) * shares / vault.totalSupply();
    }

    // ------------------------------------------------------------------ tests
    /// a USDC-only deposit into the active vault: no swap, fair shares minus the 0.3% imbalance fee
    function test_singleSidedDepositIsFair() public {
        (uint160 p0,) = vault.sqrtPrice();
        vm.prank(bob);
        (uint256 s, uint256 a0, uint256 a1) = vault.deposit(1_000e6, 0, 0, bob);
        (uint160 p1,) = vault.sqrtPrice();
        assertEq(p0, p1, "no swap");
        assertEq(a0, 1_000e6, "all of it went in");
        assertEq(a1, 0);
        uint256 worth = _shareUsd(s);
        console2.log("1,000 USDC in, shares worth (USDC):", worth / 1e6);
        assertGe(worth, 1_000e6 * 9960 / 10_000, "at most ~0.4% below fair (0.3% fee + rounding)");
        assertLe(worth, 1_000e6, "never more than put in");
        // the leftover the base could not take is placed by the keeper's redeploy (no swap)
        vm.warp(block.timestamp + 11 minutes);
        (uint160 pool,) = vault.sqrtPrice();
        vm.prank(keeper);
        vault.postReferencePrice(pool);
        vm.prank(keeper);
        vault.redeploy();
        assertGt(vault.limitLiquidity(), 0, "USDC put to work in the limit range");
    }

    /// a deposit in the vault's own ratio gets exactly the pro-rata shares (no fee), as in V4
    function test_balancedDepositUnchanged() public {
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        uint256 supply = vault.totalSupply();
        vm.prank(bob);
        (uint256 s,,) = vault.deposit(t0 / 10, t1 / 10, 0, bob);
        assertApproxEqRel(s, supply / 10, 1e14, "pro-rata, no imbalance fee");
    }

    /// single-sided KNTQ works too, and the exit returns about what went in (at today's price)
    function test_singleSidedRoundTrip() public {
        vm.prank(bob);
        (uint256 s,,) = vault.deposit(0, 5_000e18, 0, bob);
        uint256 inUsd = _usd(0, 5_000e18);
        vm.prank(bob);
        (uint256 o0, uint256 o1) = vault.withdraw(s, 0, 0, bob);
        uint256 outUsd = _usd(o0, o1);
        console2.log("KNTQ in (USDC value):", inUsd / 1e6, "out:", outUsd / 1e6);
        assertGe(outUsd, inUsd * 9960 / 10_000);
        assertLe(outUsd, inUsd);
    }

    /// more than 20% of the vault single-sided in one go is refused (split it over several deposits)
    function test_imbalanceCap() public {
        vm.prank(bob);
        vm.expectRevert(PactolusPricer.ImbalanceTooLarge.selector);
        vault.deposit(5_000e6, 0, 0, bob);
    }

    /// push the pool price inside the allowed band, deposit single-sided, push back, withdraw: no profit
    function test_pushedPriceSingleSidedDoesNotPay() public {
        (uint160 fair,) = vault.sqrtPrice();
        uint256 startBob = _usdAt(IERC20v(USDC).balanceOf(bob), IERC20v(KNTQ).balanceOf(bob), fair);
        uint256 startTr = _usdAt(IERC20v(USDC).balanceOf(address(trader)), IERC20v(KNTQ).balanceOf(address(trader)), fair);
        uint256 vaultBefore = _usdAt(0, 0, fair);
        { (uint256 v0, uint256 v1) = vault.getTotalAmounts(); vaultBefore = _usdAt(v0, v1, fair); }
        uint256 sAlice = vault.balanceOf(alice);

        // push KNTQ cheaper by ~1.2% (inside the 1.5% band), so a USDC deposit would look worth more KNTQ
        trader.swapTo(uint160(uint256(fair) * 1.006e18 / 1e18));
        vm.prank(bob);
        (uint256 s,,) = vault.deposit(1_500e6, 0, 0, bob);
        trader.swapTo(fair);
        vm.prank(bob);
        vault.withdraw(s, 0, 0, bob);

        uint256 endBob = _usdAt(IERC20v(USDC).balanceOf(bob), IERC20v(KNTQ).balanceOf(bob), fair);
        uint256 endTr = _usdAt(IERC20v(USDC).balanceOf(address(trader)), IERC20v(KNTQ).balanceOf(address(trader)), fair);
        int256 attacker = int256(endBob + endTr) - int256(startBob + startTr);
        console2.log("attacker (bob + pusher) result in USDC (6dp):", attacker);
        assertLt(attacker, 0, "manipulating around a single-sided deposit must not pay");
        (uint256 w0, uint256 w1) = vault.getTotalAmounts();
        assertGe(_usdAt(w0, w1, fair) * 1e18 / vault.totalSupply(), vaultBefore * 1e18 / (sAlice + 1000) * 9999 / 10_000,
            "existing holders not hurt");
    }

    /// outside the band the reference guard refuses deposits, single-sided or not
    function test_bigPushRefused() public {
        (uint160 fair,) = vault.sqrtPrice();
        trader.swapTo(uint160(uint256(fair) * 1.02e18 / 1e18));
        vm.prank(bob);
        vm.expectRevert(PactolusVaultV6.PriceDeviation.selector);
        vault.deposit(500e6, 0, 0, bob);
    }

    /// white-label: a partner-created vault pays the creator fees through a split
    function test_partnerVault() public {
        PoolKey memory k2 = PoolKey(USDC, KNTQ, 3000, 60, address(0));
        vm.prank(bob);
        PactolusVaultV6 v = PactolusVaultV6(payable(factory.createVaultFor(k2, 2400, partner)));
        assertEq(factory.partnerOf(address(v)), partner);
        PactolusSplit split = PactolusSplit(payable(v.creator()));
        assertEq(split.project(), bob);
        assertEq(split.partner(), partner);
        assertEq(split.partnerBps(), 2000);
    }
}
