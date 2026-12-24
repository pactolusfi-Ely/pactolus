// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {Vm} from "forge-std/Vm.sol";
import {PactolusVaultCL, PactolusVaultCLBase} from "../src/cl/PactolusVaultCL.sol";
import {PactolusFactoryCL} from "../src/cl/PactolusFactoryCL.sol";
import {PactolusCheckV9} from "../src/PactolusCheckV9.sol";
import {IRamsesV3Pool} from "../src/cl/IRamsesV3.sol";
import {FullMath} from "../src/lib/FullMath.sol";
import {TickMath} from "../src/lib/TickMath.sol";
import {LiquidityAmounts} from "../src/lib/LiquidityAmounts.sol";

interface IFactoryV9Roles { function owner() external view returns (address); function keeper() external view returns (address); function feeRecipient() external view returns (address); }

/// Opens an official vault on a Ramses pool in three runs, as OWNER, after OWNER has announced and applied the pool.
/// All take the same description of it:
///   FACTORY=0x.. POOL=0x.. WIDTH=3000 SIGNER=0x.. [FEE_BPS=1000] [BAND_BPS=300]
/// Keeper and fee recipient are those of the live V9 factory and are read there.
/// 1. makes it, official and closed to deposits. Refused if there is one for this pool and width already, unless ANOTHER=1:
///   ... SEED=<sqrt price of the market, from outside the pool> NAME=".." SYMBOL=".."
/// 2. once keeper/prices.js posts its price: finds it by that description, checks it and makes room for one first deposit of about
///    DOLLARS and for nothing else. The team then makes that deposit, from any wallet:
///   ... DOLLARS=1000 FROM_BLOCK=<block the first run named, or any before it> [OPEN_CHANGES=0]
/// 3. looks at what came in and lets others in, up to DOLLARS in all, counted with what a share is worth now:
///   ... DOLLARS=25000 FIRST=<the wallet of the first deposit> FROM_BLOCK=.. [OPEN_CHANGES=0]
/// Later, for less or more: the same with LATER=1 instead of FIRST.
///   forge script script/OpenVaultCL.s.sol --rpc-url elysium --broadcast --slow
/// The cap counts shares, and whoever gives tokens to a vault makes every share worth more. That is cheap while the vault is
/// nearly empty, so nobody else comes first, and the cap never allows more than MOST_TIMES of what the vault holds by then.
///   What the cap allows in dollars now: --sig "allows(address)" <vault>
/// It lists the changes of the vault that are announced and could still take effect (queue), and refuses if there are any: read
/// them, cancel what is not wanted, and pass how many you agree with as OPEN_CHANGES.
///   Only to look: --sig "changes(address,address,uint256)" <factory> <vault> <from block>
/// All refuse a pair with a token that has no market outside the pool: the second key could not judge its price.
/// BAND_BPS: with 300 stop orders on the vault keep up with a faster fall than with less.
contract OpenVaultCL is Script {
    IFactoryV9Roles constant V9 = IFactoryV9Roles(0x37CC8642cD80d6a35b98A985A4D98600CB3058BC);
    address constant WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;

    uint256 constant STEP = 50_000; // blocks per request for events
    uint256 constant FIRST_MOST = 2_000; // dollars, the first deposit
    uint256 constant MOST_TIMES = 50; // the cap in dollars, against what the vault holds
    string[7] NAMES = ["Keeper", "FeeRecipient", "PerformanceFee", "Params", "Rewards", "Oracle", "Owner"];

    /// what the vault must be
    struct Want { IRamsesV3Pool pool; int24 width; uint16 feeBps; uint16 bandBps; address owner; address keeper; address signer; address feeRecipient; }

    /// tokens with a price outside the pool, as in keeper/guards.js: WHYPE, USDC, KNTQ
    function listed(address t) public pure returns (bool) {
        return t == WHYPE || t == USDC || t == 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    }

    function run() external {
        PactolusFactoryCL f = PactolusFactoryCL(vm.envAddress("FACTORY"));
        Want memory w = Want(IRamsesV3Pool(vm.envAddress("POOL")), int24(int256(vm.envUint("WIDTH"))), uint16(vm.envOr("FEE_BPS", uint256(1000))),
            uint16(vm.envOr("BAND_BPS", uint256(300))), f.owner(), V9.keeper(), vm.envAddress("SIGNER"), V9.feeRecipient());
        require(V9.owner() == w.owner && w.keeper != address(0) && w.feeRecipient != address(0), "V9's factory has another owner, or no keeper or fee recipient");
        uint256 dollars = vm.envOr("DOLLARS", uint256(0));
        if (dollars == 0) {
            require(f.vaultFor(address(w.pool), w.width) == address(0) || vm.envOr("ANOTHER", uint256(0)) == 1,
                "there is a vault for this pool and width already: pass DOLLARS to open it, or ANOTHER=1 to make one more");
            PactolusVaultCLBase.Init memory p = described(f, w, uint160(vm.envUint("SEED")), vm.envString("NAME"), vm.envString("SYMBOL"));
            uint256 from = vm.getBlockNumber();
            vm.startBroadcast();
            address made = address(f.createVault(p)); // official in the same step
            vm.stopBroadcast();
            console2.log("vault, closed until its cap is set", made);
            console2.log("FROM_BLOCK of the next runs", from);
            return;
        }
        PactolusVaultCL v = PactolusVaultCL(payable(f.vaultFor(address(w.pool), w.width)));
        bool first = address(v) == address(0) || v.totalSupply() == 0;
        first ? checkOpen(f, w) : checkVault(f, w);
        require(changes(address(f), address(v), vm.envUint("FROM_BLOCK")) == vm.envOr("OPEN_CHANGES", uint256(0)),
            "changes of the vault are announced: read them above, cancel them or pass their number as OPEN_CHANGES");
        uint256 cap;
        if (first) {
            uint256 u;
            uint256 h;
            (cap, u, h) = firstCap(v, dollars);
            console2.log("the first deposit takes about this much USDC (6 decimals) and HYPE (18 decimals)", u, h);
        } else {
            address by = vm.envOr("FIRST", address(0));
            if (by != address(0)) require(v.balanceOf(by) * 5 >= v.totalSupply() * 4, "FIRST does not hold the first deposit: somebody else came first");
            else require(vm.envOr("LATER", uint256(0)) == 1, "name the wallet of the first deposit as FIRST, or pass LATER=1 if the vault is open already");
            cap = capFor(v, dollars);
        }
        vm.startBroadcast();
        require(msg.sender == w.owner, "run as OWNER");
        v.setCap(cap);
        vm.stopBroadcast();
        console2.log(first ? "room for the first deposit only" : "open", address(v), cap);
        allows(address(v));
    }

    /// what a deposit of about `dollars` into the empty vault takes, and the cap in shares with room for it and 10% more: the price
    /// moves until then, and with it how much of each token goes in
    function firstCap(PactolusVaultCL v, uint256 dollars) public view returns (uint256 cap, uint256 u, uint256 h) {
        require(dollars <= FIRST_MOST, "the first deposit comes before the cap for everybody: DOLLARS is too much for it");
        (uint256 value, uint256 shares, uint256 a0, uint256 a1) = fresh(v);
        require(a0 > 0 && a1 > 0, "the pool is outside the vault's range: wait, or make another");
        (uint256 d, bool z) = (dollars * 1e6, v.token0() == USDC);
        (cap, u, h) = (FullMath.mulDiv(shares, d, value) * 110 / 100, FullMath.mulDiv(z ? a0 : a1, d, value), FullMath.mulDiv(z ? a1 : a0, d, value));
    }

    /// the cap in shares that lets the vault hold `dollars`, at what a share is worth now
    function capFor(PactolusVaultCL v, uint256 dollars) public view returns (uint256) {
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        (uint256 value, uint256 supply) = (usd(v, t0, t1), v.totalSupply());
        require(value * MOST_TIMES >= dollars * 1e6, "the vault holds too little for this cap: add to the first deposit, or raise it in steps");
        (uint256 newValue, uint256 newShares, uint256 a0, uint256 a1) = fresh(v);
        require(a0 == 0 || a1 == 0 || FullMath.mulDiv(value, newShares, supply) <= 3 * newValue,
            "a share is worth far more than one of a new vault: was somebody there before the first deposit? Make another");
        return FullMath.mulDiv(supply, dollars * 1e6, value);
    }

    /// what the vault holds and what its cap allows it to hold, in dollars at the pool's price
    function allows(address vault) public view returns (uint256 dollars) {
        PactolusVaultCL v = PactolusVaultCL(payable(vault));
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        (uint256 value, uint256 supply) = (usd(v, t0, t1), v.totalSupply());
        if (supply == 0) (value, supply,,) = fresh(v);
        else console2.log("the vault holds, in dollars", value / 1e6);
        dollars = FullMath.mulDiv(v.maxTotalSupply(), value, supply) / 1e6;
        console2.log("its cap allows, in dollars now", dollars);
    }

    /// some deposit into an empty vault at the pool's price: its worth, the shares for it, the amounts
    function fresh(PactolusVaultCL v) internal view returns (uint256 value, uint256 shares, uint256 a0, uint256 a1) {
        (uint160 sp,) = v.sqrtPrice();
        (a0, a1) = LiquidityAmounts.getAmountsForLiquidity(sp, TickMath.getSqrtPriceAtTick(v.lower()), TickMath.getSqrtPriceAtTick(v.upper()), 1e24);
        (value, shares) = (usd(v, a0, a1), a0 > a1 ? a0 : a1);
    }

    /// amounts of the vault's tokens in USDC (6 decimals), at the pool's price
    function usd(PactolusVaultCL v, uint256 a0, uint256 a1) public view returns (uint256) {
        (uint160 sp,) = v.sqrtPrice();
        if (v.token0() == USDC) return a0 + FullMath.mulDiv(FullMath.mulDiv(a1, 1 << 96, sp), 1 << 96, sp);
        require(v.token1() == USDC, "no USDC in this vault: set its cap by hand");
        return a1 + FullMath.mulDiv(FullMath.mulDiv(a0, sp, 1 << 96), sp, 1 << 96);
    }

    /// the settings of a new vault, closed and with the check and the timelock of its factory
    function described(PactolusFactoryCL f, Want memory w, uint160 seed, string memory name, string memory symbol) public view returns (PactolusVaultCLBase.Init memory p) {
        PactolusCheckV9 c = _check(f, w);
        p = PactolusVaultCLBase.Init(w.pool, f.wrappedNative(), w.width, w.owner, w.keeper, w.feeRecipient, w.feeBps, 0, f.timelockDelay(),
            w.bandBps, seed, address(c), name, symbol);
    }

    /// the check a vault on this pair must have, and that it is a complete one
    function _check(PactolusFactoryCL f, Want memory w) internal view returns (PactolusCheckV9 c) {
        (address a, address b) = (w.pool.token0(), w.pool.token1());
        require(listed(a) && listed(b), "a token without an outside price");
        c = PactolusCheckV9(f.checkFor(a, b));
        require(c.signer() == w.signer && w.signer != address(0) && w.signer != w.keeper && c.admin() == w.owner, "no second key");
        require(!(a == USDC && b == WHYPE) || c.inner() != address(0), "USDC/WHYPE without its outside feeds");
    }

    /// everything a vault needs before its first deposit. It is looked up here, never passed in
    function checkOpen(PactolusFactoryCL f, Want memory w) public view returns (address vault) {
        vault = checkVault(f, w);
        PactolusVaultCL v = PactolusVaultCL(payable(vault));
        require(v.totalSupply() == 0 && v.maxTotalSupply() == 0, "not empty or already open");
        // all of these start at the seed: that must have been a real price
        (uint160 p,) = PactolusCheckV9(v.oracle()).marks(vault);
        require(near(v.refSqrtPriceX96(), p, 200) && near(v.anchorSqrtPriceX96(), p, 200) && near(v.recentLowSqrtPriceX96(), p, 200)
            && near(v.recentHighSqrtPriceX96(), p, 200),
            "the vault started far from today's price: wait until its slow prices have followed, or make another");
    }

    /// is it the vault described, official, with its keys, its check and a fresh price
    function checkVault(PactolusFactoryCL f, Want memory w) public view returns (address vault) {
        vault = f.vaultFor(address(w.pool), w.width);
        require(vault != address(0) && f.official(vault), "no official vault for this pool and width");
        PactolusVaultCL v = PactolusVaultCL(payable(vault));
        require(f.owner() == w.owner && f.creatorOf(vault) == w.owner && v.owner() == w.owner && v.pendingOwner() == address(0), "not made by or not owned by the owner");
        require(address(v.pool()) == address(w.pool) && v.rangeWidth() == w.width, "another pool or width");
        require(v.keeper() == w.keeper, "another keeper");
        require(v.feeRecipient() == w.feeRecipient && v.performanceFeeBps() == w.feeBps, "another fee or fee recipient");
        (, uint16 band,,,,,,) = v.params();
        require(band == w.bandBps, "another band");
        PactolusCheckV9 c = _check(f, w);
        require(v.oracle() == address(c), "another price check");
        (uint160 p,) = v.sqrtPrice();
        (bool ok,) = c.passes(vault, p);
        require(ok, "a price is missing or the pool is away from it: is keeper/prices.js running?");
    }

    /// lists the announced changes of a vault that could still take effect, and counts them. The vault keeps only their hashes, so
    /// they are read from its events, from block `from` on: that must not be later than the block in which the vault was made
    function changes(address factory, address vault, uint256 from) public view returns (uint256 open) {
        bytes32[] memory made = new bytes32[](2);
        (made[0], made[1]) = (PactolusFactoryCL.VaultCreated.selector, bytes32(uint256(uint160(vault))));
        bytes32[] memory queued = new bytes32[](1);
        queued[0] = PactolusVaultCLBase.ChangeQueued.selector;
        PactolusVaultCL v = PactolusVaultCL(payable(vault));
        (uint256 last, uint256 grace, bool whole) = (vm.getBlockNumber(), PactolusFactoryCL(factory).GRACE(), false);
        for (uint256 a = from; a <= last; a += STEP) {
            uint256 b = a + STEP - 1 < last ? a + STEP - 1 : last;
            if (!whole) whole = _logs(a, b, factory, made).length > 0;
            Vm.EthGetLogs[] memory l = _logs(a, b, vault, queued);
            for (uint256 i; i < l.length; i++) {
                (PactolusVaultCLBase.Change what, bytes memory data, uint256 at) = abi.decode(l[i].data, (PactolusVaultCLBase.Change, bytes, uint256));
                // announced again: only the last time counts. Cancelled or done: 0
                if (v.readyAt(l[i].topics[1]) != at || block.timestamp > at + grace) continue;
                open++;
                console2.log(string.concat("announced change: ", NAMES[uint256(what)], ", can take effect from (unix time)"), at);
                console2.logBytes(data);
                console2.log("  to cancel it, as OWNER: cancel(bytes32) with");
                console2.logBytes32(l[i].topics[1]);
            }
        }
        require(whole, "FROM_BLOCK is later than the vault, or the RPC does not give old events");
        console2.log("announced changes that could still take effect", open);
    }

    function _logs(uint256 a, uint256 b, address from, bytes32[] memory topics) internal view virtual returns (Vm.EthGetLogs[] memory) {
        return vm.eth_getLogs(a, b, from, topics);
    }

    /// are two sqrt prices within `bps` of each other, as prices
    function near(uint160 a, uint160 b, uint256 bps) public pure returns (bool) {
        uint256 r = uint256(a) * 1e9 / b;
        r = r * r / 1e14;
        return r + bps >= 10_000 && r <= 10_000 + bps;
    }
}
