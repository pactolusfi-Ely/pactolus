// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PoolKey} from "../src/interfaces/IUniswapV4.sol";

interface IFactoryOpen {
    function createOfficial(PoolKey calldata key, int24 width) external returns (address);
    function vaultFor(bytes32 poolId, int24 width) external view returns (address);
    function official(address vault) external view returns (bool);
    function creatorOf(address vault) external view returns (address);
    function owner() external view returns (address);
    function keeper() external view returns (address);
    function feeRecipient() external view returns (address);
    function priceCheck() external view returns (address);
    function oracleFor(address c0, address c1) external view returns (address);
}

interface IVaultOpen {
    function owner() external view returns (address);
    function keeper() external view returns (address);
    function feeRecipient() external view returns (address);
    function oracle() external view returns (address);
    function pendingOracle() external view returns (address);
    function pendingKeeper() external view returns (address);
    function poolId() external view returns (bytes32);
    function rangeWidth() external view returns (int24);
    function sqrtPrice() external view returns (uint160, int24);
    function refSqrtPriceX96() external view returns (uint160);
    function anchorSqrtPriceX96() external view returns (uint160);
    function recentLowSqrtPriceX96() external view returns (uint160);
    function recentHighSqrtPriceX96() external view returns (uint160);
    function totalSupply() external view returns (uint256);
    function setCap(uint256 cap) external;
}

interface ICheckOpen {
    function signer() external view returns (address);
    function admin() external view returns (address);
    function inner() external view returns (address);
    function marks(address vault) external view returns (uint160, uint64);
    function passes(address vault, uint160 sqrtPriceX96) external view returns (bool, bytes4);
    function outsidePrice(address vault) external view returns (bool);
    function setOutsidePrice(address[] calldata vaults, bool on) external;
}

/// Opens an official V9 vault in two runs, as OWNER, both with the same description of it:
///   FACTORY=0x.. KEEPER=0x.. SIGNER=0x.. CURRENCY0=0x.. CURRENCY1=0x.. FEE=3000 SPACING=60 [HOOK=0x..] WIDTH=3000
/// The first makes it, official and closed to deposits, and names it in its price check as a vault with an outside price. The second, once keeper/prices.js posts its price, finds it by
/// that description, checks it and lets deposits in:
///   ... CAP=...
///   forge script script/OpenVaultV9.s.sol --rpc-url elysium --broadcast
/// Both refuse a pair with a token that has no market outside the pool: the second key could not judge its price.
contract OpenVaultV9 is Script {
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;

    /// what the vault must be
    struct Want { PoolKey key; int24 width; address owner; address keeper; address signer; }

    /// tokens with a price outside the pool, as in keeper/guards.js: HYPE, WHYPE, USDC, KNTQ
    function listed(address t) public pure returns (bool) {
        return t == address(0) || t == 0xbA876237B0F021A6c6D852d6c26E107997cC5E81 || t == USDC
            || t == 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    }

    function run() external {
        IFactoryOpen f = IFactoryOpen(vm.envAddress("FACTORY"));
        Want memory w = Want(PoolKey(vm.envAddress("CURRENCY0"), vm.envAddress("CURRENCY1"), uint24(vm.envUint("FEE")),
            int24(int256(vm.envUint("SPACING"))), vm.envOr("HOOK", address(0))), int24(int256(vm.envUint("WIDTH"))),
            f.owner(), vm.envAddress("KEEPER"), vm.envAddress("SIGNER"));
        uint256 cap = vm.envOr("CAP", uint256(0));
        require(listed(w.key.currency0) && listed(w.key.currency1), "a token without an outside price");
        if (cap == 0) {
            vm.startBroadcast();
            address[] memory made = new address[](1);
            made[0] = f.createOfficial(w.key, w.width); // one step: no other vault can come in between
            ICheckOpen(IVaultOpen(made[0]).oracle()).setOutsidePrice(made, true); // the owner is the check's admin
            vm.stopBroadcast();
            console2.log("made, closed until its cap is set. Its address: factory.vaultFor(poolId, width), pool id:");
            console2.logBytes32(keccak256(abi.encode(w.key)));
        } else {
            address vault = checkOpen(f, w);
            vm.startBroadcast();
            require(msg.sender == w.owner, "run as OWNER");
            IVaultOpen(vault).setCap(cap);
            vm.stopBroadcast();
            console2.log("open", vault, cap);
        }
    }

    /// everything a vault needs before it may take deposits. It is looked up here, never passed in
    function checkOpen(IFactoryOpen f, Want memory w) public view returns (address vault) {
        bytes32 id = keccak256(abi.encode(w.key));
        vault = f.vaultFor(id, w.width);
        require(vault != address(0) && f.official(vault), "no official vault for this pool and width");
        IVaultOpen v = IVaultOpen(vault);
        require(f.owner() == w.owner && f.creatorOf(vault) == w.owner && v.owner() == w.owner, "not made by or not owned by the owner");
        require(v.poolId() == id && v.rangeWidth() == w.width, "another pool or width");
        require(listed(w.key.currency0) && listed(w.key.currency1), "a token without an outside price");
        require(v.keeper() == w.keeper && v.pendingKeeper() == address(0), "another keeper");
        require(v.feeRecipient() == f.feeRecipient(), "another fee recipient");
        require(v.totalSupply() == 0, "not empty");
        address own = f.oracleFor(w.key.currency0, w.key.currency1);
        ICheckOpen c = ICheckOpen(v.oracle());
        require(address(c) == (own == address(0) ? f.priceCheck() : own) && v.pendingOracle() == address(0), "another price check");
        require(c.signer() == w.signer && w.signer != w.keeper && c.admin() == w.owner, "no second key");
        require(c.outsidePrice(vault), "its price check has no outside price for it");
        bool feeds = w.key.currency0 == address(0) && w.key.currency1 == USDC;
        require(!feeds || c.inner() != address(0), "HYPE/USDC without its outside feeds");
        (uint160 p,) = v.sqrtPrice();
        (bool ok,) = c.passes(vault, p);
        require(ok, "a price is missing or the pool is away from it: is keeper/prices.js running?");
        // all of these start at the pool's price when the vault was made: that must have been a real one
        (p,) = c.marks(vault);
        require(near(v.refSqrtPriceX96(), p, 200) && near(v.anchorSqrtPriceX96(), p, 200) && near(v.recentLowSqrtPriceX96(), p, 200)
            && near(v.recentHighSqrtPriceX96(), p, 200),
            "the vault started far from today's price: wait until its slow prices have followed, or make another");
    }

    /// are two sqrt prices within `bps` of each other, as prices
    function near(uint160 a, uint160 b, uint256 bps) public pure returns (bool) {
        uint256 r = uint256(a) * 1e9 / b;
        r = r * r / 1e14;
        return r + bps >= 10_000 && r <= 10_000 + bps;
    }
}
