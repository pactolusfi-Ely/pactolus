// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {PactolusVaultV9, PactolusVaultV9Base, PactolusVaultV9Module} from "../../src/PactolusVaultV9.sol";
import {PactolusFactoryV9} from "../../src/PactolusFactoryV9.sol";
import {PactolusCheckV9} from "../../src/PactolusCheckV9.sol";
import {PactolusMathV9} from "../../src/PactolusMathV9.sol";
import {FullMath} from "../../src/lib/FullMath.sol";
import {PoolKey, IPoolManager, IStateView} from "../../src/interfaces/IUniswapV4.sol";
import {IPoolManagerInit} from "../PactolusVaultFork.t.sol";
import {Att} from "../PactolusVaultV3Fork.t.sol";

interface IERC20s {
    function approve(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

/// One official vault with native HYPE on a pool of its own, the real price check, and two holders of the same size.
abstract contract V9Setup is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    uint256 constant Q96 = 1 << 96;
    uint160 constant MKT = 648e21; // HYPE at about $66.9: sqrt(66.9e6 / 1e18) * 2^96

    PactolusFactoryV9 factory; PactolusVaultV9 vault; PactolusVaultV9Module m; PactolusCheckV9 chk;
    PoolKey key; Att trader;
    address owner = makeAddr("owner"); address keeper = makeAddr("keeper"); address second = makeAddr("second");
    address alice = makeAddr("alice"); address bob = makeAddr("bob"); address carol = makeAddr("carol");

    function setUp() public virtual {
        vm.createSelectFork(vm.rpcUrl("elysium"), 29_291_515); // pinned: the same every time
        chk = new PactolusCheckV9(owner, second, address(0), 1 days, 15 minutes, 100);
        factory = new PactolusFactoryV9(PM, SV, address(new PactolusVaultV9(address(new PactolusVaultV9Module()))), address(new PactolusMathV9(30)),
            owner, keeper, makeAddr("treasury"), 1000, 2500, type(uint256).max, 1 days, new address[](0), address(chk));
        key = PoolKey(address(0), USDC, 2600, 50, address(0));
        IPoolManagerInit(address(PM)).initialize(key, MKT);
        _use(_create(address(this), 1200));
        trader = new Att(PM, SV, key);
        vm.deal(address(trader), 1e9 ether);
        deal(USDC, address(trader), 1e15);
        address[3] memory us = [alice, bob, carol];
        for (uint256 i; i < 3; i++) _fund(us[i]);
        _both(MKT);
        vm.prank(alice);
        vault.deposit{value: 1_000 ether}(1_000 ether, 100_000e6, 0, alice);
        _ratio(bob, 1e18);
    }

    function _create(address creator, int24 width) internal returns (address v) {
        vm.prank(creator);
        v = factory.createVault(key, width);
        address[] memory a = new address[](1);
        a[0] = v;
        vm.prank(owner);
        chk.setOutsidePrice(a, true);
    }

    function _use(address v) internal { (vault, m) = (PactolusVaultV9(payable(v)), PactolusVaultV9Module(v)); }

    function _fund(address who) internal {
        vm.deal(who, 1e6 ether);
        deal(USDC, who, 1e14);
        vm.prank(who);
        IERC20s(USDC).approve(address(vault), type(uint256).max);
    }

    /// both keys at p, as far as the reference may go in one step
    function _both(uint160 p) internal { _mark(p); vm.warp(vm.getBlockTimestamp() + 61); _mark(p); vm.prank(keeper); vault.postReferencePrice(p); }

    function _mark(uint160 p) internal {
        (address[] memory a, uint160[] memory q) = (new address[](1), new uint160[](1));
        (a[0], q[0]) = (address(vault), p);
        vm.prank(second);
        chk.post(a, q, uint64(vm.getBlockTimestamp()));
    }

    /// a deposit in the vault's ratio, `part` (1e18 = all) of what it holds
    function _ratio(address who, uint256 part) internal returns (uint256 shares) {
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        (t0, t1) = (t0 * part / 1e18, t1 * part / 1e18);
        vm.prank(who);
        (shares,,) = vault.deposit{value: t0}(t0, t1, 0, who);
    }

    /// trades there and back: fees in both tokens, the price ends where it was
    function _churn() internal {
        (uint160 p,) = vault.sqrtPrice();
        for (uint256 i; i < 5; i++) { trader.swapTo(_off(p, 60)); trader.swapTo(_off(p, -60)); }
        trader.swapTo(p);
    }

    /// a price `bps` away from p (in price)
    function _off(uint160 p, int256 bps) internal pure returns (uint160) { return uint160(uint256(p) * _root(uint256(10_000 + bps) * 1e14) / 1e9); }
    function _root(uint256 x) internal pure returns (uint256 z) { z = x; uint256 y = x / 2 + 1; while (y < z) { z = y; y = (x / y + y) / 2; } }

    /// in USDC at the market price
    function _usd(uint256 a0, uint256 a1) internal pure returns (uint256) { return FullMath.mulDiv(FullMath.mulDiv(a0, MKT, Q96), MKT, Q96) + a1; }
    function _due(address who) internal view returns (uint256) { (uint256 a, uint256 b) = m.incomeOf(who); return _usd(a, b); }
}
