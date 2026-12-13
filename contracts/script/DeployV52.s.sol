// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PactolusLaunchVaultV52} from "../src/PactolusLaunchVaultV52.sol";
import {PactolusFactoryV52} from "../src/PactolusFactoryV52.sol";
import {IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";

/// Deploys the launch-vault implementation + PactolusFactoryV52 and queues the first hooks for allowlisting
/// (apply with `applyHook()` after TIMELOCK seconds; one hook is queued at a time, so the second is queued later).
///   OWNER=0x.. TREASURY=0x.. TIMELOCK=86400 DEFAULT_CAP=0 HOOK=0x.. (optional) \
///   forge script script/DeployV5.s.sol --rpc-url elysium --broadcast
contract DeployV52 is Script {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);

    function run() external {
        address owner = vm.envAddress("OWNER");
        vm.startBroadcast();
        require(msg.sender == owner, "run as OWNER");
        PactolusLaunchVaultV52 impl = new PactolusLaunchVaultV52();
        PactolusFactoryV52 f = new PactolusFactoryV52(
            PM, SV, address(impl), owner, vm.envAddress("TREASURY"), 1000, 2500, 2000,
            vm.envUint("DEFAULT_CAP"), uint32(vm.envUint("TIMELOCK"))
        );
        address hook = vm.envOr("HOOK", address(0));
        if (hook != address(0)) f.proposeHook(hook);
        vm.stopBroadcast();
        console2.log("launch implementation", address(impl));
        console2.log("factoryV5", address(f));
    }
}
