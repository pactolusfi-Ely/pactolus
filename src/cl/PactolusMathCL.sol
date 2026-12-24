// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {PactolusMathV9} from "../PactolusMathV9.sol";

/// @title PactolusMathCL
/// @notice The math of PactolusMathV9, and how the slow prices of a pool vault follow its reference and its pool's average.
contract PactolusMathCL is PactolusMathV9 {
    /// @notice As `follow`, but no further than the pool's average price (`avg`, 30 minutes) has gone too: a reference that
    ///         leaves the pool's own price for hours takes the slow prices nowhere. A new low or high counts at once.
    function followAverage(uint160 anchor, uint160 lo, uint160 hi, uint160 ref, uint160 avg, uint256 elapsed, uint256 dailyBps)
        external pure returns (uint160, uint160, uint160)
    {
        if (elapsed > FOLLOW_TIME) elapsed = FOLLOW_TIME;
        uint256 fast = dailyBps * BOUND_SPEED;
        return (
            leak(anchor, _nearer(anchor, ref, avg), elapsed, dailyBps),
            ref < lo ? ref : leak(lo, _nearer(lo, ref, avg), elapsed, fast),
            ref > hi ? ref : leak(hi, _nearer(hi, ref, avg), elapsed, fast)
        );
    }

    /// @dev where `a` may go: to the nearer of two prices on the same side of it, nowhere if they are on both sides
    function _nearer(uint160 a, uint160 x, uint160 y) internal pure returns (uint160) {
        if (x > y) (x, y) = (y, x);
        return x > a ? x : y < a ? y : a;
    }
}
