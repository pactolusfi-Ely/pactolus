// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PactolusFactoryV3} from "../src/PactolusFactoryV3.sol";
import {PactolusVaultV3} from "../src/PactolusVaultV3.sol";
import {IPoolManager, IStateView, PoolKey} from "../src/interfaces/IUniswapV4.sol";
import {MockToken, Router, IPoolManagerInit} from "../test/PactolusVaultFork.t.sol";

/// Local keeper rehearsal (v3) on an anvil fork of Elysium: a fresh HYPE/GOLD pool with background liquidity,
/// a factory + vault, and a deposit. Prints addresses for the keeper and the price-push script.
contract LocalSetupV3 is Script {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);

    function run() external {
        address keeper = vm.envAddress("KEEPER");
        vm.startBroadcast();
        address me = msg.sender;
        MockToken gold = new MockToken();
        PoolKey memory key = PoolKey(address(0), address(gold), 3000, 60, address(0));
        IPoolManagerInit(address(PM)).initialize(key, uint160(2 ** 96));
        Router router = new Router(PM, key);
        gold.mint(address(router), 1_000_000 ether);
        router.addLiquidity{value: 200_000 ether}(-60_000, 60_000, 100_000 ether);

        PactolusFactoryV3 f = new PactolusFactoryV3(PM, SV, me, keeper, me, 1 days);
        PactolusVaultV3 v = PactolusVaultV3(payable(f.createVault(key, -600, 600, 1000, 1_000_000 ether, uint160(2 ** 96), "Pactolus HYPE/GOLD", "pHYPE-GOLD")));
        // v3: only the keeper may post the first reference; the rehearsal deposits after it does
        gold.mint(me, 1_000 ether);
        gold.approve(address(v), type(uint256).max);
        vm.stopBroadcast();

        console2.log("FACTORY", address(f));
        console2.log("VAULT", address(v));
        console2.log("ROUTER", address(router));
        console2.log("GOLD", address(gold));
    }
}
