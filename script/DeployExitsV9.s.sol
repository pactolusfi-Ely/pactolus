// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PactolusExitsV9} from "../src/PactolusExitsV9.sol";
import {IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";

interface IFactoryCheck {
    function poolManager() external view returns (address);
    function stateView() external view returns (address);
    function owner() external view returns (address);
    function admin() external view returns (address);
    function keeper() external view returns (address);
    function priceCheck() external view returns (address); // V9 factories
    function oracleFor(address c0, address c1) external view returns (address); // checks of single pairs
    function creatorOf(address vault) external view returns (address);
    function hookChanged(address vault) external view returns (bool); // Nest factories
    function allVaults() external view returns (address[] memory);
}

interface ISigner { function signer() external view returns (address); }

interface IVaultCheck {
    function oracle() external view returns (address);
    function keeper() external view returns (address);
    function owner() external view returns (address);
    function maxRefStepBps() external view returns (uint16);
    function minRefInterval() external view returns (uint32);
}

/// Deploys PactolusExitsV9 (no owner). The factories are fixed for good, and one that does not answer stops every order
/// of the contract, so each is checked first: a contract on the same v4 PoolManager and StateView, with the expected
/// owner, that knows its own vaults and no others. List every factory whose vaults should be accepted, so deploy after
/// the V9 factories.
/// CONFIRMER is the address of the second key. It is fixed for good too: make the key on the machine that will run
/// keeper/watch.js, never on the keeper's or the owner's, and start watch.js before the first order is placed: no
/// order sells while it is off. No vault takes orders until CONFIRMER has named it in setOutsidePrice: only vaults whose
/// pair it can price without looking at their pool.
///   FACTORIES=0x..,0x.. FACTORY_OWNER=0x.. CONFIRMER=0x.. forge script script/DeployExitsV9.s.sol --rpc-url elysium
contract DeployExitsV9 is Script {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);

    function run() external returns (PactolusExitsV9 x) {
        address[] memory f = vm.envAddress("FACTORIES", ",");
        address confirmer = vm.envAddress("CONFIRMER");
        checkFactories(f, vm.envAddress("FACTORY_OWNER"));
        checkConfirmer(f, confirmer);
        // smallest order: 5 USDC, or 0.08 HYPE / WHYPE
        (address[] memory c, uint256[] memory m) = (new address[](3), new uint256[](3));
        (c[0], m[0]) = (0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65, 5e6);
        (c[1], m[1]) = (address(0), 0.08 ether);
        (c[2], m[2]) = (0xbA876237B0F021A6c6D852d6c26E107997cC5E81, 0.08 ether);
        vm.startBroadcast();
        require(msg.sender != confirmer, "confirmer: also the deployer");
        x = new PactolusExitsV9(PM, SV, f, c, m, confirmer);
        vm.stopBroadcast();
        require(x.confirmer() == confirmer && x.allFactories().length == f.length, "deployed with other values");
        console2.log("exitsV9", address(x));
    }

    /// the second key must not be any key that already has a role
    function checkConfirmer(address[] memory f, address confirmer) public view {
        require(confirmer != address(0), "confirmer: missing");
        require(confirmer.code.length == 0, "confirmer: a contract, not a key");
        for (uint256 i; i < f.length; i++) {
            require(confirmer != IFactoryCheck(f[i]).keeper(), "confirmer: also a keeper");
            require(confirmer != ownerOf(f[i]), "confirmer: also an owner");
            // the same machine, but not the same key: posting prices must never hold up a confirmation
            try IFactoryCheck(f[i]).priceCheck() returns (address c) { notPoster(c, confirmer); } catch {}
            try IFactoryCheck(f[i]).oracleFor(address(0), 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65) returns (address c) { notPoster(c, confirmer); } catch {}
            address[] memory v = IFactoryCheck(f[i]).allVaults();
            for (uint256 k; k < v.length; k++) {
                require(confirmer != IVaultCheck(v[k]).keeper(), "confirmer: also a keeper");
                require(confirmer != IVaultCheck(v[k]).owner(), "confirmer: also an owner");
                try IVaultCheck(v[k]).oracle() returns (address c) { notPoster(c, confirmer); } catch {}
            }
        }
        console2.log("confirmer, HYPE for gas", confirmer, confirmer.balance);
        if (confirmer.balance < 0.05 ether) console2.log("  fund it before the first order: no order sells without it");
    }

    function notPoster(address check, address confirmer) public view {
        if (check.code.length == 0) return;
        (bool ok, bytes memory r) = check.staticcall(abi.encodeCall(ISigner.signer, ()));
        require(!ok || r.length < 32 || abi.decode(r, (uint256)) != uint160(confirmer), "confirmer: also posts prices");
    }

    /// community factories have an admin instead of an owner
    function ownerOf(address factory) public view returns (address) {
        try IFactoryCheck(factory).owner() returns (address a) { return a; } catch { return IFactoryCheck(factory).admin(); }
    }

    function checkFactories(address[] memory f, address owner) public view {
        for (uint256 i; i < f.length; i++) {
            console2.log("factory", f[i]);
            require(f[i].code.length > 0, "factory: no code");
            for (uint256 j; j < i; j++) require(f[j] != f[i], "factory: listed twice");
            IFactoryCheck x = IFactoryCheck(f[i]);
            require(x.poolManager() == address(PM) && x.stateView() == address(SV), "factory: other PoolManager or StateView");
            require(ownerOf(f[i]) == owner, "factory: unexpected owner");
            require(x.creatorOf(address(0)) == address(0) && x.creatorOf(address(1)) == address(0), "factory: accepts unknown vaults");
            address[] memory v = x.allVaults();
            for (uint256 k; k < v.length; k++) {
                require(x.creatorOf(v[k]) != address(0), "factory: does not know its own vault");
                try x.hookChanged(v[k]) returns (bool changed) { if (changed) console2.log("  hook changed, orders wait on", v[k]); } catch {}
                IVaultCheck y = IVaultCheck(v[k]);
                if (y.keeper() != x.keeper()) console2.log("  other keeper than its factory:", v[k]);
                if (uint256(y.maxRefStepBps()) * 60 > 50 * uint256(y.minRefInterval())) console2.log("  reference may move faster than by default:", v[k]);
            }
            console2.log("  ok, vaults", v.length);
        }
    }
}
