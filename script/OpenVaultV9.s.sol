// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PoolKey} from "../src/interfaces/IUniswapV4.sol";
import {FullMath} from "../src/lib/FullMath.sol";
import {TickMath} from "../src/lib/TickMath.sol";
import {LiquidityAmounts} from "../src/lib/LiquidityAmounts.sol";

interface ISupply { function totalSupply() external view returns (uint256); }

interface IFactoryOpen {
    function createOfficial(PoolKey calldata key, int24 width) external returns (address);
    function vaultFor(bytes32 poolId, int24 width) external view returns (address);
    function official(address vault) external view returns (bool);
    function creatorOf(address vault) external view returns (address);
    function owner() external view returns (address);
    function keeper() external view returns (address);
    function feeRecipient() external view returns (address);
    function priceCheck() external view returns (address);
    function pricer() external view returns (address);
    function oracleFor(address c0, address c1) external view returns (address);
    function ownerCall(address vault, bytes calldata data) external returns (bytes memory); // Nest factory only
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
    function maxTotalSupply() external view returns (uint256);
    function balanceOf(address holder) external view returns (uint256);
    function getTotalAmounts() external view returns (uint256, uint256);
    function currency0() external view returns (address);
    function currency1() external view returns (address);
    function lower() external view returns (int24);
    function upper() external view returns (int24);
    function setCap(uint256 cap) external;
}

interface IMathOpen { function ONE_SIDED_FEE_BPS() external view returns (uint256); }

interface ICheckOpen {
    function signer() external view returns (address);
    function admin() external view returns (address);
    function inner() external view returns (address);
    function bandBps() external view returns (uint16);
    function marks(address vault) external view returns (uint160, uint64);
    function passes(address vault, uint160 sqrtPriceX96) external view returns (bool, bytes4);
    function outsidePrice(address vault) external view returns (bool);
    function setOutsidePrice(address[] calldata vaults, bool on) external;
}

