// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PactolusFeeRouterV2} from "../src/PactolusFeeRouterV2.sol";
import {IPoolManager, IStateView, PoolKey} from "../src/interfaces/IUniswapV4.sol";

/// Deploys PactolusFeeRouterV2 with V1's four routes plus EQTR (Montra pool), EQTSLA, wSPYx. (WHYPE: Nest hooks fail the hook check; no hookless WHYPE pool yet.)
///   OWNER=0x.. forge script script/DeployFeeRouterV2.s.sol --rpc-url elysium --broadcast
contract DeployFeeRouterV2 is Script {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant STAKING = 0xcFBAC9C54005E0A9d548FD5a5F4bBB717c9FAC40;
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    address constant ICE = 0x49c08C6Bb912f512A467a2973FB93Cb2c91436dE;
    address constant MONTRA = 0x063F7Cc5339f92a5FD7BaF3D22233044FdA1F327;
    address constant HERMES = 0x1de6DC5e51967671Bbc85244A5cE29aeF141B7D9;
    address constant EQTR = 0xBf9bbdcCA34FF3EdF640ced2d78Cc1B02b2382a9;
    address constant EQTSLA = 0x7559191F12413d122493Fe43dE6d0B4544C6579F;
    address constant WSPYX = 0x437c847644ff22Cbcf0eA56896aA25504Aad93b4;
    address constant MONTRA_HOOK = 0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC;

    function run() external {
        address owner = vm.envAddress("OWNER");
        PactolusFeeRouterV2.RouteInit[] memory r = new PactolusFeeRouterV2.RouteInit[](7);
        r[0] = PactolusFeeRouterV2.RouteInit(KNTQ, PoolKey(address(0), KNTQ, 3000, 60, address(0)), 1_500e18, 3000);
        r[1] = PactolusFeeRouterV2.RouteInit(ICE, PoolKey(ICE, USDC, 10_000, 100, address(0)), 110_000e18, 10_000);
        r[2] = PactolusFeeRouterV2.RouteInit(MONTRA, PoolKey(MONTRA, USDC, 20_000, 200, address(0)), 2_000e18, 20_000);
        r[3] = PactolusFeeRouterV2.RouteInit(HERMES, PoolKey(HERMES, USDC, 40_000, 400, address(0)), 750_000e18, 40_000);
        r[4] = PactolusFeeRouterV2.RouteInit(EQTR, PoolKey(address(0), EQTR, 0x800000, 200, MONTRA_HOOK), 50_000e18, 25_000);
        r[5] = PactolusFeeRouterV2.RouteInit(EQTSLA, PoolKey(address(0), EQTSLA, 3000, 60, address(0)), 1e8, 3000);
        r[6] = PactolusFeeRouterV2.RouteInit(WSPYX, PoolKey(address(0), WSPYX, 3000, 60, address(0)), 1e18, 3000);
        vm.startBroadcast();
        require(msg.sender == owner, "run as OWNER");
        PactolusFeeRouterV2 f = new PactolusFeeRouterV2(PM, SV, STAKING, 0, owner, 86400, r);
        vm.stopBroadcast();
        console2.log("feeRouterV2", address(f));
    }
}
