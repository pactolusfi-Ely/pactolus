// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {TickMath} from "../src/lib/TickMath.sol";
import {FullMath} from "../src/lib/FullMath.sol";
import {LiquidityAmounts} from "../src/lib/LiquidityAmounts.sol";
import {IERC20} from "../src/interfaces/IUniswapV3.sol";
import {
    PoolKey, ModifyLiquidityParams, SwapParams, IPoolManager, IUnlockCallback, IStateView
} from "../src/interfaces/IUniswapV4.sol";

/// @title PactolusVaultV8
/// @notice V8 = V7 on pools with an allowlisted hook (e.g. Montra's): the vault keeps the pool's hook in `hooks` and
///         uses it in every pool key. The factory only accepts hooks that cannot block withdrawals or take a cut of
///         liquidity (see PactolusFactoryV8.hookUsable); a swap tax only touches the keeper's rebalance swaps.
/// @notice V7 = V6 + two additions (stop-loss / take-profit lives outside the vault, in PactolusExits):
///         - INCOME MODE: a holder can take the fees their shares earn as income instead of compounding them. Fees
///           still compound for everyone (one share price); the vault keeps a per-share fee counter, and claiming
///           income burns the holder's own shares worth the fees they earned (valued at the keeper reference) and
///           pays them out pro-rata. It only ever burns the claimer's own shares, so it cannot affect anyone else.
///         - POOL SWITCH: the keeper may move the vault to another pool of the same two tokens and hook (another fee
///           tier), but only to the one tier the owner approved behind the timelock, and only when that pool paid
///           clearly more fees per unit of liquidity over a measured trial of at least 3 days (feeGrowthGlobal of
///           both pools, the candidate diluted by the vault's own liquidity, at least MIGRATE_MARGIN_BPS better),
///           held at least the vault's liquidity from outside at the start and at the end, and trades within
///           maxSwapImpactBps of the old pool in the same transaction. No swap is involved. Note: the factory's
///           vaultFor() keeps the pool the vault was opened on; read poolId()/fee()/tickSpacing() from the vault.
/// @dev Was PactolusVaultV6:
/// @notice V4 + any-ratio deposits: the part of a deposit in the vault's ratio is minted pro-rata as before; the
///         rest is priced by PactolusPricer at the worse of the keeper reference and the pool price, pays an
///         imbalance fee to existing holders, and is capped per deposit. No swap: what doesn't fit the base goes to
///         the limit range (or the keeper's redeploy()).
/// @dev Was PactolusVaultV4:
/// @notice Auto-ranging liquidity vault for one Uniswap v4 pool on Elysium. Deployed as an EIP-1167 clone
///         by PactolusFactoryV4 (anyone can create one), initialised once.
///
///         Same safety model as v3 (keeper only chooses *when*; ranges and swaps are bound to a slow anchor that
///         moves at most maxDailyDriftBps per day; withdrawals never depend on keeper, anchor, pause or fees), plus:
///
///         - TWO positions. The BASE position (salt 0) holds as much as fits around the anchor. Whatever is left over
///           (one token, after the base takes all it can) goes into a LIMIT position (salt 1): a one-sided range
///           right next to the pool price, on the side where only that token is needed. In v3 that remainder sat
///           idle whenever the guarded swap was skipped (pool more than maxSwapImpactBps away from the anchor) and
///           deposits then kept copying the idle share. The limit position needs no swap, so it carries no price
///           risk from the anchor gap: it earns fees and is converted only when traders cross it.
///         - `redeploy()`: the keeper can re-place the leftover at any time (no swap, no range move), e.g. after a
///           deposit brought in the "wrong" token or the price crossed the limit range.
///         - Fee split: the vault creator gets `creatorShareBps` of the performance fee, claimed by the creator
///           (`claimCreatorFees`); the rest goes to `feeRecipient` (the Pactolus treasury).
interface IPactolusPricer {
    function sharesFor(uint256, uint256, uint256, uint256, uint256, uint160, uint160, uint16, uint16)
        external pure returns (uint256);
    function swapPlan(uint256, uint256, uint256, uint256, uint160, uint16) external pure returns (bool, uint256);
    function anchorLimit(uint160, uint16, bool) external pure returns (uint160);
    function leak(uint160, uint160, uint256, uint16) external pure returns (uint160);
    function within(uint160, uint160, uint16) external pure returns (bool);
}

