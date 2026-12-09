// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PactolusFactoryV2} from "../src/PactolusFactoryV2.sol";
import {IPoolManager, IStateView, PoolKey} from "../src/interfaces/IUniswapV4.sol";

/// Deploys the v2 factory and the HYPE/KNTQ + HYPE/USDC vaults (0.3%, tick spacing 60, hookless).
///   OWNER=0x.. KEEPER=0x.. FEE_RECIPIENT=0x.. TIMELOCK=86400 \
///   K_LOWER=.. K_UPPER=.. K_CAP=.. U_LOWER=.. U_UPPER=.. U_CAP=.. \
///   forge script script/DeployV2.s.sol --rpc-url elysium --broadcast
contract DeployV2 is Script {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;

    function run() external {
        address owner = vm.envAddress("OWNER");
        address keeper = vm.envAddress("KEEPER");
        address feeRecipient = vm.envAddress("FEE_RECIPIENT");
        uint32 timelock = uint32(vm.envUint("TIMELOCK"));
        vm.startBroadcast();
        PactolusFactoryV2 f = new PactolusFactoryV2(PM, SV, owner, keeper, feeRecipient, timelock);
        address vk = f.createVault(
            PoolKey(address(0), KNTQ, 3000, 60, address(0)),
            int24(vm.envInt("K_LOWER")), int24(vm.envInt("K_UPPER")), 1000, vm.envUint("K_CAP"), false, 120,
            "Pactolus HYPE/KNTQ", "pHYPE-KNTQ"
        );
        address vu = f.createVault(
            PoolKey(address(0), USDC, 3000, 60, address(0)),
            int24(vm.envInt("U_LOWER")), int24(vm.envInt("U_UPPER")), 1000, vm.envUint("U_CAP"), false, 120,
            "Pactolus HYPE/USDC", "pHYPE-USDC"
        );
        vm.stopBroadcast();
        console2.log("factory", address(f));
        console2.log("vault HYPE/KNTQ", vk);
        console2.log("vault HYPE/USDC", vu);
    }
}
