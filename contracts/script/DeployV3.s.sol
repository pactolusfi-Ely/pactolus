// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PactolusFactoryV3} from "../src/PactolusFactoryV3.sol";
import {IPoolManager, IStateView, PoolKey} from "../src/interfaces/IUniswapV4.sol";

/// Deploys the v3 factory and the HYPE/KNTQ + HYPE/USDC vaults (0.3%, tick spacing 60, hookless).
///   OWNER=0x.. KEEPER=0x.. FEE_RECIPIENT=0x.. TIMELOCK=86400 \
///   K_LOWER=.. K_UPPER=.. K_CAP=.. U_LOWER=.. U_UPPER=.. U_CAP=.. \
///   Ranges: width must be a multiple of 2×60 ticks and ≥ 240 (e.g. centre ± 600).
///   forge script script/DeployV3.s.sol --rpc-url elysium --broadcast
contract DeployV3 is Script {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;

    /// seed price = the pool's price right now (the factory re-checks it is within 1.5% of the pool on-chain)
    function _slot0(PoolKey memory k) internal view returns (uint160 p) {
        (p,,,) = SV.getSlot0(keccak256(abi.encode(k)));
    }

    function run() external {
        address owner = vm.envAddress("OWNER");
        address keeper = vm.envAddress("KEEPER");
        address feeRecipient = vm.envAddress("FEE_RECIPIENT");
        uint32 timelock = uint32(vm.envUint("TIMELOCK"));
        vm.startBroadcast();
        PactolusFactoryV3 f = new PactolusFactoryV3(PM, SV, owner, keeper, feeRecipient, timelock);
        address vk = f.createVault(
            PoolKey(address(0), KNTQ, 3000, 60, address(0)),
            int24(vm.envInt("K_LOWER")), int24(vm.envInt("K_UPPER")), 1000, vm.envUint("K_CAP"), _slot0(PoolKey(address(0), KNTQ, 3000, 60, address(0))),
            "Pactolus HYPE/KNTQ", "pHYPE-KNTQ"
        );
        address vu = f.createVault(
            PoolKey(address(0), USDC, 3000, 60, address(0)),
            int24(vm.envInt("U_LOWER")), int24(vm.envInt("U_UPPER")), 1000, vm.envUint("U_CAP"), _slot0(PoolKey(address(0), USDC, 3000, 60, address(0))),
            "Pactolus HYPE/USDC", "pHYPE-USDC"
        );
        vm.stopBroadcast();
        console2.log("factory", address(f));
        console2.log("vault HYPE/KNTQ", vk);
        console2.log("vault HYPE/USDC", vu);
    }
}