/// @dev Storage, events, errors and internals shared by PactolusVaultV8 and PactolusVaultV8Module (same layout).
abstract contract PactolusVaultV8Base {
    // ------------------------------------------------------------------ ERC20 shares
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    // ------------------------------------------------------------------ config set once in initialize()
    bool public initialized;
    IPoolManager public poolManager;
    IStateView public stateView;
    bytes32 public poolId;
    address public currency0; // address(0) = native HYPE
    address public currency1;
    uint24 public fee;
    int24 public tickSpacing;
    address public hooks;     // V8: the pool's hook (0 = hookless); allowlisted by the factory
    uint32 public timelockDelay;
    int24 public rangeWidth;  // base and limit ranges are this wide (ticks)
    int24 public edgeTicks;   // rebalance allowed once the pool is this close to a base edge
    address public creator;
    uint16 public creatorShareBps; // share of the performance fee that goes to the creator
    address public pricer;

    // ------------------------------------------------------------------ mutable config
    address public owner;
    address public pendingOwner;
    address public keeper;
    address public feeRecipient;
    uint16 public performanceFeeBps;
    uint256 public maxTotalSupply;
    bool public paused;

    uint160 public refSqrtPriceX96;
    uint64 public refUpdatedAt;
    uint160 public anchorSqrtPriceX96;
    uint64 public anchorAt;
    uint64 public lastRebalance;

    uint32 public maxRefAge;
    uint16 public maxDeviationBps;
    uint16 public maxRefStepBps;
    uint32 public minRefInterval;
    uint16 public maxDailyDriftBps;
    uint16 public maxSwapImpactBps;
    uint16 public maxSwapShareBps;
    uint32 public minRebalanceInterval;

    int24 public lower;      // base range
    int24 public upper;
    int24 public limitLower; // limit range (limitLower == limitUpper: none)
    int24 public limitUpper;
    uint256 public owed0;    // performance fee owed to feeRecipient
    uint256 public owed1;
    uint256 public creatorOwed0;
    uint256 public creatorOwed1;

    struct Params { uint32 maxRefAge; uint16 maxDeviationBps; uint16 maxRefStepBps; uint32 minRefInterval;
        uint16 maxDailyDriftBps; uint16 maxSwapImpactBps; uint16 maxSwapShareBps; uint32 minRebalanceInterval; }
    Params public pendingParams;
    uint64 public paramsReadyAt;
    address public pendingKeeper;
    uint64 public keeperReadyAt;
    uint16 public pendingPerformanceFeeBps;
    uint64 public perfFeeReadyAt;
    uint64 public ownerReadyAt;
    address public pendingFeeRecipient;
    uint64 public feeRecipientReadyAt;

    uint16 public constant MAX_PERF_FEE = 2000;
    uint16 public constant IMBALANCE_FEE_BPS = 30;    // on the part of a deposit that is not in the vault's ratio
    uint16 public constant MAX_IMBALANCE_BPS = 2000;  // imbalanced shares per deposit, at most 20% of the supply
    uint32 public constant MIN_TIMELOCK = 1 hours;
    uint32 public constant GRACE = 3 days;
    uint256 internal constant MIN_SHARES = 1000;
    uint256 internal constant Q96 = 2 ** 96;
    bytes32 internal constant BASE = bytes32(0);
    bytes32 internal constant LIMIT = bytes32(uint256(1));

    // income mode
    mapping(address => bool) public incomeMode;
    uint256 public accFee0; // net fees per share since inception, scaled by 1e36
    uint256 public accFee1;
    mapping(address => uint256) public incomeSnap0;
    mapping(address => uint256) public incomeSnap1;
    mapping(address => uint256) public income0; // earned, not yet claimed (token amounts)
    mapping(address => uint256) public income1;

    // pool switch trial
    uint24 public trialFee;
    int24 public trialTickSpacing;
    uint64 public trialAt;   // 0 = no trial
    uint256 public trialCur0; // feeGrowthGlobal snapshots (current pool, candidate)
    uint256 public trialCur1;
    uint256 public trialCand0;
    uint256 public trialCand1;
    uint128 public trialLiq;  // candidate pool liquidity when the trial started
    // the only other pool the vault may move to: set by the owner behind the timelock (holders see it coming)
    uint24 public approvedFee;
    int24 public approvedTickSpacing;
    uint24 public pendingPoolFee;
    int24 public pendingPoolTickSpacing;
    uint64 public poolReadyAt;

    uint32 public constant MIN_TRIAL = 3 days;
    uint32 public constant MAX_TRIAL = 14 days;
    uint16 public constant MIGRATE_MARGIN_BPS = 2500; // candidate must pay >= 25% more per unit of liquidity
    uint256 internal constant ACC = 1e36;

    uint256 internal _lock;
    bool internal _inUnlock;

    // ------------------------------------------------------------------ events / errors
    event Deposit(address indexed sender, address indexed to, uint256 shares, uint256 amount0, uint256 amount1);
    event Withdraw(address indexed sender, address indexed to, uint256 shares, uint256 amount0, uint256 amount1);
    event Rebalance(int24 tick, int24 lower, int24 upper, uint256 total0, uint256 total1);
    event LimitPlaced(int24 lower, int24 upper, uint128 liquidity);
    event FeesEarned(uint256 fees0, uint256 fees1, uint256 perf0, uint256 perf1);
    event FeesClaimed(address indexed to, uint256 amount0, uint256 amount1);
    event ReferencePrice(uint160 sqrtPriceX96, uint160 anchorSqrtPriceX96);
    event ConfigChanged();
    event ChangeQueued(bytes32 indexed what, uint256 value, uint64 readyAt);
    event ChangeCancelled(bytes32 indexed what);
    event OwnershipTransferred(address indexed from, address indexed to);
    event IncomeMode(address indexed holder, bool on);
    event IncomePaid(address indexed holder, address indexed to, uint256 shares, uint256 amount0, uint256 amount1);
    event TrialStarted(uint24 fee, int24 tickSpacing);
    event Migrated(bytes32 indexed poolId, uint24 fee, int24 tickSpacing, int24 lower, int24 upper);

    error Locked();
    error NotOwner();
    error NotKeeper();
    error IsPaused();
    error ZeroShares();
    error CapExceeded();
    error Slippage();
    error PriceDeviation();
    error StaleReference();
    error ReferenceStep();
    error TooSoon();
    error NotNeeded();
    error BadRange();
    error PriceMoved();
    error BadCallback();
    error BadConfig();
    error BadValue();
    error NotReady();
    error TransferFailed();
    error NotBetter();

    modifier nonReentrant() {
        if (_lock != 1) revert Locked();
        _lock = 2;
        _;
        _lock = 1;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyKeeper() {
        if (msg.sender != keeper || msg.sender == address(0)) revert NotKeeper();
        _;
    }

    struct Init {
        IPoolManager poolManager;
        IStateView stateView;
        PoolKey key;
        int24 lower;
        int24 upper;
        address owner;
        address keeper;
        address feeRecipient;
        address creator;
        uint16 creatorShareBps;
        uint16 perfFeeBps;
        uint256 cap;
        string name;
        string symbol;
        uint32 timelockDelay;
        uint160 seedSqrtPriceX96; // starting reference + anchor (the factory checks it against the pool)
        address pricer;           // PactolusPricer (pure math for any-ratio deposits)
    }

    /// @dev the implementation and the module can never be initialised; clones start uninitialised
    constructor() { initialized = true; }

    function _poolKey() internal view returns (PoolKey memory) {
        return PoolKey(currency0, currency1, fee, tickSpacing, hooks);
    }

    function sqrtPrice() public view returns (uint160 sqrtP, int24 tick) {
        (sqrtP, tick,,) = stateView.getSlot0(poolId);
    }

    function positionLiquidity() public view returns (uint128) { return _liq(lower, upper, BASE); }

    function limitLiquidity() public view returns (uint128) { return _liq(limitLower, limitUpper, LIMIT); }

    function pendingFees() public view returns (uint256 f0, uint256 f1) {
        (f0, f1) = _pendingFees(lower, upper, BASE);
        (uint256 g0, uint256 g1) = _pendingFees(limitLower, limitUpper, LIMIT);
        (f0, f1) = (f0 + g0, f1 + g1);
    }

    /// @notice Everything depositors own: idle (excluding owed fees) + both positions + pending fees net of the cut.
    function getTotalAmounts() public view returns (uint256 total0, uint256 total1) {
        (uint256 p0, uint256 p1) = _principal();
        (uint256 f0, uint256 f1) = pendingFees();
        total0 = _bal(currency0) + p0 + f0 - f0 * performanceFeeBps / 10_000;
        total1 = _bal(currency1) + p1 + f1 - f1 * performanceFeeBps / 10_000;
    }

    /// @notice The base range the next rebalance would use: centred on the anchor, fixed width, on tick spacing.
    function _targetRange() internal view returns (int24 l, int24 u) {
        l = _floorTick(TickMath.getTickAtSqrtPrice(anchorSqrtPriceX96)) - rangeWidth / 2;
        u = l + rangeWidth;
    }

    function _withdraw(address from, uint256 shares, address to) internal returns (uint256 amount0, uint256 amount1) {
        if (shares == 0) revert ZeroShares();
        uint256 supply = totalSupply;
        _burn(from, shares);

        amount0 = FullMath.mulDiv(_bal(currency0), shares, supply);
        amount1 = FullMath.mulDiv(_bal(currency1), shares, supply);
        (uint256 a0, uint256 a1) = _withdrawShare(lower, upper, BASE, shares, supply);
        (uint256 b0, uint256 b1) = _withdrawShare(limitLower, limitUpper, LIMIT, shares, supply);
        amount0 += a0 + b0;
        amount1 += a1 + b1;
        if (amount0 > 0) _send(currency0, to, amount0);
        if (amount1 > 0) _send(currency1, to, amount1);
        emit Withdraw(from, to, shares, amount0, amount1);
    }

    function _payIncome(address holder, address to) internal returns (uint256 amount0, uint256 amount1) {
        _checkReference();
        _realiseFees();
        _settle(holder);
        (uint256 e0, uint256 e1) = (income0[holder], income1[holder]);
        (income0[holder], income1[holder]) = (0, 0);
        (uint256 t0, uint256 t1) = getTotalAmounts();
        uint160 r = refSqrtPriceX96;
        uint256 nav = _value1(t0, t1, r);
        if (nav == 0) revert ZeroShares();
        uint256 shares = FullMath.mulDiv(_value1(e0, e1, r), totalSupply, nav);
        if (shares > balanceOf[holder]) shares = balanceOf[holder];
        (amount0, amount1) = _withdraw(holder, shares, to);
        emit IncomePaid(holder, to, shares, amount0, amount1);
    }

    function _value1(uint256 a0, uint256 a1, uint160 sp) internal pure returns (uint256) {
        return FullMath.mulDiv(FullMath.mulDiv(a0, sp, Q96), sp, Q96) + a1;
    }

    function _settle(address h) internal {
        if (incomeMode[h]) {
            uint256 b = balanceOf[h];
            income0[h] += FullMath.mulDiv(b, accFee0 - incomeSnap0[h], ACC);
            income1[h] += FullMath.mulDiv(b, accFee1 - incomeSnap1[h], ACC);
        }
        (incomeSnap0[h], incomeSnap1[h]) = (accFee0, accFee1);
    }

    function _pid(uint24 f, int24 ts) internal view returns (bytes32) {
        return keccak256(abi.encode(PoolKey(currency0, currency1, f, ts, hooks)));
    }

    function _readyAt() internal view returns (uint64) { return uint64(block.timestamp + timelockDelay); }

    function _ready(uint64 at) internal view {
        if (at == 0 || block.timestamp < at || block.timestamp > at + GRACE) revert NotReady();
    }

    function _unlock(bytes memory data) internal returns (bytes memory r) {
        _inUnlock = true;
        r = poolManager.unlock(data);
        _inUnlock = false;
    }

    /// @dev V8: some hooks (e.g. Montra's) reject a swap that stops at the price limit before filling. Try the full
    ///      amount, then 1/2 and 1/4; if all are refused, skip the swap and let the limit range hold the leftover.
    function _trySwap(bool zeroForOne, uint256 amountIn, uint160 limit) internal {
        for (uint256 i; i < 3 && amountIn > 0; i++) {
            _inUnlock = true;
            try poolManager.unlock(abi.encode(uint8(1), abi.encode(zeroForOne, amountIn, limit))) {
                _inUnlock = false;
                return;
            } catch {
                _inUnlock = false;
                amountIn /= 2;
            }
        }
    }

    function _modify(int24 l, int24 u, bytes32 salt, int256 liqDelta) internal returns (int256 delta, int256 fees) {
        (delta, fees) = abi.decode(_unlock(abi.encode(uint8(0), abi.encode(l, u, salt, liqDelta))), (int256, int256));
    }

    function _settleDelta(int256 delta) internal {
        _settleOne(currency0, int128(delta >> 128));
        _settleOne(currency1, int128(delta));
    }

    function _settleOne(address c, int128 amt) internal {
        if (amt < 0) {
            uint256 owe = uint256(uint128(-amt));
            if (c == address(0)) {
                poolManager.settle{value: owe}();
            } else {
                poolManager.sync(c);
                _send(c, address(poolManager), owe);
                poolManager.settle();
            }
        } else if (amt > 0) {
            poolManager.take(c, address(this), uint256(uint128(amt)));
        }
    }

    function _liq(int24 l, int24 u, bytes32 salt) internal view returns (uint128 liq) {
        if (l >= u) return 0;
        (liq,,) = stateView.getPositionInfo(poolId, address(this), l, u, salt);
    }

    function _pendingFees(int24 l, int24 u, bytes32 salt) internal view returns (uint256 f0, uint256 f1) {
        if (l >= u) return (0, 0);
        (uint128 liq, uint256 last0, uint256 last1) = stateView.getPositionInfo(poolId, address(this), l, u, salt);
        if (liq == 0) return (0, 0);
        (uint256 g0, uint256 g1) = stateView.getFeeGrowthInside(poolId, l, u);
        unchecked {
            f0 = FullMath.mulDiv(g0 - last0, liq, 1 << 128);
            f1 = FullMath.mulDiv(g1 - last1, liq, 1 << 128);
        }
    }

    function _amounts(int24 l, int24 u, uint160 sp, uint128 liq) internal pure returns (uint256, uint256) {
        return LiquidityAmounts.getAmountsForLiquidity(sp, TickMath.getSqrtPriceAtTick(l), TickMath.getSqrtPriceAtTick(u), liq);
    }

    function _principal() internal view returns (uint256 a0, uint256 a1) {
        (uint160 sp,) = sqrtPrice();
        uint128 lb = positionLiquidity();
        uint128 ll = limitLiquidity();
        if (lb > 0) (a0, a1) = _amounts(lower, upper, sp, lb);
        if (ll > 0) {
            (uint256 b0, uint256 b1) = _amounts(limitLower, limitUpper, sp, ll);
            (a0, a1) = (a0 + b0, a1 + b1);
        }
    }

    function _withdrawShare(int24 l, int24 u, bytes32 salt, uint256 shares, uint256 supply)
        internal
        returns (uint256 out0, uint256 out1)
    {
        uint128 liqShare = uint128(FullMath.mulDiv(_liq(l, u, salt), shares, supply));
        if (liqShare == 0) return (0, 0);
        (int256 delta, int256 fees) = _modify(l, u, salt, -int256(uint256(liqShare)));
        (uint256 n0, uint256 n1) = _accrueFees(_pos0(fees), _pos1(fees), supply);
        out0 = _pos0(delta) - _pos0(fees) + FullMath.mulDiv(n0, shares, supply);
        out1 = _pos1(delta) - _pos1(fees) + FullMath.mulDiv(n1, shares, supply);
    }

    function _removeAll(int24 l, int24 u, bytes32 salt) internal {
        uint128 liq = _liq(l, u, salt);
        if (liq == 0) return;
        (, int256 fees) = _modify(l, u, salt, -int256(uint256(liq)));
        _accrueFees(_pos0(fees), _pos1(fees), totalSupply);
    }

    function _realiseFees() internal {
        if (positionLiquidity() > 0) {
            (, int256 fees) = _modify(lower, upper, BASE, 0);
            _accrueFees(_pos0(fees), _pos1(fees), totalSupply);
        }
        if (limitLiquidity() > 0) {
            (, int256 fees) = _modify(limitLower, limitUpper, LIMIT, 0);
            _accrueFees(_pos0(fees), _pos1(fees), totalSupply);
        }
    }

    /// @dev add as much idle as fits into a range at the current price; returns the liquidity added
    function _addTo(int24 l, int24 u, bytes32 salt) internal returns (uint128 liq) {
        if (l >= u) return 0;
        (uint160 sp,) = sqrtPrice();
        liq = LiquidityAmounts.getLiquidityForAmounts(
            sp, TickMath.getSqrtPriceAtTick(l), TickMath.getSqrtPriceAtTick(u), _bal(currency0), _bal(currency1)
        );
        liq -= liq / 100_000;
        if (liq <= 1000) return 0;
        _modify(l, u, salt, int256(uint256(liq - 1)));
    }

    function _addBase() internal { _addTo(lower, upper, BASE); }

    /// @dev deposits / compounds: fill the base first, then top up the existing limit range with what's left
    function _addAllLiquidity() internal {
        _addBase();
        _addTo(limitLower, limitUpper, LIMIT);
    }

    /// @dev Put the leftover (after the base took all it could) into a one-sided range right next to the pool
    ///      price: token0 above the price, token1 below. It holds only the surplus token, so no swap is needed.
    ///      Called with the old limit position already removed.
    function _placeLimit() internal {
        uint256 b0 = _bal(currency0);
        uint256 b1 = _bal(currency1);
        (uint160 sp, int24 tick) = sqrtPrice();
        // value both leftovers in token1 at the pool price, only to pick the side (no amounts depend on it)
        uint256 v0 = FullMath.mulDiv(FullMath.mulDiv(b0, sp, Q96), sp, Q96);
        int24 l;
        int24 u;
        if (v0 > b1) { l = _floorTick(tick) + tickSpacing; u = l + rangeWidth; }    // token0 only: above
        else { u = _floorTick(tick); l = u - rangeWidth; }                           // token1 only: below
        if (l < TickMath.MIN_TICK || u > TickMath.MAX_TICK) { (limitLower, limitUpper) = (0, 0); return; }
        (limitLower, limitUpper) = (l, u);
        uint128 liq = _addTo(l, u, LIMIT);
        emit LimitPlaced(l, u, liq);
    }

    function _floorTick(int24 t) internal view returns (int24 c) {
        c = t / tickSpacing * tickSpacing;
        if (t < 0 && c != t) c -= tickSpacing;
    }

    function _leakAnchor(uint160 ref) internal {
        anchorSqrtPriceX96 = IPactolusPricer(pricer).leak(anchorSqrtPriceX96, ref, block.timestamp - anchorAt, maxDailyDriftBps);
        anchorAt = uint64(block.timestamp);
    }

    function _swapPlan(uint160 sp) internal view returns (bool, uint256) {
        (uint256 x0, uint256 x1) = _amounts(lower, upper, sp, 1e24);
        return IPactolusPricer(pricer).swapPlan(x0, x1, _bal(currency0), _bal(currency1), sp, maxSwapShareBps);
    }

    function _anchorLimit(bool zeroForOne) internal view returns (uint160) {
        return IPactolusPricer(pricer).anchorLimit(anchorSqrtPriceX96, maxSwapImpactBps, zeroForOne);
    }

    /// @dev `supply`: the shares the net fees belong to (before a withdrawal's burn), for the income counter
    function _accrueFees(uint256 fees0, uint256 fees1, uint256 supply) internal returns (uint256 net0, uint256 net1) {
        uint256 p0 = fees0 * performanceFeeBps / 10_000;
        uint256 p1 = fees1 * performanceFeeBps / 10_000;
        uint256 c0 = p0 * creatorShareBps / 10_000;
        uint256 c1 = p1 * creatorShareBps / 10_000;
        (owed0, owed1) = (owed0 + p0 - c0, owed1 + p1 - c1);
        (creatorOwed0, creatorOwed1) = (creatorOwed0 + c0, creatorOwed1 + c1);
        (net0, net1) = (fees0 - p0, fees1 - p1);
        if (fees0 > 0 || fees1 > 0) {
            emit FeesEarned(fees0, fees1, p0, p1);
            if (supply > 0) {
                accFee0 += FullMath.mulDiv(net0, ACC, supply);
                accFee1 += FullMath.mulDiv(net1, ACC, supply);
            }
        }
    }

    function _checkReference() internal view {
        uint160 ref = refSqrtPriceX96;
        if (ref == 0 || block.timestamp > refUpdatedAt + maxRefAge) revert StaleReference();
        (uint160 sqrtP,) = sqrtPrice();
        if (!_within(ref, sqrtP, maxDeviationBps)) revert PriceDeviation();
    }

    function _within(uint160 a, uint160 b, uint16 bps) internal view returns (bool) {
        return IPactolusPricer(pricer).within(a, b, bps);
    }

    function _checkRange(int24 l, int24 u) internal view {
        if (l >= u || l < TickMath.MIN_TICK || u > TickMath.MAX_TICK || l % tickSpacing != 0 || u % tickSpacing != 0) {
            revert BadRange();
        }
    }

    function _pos0(int256 d) internal pure returns (uint256) {
        int128 a = int128(d >> 128);
        return a > 0 ? uint256(uint128(a)) : 0;
    }

    function _pos1(int256 d) internal pure returns (uint256) {
        int128 a = int128(d);
        return a > 0 ? uint256(uint128(a)) : 0;
    }

    /// @dev idle balance that belongs to depositors (excludes everything owed as fees)
    function _bal(address c) internal view returns (uint256) {
        uint256 b = c == address(0) ? address(this).balance : IERC20(c).balanceOf(address(this));
        uint256 owed = c == currency0 ? owed0 + creatorOwed0 : owed1 + creatorOwed1;
        return b > owed ? b - owed : 0;
    }

    function _pull(address t, uint256 v) internal {
        (bool ok, bytes memory r) = t.call(abi.encodeCall(IERC20.transferFrom, (msg.sender, address(this), v)));
        if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert TransferFailed();
    }

    function _send(address t, address to, uint256 v) internal {
        bool ok;
        bytes memory r;
        if (t == address(0)) {
            (ok,) = to.call{value: v}("");
        } else {
            (ok, r) = t.call(abi.encodeCall(IERC20.transfer, (to, v)));
        }
        if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert TransferFailed();
    }

    function _transfer(address f, address to, uint256 v) internal {
        _settle(f);
        _settle(to);
        balanceOf[f] -= v;
        balanceOf[to] += v;
        emit Transfer(f, to, v);
    }

    function _mint(address to, uint256 v) internal {
        _settle(to);
        totalSupply += v;
        balanceOf[to] += v;
        emit Transfer(address(0), to, v);
    }

    function _burn(address f, uint256 v) internal {
        _settle(f);
        balanceOf[f] -= v;
        totalSupply -= v;
        emit Transfer(f, address(0), v);
    }
}

/// @notice The vault. Rarely used and admin functions (income mode, pool switch, owner settings) live in
///         PactolusVaultV8Module and run here via delegatecall (fallback), on this vault's own storage.
contract PactolusVaultV8 is PactolusVaultV8Base, IUnlockCallback {
    address public immutable module;

    constructor(address _module) {
        if (_module.code.length == 0) revert BadConfig();
        module = _module;
    }

    fallback() external payable {
        address m = module;
        assembly ("memory-safe") {
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), m, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch ok
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }

    function initialize(Init calldata p) external {
        if (initialized) revert BadConfig();
        initialized = true;
        int24 w = p.upper - p.lower;
        if (p.perfFeeBps > MAX_PERF_FEE || p.creatorShareBps > 10_000 || p.key.currency0 >= p.key.currency1
            || p.owner == address(0) || p.feeRecipient == address(0)
            || p.timelockDelay < MIN_TIMELOCK || p.timelockDelay > 30 days
            || w < 4 * p.key.tickSpacing || w > 20_000 || (w / 2) % p.key.tickSpacing != 0) revert BadConfig();
        _lock = 1;
        poolManager = p.poolManager;
        stateView = p.stateView;
        poolId = keccak256(abi.encode(p.key));
        (currency0, currency1, fee, tickSpacing, hooks) = (p.key.currency0, p.key.currency1, p.key.fee, p.key.tickSpacing, p.key.hooks);
        timelockDelay = p.timelockDelay;
        rangeWidth = w;
        edgeTicks = w * 15 / 100;
        _checkRange(p.lower, p.upper);
        (lower, upper) = (p.lower, p.upper);
        (owner, keeper, feeRecipient) = (p.owner, p.keeper, p.feeRecipient);
        (creator, creatorShareBps) = (p.creator, p.creator == address(0) ? 0 : p.creatorShareBps);
        performanceFeeBps = p.perfFeeBps;
        maxTotalSupply = p.cap;
        (name, symbol) = (p.name, p.symbol);
        (maxRefAge, maxDeviationBps, maxRefStepBps, minRefInterval) = (15 minutes, 150, 50, 2 minutes);
        (maxDailyDriftBps, maxSwapImpactBps, maxSwapShareBps, minRebalanceInterval) = (500, 50, 6000, 10 minutes);
        (refSqrtPriceX96, anchorSqrtPriceX96) = (p.seedSqrtPriceX96, p.seedSqrtPriceX96);
        (refUpdatedAt, anchorAt) = (uint64(block.timestamp), uint64(block.timestamp));
        if (p.pricer.code.length == 0) revert BadConfig();
        pricer = p.pricer;
    }

    receive() external payable {}

    function deposit(uint256 amount0Max, uint256 amount1Max, uint256 minShares, address to)
        external
        payable
        nonReentrant
        returns (uint256 shares, uint256 amount0, uint256 amount1)
    {
        if (paused) revert IsPaused();
        if (currency0 == address(0) ? msg.value < amount0Max : msg.value != 0) revert BadValue();
        _checkReference();
        _realiseFees();
        (uint160 sqrtP0,) = sqrtPrice();

        uint256 supply = totalSupply;
        if (supply == 0) {
            uint160 sa = TickMath.getSqrtPriceAtTick(lower);
            uint160 sb = TickMath.getSqrtPriceAtTick(upper);
            uint128 liq = LiquidityAmounts.getLiquidityForAmounts(sqrtP0, sa, sb, amount0Max, amount1Max);
            (amount0, amount1) = LiquidityAmounts.getAmountsForLiquidity(sqrtP0, sa, sb, liq);
            if (amount0 > 0) amount0 += 1;
            if (amount1 > 0) amount1 += 1;
            if (amount0 > amount0Max) amount0 = amount0Max;
            if (amount1 > amount1Max) amount1 = amount1Max;
            shares = amount0 > amount1 ? amount0 : amount1;
            if (shares <= MIN_SHARES) revert ZeroShares();
            _mint(address(0xdead), MIN_SHARES);
            shares -= MIN_SHARES;
        } else {
            // pro-rata to everything the vault owns: fair without valuing either token at the pool price
            uint256 total0 = _bal(currency0) - msg.value;
            uint256 total1 = _bal(currency1);
            (uint256 p0, uint256 p1) = _principal();
            total0 += p0;
            total1 += p1;
            if (total0 == 0 && total1 == 0) revert ZeroShares();
            // any ratio: the whole amounts go in; the pricer mints the balanced part pro-rata and prices the rest
            // at the worse of reference and pool price, minus the imbalance fee (reference checked above)
            shares = IPactolusPricer(pricer).sharesFor(
                amount0Max, amount1Max, total0, total1, supply, refSqrtPriceX96, sqrtP0, IMBALANCE_FEE_BPS, MAX_IMBALANCE_BPS
            );
            (amount0, amount1) = (amount0Max, amount1Max);
        }
        if (shares == 0) revert ZeroShares();
        if (shares < minShares) revert Slippage();
        if (totalSupply + shares > maxTotalSupply) revert CapExceeded();

        if (currency0 != address(0) && amount0 > 0) _pull(currency0, amount0);
        if (amount1 > 0) _pull(currency1, amount1);
        _mint(to, shares);

        if (currency0 == address(0) && msg.value > amount0) _send(address(0), msg.sender, msg.value - amount0);
        (uint160 sqrtP1,) = sqrtPrice();
        if (sqrtP1 != sqrtP0) revert PriceMoved();

        _addAllLiquidity();
        emit Deposit(msg.sender, to, shares, amount0, amount1);
    }

    function withdraw(uint256 shares, uint256 amount0Min, uint256 amount1Min, address to)
        external
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        (amount0, amount1) = _withdraw(msg.sender, shares, to);
        if (amount0 < amount0Min || amount1 < amount1Min) revert Slippage();
    }

    function compound() external nonReentrant {
        if (paused) revert IsPaused();
        _checkReference();
        _realiseFees();
        _addAllLiquidity();
    }

    function claimFees() external nonReentrant returns (uint256 a0, uint256 a1) {
        (a0, a1) = (owed0, owed1);
        (owed0, owed1) = (0, 0);
        if (a0 > 0) _send(currency0, feeRecipient, a0);
        if (a1 > 0) _send(currency1, feeRecipient, a1);
        emit FeesClaimed(feeRecipient, a0, a1);
    }

    /// @notice The creator pulls their own share, so a creator that can't receive never blocks anyone else.
    function claimCreatorFees() external nonReentrant returns (uint256 a0, uint256 a1) {
        (a0, a1) = (creatorOwed0, creatorOwed1);
        (creatorOwed0, creatorOwed1) = (0, 0);
        if (a0 > 0) _send(currency0, creator, a0);
        if (a1 > 0) _send(currency1, creator, a1);
        emit FeesClaimed(creator, a0, a1);
    }

    function postReferencePrice(uint160 sqrtPriceX96) external onlyKeeper {
        if (sqrtPriceX96 < TickMath.MIN_SQRT_PRICE || sqrtPriceX96 > TickMath.MAX_SQRT_PRICE) revert BadConfig();
        (uint160 pool,) = sqrtPrice();
        uint160 ref = refSqrtPriceX96;
        if (block.timestamp < refUpdatedAt + minRefInterval) revert TooSoon();
        bool up = pool >= ref;
        if (up ? (sqrtPriceX96 < ref || sqrtPriceX96 > pool) : (sqrtPriceX96 > ref || sqrtPriceX96 < pool)) {
            revert ReferenceStep();
        }
        if (!_within(ref, sqrtPriceX96, maxRefStepBps)) revert ReferenceStep();
        _leakAnchor(sqrtPriceX96);
        refSqrtPriceX96 = sqrtPriceX96;
        refUpdatedAt = uint64(block.timestamp);
        emit ReferencePrice(sqrtPriceX96, anchorSqrtPriceX96);
    }

    /// @notice Re-centre the base on the anchor (only near/outside an edge), guarded swap toward the base ratio,
    ///         then put whatever is left into the limit position next to the price.
    function rebalance() external onlyKeeper nonReentrant {
        if (paused) revert IsPaused();
        if (block.timestamp < lastRebalance + minRebalanceInterval) revert TooSoon();
        _checkReference();
        (, int24 tick) = sqrtPrice();
        if (tick >= lower + edgeTicks && tick < upper - edgeTicks) revert NotNeeded();
        (int24 nl, int24 nu) = _targetRange();
        _checkRange(nl, nu);
        if (tick < nl || tick >= nu || (nl == lower && nu == upper)) revert BadRange();

        _removeAll(lower, upper, BASE);
        _removeAll(limitLower, limitUpper, LIMIT);
        (lower, upper) = (nl, nu);

        (uint160 sp,) = sqrtPrice();
        (bool zeroForOne, uint256 amountIn) = _swapPlan(sp);
        if (amountIn > 0) {
            uint160 limit = _anchorLimit(zeroForOne);
            // only trade at prices no worse than anchor ± maxSwapImpactBps; otherwise the limit position takes it
            if (zeroForOne ? sp > limit : sp < limit) {
                _trySwap(zeroForOne, amountIn, limit);
            }
        }
        lastRebalance = uint64(block.timestamp);
        _addBase();
        _placeLimit();
        (uint256 t0, uint256 t1) = getTotalAmounts();
        (, int24 tickNow) = sqrtPrice();
        emit Rebalance(tickNow, nl, nu, t0, t1);
    }

    /// @notice Re-place the leftover without moving the base or swapping: fees and idle tokens go into the base
    ///         as far as they fit, the rest into a fresh limit range next to the price. Any time, but rate-limited.
    function redeploy() external onlyKeeper nonReentrant {
        if (paused) revert IsPaused();
        if (block.timestamp < lastRebalance + minRebalanceInterval) revert TooSoon();
        _checkReference();
        _realiseFees();
        _removeAll(limitLower, limitUpper, LIMIT);
        lastRebalance = uint64(block.timestamp);
        _addBase();
        _placeLimit();
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager) || !_inUnlock) revert BadCallback();
        (uint8 action, bytes memory args) = abi.decode(data, (uint8, bytes));
        PoolKey memory key = _poolKey();
        if (action == 0) {
            (int24 l, int24 u, bytes32 salt, int256 liqDelta) = abi.decode(args, (int24, int24, bytes32, int256));
            (int256 delta, int256 fees) =
                poolManager.modifyLiquidity(key, ModifyLiquidityParams(l, u, liqDelta, salt), "");
            _settleDelta(delta);
            return abi.encode(delta, fees);
        } else {
            (bool zeroForOne, uint256 amountIn, uint160 limit) = abi.decode(args, (bool, uint256, uint160));
            int256 delta = poolManager.swap(key, SwapParams(zeroForOne, -int256(amountIn), limit), "");
            _settleDelta(delta);
            return abi.encode(delta);
        }
    }

    function transfer(address to, uint256 v) external returns (bool) {
        _transfer(msg.sender, to, v);
        return true;
    }

    function approve(address s, uint256 v) external returns (bool) {
        allowance[msg.sender][s] = v;
        emit Approval(msg.sender, s, v);
        return true;
    }

    function transferFrom(address f, address to, uint256 v) external returns (bool) {
        uint256 a = allowance[f][msg.sender];
        if (a != type(uint256).max) allowance[f][msg.sender] = a - v;
        _transfer(f, to, v);
        return true;
    }
}

