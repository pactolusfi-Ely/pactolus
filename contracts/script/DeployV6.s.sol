// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PactolusVaultV6} from "../src/PactolusVaultV6.sol";
import {PactolusFactoryV6} from "../src/PactolusFactoryV6.sol";
import {PactolusPricer} from "../src/PactolusPricer.sol";
import {IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";

/// Deploys the V6 pricer + implementation + open factory (two-sided vaults with any-ratio deposits and
/// white-label partner vaults). V4 stays live; nothing is migrated.
///   OWNER=0x.. KEEPER=0x.. TREASURY=0x.. TIMELOCK=86400 DEFAULT_CAP=.. CREATOR_SHARE=2500 \
///   forge script script/DeployV6.s.sol --rpc-url elysium --broadcast
contract DeployV6 is Script {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);

    function run() external {
        address owner = vm.envAddress("OWNER");
        vm.startBroadcast();
        require(msg.sender == owner, "run as OWNER");
        PactolusPricer pricer = new PactolusPricer();
        PactolusVaultV6 impl = new PactolusVaultV6();
        PactolusFactoryV6 f = new PactolusFactoryV6(
            PM, SV, address(impl), address(pricer), owner, vm.envAddress("KEEPER"), vm.envAddress("TREASURY"),
            1000, uint16(vm.envUint("CREATOR_SHARE")), vm.envUint("DEFAULT_CAP"), uint32(vm.envUint("TIMELOCK"))
        );
        vm.stopBroadcast();
        console2.log("pricer", address(pricer));
        console2.log("implementation", address(impl));
        console2.log("factoryV6", address(f));
    }
}
