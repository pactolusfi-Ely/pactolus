// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OpenCheck} from "./OpenCheck.sol";
import {Test, console2} from "forge-std/Test.sol";
import {PactolusVaultV8, PactolusVaultV8Module} from "../../reference/PactolusVaultV8.sol";
import {PactolusFactoryV8} from "../../reference/PactolusFactoryV8.sol";
import {PactolusMathV7} from "../../reference/PactolusMathV7.sol";
import {PactolusVaultV9, PactolusVaultV9Module} from "../../src/PactolusVaultV9.sol";
import {PactolusFactoryV9} from "../../src/PactolusFactoryV9.sol";
import {PactolusMathV9} from "../../src/PactolusMathV9.sol";
import {PoolKey, IPoolManager, IStateView} from "../../src/interfaces/IUniswapV4.sol";

interface IERC20g { function approve(address, uint256) external returns (bool); }

/// Gas of the everyday calls, V8 next to V9, on the live HYPE/USDC pool; and the same results where nothing was changed.
contract GasV9Test is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address keeper = makeAddr("keeper");
    address alice = makeAddr("alice");
    PactolusVaultV9 a; // V8 behind the V9 interface: every function used here is the same
    PactolusVaultV9 b;
    PoolKey k = PoolKey(address(0), USDC, 3000, 60, address(0));

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"));
        address[] memory none = new address[](0);
        a = PactolusVaultV9(payable(new PactolusFactoryV8(PM, SV, address(new PactolusVaultV8(address(new PactolusVaultV8Module()))),
            address(new PactolusMathV7()), address(this), keeper, address(0xFEE), 1000, 2500, type(uint256).max, 1 days, none).createVault(k, 1200)));
        b = PactolusVaultV9(payable(new PactolusFactoryV9(PM, SV, address(new PactolusVaultV9(address(new PactolusVaultV9Module()))),
            address(new PactolusMathV9(30)), address(this), keeper, address(0xFEE), 1000, 2500, type(uint256).max, 1 days, none, address(new OpenCheck())).createVault(k, 1200)));
        vm.deal(alice, 1000 ether);
        deal(USDC, alice, 100_000e6);
        vm.startPrank(alice);
        IERC20g(USDC).approve(address(a), type(uint256).max);
        IERC20g(USDC).approve(address(b), type(uint256).max);
        vm.stopPrank();
    }

    function _run(PactolusVaultV9 v) internal returns (uint256[8] memory g, uint256[8] memory r) {
        vm.startPrank(alice);
        uint256 x = gasleft();
        (r[0], r[1], r[2]) = v.deposit{value: 10 ether}(10 ether, 10_000e6, 0, alice);
        g[0] = x - gasleft();
        x = gasleft();
        (r[3], r[4], r[5]) = v.deposit{value: 1 ether}(1 ether, r[2] / 10 + 1, 0, alice);
        g[1] = x - gasleft();
        x = gasleft();
        v.deposit{value: 0.5 ether}(0.5 ether, 0, 0, alice);
        g[2] = x - gasleft();
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 130);
        (uint160 p,) = v.sqrtPrice();
        vm.prank(keeper);
        x = gasleft();
        v.postReferencePrice(p);
        g[3] = x - gasleft();
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.prank(keeper);
        v.postReferencePrice(p);
        vm.prank(keeper);
        x = gasleft();
        v.redeploy();
        g[4] = x - gasleft();
        x = gasleft();
        v.compound();
        g[5] = x - gasleft();
        uint256 s = v.balanceOf(alice);
        vm.prank(alice);
        x = gasleft();
        (r[6], r[7]) = v.withdraw(s / 2, 0, 0, alice);
        g[6] = x - gasleft();
        vm.prank(alice);
        x = gasleft();
        v.withdraw(s - s / 2, 0, 0, alice);
        g[7] = x - gasleft();
    }

    function test_gasAndResultsNextToV8() public {
        uint256 t = vm.getBlockTimestamp();
        (uint256[8] memory g8, uint256[8] memory r8) = _run(a);
        vm.warp(t);
        (uint256[8] memory g9, uint256[8] memory r9) = _run(b);
        string[8] memory n = ["first deposit", "deposit in ratio", "one-token deposit", "keeper post", "redeploy", "compound", "withdraw half", "withdraw rest"];
        for (uint256 i; i < 8; i++) {
            console2.log(n[i], g8[i], g9[i]);
            assertApproxEqRel(r9[i], r8[i], 0.0001e18, "same amounts as V8 in a calm market");
        }
    }
}
