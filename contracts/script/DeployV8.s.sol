// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PactolusVaultV8, PactolusVaultV8Module} from "../src/PactolusVaultV8.sol";
import {PactolusFactoryV8} from "../src/PactolusFactoryV8.sol";
import {PactolusExitsV8} from "../src/PactolusExitsV8.sol";
import {IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";

/// Deploys V8 next to V7 (nothing of V7 changes): vault implementation + module, factory with Montra's hook
/// allowlisted at deploy, and PactolusExitsV8 (stop-loss / take-profit for V7 and V8 vaults). Reuses the live
/// PactolusMathV7 pricer.
///   OWNER=0x.. KEEPER=0x.. FEE_RECIPIENT=0x.. PRICER=0x.. HOOKS=0x..[,0x..] TIMELOCK=86400 DEFAULT_CAP=0 CREATOR_SHARE=2500 \
///   forge script script/DeployV8.s.sol --rpc-url elysium --broadcast
contract DeployV8 is Script {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);

    function run() external {
        address owner = vm.envAddress("OWNER");
        address[] memory hooks = vm.envAddress("HOOKS", ",");
        vm.startBroadcast();
        require(msg.sender == owner, "run as OWNER");
        PactolusVaultV8Module module = new PactolusVaultV8Module();
        PactolusVaultV8 impl = new PactolusVaultV8(address(module));
        PactolusFactoryV8 f = new PactolusFactoryV8(
            PM, SV, address(impl), vm.envAddress("PRICER"), owner, vm.envAddress("KEEPER"), vm.envAddress("FEE_RECIPIENT"),
            1000, uint16(vm.envUint("CREATOR_SHARE")), vm.envUint("DEFAULT_CAP"), uint32(vm.envUint("TIMELOCK")), hooks
        );
        PactolusExitsV8 exits = new PactolusExitsV8(PM, SV);
        vm.stopBroadcast();
        console2.log("moduleV8", address(module));
        console2.log("implementationV8", address(impl));
        console2.log("factoryV8", address(f));
        console2.log("exitsV8", address(exits));
    }
}