/// Opens an official V9 vault in three runs, as OWNER, all with the same description of it:
///   FACTORY=0x.. KEEPER=0x.. SIGNER=0x.. CURRENCY0=0x.. CURRENCY1=0x.. FEE=3000 SPACING=60 [HOOK=0x..] WIDTH=3000
///   [HOOK_FEE=<all a trade in this pool pays, in 1/1,000,000: needed when a hook sets or takes a fee>]
/// 1. makes it, official and closed to deposits, and names it in its price check as a vault with an outside price.
/// 2. once keeper/prices.js posts its price: finds it by that description, checks it and makes room for one first deposit of
///    about DOLLARS and for nothing else. The team then makes that deposit, from any wallet, and leaves it there:
///   ... DOLLARS=1000
/// 3. looks at what came in and lets others in, up to DOLLARS in all, counted with what a share is worth now:
///   ... DOLLARS=25000 FIRST=<the wallet of the first deposit>
/// Later, for less or more: the same with LATER=1 instead of FIRST. A pair without USDC: CAP=<shares> in place of DOLLARS.
///   forge script script/OpenVaultV9.s.sol --rpc-url elysium --broadcast
/// The cap counts shares, and whoever gives tokens to a vault makes every share worth more, or changes the ratio in which it
/// takes deposits. That is cheap while the vault is nearly empty, so nobody else comes first, and the cap never allows more
/// than MOST_TIMES of what the vault holds by then.
///   What the cap allows in dollars now: --sig "allows(address)" <vault>
/// All refuse a pair with a token that has no market outside the pool (the second key could not judge its price), a token with
/// a supply that Uniswap v4 cannot count (int128), and a pool fee that is not clearly below the band of the price check: trades
/// bring a price back only when it is further off than the fee, so there the check could stay shut for long. Nor is a fee above
/// the vaults' own for deposits of one token taken: such a deposit, withdrawn again, would be a cheaper trade.
contract OpenVaultV9 is Script {
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;

    uint256 constant FIRST_MOST = 2_000; // dollars, the first deposit
    uint256 constant MOST_TIMES = 50; // the cap, against what the vault holds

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
        (uint256 dollars, uint256 cap) = (vm.envOr("DOLLARS", uint256(0)), vm.envOr("CAP", uint256(0)));
        require(dollars == 0 || cap == 0, "DOLLARS or CAP, not both");
        address own = f.oracleFor(w.key.currency0, w.key.currency1);
        checkPool(w.key, vm.envOr("HOOK_FEE", uint256(0)), ICheckOpen(own == address(0) ? f.priceCheck() : own).bandBps(),
            IMathOpen(f.pricer()).ONE_SIDED_FEE_BPS());
        if (dollars == 0 && cap == 0) {
            vm.startBroadcast();
            address[] memory made = new address[](1);
            made[0] = f.createOfficial(w.key, w.width); // one step: no other vault can come in between
            ICheckOpen(IVaultOpen(made[0]).oracle()).setOutsidePrice(made, true); // the owner is the check's admin
            vm.stopBroadcast();
            console2.log("made, closed until its cap is set. Its address: factory.vaultFor(poolId, width), pool id:");
            console2.logBytes32(keccak256(abi.encode(w.key)));
            return;
        }
        IVaultOpen v = IVaultOpen(f.vaultFor(keccak256(abi.encode(w.key)), w.width));
        bool first = address(v) == address(0) || v.totalSupply() == 0;
        first ? checkOpen(f, w) : checkVault(f, w);
        if (first && dollars != 0) {
            uint256 a0;
            uint256 a1;
            (cap, a0, a1) = firstCap(v, dollars);
            console2.log("the first deposit takes about this much of currency0 and currency1", a0, a1);
        } else if (!first) {
            address by = vm.envOr("FIRST", address(0));
            if (by != address(0)) checkFirst(v, by);
            else require(vm.envOr("LATER", uint256(0)) == 1, "name the wallet of the first deposit as FIRST, or pass LATER=1 if the vault is open already");
            if (dollars != 0) cap = capFor(v, dollars);
            else require(cap <= v.totalSupply() * MOST_TIMES, "the vault holds too little for this cap: raise it in steps");
        }
        vm.startBroadcast();
        require(msg.sender == w.owner, "run as OWNER");
        if (v.owner() == w.owner) v.setCap(cap);
        else f.ownerCall(address(v), abi.encodeCall(IVaultOpen.setCap, (cap))); // a Nest vault: checkVault saw that the factory owns it
        vm.stopBroadcast();
        console2.log(first ? "room for the first deposit only" : "open", address(v), cap);
        if (dollars != 0) allows(address(v));
    }

    /// what no vault can change later: the tokens and the fee of its pool. `hookFee` counts when it is more
    /// than the pool's own, `oneSidedBps` is what the vaults of this factory take for a deposit of one token
    function checkPool(PoolKey memory key, uint256 hookFee, uint256 bandBps, uint256 oneSidedBps) public view {
        require(listed(key.currency0) && listed(key.currency1), "a token without an outside price");
        address[2] memory t = [key.currency0, key.currency1];
        for (uint256 i; i < 2; i++) {
            require(t[i] == address(0) || ISupply(t[i]).totalSupply() <= uint128(type(int128).max), "a token with too large a supply");
        }
        uint256 fee = key.fee;
        if (fee == 0x800000) {
            require(hookFee != 0, "the hook sets the fee: pass the most a trade pays as HOOK_FEE");
            fee = 0;
        }
        if (hookFee > fee) fee = hookFee;
        require(fee * 10 <= bandBps * 100 * 8, "the pool's fee is too near the band of the price check");
        require(fee <= oneSidedBps * 100, "a deposit of one token would cost less than a trade in this pool");
    }

    /// the first deposit is there, and whoever made it has nearly all of the vault
    function checkFirst(IVaultOpen v, address by) public view {
        require(v.balanceOf(by) * 5 >= v.totalSupply() * 4, "FIRST does not hold the first deposit: somebody else came first");
    }

    /// what a deposit of about `dollars` into the empty vault takes, and the cap in shares with room for it and 10% more: the
    /// price moves until then, and with it how much of each token goes in
    function firstCap(IVaultOpen v, uint256 dollars) public view returns (uint256 cap, uint256 in0, uint256 in1) {
        require(dollars <= FIRST_MOST, "the first deposit comes before the cap for everybody: DOLLARS is too much for it");
        (uint256 value, uint256 shares, uint256 a0, uint256 a1) = fresh(v);
        require(a0 > 0 && a1 > 0, "the pool is outside the vault's range: wait, or make another");
        uint256 d = dollars * 1e6;
        (cap, in0, in1) = (FullMath.mulDiv(shares, d, value) * 110 / 100, FullMath.mulDiv(a0, d, value), FullMath.mulDiv(a1, d, value));
    }

    /// the cap in shares that lets the vault hold `dollars`, at what a share is worth now
    function capFor(IVaultOpen v, uint256 dollars) public view returns (uint256) {
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        (uint256 value, uint256 supply) = (usd(v, t0, t1), v.totalSupply());
        require(value * MOST_TIMES >= dollars * 1e6, "the vault holds too little for this cap: add to the first deposit, or raise it in steps");
        return FullMath.mulDiv(supply, dollars * 1e6, value);
    }

    /// what the vault holds and what its cap allows it to hold, in dollars at the pool's price
    function allows(address vault) public view returns (uint256 dollars) {
        IVaultOpen v = IVaultOpen(vault);
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        (uint256 value, uint256 supply) = (usd(v, t0, t1), v.totalSupply());
        if (supply == 0) (value, supply,,) = fresh(v);
        else console2.log("the vault holds, in dollars", value / 1e6);
        dollars = FullMath.mulDiv(v.maxTotalSupply(), value, supply) / 1e6;
        console2.log("its cap allows, in dollars now", dollars);
    }

    /// some deposit into an empty vault at the pool's price: its worth, the shares for it, the amounts
    function fresh(IVaultOpen v) internal view returns (uint256 value, uint256 shares, uint256 a0, uint256 a1) {
        (uint160 sp,) = v.sqrtPrice();
        (a0, a1) = LiquidityAmounts.getAmountsForLiquidity(sp, TickMath.getSqrtPriceAtTick(v.lower()), TickMath.getSqrtPriceAtTick(v.upper()), 1e24);
        (value, shares) = (usd(v, a0, a1), a0 > a1 ? a0 : a1);
    }

    /// amounts of the vault's tokens in USDC (6 decimals), at the pool's price
    function usd(IVaultOpen v, uint256 a0, uint256 a1) public view returns (uint256) {
        (uint160 sp,) = v.sqrtPrice();
        if (v.currency0() == USDC) return a0 + FullMath.mulDiv(FullMath.mulDiv(a1, 1 << 96, sp), 1 << 96, sp);
        require(v.currency1() == USDC, "no USDC in this vault: give its cap in shares, as CAP");
        return a1 + FullMath.mulDiv(FullMath.mulDiv(a0, sp, 1 << 96), sp, 1 << 96);
    }

    /// everything a vault needs before its first deposit. It is looked up here, never passed in
    function checkOpen(IFactoryOpen f, Want memory w) public view returns (address vault) {
        vault = checkVault(f, w);
        IVaultOpen v = IVaultOpen(vault);
        require(v.totalSupply() == 0, "not empty");
        // all of these start at the pool's price when the vault was made: that must have been a real one
        (uint160 p,) = ICheckOpen(v.oracle()).marks(vault);
        require(near(v.refSqrtPriceX96(), p, 200) && near(v.anchorSqrtPriceX96(), p, 200) && near(v.recentLowSqrtPriceX96(), p, 200)
            && near(v.recentHighSqrtPriceX96(), p, 200),
            "the vault started far from today's price: wait until its slow prices have followed, or make another");
    }

    /// is it the vault described, official, with its keys, its check and a fresh price
    function checkVault(IFactoryOpen f, Want memory w) public view returns (address vault) {
        bytes32 id = keccak256(abi.encode(w.key));
        vault = f.vaultFor(id, w.width);
        require(vault != address(0) && f.official(vault), "no official vault for this pool and width");
        IVaultOpen v = IVaultOpen(vault);
        // a vault on a pool with a hook of Nest's belongs to its factory, which obeys its owner alone
        require(f.owner() == w.owner && f.creatorOf(vault) == w.owner && (v.owner() == w.owner || (w.key.hooks != address(0) && v.owner() == address(f))),
            "not made by or not owned by the owner");
        require(v.poolId() == id && v.rangeWidth() == w.width, "another pool or width");
        require(listed(w.key.currency0) && listed(w.key.currency1), "a token without an outside price");
        require(v.keeper() == w.keeper && v.pendingKeeper() == address(0), "another keeper");
        require(v.feeRecipient() == f.feeRecipient(), "another fee recipient");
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
    }

    /// are two sqrt prices within `bps` of each other, as prices
    function near(uint160 a, uint160 b, uint256 bps) public pure returns (bool) {
        uint256 r = uint256(a) * 1e9 / b;
        r = r * r / 1e14;
        return r + bps >= 10_000 && r <= 10_000 + bps;
    }
}
