// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FullMath} from "./lib/FullMath.sol";
import {IPactolusInnerCheck} from "./PactolusCheckV9.sol";

/// @dev Elysium's helper for HyperCore snapshots. Reverts when there is none, an outage is reported, or it is too old.
interface ICoreClock { function requireLive(uint64 maxCoreAgeMs) external view returns (uint64 height, uint64 timeMs); }

/// @title PactolusHyperPrice
/// @notice TESTNET ONLY, NOT AUDITED. It needs Elysium's HyperCore reads (EL1Read), which mainnet does not have yet.
///         There every refresh fails, and a vault that names this contract waits.
///
///         Price check for one pair of `asset` against a dollar stablecoin, made from the mark and the oracle price of
///         Hyperliquid's own perp. It is meant for the `inner` slot of PactolusCheckV9: a vault then trusts a price only
///         when the keeper, the second key and Hyperliquid agree, and nobody holds a key for the third.
///
///         Why it stores prices. A HyperCore read must be declared in the transaction's access list, which ordinary
///         wallets do not do. So anybody may call `refresh`, with an access list, and `check` reads only what is stored.
///
///         What a caller can choose, and why it does not help:
///         - The access list, the gas. Every read that fails, for whatever reason, reverts the whole refresh.
///         - The moment. A new price never replaces an earlier one, it only widens the recent low and high, and the pool
///           must be within `bandBps` of BOTH. So more refreshes can only make the check stricter. There must also be
///           two of them at least `minSpan` apart: one good moment is not enough, however often it is stored.
///         - Nothing else: there are no arguments, no owner and no setting that can change.
///
///         How far back it looks. Time is cut into slots of `window` seconds. The current and the previous slot count, so
///         no price is dropped before it is `window` old, and none counts after twice that. `window` is
///         minSpan + 2 * maxAge: who refreshes at least every `maxAge` never falls below `minSpan`.
///
///         If Hyperliquid, the reads or whoever calls `refresh` stop: after `maxAge` deposits, compounding and the
///         keeper's moves wait, and the vault's slow prices stay. Withdrawals never ask this contract, nor do stop orders.
///
/// @dev What it does not do:
///      - The reads are attested by Elysium's sequencer, not proven. Whoever controls that controls this price.
///      - It is another road to the price, not another market: a wrong price on Hyperliquid itself passes.
///      - The stablecoin is taken as one dollar.
///      - Wrong decimals or a wrong perp in the constructor cannot be seen here; the pool is then refused at
///        any likely price. hyper/run.mjs compares the perp's name and decimals before it deploys.
///      - Alone in a vault's `oracle` slot it would replace the second key instead of adding to it.
contract PactolusHyperPrice {
    ICoreClock internal constant CORE = ICoreClock(address(0xE15));
    address internal constant MARK = address(0x806);
    address internal constant ORACLE = address(0x807);
    uint64 internal constant MAX_CORE_AGE_MS = 3_000; // usually a quarter of a second
    uint256 internal constant MAX_CLOCK_GAP_MS = 5_000;
    uint256 internal constant GAS_PER_READ = 200_000;  // a read costs about 3,100; a bad one burns what it gets

    uint32 public immutable perp;          // index of the asset's perp on HyperCore
    bool public immutable assetIs0;        // the asset is currency0, the stablecoin currency1
    uint256 public immutable rawToE18;     // HyperCore's price * this = dollars with 18 decimals
    uint256 public immutable poolToE18;    // 10^(asset decimals + 18 - stable decimals)
    uint32 public immutable maxAge;        // of the newest price
    uint32 public immutable minSpan;       // between the oldest and the newest price that count
    uint32 public immutable window;
    uint16 public immutable bandBps;       // pool against recent low and high
    uint16 public immutable maxGapBps;     // mark against oracle price
    address public immutable next;         // optional: another check that must agree as well (0 = none)

    /// @dev prices as HyperCore gives them; `id` is the slot's number, block time / window
    struct Slot { uint64 low; uint64 high; uint40 first; uint40 last; uint48 id; }
    Slot[2] internal _slots;

    struct Config {
        uint32 perp; uint8 szDecimals; bool assetIs0; uint8 assetDecimals; uint8 stableDecimals;
        uint32 maxAge; uint32 minSpan; uint16 bandBps; uint16 maxGapBps; address next;
    }

    event Refreshed(uint64 mark, uint64 oracle, uint64 coreHeight, uint64 coreTimeMs);

    error BadConfig();
    error NoRead();           // HyperCore gave no price: no access list, too little gas, an outage, or no such chain
    error ClockGap();         // the snapshot's time is not the block's time
    error MarkOffOracle();    // Hyperliquid's two prices are too far apart to trust either
    error NoHyperPrice();     // no refresh within maxAge
    error TooFewMoments();    // the prices that count are less than minSpan apart
    error HyperDisagrees();   // the pool is too far from the recent low or high

    constructor(Config memory c) {
        if (c.szDecimals > 6 || c.assetDecimals > 18 || c.stableDecimals > 18 || c.maxAge < 1 minutes || c.maxAge > 15 minutes
            || c.minSpan < 1 minutes || c.minSpan > 15 minutes || c.bandBps < 50 || c.bandBps > 500 || c.maxGapBps < 10
            || c.maxGapBps > 200 || (c.next != address(0) && c.next.code.length == 0)) revert BadConfig();
        (perp, assetIs0, maxAge, minSpan, bandBps, maxGapBps, next) =
            (c.perp, c.assetIs0, c.maxAge, c.minSpan, c.bandBps, c.maxGapBps, c.next);
        window = c.minSpan + 2 * c.maxAge;
        rawToE18 = 10 ** (12 + uint256(c.szDecimals));   // a perp's price has 6 - szDecimals decimals
        poolToE18 = 10 ** (uint256(c.assetDecimals) + 18 - c.stableDecimals);
    }

    // ------------------------------------------------------------------ store
    /// @notice Stores Hyperliquid's prices of this moment. For anybody. The transaction's access list must name 0x806 and
    ///         0x807, each with `perp` as its key.
    function refresh() external {
        (uint64 height, uint64 timeMs) = CORE.requireLive(MAX_CORE_AGE_MS);
        uint256 nowMs = block.timestamp * 1000;
        if (timeMs + MAX_CLOCK_GAP_MS < nowMs || timeMs > nowMs + MAX_CLOCK_GAP_MS) revert ClockGap();
        (uint64 mark, uint64 oracle) = (_read(MARK), _read(ORACLE));
        (uint64 low, uint64 high) = mark < oracle ? (mark, oracle) : (oracle, mark);
        if (uint256(high - low) * 10_000 > uint256(oracle) * maxGapBps) revert MarkOffOracle();

        uint256 id = block.timestamp / window;
        Slot memory s = _slots[id & 1];
        if (s.id != id) {
            s = Slot(low, high, uint40(block.timestamp), uint40(block.timestamp), uint48(id));
        } else {
            if (low < s.low) s.low = low;
            if (high > s.high) s.high = high;
            s.last = uint40(block.timestamp);
        }
        _slots[id & 1] = s;
        emit Refreshed(mark, oracle, height, timeMs);
    }

    /// @dev the reads take their argument without a function name; at an address without code nothing comes back
    function _read(address what) internal view returns (uint64) {
        (bool ok, bytes memory r) = what.staticcall{gas: GAS_PER_READ}(abi.encode(perp));
        if (!ok || r.length != 32) revert NoRead();
        uint256 p = abi.decode(r, (uint256));
        if (p == 0 || p > type(uint64).max) revert NoRead();
        return uint64(p);
    }

    // ------------------------------------------------------------------ ask
    /// @notice Reverts unless the pool's sqrt price agrees with Hyperliquid's recent prices, and `next` with it as well.
    ///         Needs no access list. Returns 0: it holds no price of the pool.
    function check(uint160 sqrtPriceX96) external view returns (uint160) {
        (uint256 low, uint256 high, uint256 first, uint256 last) = recent();
        if (last == 0 || block.timestamp > last + maxAge) revert NoHyperPrice();
        if (last - first < minSpan) revert TooFewMoments();
        uint256 p = assetPrice(sqrtPriceX96);
        if (p * 10_000 < high * (10_000 - bandBps) || p * 10_000 > low * (10_000 + bandBps)) revert HyperDisagrees();
        if (next != address(0)) IPactolusInnerCheck(next).check(sqrtPriceX96);
        return 0;
    }

    /// @notice Lowest and highest price that count now, in dollars with 18 decimals, and the block times of the oldest and
    ///         the newest refresh behind them (all 0: none).
    function recent() public view returns (uint256 low, uint256 high, uint256 first, uint256 last) {
        uint256 id = block.timestamp / window;
        for (uint256 i; i < 2; i++) { // the previous slot, then the current one
            Slot memory s = _slots[(id + 1 + i) & 1];
            if (uint256(s.id) + 1 != id + i || s.last == 0) continue;
            if (last == 0) (low, first) = (s.low, s.first);
            if (s.low < low) low = s.low;
            if (s.high > high) high = s.high;
            last = s.last;
        }
        (low, high) = (low * rawToE18, high * rawToE18);
    }

    /// @notice The asset's price in the stablecoin at this pool price, with 18 decimals.
    function assetPrice(uint160 sp) public view returns (uint256) {
        if (sp == 0) return 0;
        // price of token0 in token1 = sp^2 / 2^192
        if (assetIs0) return FullMath.mulDiv(FullMath.mulDiv(sp, sp, 1 << 64), poolToE18, 1 << 128);
        return FullMath.mulDiv(FullMath.mulDiv(1 << 96, 1 << 96, sp), poolToE18, sp);
    }
}
