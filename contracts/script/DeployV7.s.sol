// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PactolusVaultV7, PactolusVaultV7Module} from "../src/PactolusVaultV7.sol";
import {PactolusFactoryV7} from "../src/PactolusFactoryV7.sol";
import {PactolusMathV7} from "../src/PactolusMathV7.sol";
import {PactolusExits} from "../src/PactolusExits.sol";
import {PactolusStaking} from "../src/PactolusStaking.sol";
import {PactolusFeeRouter} from "../src/PactolusFeeRouter.sol";
import {PoolKey, IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";

/// Deploys the V7 set: PCTLS staking (ownerless) + fee router (ownerless, 100% to stakers) + V7 vault implementation,
/// module, math + factory (feeRecipient = router) + PactolusExits (stop-loss / take-profit). Older vaults stay
/// withdraw-only; nothing is migrated on-chain.
///   OWNER=0x.. KEEPER=0x.. TIMELOCK=86400 DEFAULT_CAP=.. CREATOR_SHARE=2500 \
///   forge script script/DeployV7.s.sol --rpc-url elysium --broadcast
contract DeployV7 is Script {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant PCTLS = 0xdcF07e937fc04aC32CA58d5C580753497451e4c0;
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    address constant ICE = 0x49c08C6Bb912f512A467a2973FB93Cb2c91436dE;
    address constant MONTRA = 0x063F7Cc5339f92a5FD7BaF3D22233044FdA1F327;
    address constant HERMES = 0x1de6DC5e51967671Bbc85244A5cE29aeF141B7D9;

    function routes() internal pure returns (PactolusFeeRouter.RouteInit[] memory r) {
        // fee tokens -> HYPE / USDC on existing hookless pools; maxSwap ~ $250 per swap at Dec 16 2026 prices,
        // ~$25 on the thin ICE / MONTRA pools (audit: a reference walk + sandwich pays there above ~$100 per swap)
        r = new PactolusFeeRouter.RouteInit[](4);
        r[0] = PactolusFeeRouter.RouteInit(KNTQ, PoolKey(address(0), KNTQ, 3000, 60, address(0)), 1_500e18);
        r[1] = PactolusFeeRouter.RouteInit(ICE, PoolKey(ICE, USDC, 10_000, 100, address(0)), 110_000e18);
        r[2] = PactolusFeeRouter.RouteInit(MONTRA, PoolKey(MONTRA, USDC, 20_000, 200, address(0)), 2_000e18);
        r[3] = PactolusFeeRouter.RouteInit(HERMES, PoolKey(HERMES, USDC, 40_000, 400, address(0)), 750_000e18);
    }

    function run() external {
        address owner = vm.envAddress("OWNER");
        vm.startBroadcast();
        require(msg.sender == owner, "run as OWNER");
        PactolusStaking staking = new PactolusStaking(PCTLS, USDC);
        PactolusFeeRouter router = new PactolusFeeRouter(PM, SV, address(staking), 0, routes()); // no tip: 100% to stakers
        PactolusMathV7 math = new PactolusMathV7();
        PactolusVaultV7Module module = new PactolusVaultV7Module();
        PactolusVaultV7 impl = new PactolusVaultV7(address(module));
        PactolusFactoryV7 f = new PactolusFactoryV7(
            PM, SV, address(impl), address(math), owner, vm.envAddress("KEEPER"), address(router),
            1000, uint16(vm.envUint("CREATOR_SHARE")), vm.envUint("DEFAULT_CAP"), uint32(vm.envUint("TIMELOCK"))
        );
        PactolusExits exits = new PactolusExits(PM, SV);
        vm.stopBroadcast();
        console2.log("staking", address(staking));
        console2.log("feeRouter", address(router));
        console2.log("mathV7", address(math));
        console2.log("moduleV7", address(module));
        console2.log("implementationV7", address(impl));
        console2.log("factoryV7", address(f));
        console2.log("exits", address(exits));
    }
}
