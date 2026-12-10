// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PactolusVaultV4} from "../src/PactolusVaultV4.sol";
import {PactolusFactoryV4} from "../src/PactolusFactoryV4.sol";
import {IPoolManager, IStateView, PoolKey} from "../src/interfaces/IUniswapV4.sol";

/// Deploys the v4 implementation + open factory and the two official vaults (HYPE/KNTQ, HYPE/USDC; 0.3%, ts 60,
/// width 1200 = ±6%). Run by the owner (the deployer): the official vaults are created with a 0% creator share so
/// the whole performance fee goes to the treasury; the 25% creator share for community vaults is then queued
/// through the factory timelock (applyDefaults() after TIMELOCK seconds).
///   OWNER=0x.. KEEPER=0x.. TREASURY=0x.. TIMELOCK=86400 DEFAULT_CAP=.. K_CAP=.. U_CAP=.. CREATOR_SHARE=2500 \
///   forge script script/DeployV4.s.sol --rpc-url elysium --broadcast
contract DeployV4 is Script {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;

    function run() external {
        address owner = vm.envAddress("OWNER");
        address keeper = vm.envAddress("KEEPER");
        address treasury = vm.envAddress("TREASURY");
        uint32 timelock = uint32(vm.envUint("TIMELOCK"));
        vm.startBroadcast();
        require(msg.sender == owner, "run as OWNER");
        PactolusVaultV4 impl = new PactolusVaultV4();
        PactolusFactoryV4 f = new PactolusFactoryV4(
            PM, SV, address(impl), owner, keeper, treasury, 1000, 0, vm.envUint("DEFAULT_CAP"), timelock
        );
        address vk = f.createVault(PoolKey(address(0), KNTQ, 3000, 60, address(0)), 1200);
        address vu = f.createVault(PoolKey(address(0), USDC, 3000, 60, address(0)), 1200);
        f.setOfficial(vk, true);
        f.setOfficial(vu, true);
        PactolusVaultV4(payable(vk)).setCap(vm.envUint("K_CAP"));
        PactolusVaultV4(payable(vu)).setCap(vm.envUint("U_CAP"));
        f.proposeDefaults(PactolusFactoryV4.Defaults(keeper, treasury, 1000, uint16(vm.envUint("CREATOR_SHARE"))));
        vm.stopBroadcast();
        console2.log("implementation", address(impl));
        console2.log("factory", address(f));
        console2.log("vault HYPE/KNTQ", vk);
        console2.log("vault HYPE/USDC", vu);
    }
}
