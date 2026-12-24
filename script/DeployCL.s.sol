// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PactolusVaultCL, PactolusVaultCLModule} from "../src/cl/PactolusVaultCL.sol";
import {PactolusMathCL} from "../src/cl/PactolusMathCL.sol";
import {PactolusFactoryCL} from "../src/cl/PactolusFactoryCL.sol";
import {PactolusCheckV9} from "../src/PactolusCheckV9.sol";
import {PactolusOracleV9} from "../src/PactolusOracleV9.sol";
import {IRamsesV3Factory, IRamsesV3Pool} from "../src/cl/IRamsesV3.sol";

/// Deploys the vaults for v3-style pools next to V9 (nothing live changes): math, vault module + implementation and factory. The
/// general price check is V9's own (CHECK, from DeployV9): both kinds of vault have the same second key. WHYPE/USDC vaults
/// get a check of their own that asks the five outside feeds of DeployV9 as well, for a pool whose token0 is USDC.
/// Then: announce the pool (proposePool), a day later applyPool, then OpenVaultCL. FACTORIES of keeper/prices.js and
/// keeper/alerts.js needs the new factory.
///   OWNER KEEPER SIGNER CHECK=0x.. TIMELOCK=86400
///   forge script script/DeployCL.s.sol --rpc-url elysium --broadcast
contract DeployCL is Script {
    IRamsesV3Factory constant RF = IRamsesV3Factory(0x29cd8852FF040CfE74fb20277A121eD1293AFb41);
    IRamsesV3Pool constant HYPE_USDC = IRamsesV3Pool(0xD329b88BA62483918c3F6c9421178345cF9EEBc2);
    address public constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address public constant WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;

    uint32 public constant MAX_AGE = 15 minutes; // these three as in DeployV9
    uint16 public constant BAND_BPS = 100;
    uint16 public constant FEED_BAND_BPS = 150;

    /// @notice The HYPE/USD feeds and how old an answer of each may be, as in DeployV9
    function hypeFeeds() public pure returns (address[] memory f, uint32[] memory age) {
        (f, age) = (new address[](5), new uint32[](5));
        (f[0], age[0]) = (0xA3659C451c9E40D8869341ffd5Fe296dE24C0373, 90 minutes);
        (f[1], age[1]) = (0x81FB15b7F4bEB806feD9a303d16AF8A55138b5f9, 150 minutes);
        (f[2], age[2]) = (0x9Cfeb0Fe474E809088673a56E73f657b1d530a6D, 90 minutes);
        (f[3], age[3]) = (0x4089935B805E4369BfEAAEe483650ef89C469d13, 390 minutes); // Chainlink's on HyperEVM, passed on
        (f[4], age[4]) = (0xC77ebe5af6Dc3f5183f26779aE25124393963Aa7, 390 minutes); // RedStone
    }

    /// @notice USDC/WHYPE: more than half of these feeds must agree with the pool (three of the five).
    function hypeOracle() public returns (PactolusOracleV9) {
        (address[] memory f, uint32[] memory age) = hypeFeeds();
        return new PactolusOracleV9(f, age, false, 18, 6, FEED_BAND_BPS);
    }

    /// the general check must be the one of V9, with the same second key and nothing behind it
    function checkShared(PactolusCheckV9 c, address owner, address signer, address keeper) public view {
        require(signer != address(0) && signer != owner && signer != keeper, "signer: has another role");
        require(c.admin() == owner && c.signer() == signer, "CHECK: another owner or second key");
        require(c.inner() == address(0) && c.maxAge() == MAX_AGE && c.bandBps() == BAND_BPS, "CHECK: other settings");
    }

    function run() external {
        address owner = vm.envAddress("OWNER");
        address signer = vm.envAddress("SIGNER");
        PactolusCheckV9 shared = PactolusCheckV9(vm.envAddress("CHECK"));
        uint32 delay = uint32(vm.envUint("TIMELOCK"));
        checkShared(shared, owner, signer, vm.envAddress("KEEPER"));
        vm.startBroadcast();
        require(msg.sender == owner, "run as OWNER");
        PactolusMathCL math = new PactolusMathCL();
        PactolusVaultCL impl = new PactolusVaultCL(math, address(new PactolusVaultCLModule(math)));
        PactolusFactoryCL f = new PactolusFactoryCL(RF, WHYPE, address(impl), address(shared), owner, delay);
        PactolusOracleV9 oracle = hypeOracle();
        address own = address(new PactolusCheckV9(owner, signer, address(oracle), delay, MAX_AGE, BAND_BPS));
        f.proposeOracle(USDC, WHYPE, own);
        f.applyOracle(); // at once: there is no vault yet
        vm.stopBroadcast();
        console2.log("mathCL", address(math));
        console2.log("implementationCL", address(impl));
        console2.log("factoryCL", address(f));
        console2.log("oracle of USDC/WHYPE", address(oracle));
        console2.log("check of USDC/WHYPE", own);
        (uint160 p,,,,,,) = HYPE_USDC.slot0();
        (uint256 agree,) = oracle.votes(p);
        console2.log("feeds that agree with the pool now, of 5", agree);
        require(agree >= 4, "feeds: fewer than 4 of 5 agree with the pool, look at them first");
    }
}
