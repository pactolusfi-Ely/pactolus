// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {TickMath} from "../lib/TickMath.sol";
import {IRamsesV3Pool} from "./IRamsesV3.sol";

/// @notice Average price of a Uniswap v3-style pool from its own price history.
library PoolAverage {
    uint32 internal constant WINDOW = 30 minutes;
    /// @dev the pool stores at most one entry per second, so this many always cover the window
    uint16 internal constant MIN_HISTORY = 1801;

    function sqrtPrice(IRamsesV3Pool pool) internal view returns (uint160) {
        uint32[] memory ago = new uint32[](2);
        ago[0] = WINDOW;
        (int56[] memory c,) = pool.observe(ago);
        return TickMath.getSqrtPriceAtTick(int24((c[1] - c[0]) / int56(uint56(WINDOW))));
    }

    function historyOk(IRamsesV3Pool pool) internal view returns (bool) {
        (,,, uint16 n,,,) = pool.slot0();
        return n >= MIN_HISTORY;
    }
}
