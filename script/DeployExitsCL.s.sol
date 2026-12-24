// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PactolusExitsCL, IFactoryForExits} from "../src/cl/PactolusExitsCL.sol";
import {PactolusFactoryCL} from "../src/cl/PactolusFactoryCL.sol";
import {PactolusVaultCL} from "../src/cl/PactolusVaultCL.sol";
import {PactolusCheckV9} from "../src/PactolusCheckV9.sol";

/// Deploys PactolusExitsCL (no owner): stop orders on the vaults of one PactolusFactoryCL. Factory and second key are fixed for
/// good, so both are checked first: the factory is on the right pool factory, has the expected owner and knows its own vaults
/// and no others; the second key has no other role.
/// CONFIRMER is the address of the second key. Make it on the machine that will run keeper/watch-cl.js, never on the keeper's or
/// the owner's. The one of the stop orders on V9 vaults may serve here too. Start watch-cl.js before the first order is placed:
/// no order sells while it is off.
///   FACTORY=0x.. OWNER=0x.. KEEPER=0x.. CONFIRMER=0x.. forge script script/DeployExitsCL.s.sol --rpc-url elysium
/// KEEPER is that of the vaults: this factory names none, and there may be no vault yet.
contract DeployExitsCL is Script {
    address constant RF = 0x29cd8852FF040CfE74fb20277A121eD1293AFb41;
    address constant WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;

    function run() external returns (PactolusExitsCL x) {
        PactolusFactoryCL f = PactolusFactoryCL(vm.envAddress("FACTORY"));
        address confirmer = vm.envAddress("CONFIRMER");
        checkFactory(f, vm.envAddress("OWNER"));
        checkConfirmer(f, confirmer, vm.envAddress("KEEPER"));
        (address[] memory c, uint256[] memory m) = minimums();
        vm.startBroadcast();
        require(msg.sender != confirmer, "confirmer: also the deployer");
        x = new PactolusExitsCL(IFactoryForExits(address(f)), c, m, confirmer);
        vm.stopBroadcast();
        checkDeployed(x, f, confirmer);
        console2.log("exitsCL", address(x));
    }

    /// smallest order: 5 USDC or 0.08 WHYPE
    function minimums() public pure returns (address[] memory c, uint256[] memory m) {
        (c, m) = (new address[](2), new uint256[](2));
        (c[0], m[0], c[1], m[1]) = (USDC, 5e6, WHYPE, 0.08 ether);
    }

    function checkDeployed(PactolusExitsCL x, PactolusFactoryCL f, address confirmer) public view {
        require(x.confirmer() == confirmer && address(x.factory()) == address(f) && x.wrappedNative() == WHYPE
            && x.minOrderValue(USDC) == 5e6 && x.minOrderValue(WHYPE) == 0.08 ether, "deployed with other values");
    }

    function checkFactory(PactolusFactoryCL f, address owner) public view {
        require(address(f).code.length > 0, "factory: no code");
        require(address(f.poolFactory()) == RF && f.wrappedNative() == WHYPE, "factory: other pool factory or wrapped token");
        require(f.owner() == owner, "factory: unexpected owner");
        require(f.pendingOwner() == address(0), "factory: a new owner is announced");
        require(f.creatorOf(address(0)) == address(0) && f.creatorOf(address(1)) == address(0), "factory: accepts unknown vaults");
        address[] memory v = f.allVaults();
        for (uint256 i; i < v.length; i++) require(f.creatorOf(v[i]) != address(0), "factory: does not know its own vault");
        console2.log("factory, vaults", address(f), v.length);
    }

    /// the second key must not be any key that already has a role
    function checkConfirmer(PactolusFactoryCL f, address confirmer, address keeper) public view {
        require(confirmer != address(0), "confirmer: missing");
        require(confirmer.code.length == 0, "confirmer: a contract, not a key");
        require(keeper != address(0) && confirmer != keeper, "confirmer: also a keeper");
        require(confirmer != f.owner(), "confirmer: also an owner");
        // the same machine, but not the same key: posting prices must never hold up a confirmation
        notPoster(f.priceCheck(), confirmer);
        notPoster(f.checkFor(USDC, WHYPE), confirmer);
        (,, address next,) = f.pendingOracle();
        notPoster(next, confirmer);
        address[] memory all = f.allVaults();
        for (uint256 i; i < all.length; i++) {
            PactolusVaultCL v = PactolusVaultCL(payable(all[i]));
            require(confirmer != v.keeper(), "confirmer: also a keeper");
            require(confirmer != v.owner() && confirmer != v.pendingOwner(), "confirmer: also an owner");
            notPoster(v.oracle(), confirmer);
            notPoster(f.checkFor(v.token0(), v.token1()), confirmer);
            if (v.keeper() != keeper) console2.log("  other keeper than KEEPER:", all[i]);
            (,, uint16 step, uint32 every,,,,) = v.params();
            if (uint256(step) * 60 > 50 * uint256(every)) console2.log("  reference may move faster than by default:", all[i]);
        }
        console2.log("confirmer, HYPE for gas", confirmer, confirmer.balance);
        if (confirmer.balance < 0.05 ether) console2.log("  fund it before the first order: no order sells without it");
    }

    /// neither the key that posts to this check nor one announced for it
    function notPoster(address check, address confirmer) public view {
        if (check == address(0)) return; // none announced, or a vault without one
        require(PactolusCheckV9(check).signer() != confirmer && PactolusCheckV9(check).pendingSigner() != confirmer, "confirmer: also posts prices");
    }
}
