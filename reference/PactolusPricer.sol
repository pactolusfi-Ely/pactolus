// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FullMath} from "../src/lib/FullMath.sol";

/// @title PactolusPricer
/// @notice Pure math for any-ratio deposits into a two-sided Pactolus vault (V6). No state, no funds.
///
///         A deposit (a0, a1) into a vault holding (t0, t1) with `supply` shares:
///         - the part in the vault's own ratio is minted pro-rata, exactly as before (no price needed);
///         - the rest (the imbalance) is priced. The whole deposit is valued against the whole vault at BOTH the
///           keeper reference price and the pool price, and the depositor gets the smaller result. D/V is monotonic
///           in the price, so the minimum of the two ends is the minimum over every price between them: moving the
///           pool price inside the allowed band never improves the depositor's shares;
///         - the imbalanced shares pay `imbalanceFeeBps` (they stay in the vault for existing holders);
///         - the imbalanced shares may be at most `maxImbalanceBps` of the supply per deposit.
contract PactolusPricer {
    uint256 private constant Q96 = 1 << 96;

    error ImbalanceTooLarge();

    /// @return shares to mint for depositing (a0, a1). `sqrtRef` / `sqrtSpot`: reference and pool sqrt prices (Q96).
    function sharesFor(
        uint256 a0, uint256 a1, uint256 t0, uint256 t1, uint256 supply,
        uint160 sqrtRef, uint160 sqrtSpot, uint16 imbalanceFeeBps, uint16 maxImbalanceBps
    ) external pure returns (uint256 shares) {
        // pro-rata part (as V4): limited by the scarcer token relative to the vault
        uint256 s0 = t0 == 0 ? type(uint256).max : FullMath.mulDiv(a0, supply, t0);
        uint256 s1 = t1 == 0 ? type(uint256).max : FullMath.mulDiv(a1, supply, t1);
        uint256 balanced = s0 < s1 ? s0 : s1;
        if (balanced == type(uint256).max) balanced = 0;

        uint256 all = _valueShares(a0, a1, t0, t1, supply, sqrtRef);
        uint256 atSpot = _valueShares(a0, a1, t0, t1, supply, sqrtSpot);
        if (atSpot < all) all = atSpot;
        if (all <= balanced) return all; // a balanced deposit: nothing to price

        uint256 extra = all - balanced;
        if (extra > FullMath.mulDiv(supply, maxImbalanceBps, 10_000)) revert ImbalanceTooLarge();
        return balanced + extra - FullMath.mulDiv(extra, imbalanceFeeBps, 10_000);
    }

    /// @dev supply · D(p) / V(p), with D and V valued in token1 at the sqrt price
    function _valueShares(uint256 a0, uint256 a1, uint256 t0, uint256 t1, uint256 supply, uint160 sp)
        internal pure returns (uint256)
    {
        uint256 d = _in1(a0, sp) + a1;
        uint256 v = _in1(t0, sp) + t1;
        if (v == 0) return 0;
        return FullMath.mulDiv(d, supply, v);
    }

    function _in1(uint256 amount0, uint160 sp) internal pure returns (uint256) {
        return FullMath.mulDiv(FullMath.mulDiv(amount0, sp, Q96), sp, Q96);
    }
}
