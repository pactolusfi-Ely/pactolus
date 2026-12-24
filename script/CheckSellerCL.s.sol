// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PactolusRewardSeller, IVaultCL} from "../src/cl/PactolusRewardSeller.sol";
import {IRamsesV3Factory} from "../src/cl/IRamsesV3.sol";

/// Before a reward seller is announced to a vault (queue, Change.Rewards): is it really a PactolusRewardSeller, for this vault, with a
/// sensible starting price? Creates the same seller again in the simulation, from the settings it reports, and compares the code byte
/// for byte. Sends nothing.
///   VAULT=0x.. SELLER=0x.. [MAX_FEE=25000] forge script script/CheckSellerCL.s.sol --rpc-url elysium
contract CheckSellerCL is Script {
    IRamsesV3Factory constant RF = IRamsesV3Factory(0x29cd8852FF040CfE74fb20277A121eD1293AFb41);

    function run() external {
        PactolusRewardSeller s = PactolusRewardSeller(vm.envAddress("SELLER"));
        check(vm.envAddress("VAULT"), s, uint24(vm.envOr("MAX_FEE", uint256(25_000))));
        console2.log("seller is fine. sells / for", s.token(), s.out());
        console2.log("market / fee limit", address(s.pool()), s.maxSwapFee());
    }

    /// reverts with the reason if anything is wrong
    function check(address vault, PactolusRewardSeller s, uint24 maxFee) public {
        require(address(s.vault()) == vault, "made for another vault");
        require(s.maxSwapFee() <= maxFee, "its fee limit is higher than wanted");
        uint160 avg = s.average();
        require(s.math().within(avg, s.anchorX96(), 500), "its price is over 5% from the market's average");
        PactolusRewardSeller same = new PactolusRewardSeller(IVaultCL(vault), RF, s.pool(), s.token(), avg, s.maxSwapFee());
        require(address(same).codehash == address(s).codehash, "its code is not that of PactolusRewardSeller");
    }
}
