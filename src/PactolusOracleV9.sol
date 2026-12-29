// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FullMath} from "./lib/FullMath.sol";

interface IPriceFeed {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256 answer, uint256, uint256 updatedAt, uint80);
}

/// @title PactolusOracleV9
/// @notice Outside price check for one pair of `asset` against a dollar stablecoin, built from several independent
///         Chainlink-style asset/USD feeds. It never supplies a price. `check` passes only when more than half of all
///         feeds are fresh and within `bandBps` of the pool price; a silent feed counts like one that disagrees. One
///         wrong, dead or hostile feed can neither approve a price nor block one alone. No owner, nothing can be
///         changed: a vault moves to another check only through its own timelock.
///         Each feed has its own maximum age. Some post every few minutes, others only once the price has moved or
///         some hours have passed: their silence means that it has not moved.
/// @dev The stablecoin is taken as one dollar and its peg is not tested. If the pool price leaves the band because the peg
///      is lost, deposits and keeper moves pause, and that is intended. Which feeds then agree depends on the unit each of
///      them really quotes in: name it when a feed is chosen.
contract PactolusOracleV9 {
    uint256 internal constant GAS_PER_FEED = 100_000;

    struct Feed { address feed; uint32 maxAge; }
    Feed[] internal _feeds;
    uint256 public immutable minAgree; // more than half of all feeds
    bool public immutable assetIs0;   // the asset is currency0, the stablecoin currency1
    uint256 public immutable scale;   // 10^(asset decimals) * 1e8 / 10^(stable decimals)
    uint16 public immutable bandBps;

    error BadConfig();
    error OracleDisagrees();

    constructor(address[] memory feeds_, uint32[] memory maxAges, bool _assetIs0, uint8 assetDecimals, uint8 stableDecimals, uint16 _bandBps) {
        if (feeds_.length < 3 || feeds_.length > 6 || maxAges.length != feeds_.length || _bandBps < 50
            || _bandBps > 1000 || assetDecimals > 18 || stableDecimals > 18 || assetDecimals + 8 < stableDecimals) revert BadConfig();
        for (uint256 i; i < feeds_.length; i++) {
            if (maxAges[i] < 5 minutes || maxAges[i] > 1 days || IPriceFeed(feeds_[i]).decimals() != 8) revert BadConfig();
            for (uint256 j; j < i; j++) if (feeds_[i] == feeds_[j]) revert BadConfig();
            _feeds.push(Feed(feeds_[i], maxAges[i]));
        }
        (assetIs0, minAgree, bandBps) = (_assetIs0, feeds_.length / 2 + 1, _bandBps);
        scale = 10 ** (uint256(assetDecimals) + 8 - stableDecimals);
    }

    function feeds() external view returns (Feed[] memory) { return _feeds; }

    /// @notice Reverts unless enough fresh feeds agree with the pool's sqrt price. Returns 0: it holds no price of its own.
    function check(uint160 sqrtPriceX96) external view returns (uint160) {
        (uint256 agree,) = votes(sqrtPriceX96);
        if (agree < minAgree) revert OracleDisagrees();
        return 0;
    }

    /// @notice How many fresh feeds agree / disagree with this pool price (unreadable and stale feeds do not vote).
    function votes(uint160 sqrtPriceX96) public view returns (uint256 agree, uint256 disagree) {
        uint256 p = assetPrice(sqrtPriceX96);
        for (uint256 i; i < _feeds.length; i++) {
            Feed memory f = _feeds[i];
            (bool ok, bytes memory r) = f.feed.staticcall{gas: GAS_PER_FEED}(abi.encodeCall(IPriceFeed.latestRoundData, ()));
            if (!ok || r.length < 160) continue;
            (, uint256 answer,, uint256 at,) = abi.decode(r, (uint256, uint256, uint256, uint256, uint256));
            if (answer == 0 || answer > type(uint128).max || at > block.timestamp || block.timestamp - at > f.maxAge) continue;
            uint256 d = p > answer ? p - answer : answer - p;
            if (d * 10_000 <= answer * bandBps) agree++;
            else disagree++;
        }
    }

    /// @notice The asset's price in the stablecoin at this pool price, with 8 decimals (capped at 2^128).
    function assetPrice(uint160 sp) public view returns (uint256 p) {
        if (sp == 0) return 0;
        // price of token0 in token1 = sp^2 / 2^192
        if (assetIs0) p = FullMath.mulDiv(FullMath.mulDiv(sp, sp, 1 << 64), scale, 1 << 128);
        else p = FullMath.mulDiv(FullMath.mulDiv(1 << 96, 1 << 96, sp), scale, sp);
        if (p > type(uint128).max) p = type(uint128).max;
    }
}
