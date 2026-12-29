// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PactolusVaultV9, PactolusVaultV9Module} from "../src/PactolusVaultV9.sol";
import {PactolusFactoryV9} from "../src/PactolusFactoryV9.sol";
import {PactolusFactoryNestV9} from "../src/PactolusFactoryNestV9.sol";
import {PactolusCommunityFactoryV9} from "../src/PactolusCommunityFactoryV9.sol";
import {PactolusMathV9} from "../src/PactolusMathV9.sol";
import {PactolusCheckV9} from "../src/PactolusCheckV9.sol";
import {PactolusOracleV9} from "../src/PactolusOracleV9.sol";
import {IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";

/// Deploys the V9 set next to everything live (nothing live changes): the second key's price check, math, vault module +
/// implementation and the official factory. At launch that is all: vaults open closed to deposits (DEFAULT_CAP must be 0),
/// and OpenVaultV9 opens the official ones, for tokens with a price outside the pool. The Nest factory (REF_HOOK) and the
/// community factory (COMMUNITY_KEEPER) are for later and left out unless LATER=1. Every vault gets the price check; HYPE/USDC
/// vaults get one of their own that asks five outside price feeds as well (hypeFeeds). A check says no until OWNER has named
/// the vault in setOutsidePrice: OpenVaultV9 does it for official vaults. Never name one whose only market is its pool.
/// SIGNER is the second key: made on the machine of keeper/watch.js, and no other role (not the exits' CONFIRMER either,
/// which is another key on that machine). Its posts must run before a vault can take a deposit. OWNER is admin of the check.
/// Order of a launch: DeployFeeRouterV3 first (its address is FEE_RECIPIENT here), then this, then DeployExitsV9 with all
/// factories whose vaults may have stop orders: its list is fixed.
///   OWNER KEEPER SIGNER FEE_RECIPIENT [HOOKS=0x..,0x..] TIMELOCK=86400 DEFAULT_CAP=0 CREATOR_SHARE=2500
///   [LATER=1 LATER_FEE_BPS=<one-sided fee of Nest and community vaults: what a swap in their pools costs> REF_HOOK=0x.. COMMUNITY_KEEPER MONTRA_HOOK TEMPLATES=0x.. BASES=0x..,0x.. BASE_CAPS=..,..]
///   forge script script/DeployV9.s.sol --rpc-url elysium --broadcast
contract DeployV9 is Script {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);

    uint32 public constant MAX_AGE = 15 minutes; // of a price of the second key
    uint16 public constant BAND_BPS = 100;       // how far the pool may be from it
    uint16 public constant FEED_BAND_BPS = 150;  // how far the pool may be from a feed
    address public constant NEST_HOOK_FACTORY = 0x24c1E5076230a496083a23D7c00482D982A06171; // Nest's AVRHookFactory
    address public constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    bytes32 constant HYPE_USDC = 0xb3032695ffb0a66e6342876dd2386835471466cb2bb70f341947d98a69e265cc; // v4, 0.30%

    /// @notice The HYPE/USD feeds on Elysium, each run by somebody else, and how old an answer of each may be: a bit more
    ///         than its longest silence in December 2026. The first three post every 15 to 60 minutes at the latest.
    ///         The last two post when the price has moved 0.5%; RedStone also every 6 hours.
    function hypeFeeds() public pure returns (address[] memory f, uint32[] memory age) {
        (f, age) = (new address[](5), new uint32[](5));
        (f[0], age[0]) = (0xA3659C451c9E40D8869341ffd5Fe296dE24C0373, 90 minutes);
        (f[1], age[1]) = (0x81FB15b7F4bEB806feD9a303d16AF8A55138b5f9, 150 minutes);
        (f[2], age[2]) = (0x9Cfeb0Fe474E809088673a56E73f657b1d530a6D, 90 minutes);
        (f[3], age[3]) = (0x4089935B805E4369BfEAAEe483650ef89C469d13, 390 minutes); // Chainlink's on HyperEVM, passed on
        (f[4], age[4]) = (0xC77ebe5af6Dc3f5183f26779aE25124393963Aa7, 390 minutes); // RedStone
    }

    /// @notice HYPE/USDC: more than half of these feeds must agree with the pool (three of the five).
    function hypeOracle() public returns (PactolusOracleV9) {
        (address[] memory f, uint32[] memory age) = hypeFeeds();
        return new PactolusOracleV9(f, age, true, 18, 6, FEED_BAND_BPS);
    }

    function run() external {
        address owner = vm.envAddress("OWNER");
        address keeper = vm.envAddress("KEEPER");
        address signer = vm.envAddress("SIGNER");
        address feeTo = vm.envAddress("FEE_RECIPIENT");
        uint32 delay = uint32(vm.envUint("TIMELOCK"));
        uint16 share = uint16(vm.envUint("CREATOR_SHARE"));
        uint256 cap = vm.envUint("DEFAULT_CAP");
        bool later = vm.envOr("LATER", uint256(0)) == 1;
        address communityKeeper = vm.envOr("COMMUNITY_KEEPER", address(0));
        address refHook = vm.envOr("REF_HOOK", address(0));
        require(later || (communityKeeper == address(0) && refHook == address(0)), "not at launch: official factory only");
        require(cap == 0, "vaults open closed: see OpenVaultV9");
        require(signer != address(0) && signer != owner && signer != keeper && signer != communityKeeper, "signer: has another role");
        vm.startBroadcast();
        require(msg.sender == owner, "run as OWNER");
        address check = address(new PactolusCheckV9(owner, signer, address(0), delay, MAX_AGE, BAND_BPS));
        address math = address(new PactolusMathV9(30));
        address impl = address(new PactolusVaultV9(address(new PactolusVaultV9Module())));
        console2.log("checkV9", check);
        console2.log("mathV9", math);
        // pools where a swap costs more need a higher one-sided fee: depositing and leaving again would be the cheaper swap
        address mathLater = later ? address(new PactolusMathV9(vm.envUint("LATER_FEE_BPS"))) : address(0);
        if (later) console2.log("mathV9 of Nest and community vaults", mathLater);
        console2.log("implementationV9", impl);
        PactolusFactoryV9 f = new PactolusFactoryV9(
            PM, SV, impl, math, owner, keeper, feeTo, 1000, share, cap, delay, vm.envOr("HOOKS", ",", new address[](0)), check);
        console2.log("factoryV9", address(f));
        if (refHook != address(0)) {
            console2.log("factoryNestV9", address(new PactolusFactoryNestV9(
                PM, SV, impl, mathLater, owner, keeper, feeTo, 1000, share, cap, delay, refHook, check, NEST_HOOK_FACTORY)));
        }
        if (communityKeeper != address(0)) {
            console2.log("communityFactoryV9", address(new PactolusCommunityFactoryV9(
                PM, SV, impl, mathLater, vm.envAddress("MONTRA_HOOK"), owner, communityKeeper, feeTo, 1000, share, delay,
                vm.envAddress("BASES", ","), vm.envUint("BASE_CAPS", ","), vm.envAddress("TEMPLATES", ","), check)));
        }
        PactolusOracleV9 oracle = hypeOracle();
        address own = address(new PactolusCheckV9(owner, signer, address(oracle), delay, MAX_AGE, BAND_BPS));
        f.proposeOracle(address(0), USDC, own);
        f.applyOracle(); // at once: there is no official vault yet
        console2.log("oracleV9", address(oracle));
        console2.log("checkV9 of HYPE/USDC", own);
        vm.stopBroadcast();
        (uint160 p,,,) = SV.getSlot0(HYPE_USDC);
        (uint256 agree,) = oracle.votes(p);
        console2.log("feeds that agree with the HYPE/USDC pool now, of 5", agree);
        require(agree >= 4, "feeds: fewer than 4 of 5 agree with the pool, look at them first");
    }
}
