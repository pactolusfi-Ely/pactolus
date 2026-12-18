// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PactolusFactoryNest} from "../src/PactolusFactoryNest.sol";
import {IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";

/// Deploys PactolusFactoryNest next to everything else (nothing live changes). Reuses the live V8 vault
/// implementation and the live PactolusMathV7 pricer; REF_HOOK is any live Nest pool hook (pins Nest's hook proxy
/// code, permission bits and implementation).
///   OWNER=0x.. KEEPER=0x.. FEE_RECIPIENT=0x.. IMPL=0x.. PRICER=0x.. REF_HOOK=0x.. TIMELOCK=86400 DEFAULT_CAP=0 CREATOR_SHARE=2500 \
///   forge script script/DeployNest.s.sol --rpc-url elysium --broadcast
contract DeployNest is Script {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);

    function run() external {
        address owner = vm.envAddress("OWNER");
        vm.startBroadcast();
        require(msg.sender == owner, "run as OWNER");
        PactolusFactoryNest f = new PactolusFactoryNest(
            PM, SV, vm.envAddress("IMPL"), vm.envAddress("PRICER"), owner, vm.envAddress("KEEPER"), vm.envAddress("FEE_RECIPIENT"),
            1000, uint16(vm.envUint("CREATOR_SHARE")), vm.envUint("DEFAULT_CAP"), uint32(vm.envUint("TIMELOCK")), vm.envAddress("REF_HOOK")
        );
        vm.stopBroadcast();
        console2.log("factoryNest", address(f));
        console2.log("hookImpl", f.hookImpl());
    }
}