/// @notice Code for income mode, the pool switch and owner settings. Runs only inside a PactolusVaultV8 via
///         delegatecall; called directly it has no state (never initialised, no keeper, no owner) and does nothing.
contract PactolusVaultV8Module is PactolusVaultV8Base {
    /// @notice Take your fees as income (true) or let them compound (false). Fees earned so far stay claimable.
    function setIncomeMode(bool on) external {
        _settle(msg.sender);
        incomeMode[msg.sender] = on;
        emit IncomeMode(msg.sender, on);
    }

    /// @notice Fees earned by `holder` in income mode and not yet paid (token amounts, before conversion).
    function incomeOf(address holder) public view returns (uint256 e0, uint256 e1) {
        (e0, e1) = (income0[holder], income1[holder]);
        if (incomeMode[holder]) {
            uint256 b = balanceOf[holder];
            e0 += FullMath.mulDiv(b, accFee0 - incomeSnap0[holder], ACC);
            e1 += FullMath.mulDiv(b, accFee1 - incomeSnap1[holder], ACC);
        }
    }

    /// @notice Pay out your earned fees: burns your own shares worth them (at the reference price) and sends the
    ///         pro-rata tokens to `to`. Never touches anyone else's shares.
    function claimIncome(address to, uint256 amount0Min, uint256 amount1Min)
        external nonReentrant returns (uint256 amount0, uint256 amount1)
    {
        (amount0, amount1) = _payIncome(msg.sender, to);
        if (amount0 < amount0Min || amount1 < amount1Min) revert Slippage();
    }

    /// @notice The keeper pays income out on the holder's behalf, always to the holder.
    function payIncome(address holder) external onlyKeeper nonReentrant returns (uint256, uint256) {
        if (!incomeMode[holder]) revert NotNeeded();
        return _payIncome(holder, holder);
    }

    /// @notice Start measuring another fee tier of the same pair (same hook). Restarting replaces the trial.
    function startTrial(uint24 f, int24 ts) external onlyKeeper {
        bytes32 id = _pid(f, ts);
        (uint160 sp,,,) = stateView.getSlot0(id);
        if (sp == 0 || id == poolId || ts <= 0 || f != approvedFee || ts != approvedTickSpacing) revert BadConfig();
        trialLiq = stateView.getLiquidity(id);
        (trialFee, trialTickSpacing, trialAt) = (f, ts, uint64(block.timestamp));
        (trialCur0, trialCur1) = stateView.getFeeGrowthGlobals(poolId);
        (trialCand0, trialCand1) = stateView.getFeeGrowthGlobals(id);
        emit TrialStarted(f, ts);
    }

    /// @notice Fees per unit of liquidity paid since the trial started, valued in token1 at the anchor:
    ///         current pool, and the candidate diluted by the liquidity the vault would bring.
    function trialYields() public view returns (uint256 cur, uint256 cand) {
        if (trialAt == 0) return (0, 0);
        bytes32 id = _pid(trialFee, trialTickSpacing);
        uint160 a = anchorSqrtPriceX96;
        (uint256 g0, uint256 g1) = stateView.getFeeGrowthGlobals(poolId);
        (uint256 h0, uint256 h1) = stateView.getFeeGrowthGlobals(id);
        unchecked {
            cur = _value1((g0 - trialCur0) >> 64, (g1 - trialCur1) >> 64, a);
            cand = _value1((h0 - trialCand0) >> 64, (h1 - trialCand1) >> 64, a);
        }
        uint256 lc = stateView.getLiquidity(id);
        if (trialLiq < lc) lc = trialLiq; // outside liquidity must have been there for the whole trial
        uint256 lv = uint256(positionLiquidity()) + limitLiquidity();
        cand = lc + lv == 0 ? 0 : FullMath.mulDiv(cand, lc, lc + lv);
    }

    /// @notice Move everything to the trial pool, if it measured clearly better. Same tokens, no swap; the range is
    ///         re-centred on the anchor with the width rounded up to the new tick spacing.
    function migrate() external onlyKeeper nonReentrant {
        if (paused) revert IsPaused();
        if (trialAt == 0 || block.timestamp < trialAt + MIN_TRIAL || block.timestamp > trialAt + MAX_TRIAL) revert NotReady();
        _checkReference();
        (uint256 cur, uint256 cand) = trialYields();
        if (cand == 0 || cand < cur * (10_000 + MIGRATE_MARGIN_BPS) / 10_000) revert NotBetter();
        {   // real outside liquidity in the candidate, at the start and now: at least as much as the vault brings
            uint256 lc = stateView.getLiquidity(_pid(trialFee, trialTickSpacing));
            if (trialLiq < lc) lc = trialLiq;
            if (lc < uint256(positionLiquidity()) + limitLiquidity()) revert NotBetter();
        }
        (uint160 oldP,) = sqrtPrice();
        int24 ts = trialTickSpacing;
        int24 w = (rangeWidth + 2 * ts - 1) / (2 * ts) * (2 * ts);
        if (w < 4 * ts || w > 20_000) revert BadConfig();

        _removeAll(lower, upper, BASE);
        _removeAll(limitLower, limitUpper, LIMIT);
        (poolId, fee, tickSpacing, trialAt) = (_pid(trialFee, ts), trialFee, ts, 0);
        (rangeWidth, edgeTicks) = (w, w * 15 / 100);
        _checkReference(); // the new pool's price must be inside the reference band too
        (uint160 newP, int24 tick) = sqrtPrice();
        // and match the pool we leave, in this same transaction: an empty candidate can't be parked off-market
        if (!_within(oldP, newP, maxSwapImpactBps)) revert PriceDeviation();
        (int24 nl, int24 nu) = _targetRange();
        _checkRange(nl, nu);
        if (tick < nl || tick >= nu) revert BadRange();
        (lower, upper, limitLower, limitUpper) = (nl, nu, 0, 0);
        lastRebalance = uint64(block.timestamp);
        _addBase();
        _placeLimit();
        emit Migrated(poolId, fee, ts, nl, nu);
    }

    /// @notice Where the protocol's performance fee goes (e.g. the PCTLS staking fee router): timelocked, so
    ///         holders and stakers see any change coming.
    function proposeFeeRecipient(address r) external onlyOwner {
        if (r == address(0)) revert BadConfig();
        (pendingFeeRecipient, feeRecipientReadyAt) = (r, _readyAt());
        emit ChangeQueued("feeRecipient", uint256(uint160(r)), feeRecipientReadyAt);
    }

    /// @notice Approve one other fee tier of the same pair the keeper may trial and move to (timelocked).
    function proposePool(uint24 f, int24 ts) external onlyOwner {
        if (ts <= 0) revert BadConfig();
        (pendingPoolFee, pendingPoolTickSpacing, poolReadyAt) = (f, ts, _readyAt());
        emit ChangeQueued("pool", uint256(f) << 32 | uint256(uint32(uint24(ts))), poolReadyAt);
    }

    function applyPool() external onlyOwner {
        _ready(poolReadyAt);
        (approvedFee, approvedTickSpacing, poolReadyAt, trialAt) = (pendingPoolFee, pendingPoolTickSpacing, 0, 0);
        emit ConfigChanged();
    }

    function applyFeeRecipient() external onlyOwner {
        _ready(feeRecipientReadyAt);
        (feeRecipient, pendingFeeRecipient, feeRecipientReadyAt) = (pendingFeeRecipient, address(0), 0);
        emit ConfigChanged();
    }

    function setCap(uint256 cap) external onlyOwner { maxTotalSupply = cap; emit ConfigChanged(); }

    function setPaused(bool p) external onlyOwner { paused = p; emit ConfigChanged(); }

    function revokeKeeper() external onlyOwner {
        (keeper, pendingKeeper, keeperReadyAt) = (address(0), address(0), 0);
        emit ConfigChanged();
    }

    function proposeKeeper(address k) external onlyOwner {
        (pendingKeeper, keeperReadyAt) = (k, _readyAt());
        emit ChangeQueued("keeper", uint256(uint160(k)), keeperReadyAt);
    }

    function applyKeeper() external onlyOwner {
        _ready(keeperReadyAt);
        (keeper, pendingKeeper, keeperReadyAt) = (pendingKeeper, address(0), 0);
        emit ConfigChanged();
    }

    function proposePerformanceFee(uint16 bps) external onlyOwner {
        if (bps > MAX_PERF_FEE) revert BadConfig();
        (pendingPerformanceFeeBps, perfFeeReadyAt) = (bps, _readyAt());
        emit ChangeQueued("perfFee", bps, perfFeeReadyAt);
    }

    function applyPerformanceFee() external onlyOwner nonReentrant {
        _ready(perfFeeReadyAt);
        _realiseFees();
        (performanceFeeBps, perfFeeReadyAt) = (pendingPerformanceFeeBps, 0);
        emit ConfigChanged();
    }

    function proposeParams(Params calldata p) external onlyOwner {
        if (p.maxRefAge < 5 minutes || p.maxRefAge > 1 days || p.maxDeviationBps < 10 || p.maxDeviationBps > 500
            || p.maxRefStepBps < 5 || p.maxRefStepBps > 100 || p.maxRefStepBps > p.maxDeviationBps
            || p.minRefInterval < 1 minutes || p.minRefInterval >= p.maxRefAge
            || p.maxDailyDriftBps < 50 || p.maxDailyDriftBps > 2000
            || p.maxSwapImpactBps < 4 || p.maxSwapImpactBps > 200
            || p.maxSwapShareBps < 100 || p.maxSwapShareBps > 9_000
            || p.minRebalanceInterval < 5 minutes || p.minRebalanceInterval > 1 days) revert BadConfig();
        pendingParams = p;
        paramsReadyAt = _readyAt();
        emit ChangeQueued("params", 0, paramsReadyAt);
    }

    function applyParams() external onlyOwner {
        _ready(paramsReadyAt);
        Params memory p = pendingParams;
        (maxRefAge, maxDeviationBps, maxRefStepBps, minRefInterval) =
            (p.maxRefAge, p.maxDeviationBps, p.maxRefStepBps, p.minRefInterval);
        (maxDailyDriftBps, maxSwapImpactBps, maxSwapShareBps, minRebalanceInterval) =
            (p.maxDailyDriftBps, p.maxSwapImpactBps, p.maxSwapShareBps, p.minRebalanceInterval);
        paramsReadyAt = 0;
        emit ConfigChanged();
    }

    function cancelPending(bytes32 what) external onlyOwner {
        if (what == "keeper") (pendingKeeper, keeperReadyAt) = (address(0), 0);
        else if (what == "perfFee") perfFeeReadyAt = 0;
        else if (what == "params") paramsReadyAt = 0;
        else if (what == "owner") (pendingOwner, ownerReadyAt) = (address(0), 0);
        else if (what == "feeRecipient") (pendingFeeRecipient, feeRecipientReadyAt) = (address(0), 0);
        else if (what == "pool") poolReadyAt = 0;
        else revert BadConfig();
        emit ChangeCancelled(what);
    }

    function transferOwnership(address o) external onlyOwner {
        (pendingOwner, ownerReadyAt) = (o, _readyAt());
        emit ChangeQueued("owner", uint256(uint160(o)), ownerReadyAt);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        _ready(ownerReadyAt);
        emit OwnershipTransferred(owner, pendingOwner);
        (owner, pendingOwner, ownerReadyAt) = (pendingOwner, address(0), 0);
    }
}
