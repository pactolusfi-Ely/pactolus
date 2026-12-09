// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PactolusFactory} from "../src/PactolusFactory.sol";
import {IPoolManager, IStateView, PoolKey} from "../src/interfaces/IUniswapV4.sol";

/// Deploys the factory and (optionally) a first vault.
///   OWNER=0x.. KEEPER=0x.. FEE_RECIPIENT=0x.. forge script script/Deploy.s.sol --rpc-url elysium --broadcast
/// Optional first vault: C1=<token> FEE=<uint24> TS=<int24> LOWER=<int24> UPPER=<int24> CAP=<shares wei> PERF=<bps>
contract Deploy is Script {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);

    function run() external {
        address owner = vm.envAddress("OWNER");
        address keeper = vm.envAddress("KEEPER");
        address feeRecipient = vm.envAddress("FEE_RECIPIENT");
        vm.startBroadcast();
        PactolusFactory f = new PactolusFactory(PM, SV, owner, keeper, feeRecipient);
        console2.log("factory", address(f));
        address c1 = vm.envOr("C1", address(0));
        if (c1 != address(0)) {
            PoolKey memory key = PoolKey(address(0), c1, uint24(vm.envUint("FEE")), int24(vm.envInt("TS")), address(0));
            address v = f.createVault(
                key,
                int24(vm.envInt("LOWER")),
                int24(vm.envInt("UPPER")),
                uint16(vm.envUint("PERF")),
                vm.envUint("CAP"),
                false,
                vm.envString("NAME"),
                vm.envString("SYMBOL")
            );
            console2.log("vault", v);
        }
        vm.stopBroadcast();
    }
}
