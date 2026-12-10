// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PactolusFactoryV4} from "../src/PactolusFactoryV4.sol";
import {PactolusVaultV4} from "../src/PactolusVaultV4.sol";
import {IPoolManager, IStateView, PoolKey} from "../src/interfaces/IUniswapV4.sol";
import {MockToken, Router, IPoolManagerInit} from "../test/PactolusVaultFork.t.sol";

/// Local keeper rehearsal (v4) on an anvil fork of Elysium: a fresh HYPE/GOLD pool with background liquidity,
/// a v4 implementation + factory, one community vault. Prints addresses for the keeper and the site.
contract LocalSetupV4 is Script {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);

    function run() external {
        address keeper = vm.envAddress("KEEPER");
        address treasury = vm.envAddress("TREASURY");
        vm.startBroadcast();
        address me = msg.sender;
        MockToken gold = new MockToken();
        PoolKey memory key = PoolKey(address(0), address(gold), 3000, 60, address(0));
        IPoolManagerInit(address(PM)).initialize(key, uint160(2 ** 96));
        Router router = new Router(PM, key);
        gold.mint(address(router), 1_000_000 ether);
        router.addLiquidity{value: 200_000 ether}(-60_000, 60_000, 100_000 ether);

        PactolusVaultV4 impl = new PactolusVaultV4();
        PactolusFactoryV4 f = new PactolusFactoryV4(PM, SV, address(impl), me, keeper, treasury, 1000, 2500, 1_000_000 ether, 1 days);
        PactolusVaultV4 v = PactolusVaultV4(payable(f.createVault(key, 1200)));
        gold.mint(me, 10_000 ether);
        gold.approve(address(v), type(uint256).max);
        vm.stopBroadcast();

        console2.log("FACTORY", address(f));
        console2.log("VAULT", address(v));
        console2.log("ROUTER", address(router));
        console2.log("GOLD", address(gold));
    }
}
