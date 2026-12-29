// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FullMath} from "./lib/FullMath.sol";
import {TickMath} from "./lib/TickMath.sol";

/// @title PactolusMathV9
/// @notice Maths of the V9 vault (deposit pricing, price bounds, swap size and limit), kept outside the vault so the
///         vault fits the code-size limit. No storage, no funds, no owner; the one-sided fee is fixed at deployment.
///
///         Deposits. A deposit (a0, a1) into a vault holding (t0, t1) with `supply` shares:
///         - the part in the vault's own ratio is minted pro-rata: no price is needed and it is never refused here;
///         - the rest (the one-sided part) needs a price. The whole deposit is valued against the whole vault at four
///           prices, and the depositor gets the lowest result: the lower and higher of keeper reference and pool price
///           (`low`, `high`), and the vault's slow bounds with the price its check holds (`wideLow`, `wideHigh`). The
///           value ratio is monotonic in the price, so the lowest of the ends is the lowest over the whole interval;
///         - the one-sided part pays ONE_SIDED_FEE_BPS and may use at most ONE_SIDED_LIMIT_BPS of the supply per day,
///           over all deposits together (the allowance refills evenly);
///         - if these outer prices and the allowance cost the depositor more than MAX_COST_BPS against the market price,
///           the deposit is refused instead of being priced badly: deposit nearer the vault's ratio, or later. So a
///           deposit in the vault's ratio, give or take rounding and a small move, always goes through;
///         - instead of that refusal, a deposit at least TAKEOVER_X times the whole vault goes through and leaves
///           TAKEOVER_PREMIUM_BPS of the old vault's value to the old holders. This keeps near-empty vaults usable.
contract PactolusMathV9 {
    uint256 private constant Q96 = 1 << 96;

    /// @notice Fee on the one-sided part of a deposit. Deposit and withdrawal together work like a swap against the vault,
    ///         so on a pool where a swap costs much more than this the vaults need a maths contract with a higher fee.
    uint256 public immutable ONE_SIDED_FEE_BPS;
    uint256 public constant MIN_ONE_SIDED_FEE_BPS = 30;
    uint256 public constant MAX_ONE_SIDED_FEE_BPS = 1000;
    uint256 public constant ONE_SIDED_LIMIT_BPS = 2000;
    uint256 public constant MAX_COST_BPS = 100;
    /// @dev a token that is at most 1/DUST_PART of the vault does not count for the ratio
    uint256 public constant DUST_PART = 400;
    uint256 public constant TAKEOVER_X = 50;
    uint256 public constant TAKEOVER_PREMIUM_BPS = 4000;
    /// @dev the slow bounds close in on the reference this many times faster than the anchor moves
    uint256 public constant BOUND_SPEED = 4;
    /// @dev one new reference counts for at most this long
    uint256 public constant FOLLOW_TIME = 15 minutes;

    error ImbalanceTooLarge();
    error BadConfig();

    struct Quote {
        uint256 a0; uint256 a1;          // deposit
        uint256 t0; uint256 t1;          // vault holdings
        uint256 supply;
        uint160 low; uint160 high;       // keeper reference and pool price, ordered
        uint160 wideLow; uint160 wideHigh;
        uint256 used;                    // used from the daily one-sided allowance (1e18 = the whole supply)
        uint256 elapsed;                 // seconds since `used` was written
    }

    constructor(uint256 oneSidedFeeBps) {
        if (oneSidedFeeBps < MIN_ONE_SIDED_FEE_BPS || oneSidedFeeBps > MAX_ONE_SIDED_FEE_BPS) revert BadConfig();
        ONE_SIDED_FEE_BPS = oneSidedFeeBps;
    }

    /// @return shares to mint
    /// @return used the one-sided allowance used after this deposit
    function sharesFor(Quote calldata q) external view returns (uint256 shares, uint256 used) {
        // a token that is at most 1/DUST_PART (0.25%) of the vault does not count for the ratio: out of range the vault is
        // all in one token but for collected fees and leftovers, and a deposit of that token is in its ratio
        uint256 v0 = _in1(q.t0, q.low);
        uint256 dust = (v0 + q.t1) / DUST_PART;
        uint256 s0 = v0 <= dust ? type(uint256).max : FullMath.mulDiv(q.a0, q.supply, q.t0);
        uint256 s1 = q.t1 <= dust ? type(uint256).max : FullMath.mulDiv(q.a1, q.supply, q.t1);
        uint256 balanced = _min(s0, s1);
        if (balanced == type(uint256).max) balanced = 0;

        uint256 market = _min(_valueShares(q, q.low), _valueShares(q, q.high));
        uint256 all = _min(market, _min(_valueShares(q, q.wideLow), _valueShares(q, q.wideHigh)));

        // the allowance is a fraction of the supply (1e18 = all of it), so adding and removing liquidity in the
        // vault's ratio neither uses it nor gives any of it back. The part of this deposit in the vault's ratio counts
        // as supply already, as if it had come first in a call of its own
        uint256 limit = ONE_SIDED_LIMIT_BPS * 1e14;
        uint256 refill = q.elapsed >= 1 days ? limit : limit * q.elapsed / 1 days;
        used = q.used > refill ? q.used - refill : 0;
        if (all <= balanced) return (all, used); // in the vault's ratio: nothing to price

        uint256 extra = all - balanced;
        uint256 paid = all;
        uint256 base = q.supply + balanced;
        uint256 room = FullMath.mulDiv(limit - used, base, 1e18);
        if (extra > room) { // the allowance is used up: what goes past it earns no shares
            extra = room;
            paid = balanced + extra;
        }
        if (paid < FullMath.mulDiv(market, 10_000 - MAX_COST_BPS, 10_000)) {
            if (all / TAKEOVER_X < q.supply) revert ImbalanceTooLarge();
            return (FullMath.mulDiv(all, 10_000, 10_000 + TAKEOVER_PREMIUM_BPS), used);
        }
        return (paid - FullMath.mulDivRoundingUp(extra, ONE_SIDED_FEE_BPS, 10_000), used + FullMath.mulDiv(extra, 1e18, base));
    }

    /// @dev supply * D(p) / V(p), with D and V valued in token1 at the sqrt price
    function _valueShares(Quote calldata q, uint160 sp) internal pure returns (uint256) {
        // the vault rounds up (and is never 0), the deposit down
        uint256 v = FullMath.mulDivRoundingUp(FullMath.mulDivRoundingUp(q.t0, sp, Q96), sp, Q96) + q.t1 + 1;
        return FullMath.mulDiv(_in1(q.a0, sp) + q.a1, q.supply, v);
    }

    function _in1(uint256 amount0, uint160 sp) internal pure returns (uint256) {
        return FullMath.mulDiv(FullMath.mulDiv(amount0, sp, Q96), sp, Q96);
    }

    /// @notice How much to swap (and which way) to bring (b0, b1) to the base ratio x0 : x1 at price sp, at most
    ///         capBps of the token sold. Works at any price: nothing is divided by the price itself.
    function swapPlan(uint256 x0, uint256 x1, uint256 b0, uint256 b1, uint160 sp, uint16 capBps)
        external pure returns (bool zeroForOne, uint256 amountIn)
    {
        uint256 v = _in1(x0, sp) + x1; // value of the target holding (x0, x1) in token1
        if (v == 0) return (false, 0);
        uint256 have = FullMath.mulDiv(b0, x1, v);
        uint256 want = FullMath.mulDiv(b1, x0, v);
        if (have > want) {
            (zeroForOne, amountIn) = (true, have - want);
        } else {
            have = FullMath.mulDiv(b1, v - x1, v);
            want = FullMath.mulDiv(_in1(b0, sp), x1, v);
            amountIn = have > want ? have - want : 0;
        }
        uint256 cap = FullMath.mulDiv(zeroForOne ? b0 : b1, capBps, 10_000);
        if (amountIn > cap) amountIn = cap;
    }

    /// @notice The worst sqrt price a rebalance swap may reach: within bps of the anchor, of the reference AND of the
    ///         current pool price, whichever is tightest for the direction.
    function swapLimit(uint160 anchor, uint160 ref, uint160 sp, uint16 bps, bool zeroForOne) external pure returns (uint160) {
        uint256 x = uint256(bps) * 1e14;
        uint256 a = anchor;
        if (zeroForOne ? ref > a : ref < a) a = ref;
        if (zeroForOne ? sp > a : sp < a) a = sp;
        uint256 l = a * _isqrt((zeroForOne ? 1e18 - x : 1e18 + x) * 1e18) / 1e18;
        if (l <= TickMath.MIN_SQRT_PRICE) return TickMath.MIN_SQRT_PRICE + 1;
        if (l >= TickMath.MAX_SQRT_PRICE) return TickMath.MAX_SQRT_PRICE - 1;
        return uint160(l);
    }

    /// @notice Is what a swap brought in (`delta`: both amounts as the PoolManager reports them, the hook's part taken off)
    ///         worth what it took at the price limit, less the pool's own fee? Without a fee of the hook it always is.
    function swapPays(int256 delta, uint160 limit, uint24 lpFee, bool zeroForOne) external pure returns (bool) {
        (int256 sold, int256 got) = (delta >> 128, int128(delta));
        if (!zeroForOne) (sold, got) = (got, sold);
        if (sold >= 0 || got <= 0) return false;
        uint256 due = zeroForOne
            ? _in1(uint256(-sold), limit)
            : FullMath.mulDiv(FullMath.mulDiv(uint256(-sold), Q96, limit), Q96, limit);
        return uint256(got) >= FullMath.mulDiv(due, 1e6 - lpFee, 1e6);
    }

    /// @notice Anchor and slow price bounds after a new reference. The anchor moves toward `ref` by at most dailyBps
    ///         per day. `lo` / `hi` take a new low / high at once and close in on the reference at most BOUND_SPEED
    ///         times as fast, so they remember where the reference recently was. A reference counts for FOLLOW_TIME at
    ///         most, so a gap before it is not made up for at once.
    function follow(uint160 anchor, uint160 lo, uint160 hi, uint160 ref, uint256 elapsed, uint16 dailyBps)
        external pure returns (uint160, uint160, uint160)
    {
        if (elapsed > FOLLOW_TIME) elapsed = FOLLOW_TIME;
        uint256 fast = dailyBps * BOUND_SPEED;
        return (
            leak(anchor, ref, elapsed, dailyBps),
            ref < lo ? ref : leak(lo, ref, elapsed, fast),
            ref > hi ? ref : leak(hi, ref, elapsed, fast)
        );
    }

    /// @notice `a` after moving toward `ref` by at most dailyBps per day (elapsed capped at 1 day)
    function leak(uint160 a, uint160 ref, uint256 elapsed, uint256 dailyBps) public pure returns (uint160) {
        if (elapsed > 1 days) elapsed = 1 days;
        uint256 allowed = dailyBps * 1e14 * elapsed / 1 days;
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

    function _min(uint256 a, uint256 b) private pure returns (uint256) { return a < b ? a : b; }

    function _isqrt(uint256 y) internal pure returns (uint256 z) {
        if (y < 4) return y == 0 ? 0 : 1;
        z = y;
        uint256 x = y / 2 + 1;
        while (x < z) { z = x; x = (y / x + x) / 2; }
    }
}
