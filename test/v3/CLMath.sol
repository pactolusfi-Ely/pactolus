// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FullMath} from "../../src/lib/FullMath.sol";
import {TickMath} from "../../src/lib/TickMath.sol";

/// @title CLMath (tests only)
/// @notice Price helpers of the tests, written apart from the math the contracts use.

library CLMath {
    uint256 internal constant Q96 = 1 << 96;

    /// @notice Shares for depositing (a0, a1) into a vault holding (t0, t1) with `supply` shares.
    ///         The part in the vault's own ratio is pro-rata (no price needed). The rest is priced at all three given
    ///         sqrt prices and the depositor gets the lowest result; the value ratio is monotonic in the price, so that
    ///         is the lowest over the whole span between them. The priced part pays `feeBps` to existing holders.
    /// @return shares to mint, and `extra`: the priced part before its fee (for the vault's daily limit)
    function sharesFor(uint256 a0, uint256 a1, uint256 t0, uint256 t1, uint256 supply, uint160[3] calldata sp, uint256 feeBps)
        external pure returns (uint256 shares, uint256 extra)
    {
        uint256 s0 = t0 == 0 ? type(uint256).max : FullMath.mulDiv(a0, supply, t0);
        uint256 s1 = t1 == 0 ? type(uint256).max : FullMath.mulDiv(a1, supply, t1);
        uint256 balanced = s0 < s1 ? s0 : s1;
        if (balanced == type(uint256).max) balanced = 0;

        uint256 all = type(uint256).max;
        for (uint256 i; i < 3; i++) {
            uint256 v = in1(t0, sp[i]) + t1;
            uint256 s = v == 0 ? 0 : FullMath.mulDiv(in1(a0, sp[i]) + a1, supply, v);
            if (s < all) all = s;
        }
        if (all <= balanced) return (all, 0);
        extra = all - balanced;
        shares = all - FullMath.mulDivRoundingUp(extra, feeBps, 10_000);
    }

    /// @notice How much to swap, and which way, so that (b0, b1) ends up in the ratio x0 : x1 at price `sp`.
    function swapPlan(uint256 x0, uint256 x1, uint256 b0, uint256 b1, uint160 sp, uint256 maxShareBps)
        external pure returns (bool zeroForOne, uint256 amountIn)
    {
        uint256 w0 = in1(x0, sp);
        uint256 v0 = in1(b0, sp);
        if (w0 + x1 == 0) return (false, 0);
        uint256 target0 = FullMath.mulDiv(v0 + b1, w0, w0 + x1); // value token0 should have
        uint256 cap;
        if (v0 > target0) {
            zeroForOne = true;
            amountIn = FullMath.mulDiv(b0, v0 - target0, v0);
            cap = b0 * maxShareBps / 10_000;
        } else {
            amountIn = target0 - v0;
            cap = b1 * maxShareBps / 10_000;
        }
        if (amountIn > cap) amountIn = cap;
    }

    /// @notice sqrt price of `p` lowered (down) or raised (up) by `bps`, kept inside the tick range
    function shift(uint160 p, uint256 bps, bool down) external pure returns (uint160) {
        uint256 r = isqrt((down ? 10_000 - bps : 10_000 + bps) * 1e32); // sqrt(1 +- x) * 1e18
        uint256 s = uint256(p) * r / 1e18;
        if (s <= TickMath.MIN_SQRT_PRICE) return TickMath.MIN_SQRT_PRICE + 1;
        if (s >= TickMath.MAX_SQRT_PRICE) return TickMath.MAX_SQRT_PRICE - 1;
        return uint160(s);
    }

    /// @notice `anchor` moved toward `target` by at most dailyBps per day (at most one day counts)
    function leak(uint160 anchor, uint160 target, uint256 elapsed, uint256 dailyBps) external pure returns (uint160) {
        if (elapsed > 1 days) elapsed = 1 days;
        uint256 x = dailyBps * 1e14 * elapsed / 1 days;
        if (target >= anchor) {
            uint256 hi = uint256(anchor) * isqrt((1e18 + x) * 1e18) / 1e18;
            return target <= hi ? target : uint160(hi);
        }
        uint256 lo = uint256(anchor) * isqrt((1e18 - x) * 1e18) / 1e18;
        return target >= lo ? target : uint160(lo);
    }

    /// @notice is price b within +-bps of price a (sqrt prices in, prices compared)
    function within(uint160 a, uint160 b, uint256 bps) external pure returns (bool) {
        if (a == 0) return false;
        uint256 r = FullMath.mulDiv(b, Q96, a);
        if (r > 2 * Q96) return false;
        r = FullMath.mulDiv(r, r, Q96);
        uint256 dev = Q96 * bps / 10_000;
        return r <= Q96 + dev && r >= Q96 - dev;
    }

    /// @notice amount0 valued in token1
    function in1(uint256 amount0, uint160 sp) internal pure returns (uint256) {
        return FullMath.mulDiv(FullMath.mulDiv(amount0, sp, Q96), sp, Q96);
    }

    function isqrt(uint256 y) internal pure returns (uint256 z) {
        if (y < 4) return y == 0 ? 0 : 1;
        z = y;
        uint256 x = y / 2 + 1;
        while (x < z) { z = x; x = (y / x + x) / 2; }
    }
}
