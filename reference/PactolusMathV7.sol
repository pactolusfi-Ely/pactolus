// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FullMath} from "../src/lib/FullMath.sol";
import {TickMath} from "../src/lib/TickMath.sol";
import {PactolusPricer} from "./PactolusPricer.sol";

/// @title PactolusMathV7
/// @notice PactolusPricer + the pure range/anchor math of the V7 vault, moved out so the vault fits the code-size
///         limit. No state, no funds; every function is pure.
contract PactolusMathV7 is PactolusPricer {
    uint256 private constant Q96 = 1 << 96;

    /// @notice How much to swap (and which way) to bring (b0, b1) to the base ratio x1/x0, capped at capBps.
    function swapPlan(uint256 x0, uint256 x1, uint256 b0, uint256 b1, uint160 sp, uint16 capBps)
        external pure returns (bool zeroForOne, uint256 amountIn)
    {
        if (x0 == 0) { zeroForOne = true; amountIn = b0; }
        else if (x1 == 0) { zeroForOne = false; amountIn = b1; }
        else {
            uint256 r = FullMath.mulDiv(x1, 1e18, x0);
            uint256 p = FullMath.mulDiv(FullMath.mulDiv(sp, sp, Q96), 1e18, Q96);
            uint256 need1 = FullMath.mulDiv(b0, r, 1e18);
            if (b1 < need1) { zeroForOne = true; amountIn = FullMath.mulDiv(need1 - b1, 1e18, r + p); }
            else { zeroForOne = false; amountIn = FullMath.mulDiv(b1 - need1, p, p + r); }
        }
        uint256 cap = (zeroForOne ? b0 : b1) * capBps / 10_000;
        if (amountIn > cap) amountIn = cap;
    }

    /// @notice anchor ± bps as a sqrt price limit for a swap in direction zeroForOne
    function anchorLimit(uint160 anchor, uint16 bps, bool zeroForOne) external pure returns (uint160) {
        uint256 x = uint256(bps) * 1e14;
        uint256 l = uint256(anchor) * _isqrt((zeroForOne ? 1e18 - x : 1e18 + x) * 1e18) / 1e18;
        if (l <= TickMath.MIN_SQRT_PRICE) return TickMath.MIN_SQRT_PRICE + 1;
        if (l >= TickMath.MAX_SQRT_PRICE) return TickMath.MAX_SQRT_PRICE - 1;
        return uint160(l);
    }

    /// @notice the anchor after moving toward `ref` by at most dailyBps per day (elapsed capped at 1 day)
    function leak(uint160 a, uint160 ref, uint256 elapsed, uint16 dailyBps) external pure returns (uint160) {
        if (elapsed > 1 days) elapsed = 1 days;
        uint256 allowed = uint256(dailyBps) * 1e14 * elapsed / 1 days;
        if (allowed == 0) return a;
        if (ref >= a) {
            uint256 hi = uint256(a) * _isqrt((1e18 + allowed) * 1e18) / 1e18;
            return ref <= hi ? ref : uint160(hi);
        }
        uint256 lo = uint256(a) * _isqrt((1e18 - allowed) * 1e18) / 1e18;
        return ref >= lo ? ref : uint160(lo);
    }

    /// @notice is price b within ±bps of price a (sqrt prices in, prices compared)
    function within(uint160 a, uint160 b, uint16 bps) external pure returns (bool) {
        uint256 r = FullMath.mulDiv(b, Q96, a);
        if (r > 2 * Q96) return false;
        r = FullMath.mulDiv(r, r, Q96);
        uint256 dev = Q96 * bps / 10_000;
        return r <= Q96 + dev && r >= Q96 - dev;
    }

    function _isqrt(uint256 y) internal pure returns (uint256 z) {
        if (y < 4) return y == 0 ? 0 : 1;
        z = y;
        uint256 x = y / 2 + 1;
        while (x < z) { z = x; x = (y / x + x) / 2; }
    }
}
