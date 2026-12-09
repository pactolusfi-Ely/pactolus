// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {PactolusVaultV3} from "../src/PactolusVaultV3.sol";
import {PactolusFactoryV3} from "../src/PactolusFactoryV3.sol";
import {PoolKey, IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";
import {IPoolManagerInit} from "./PactolusVaultFork.t.sol";
import {Att} from "./PactolusVaultV3Fork.t.sol";

interface IERC20x {
    function approve(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
    function decimals() external view returns (uint8);
}

/// Dry run of a USDC/KNTQ vault (token/token, no native HYPE) against the LIVE v3 factory on a mainnet fork:
/// a new hookless 0.3% pool is initialised at the market price of the existing hooked pool, the real factory owner
/// creates the vault, then deposit → trading fees → compound → price move + keeper re-centre → withdraw.
/// Nothing here touches mainnet.
contract KntqUsdcVaultForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    PactolusFactoryV3 constant FACTORY = PactolusFactoryV3(0x1032d872335c5dB0b213366e4932B652E4Cd8A15);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    bytes32 constant HOOKED_ID = 0xc22f862224bc03d2f8c98ab0521571526b9ea5fc2203641faf2301ba9fadfd59;

    PoolKey key;
    PactolusVaultV3 vault;
    Att trader;
    address keeper;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    int24 centre;

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"));
        key = PoolKey(USDC, KNTQ, 3000, 60, address(0));
        (uint160 mkt, int24 t,,) = SV.getSlot0(HOOKED_ID);
        IPoolManagerInit(address(PM)).initialize(key, mkt);
        centre = t / 60 * 60;
        keeper = FACTORY.keeper();
        vm.prank(FACTORY.owner());
        vault = PactolusVaultV3(payable(FACTORY.createVault(
            key, centre - 600, centre + 600, 1000, 30_000e18, mkt, "Pactolus USDC/KNTQ", "pUSDC-KNTQ")));
        trader = new Att(PM, SV, key);
        deal(USDC, address(trader), 1_000_000e6);
        deal(KNTQ, address(trader), 10_000_000e18);
        for (uint256 i; i < 2; i++) {
            address u = i == 0 ? alice : bob;
            deal(USDC, u, 10_000e6);
            deal(KNTQ, u, 100_000e18);
            vm.startPrank(u);
            IERC20x(USDC).approve(address(vault), type(uint256).max);
            IERC20x(KNTQ).approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _skip(uint256 s) internal { vm.warp(vm.getBlockTimestamp() + s); vm.roll(block.number + s); }
    function _usd(uint256 a0, uint256 a1) internal view returns (uint256) {
        (uint160 p,) = vault.sqrtPrice();
        // value in USDC (6 dp): a0 + a1 * (USDC per KNTQ) = a0 + a1 * 2^192 / p^2
        return a0 + a1 * (uint256(1) << 96) / p * (uint256(1) << 96) / p;
    }
    function _vaultUsd() internal view returns (uint256) { (uint256 a, uint256 b) = vault.getTotalAmounts(); return _usd(a, b); }

    function _catchUp() internal returns (uint256 posts) {
        for (uint256 i; i < 400; i++) {
            (uint160 pool,) = vault.sqrtPrice();
            uint160 ref = vault.refSqrtPriceX96();
            if (ref == pool) return posts;
            uint160 next = pool > ref ? uint160(uint256(ref) * 1.00224e18 / 1e18) : uint160(uint256(ref) * 0.99776e18 / 1e18);
            if (pool > ref ? next > pool : next < pool) next = pool;
            _skip(2 minutes);
            vm.prank(keeper);
            vault.postReferencePrice(next);
            posts++;
        }
    }

    function test_kntqUsdcLifecycle() public {
        assertEq(IERC20x(USDC).decimals(), 6);
        assertEq(IERC20x(KNTQ).decimals(), 18);
        (uint160 p0,) = vault.sqrtPrice();
        console2.log("KNTQ price (USDC, 1e6) at start:", _usd(0, 1e18));

        // 1. deposits ($100 + $1000 each side cap), both tokens pulled, no HYPE involved
        vm.prank(alice);
        (uint256 sa, uint256 a0, uint256 a1) = vault.deposit(500e6, 3_000e18, 0, alice);
        console2.log("alice shares", sa); console2.log("  usdc in", a0); console2.log("  kntq in", a1);
        assertGt(a0, 0); assertGt(a1, 0);
        uint256 aliceIn = _usd(a0, a1);
        vm.prank(bob);
        (uint256 sb, uint256 b0, uint256 b1) = vault.deposit(1_000e6, 10_000e18, 0, bob);
        assertGt(sb, 0);
        assertApproxEqRel(_usd(b0, b1) * 1e18 / sb, aliceIn * 1e18 / sa, 0.001e18, "same price per share");
        uint256 v0 = _vaultUsd();
        console2.log("vault value (usdc 1e6)", v0);

        // 2. trading round trips through the vault's liquidity (only LP) -> fees
        (uint160 cur,) = vault.sqrtPrice();
        for (uint256 i; i < 10; i++) {
            trader.swapTo(uint160(uint256(cur) * 1.004e18 / 1e18));
            trader.swapTo(uint160(uint256(cur) * 0.996e18 / 1e18));
        }
        trader.swapTo(cur);
        vault.compound();
        uint256 v1 = _vaultUsd();
        console2.log("after 20 swaps, vault value", v1);
        assertGt(v1, v0, "fees grew the vault");

        // 3. price moves +8% (KNTQ cheaper vs USDC in this orientation) and stays; keeper follows, vault re-centres
        trader.swapTo(uint160(uint256(cur) * 1.04e18 / 1e18)); // sqrt +4% = price +8%: out of the ±600-tick range
        (, int24 tNow) = vault.sqrtPrice();
        console2.log("tick moved to", tNow);
        uint256 posts = _catchUp();
        console2.log("keeper posts to catch up", posts);
        // anchor leaks at most 5%/day: wait until it allows a re-centre around the new price
        bool done;
        for (uint256 i; i < 48 && !done; i++) {
            _skip(30 minutes);
            _catchUp();
            { (uint160 pl,) = vault.sqrtPrice(); vm.prank(keeper); vault.postReferencePrice(pl); } // like the live keeper: keep posting so the anchor can leak
            vm.prank(keeper);
            try vault.rebalance() { done = true; } catch {}
        }
        assertTrue(done, "re-centred");
        console2.log("new range lower", vault.lower()); console2.log("new range upper", vault.upper());
        assertTrue(vault.lower() <= tNow && tNow < vault.upper(), "back in range");

        // 4. everyone can leave; nothing stuck
        uint256 aU = IERC20x(USDC).balanceOf(alice); uint256 aK = IERC20x(KNTQ).balanceOf(alice);
        uint256 sh = vault.balanceOf(alice);
        vm.prank(alice);
        (uint256 o0, uint256 o1) = vault.withdraw(sh, 0, 0, alice);
        assertEq(IERC20x(USDC).balanceOf(alice) - aU, o0);
        assertEq(IERC20x(KNTQ).balanceOf(alice) - aK, o1);
        console2.log("alice out usdc", o0); console2.log("alice out kntq", o1);
        console2.log("alice in value", aliceIn); console2.log("alice out value", _usd(o0, o1));
        sh = vault.balanceOf(bob);
        vm.prank(bob);
        vault.withdraw(sh, 0, 0, bob);
        (uint256 r0, uint256 r1) = vault.getTotalAmounts();
        console2.log("left in vault (dead shares) usdc", r0); console2.log("kntq", r1);
        assertLt(_usd(r0, r1), 10_000, "< 1 cent left behind");
        p0;
    }

    /// one-sided first deposit (only USDC) must not create a broken share price for later depositors
    function test_firstDepositTinyThenNormal() public {
        vm.prank(alice);
        (uint256 sa,,) = vault.deposit(1e6, 10e18, 0, alice); // ~$3 starter
        vm.prank(bob);
        (uint256 sb, uint256 b0, uint256 b1) = vault.deposit(1_000e6, 10_000e18, 0, bob);
        vm.prank(bob);
        (uint256 o0, uint256 o1) = vault.withdraw(sb, 0, 0, bob);
        assertApproxEqRel(_usd(o0, o1), _usd(b0, b1), 0.001e18, "bob gets back what he put in (no swaps)");
        sa;
    }

    function test_depositGuardsAgainstPushedPrice() public {
        // empty pool: anyone can push the price for free; deposits must refuse a price far from the reference
        (uint160 cur,) = vault.sqrtPrice();
        trader.swapTo(uint160(uint256(cur) * 1.05e18 / 1e18));
        vm.prank(alice);
        vm.expectRevert();
        vault.deposit(500e6, 3_000e18, 0, alice);
    }
}
