// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PactolusRangeOrders} from "../src/dip/PactolusRangeOrders.sol";
import {PoolKey, IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";

/// Deploys PactolusRangeOrders (buy-the-dip / take-profit orders) on the hookless HYPE/USDC 0.3% Uniswap v4 pool.
///
/// Dry run (default: simulates against the chain, sends nothing; there is no --broadcast):
///   OWNER=0x.. KEEPER=0x.. TREASURY=0x.. \
///   forge script script/DeployRangeOrders.s.sol --rpc-url elysium --sender 0x<OWNER-or-deployer>
///
/// Real deployment (only after the dry run looks right; use a hardware wallet or a keystore account, never a raw key
/// on the command line):
///   OWNER=0x.. KEEPER=0x.. TREASURY=0x.. PERF_FEE_BPS=1000 MAX_DRIFT_TICKS=488 MIN_AMOUNT0=10000000000000000 MIN_AMOUNT1=1000000 \
///   forge script script/DeployRangeOrders.s.sol --rpc-url elysium --ledger --sender 0x<deployer> --broadcast
///
/// Env (all addresses required, the rest optional):
///   OWNER            admin (two-step transfer later): keeper, fee recipient, perf fee, drift, min sizes, unpause
///   KEEPER           the dip-keeper wallet (may call trail() and pause; settle() is permissionless anyway)
///   TREASURY         fee recipient (claims the performance fee)
///   PERF_FEE_BPS     performance fee on LP fees only (default 1000 = 10%, max 2000)
///   MAX_DRIFT_TICKS  trailing speed limit per day (default 488 ticks ~ 5%/day, max 1000)
///   MIN_AMOUNT0      smallest take-profit order in HYPE wei (default 0.01 HYPE)
///   MIN_AMOUNT1      smallest dip order in USDC units (default 1e6 = 1 USDC)
///   EXPECT_CHAIN_ID  refuse to run on another chain (default 99901 = Elysium; an anvil fork keeps it)
///   Trailing guard (contract defaults: 100 ticks, 600 s, 21600 s, 2000 ticks). Set any of them only when the deployer
///   (--sender) is OWNER, since the setters are owner-only; otherwise the owner sets them after the deploy:
///   TRAIL_BUFFER_TICKS (10..2000), MIN_OBS_AGE_S (60..86400), MAX_OBS_AGE_S (> min, <= 7 days),
///   MAX_CAP_OFFSET_TICKS (<= 4000)
///   Launch caps (contract defaults 75 HYPE / 5,000 USDC of open orders; owner-only setter, so --sender == OWNER to
///   change them here): MAX_OPEN0 (HYPE wei), MAX_OPEN1 (USDC units)
contract DeployRangeOrders is Script {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    bytes32 constant POOL_ID = 0xb3032695ffb0a66e6342876dd2386835471466cb2bb70f341947d98a69e265cc;

    function run() external returns (PactolusRangeOrders vault) {
        require(block.chainid == vm.envOr("EXPECT_CHAIN_ID", uint256(99901)), "wrong chain");
        address owner = vm.envAddress("OWNER");
        address keeper = vm.envAddress("KEEPER");
        address treasury = vm.envAddress("TREASURY");
        uint16 perf = uint16(vm.envOr("PERF_FEE_BPS", uint256(1000)));
        uint16 drift = uint16(vm.envOr("MAX_DRIFT_TICKS", uint256(488)));
        uint256 min0 = vm.envOr("MIN_AMOUNT0", uint256(0.01 ether));
        uint256 min1 = vm.envOr("MIN_AMOUNT1", uint256(1e6));
        require(owner != address(0) && keeper != address(0) && treasury != address(0), "zero address");
        require(perf <= 2000 && drift <= 1000, "perf fee / drift above the contract max");

        PoolKey memory key = PoolKey(address(0), USDC, 3000, 60, address(0));
        require(keccak256(abi.encode(key)) == POOL_ID, "pool key");
        (uint160 sp, int24 tick,,) = SV.getSlot0(POOL_ID);
        require(sp != 0, "pool not initialised");

        uint16 buf = uint16(vm.envOr("TRAIL_BUFFER_TICKS", uint256(100)));
        uint32 minAge = uint32(vm.envOr("MIN_OBS_AGE_S", uint256(600)));
        uint32 maxAge = uint32(vm.envOr("MAX_OBS_AGE_S", uint256(21600)));
        uint16 capOff = uint16(vm.envOr("MAX_CAP_OFFSET_TICKS", uint256(2000)));
        bool guardDefault = buf == 100 && minAge == 600 && maxAge == 21600;
        if (!guardDefault || capOff != 2000) require(owner == msg.sender, "guard params need --sender == OWNER");

        vm.startBroadcast();
        vault = new PactolusRangeOrders(PM, SV, key, owner, keeper, treasury, perf, drift, min0, min1);
        if (!guardDefault) vault.setTrailGuard(buf, minAge, maxAge);
        if (capOff != 2000) vault.setMaxCapOffsetTicks(capOff);
        vm.stopBroadcast();

        // read back what was deployed
        require(vault.poolId() == POOL_ID, "poolId");
        require(vault.owner() == owner && vault.keeper() == keeper && vault.feeRecipient() == treasury, "roles");
        require(vault.perfFeeBps() == perf && vault.maxDriftTicksPerDay() == drift, "config");
        console2.log("PactolusRangeOrders", address(vault));
        console2.log("owner   ", owner);
        console2.log("keeper  ", keeper);
        console2.log("treasury", treasury);
        console2.log("perfFeeBps / maxDriftTicksPerDay", perf, drift);
        console2.log("minAmount0 (HYPE wei) / minAmount1 (USDC)", min0, min1);
        require(vault.trailBufferTicks() == buf && vault.minObsAge() == minAge && vault.maxObsAge() == maxAge, "guard");
        require(vault.maxCapOffsetTicks() == capOff, "cap offset");
        console2.log("trailBufferTicks / maxCapOffsetTicks", buf, capOff);
        _caps(vault, owner);
        console2.log("minObsAge / maxObsAge (s)", minAge, maxAge);
        console2.log("pool tick at deploy", tick);
        console2.log("deploy block (keeper START_BLOCK)", block.number);
    }

    /// launch caps: total input of open orders (owner-only setter, so non-default values need --sender == OWNER)
    function _caps(PactolusRangeOrders vault, address owner) internal {
        uint256 maxOpen0 = vm.envOr("MAX_OPEN0", uint256(75 ether));
        uint256 maxOpen1 = vm.envOr("MAX_OPEN1", uint256(5_000e6));
        if (maxOpen0 != vault.maxOpen0() || maxOpen1 != vault.maxOpen1()) {
            require(owner == msg.sender, "cap params need --sender == OWNER");
            vm.startBroadcast();
            vault.setMaxOpen(maxOpen0, maxOpen1);
            vm.stopBroadcast();
        }
        require(vault.maxOpen0() == maxOpen0 && vault.maxOpen1() == maxOpen1, "caps");
        console2.log("launch caps: open HYPE wei / open USDC units", maxOpen0, maxOpen1);
    }
}
