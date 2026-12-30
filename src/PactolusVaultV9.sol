// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {TickMath} from "./lib/TickMath.sol";
import {FullMath} from "./lib/FullMath.sol";
import {LiquidityAmounts} from "./lib/LiquidityAmounts.sol";
import {IERC20} from "./interfaces/IUniswapV3.sol";
import {
    PoolKey, ModifyLiquidityParams, SwapParams, IPoolManager, IUnlockCallback, IStateView
} from "./interfaces/IUniswapV4.sol";

/// @dev as a vault's cap: its owner is a contract that knows the present one
uint256 constant CAP_FROM_OWNER = type(uint256).max - 1;

interface ICapSource { function capFor(address vault) external view returns (uint256); }

/// @title PactolusVaultV9
/// @notice Auto-ranging liquidity vault for one Uniswap v4 pool, deployed as an EIP-1167 clone by a Pactolus factory.
///         Holders deposit the pool's two tokens in any ratio and get ERC-20 shares; fees compound.
///
///         Positions. The BASE position (salt 0) is centred on a slow price anchor. What does not fit its ratio goes
///         into a LIMIT position (salt 1), a one-sided range next to the pool price that needs no swap.
///
///         Keeper. It only chooses *when*. It posts a reference price that can step only toward the pool price, by a
///         small amount per interval; the anchor follows the reference by at most maxDailyDriftBps per day. Ranges are
///         centred on the anchor, and a rebalance swap stays within maxSwapImpactBps of anchor, reference, the check's
///         price and pool.
///
///         Second key. A vault trusts a price only when both keys agree. Its price check (`oracle`, PactolusCheckV9) holds a
///         price that a second key posts from another machine: deposits, compounding, rebalance and redeploy need the pool
///         near it, the one-sided part of a deposit is priced at the worst of it as well, and anchor and recent low / high
///         follow a reference only if the check accepts it. Without a fresh price those wait; nothing else does.
///
///         Withdrawals never depend on the keeper, the prices, the oracle, the pause or the fees.
///
///         Income mode: a holder can take the fees their shares earn as income. Fees still compound for everyone; a
///         per-share counter tracks them, and claiming burns only the claimer's own shares worth that amount.
///
///         Changes from V8 (same functions, events and errors for deposits, withdrawals and views):
///         - the one-sided part of a deposit is priced at the worst of reference, pool, the check's price, anchor and the recent low and
///           high of the reference; it is refused when those slow prices would cost the depositor more than 1%, and
///           the allowance for one-sided shares (20% of the supply) is per day instead of per deposit;
///         - the rebalance swap is bound to the reference, the check's price and the current price too, not only to the anchor;
///         - an emptied vault starts again with the first-deposit rule; near-empty ones accept normal deposits;
///         - price check by a second key and outside feeds (see IPactolusOracle), changeable only behind the timelock;
///         - no pool switch: the pool (poolId, fee, tickSpacing) and the range width are fixed in initialize().
interface IPactolusOracle {
    /// @notice Asked by the vault about a price of its pool: reverts unless the check agrees with it. Returns the price
    ///         the check itself holds for the vault (PactolusCheckV9: the second key's), or 0 if it holds none.
    function check(uint160 sqrtPriceX96) external view returns (uint160);
}

interface IPactolusMath {
    struct Quote { uint256 a0; uint256 a1; uint256 t0; uint256 t1; uint256 supply; uint160 low; uint160 high;
        uint160 wideLow; uint160 wideHigh; uint256 used; uint256 elapsed; }
    function ONE_SIDED_FEE_BPS() external view returns (uint256);
    function sharesFor(Quote calldata) external view returns (uint256 shares, uint256 used);
    function swapPlan(uint256, uint256, uint256, uint256, uint160, uint16) external pure returns (bool, uint256);
    function swapLimit(uint160, uint160, uint160, uint16, bool) external pure returns (uint160);
    function follow(uint160, uint160, uint160, uint160, uint256, uint16) external pure returns (uint160, uint160, uint160);
    function within(uint160, uint160, uint16) external pure returns (bool);
    function swapPays(int256, uint160, uint24, bool) external pure returns (bool);
}

/// @dev Storage, events, errors and internals shared by PactolusVaultV9 and PactolusVaultV9Module (same layout).
abstract contract PactolusVaultV9Base {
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
    address public hooks;     // the pool's hook (0 = hookless); allowlisted by the factory
    uint32 public timelockDelay;
    int24 public rangeWidth;  // base and limit ranges are this wide (ticks)
    int24 public edgeTicks;   // rebalance allowed once the pool is this close to a base edge
    address public creator;
    uint16 public creatorShareBps; // share of the performance fee that goes to the creator
    address public pricer;

    // ------------------------------------------------------------------ mutable config
    address public owner;
    address internal _pendingOwner;
    address public keeper;
    address public feeRecipient;
    uint16 public performanceFeeBps;
    uint256 internal _cap; // see maxTotalSupply()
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
    // queued changes: read through the module's views of the same names (without the underscore)
    Params internal _pendingParams;
    uint64 internal _paramsReadyAt;
    address internal _pendingKeeper;
    uint64 internal _keeperReadyAt;
    uint16 internal _pendingPerformanceFeeBps;
    uint64 internal _perfFeeReadyAt;
    uint64 internal _ownerReadyAt;
    address internal _pendingFeeRecipient;
    uint64 internal _feeRecipientReadyAt;

    uint16 internal constant _MAX_PERF_FEE = 2000;
    uint32 internal constant _MIN_TIMELOCK = 1 hours;
    uint32 internal constant _GRACE = 3 days;
    uint256 internal constant MIN_SHARES = 1_000_000; // locked at the first deposit; as in PactolusCommunityFactoryV9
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

    uint256 internal constant ACC = 1e36;
    int24 internal constant LIMIT_SLACK = 100;

    // slow price bounds and one-sided allowance for deposits
    uint160 public recentLowSqrtPriceX96;  // recent low / high of the reference, closing in at BOUND_SPEED x anchor speed
    uint160 public recentHighSqrtPriceX96;
    uint64 public oneSidedAt;
    uint256 public oneSidedUsed;           // used from the daily one-sided allowance, as of oneSidedAt (1e18 = all shares)

    // price check, given by the factory (PactolusCheckV9): deposits, moves and the slow prices need its yes, and the
    // one-sided part of a deposit is priced with the price it returns (0 = it holds none). Can be replaced, never removed
    address public oracle;
    address internal _pendingOracle;
    uint64 internal _oracleReadyAt;

    // on a pool whose hook keeps part of the fees: the share that arrived last time (1e18 = all), only for pendingFees()
    uint64 internal feeKept0;
    uint64 internal feeKept1;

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
        address pricer;           // PactolusMathV9
        address oracle;           // price check (IPactolusOracle); the V9 factories never leave it out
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

    /// @notice Fees earned and not yet collected. Exact, except on a pool whose hook keeps part of the fees: there it is
    ///         an estimate from the share that arrived at the last collection (0 before the first one). A tiny collection can
    ///         throw it off. For display, and for the smallest size of an exit order; deposits, withdrawals and income
    ///         collect first and count what arrived.
    function pendingFees() public view returns (uint256 f0, uint256 f1) {
        (f0, f1) = _pendingFees(lower, upper, BASE);
        (uint256 g0, uint256 g1) = _pendingFees(limitLower, limitUpper, LIMIT);
        (f0, f1) = (f0 + g0, f1 + g1);
        if (_hookTakes()) (f0, f1) = (FullMath.mulDiv(f0, feeKept0, 1e18), FullMath.mulDiv(f1, feeKept1, 1e18));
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
        // currency0 last: native HYPE hands control to the receiver, and by then nothing is left to pay
        if (amount1 > 0) _send(currency1, to, amount1);
        if (amount0 > 0) _send(currency0, to, amount0);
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
        uint256 b = balanceOf[holder];
        if (shares > b) { // more than the holder has here: what is not paid now stays due
            (income0[holder], income1[holder]) = (e0 - FullMath.mulDiv(e0, b, shares), e1 - FullMath.mulDiv(e1, b, shares));
            shares = b;
        }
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

    function _readyAt() internal view returns (uint64) { return uint64(block.timestamp + timelockDelay); }

    function _ready(uint64 at) internal view {
        if (at == 0 || block.timestamp < at || block.timestamp > at + _GRACE) revert NotReady();
    }

    function _unlock(bytes memory data) internal returns (bytes memory r) {
        _inUnlock = true;
        r = poolManager.unlock(data);
        _inUnlock = false;
    }

    /// @dev some hooks (e.g. Montra's) reject a swap that stops at the price limit before filling. Try the full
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
            poolManager.sync(c); // for the native coin as well: it clears what an earlier call in this transaction left
            if (c == address(0)) {
                poolManager.settle{value: owe}();
            } else {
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
        (uint256 n0, uint256 n1) = _collect(l, u, salt, supply);
        (int256 delta,) = _modify(l, u, salt, -int256(uint256(liqShare)));
        out0 = _pos0(delta) + FullMath.mulDiv(n0, shares, supply);
        out1 = _pos1(delta) + FullMath.mulDiv(n1, shares, supply);
    }

    /// @dev Take the fees of a position on their own, before any liquidity leaves it. A pool's hook may keep part of
    ///      them, so what counts is what arrived, not what the pool reports; every holder bears the difference alike.
    function _collect(int24 l, int24 u, bytes32 salt, uint256 supply) internal returns (uint256, uint256) {
        (int256 delta, int256 fees) = _modify(l, u, salt, 0);
        (uint256 g0, uint256 g1) = (_pos0(delta), _pos1(delta));
        if (_hookTakes()) {
            if (_pos0(fees) > 0) feeKept0 = uint64(FullMath.mulDiv(g0, 1e18, _pos0(fees)));
            if (_pos1(fees) > 0) feeKept1 = uint64(FullMath.mulDiv(g1, 1e18, _pos1(fees)));
        }
        return _accrueFees(g0, g1, supply);
    }

    /// @dev Uniswap v4 permission bit: the hook may change what a liquidity removal pays out
    function _hookTakes() internal view returns (bool) { return uint160(hooks) & 1 != 0; }

    function _removeAll(int24 l, int24 u, bytes32 salt) internal {
        uint128 liq = _liq(l, u, salt);
        if (liq == 0) return;
        _collect(l, u, salt, totalSupply);
        _modify(l, u, salt, -int256(uint256(liq)));
    }

    function _realiseFees() internal {
        if (positionLiquidity() > 0) _collect(lower, upper, BASE, totalSupply);
        if (limitLiquidity() > 0) _collect(limitLower, limitUpper, LIMIT, totalSupply);
    }

    /// @dev Add as much idle as fits into a range at the current price; returns the liquidity added. For a deposit (`shares`
    ///      new ones on `supply`) at most what its shares are a claim on in this range, so that leaving again takes no more
    ///      out of it than entering put in; what is left over waits for the next compound or redeploy.
    function _addTo(int24 l, int24 u, bytes32 salt, uint256 shares, uint256 supply) internal returns (uint128 liq) {
        if (l >= u) return 0;
        (uint160 sp,) = sqrtPrice();
        liq = _liquidityFor(
            sp, TickMath.getSqrtPriceAtTick(l), TickMath.getSqrtPriceAtTick(u), _bal(currency0), _bal(currency1)
        );
        liq -= liq / 100_000;
        if (supply > 0) {
            uint256 max = FullMath.mulDiv(_liq(l, u, salt), shares, supply);
            if (liq > max) liq = uint128(max);
        }
        if (liq <= 1000) return 0;
        _modify(l, u, salt, int256(uint256(liq - 1)));
    }

    /// @dev LiquidityAmounts.getLiquidityForAmounts, but only the smaller of the two estimates has to fit into uint128:
    ///      right at an edge of the range the other one can be of any size
    function _liquidityFor(uint160 sp, uint160 sa, uint160 sb, uint256 amount0, uint256 amount1) internal pure returns (uint128) {
        if (sp < sa) sp = sa;
        if (sp > sb) sp = sb;
        uint256 x = type(uint256).max;
        if (sp < sb) x = FullMath.mulDiv(amount0, FullMath.mulDiv(sp, sb, Q96), sb - sp);
        if (sp > sa) {
            uint256 y = FullMath.mulDiv(amount1, Q96, sp - sa);
            if (y < x) x = y;
        }
        if (x > type(uint128).max) revert BadRange();
        return uint128(x);
    }

    function _addBase() internal { _addTo(lower, upper, BASE, 0, 0); }

    /// @dev fill the base first, then top up the existing limit range with what's left (supply 0: with all of it)
    function _addAllLiquidity(uint256 shares, uint256 supply) internal {
        _addTo(lower, upper, BASE, shares, supply);
        _addTo(limitLower, limitUpper, LIMIT, shares, supply);
    }

    /// @dev Put the leftover (after the base took all it could) into a one-sided range right next to the pool
    ///      price: token0 above the price, token1 below. It holds only the surplus token, so no swap is needed.
    ///      It sells token0 no lower than just under the recent high of the reference and buys no higher than just
    ///      over the recent low (width / 16, at most LIMIT_SLACK ticks): after a fast move it starts further away.
    ///      Called with the old limit position already removed.
    function _placeLimit() internal {
        uint256 b0 = _bal(currency0);
        uint256 b1 = _bal(currency1);
        (uint160 sp, int24 tick) = sqrtPrice();
        // value both leftovers in token1 at the pool price, only to pick the side (no amounts depend on it)
        uint256 v0 = FullMath.mulDiv(FullMath.mulDiv(b0, sp, Q96), sp, Q96);
        int24 l;
        int24 u;
        int24 slack = rangeWidth / 16;
        if (slack > LIMIT_SLACK) slack = LIMIT_SLACK;
        if (v0 > b1) {                                                               // token0 only: above
            int24 t = TickMath.getTickAtSqrtPrice(recentHighSqrtPriceX96) - slack;
            l = _floorTick(t > tick ? t : tick) + tickSpacing;
            u = l + rangeWidth;
        } else {                                                                     // token1 only: below
            int24 t = TickMath.getTickAtSqrtPrice(recentLowSqrtPriceX96) + slack;
            u = _floorTick(t < tick ? t : tick);
            l = u - rangeWidth;
        }
        if (l < TickMath.MIN_TICK || u > TickMath.MAX_TICK) { (limitLower, limitUpper) = (0, 0); return; }
        (limitLower, limitUpper) = (l, u);
        uint128 liq = _addTo(l, u, LIMIT, 0, 0);
        emit LimitPlaced(l, u, liq);
    }

    function _floorTick(int24 t) internal view returns (int24 c) {
        c = t / tickSpacing * tickSpacing;
        if (t < 0 && c != t) c -= tickSpacing;
    }

    /// @dev the slow prices follow only a reference that the check accepts; the time until then is not made up for
    function _followReference(uint160 ref) internal {
        uint256 elapsed = block.timestamp - anchorAt;
        anchorAt = uint64(block.timestamp);
        address o = oracle;
        if (o != address(0)) {
            bool ok; // a check that fails in any way (no answer, too long, out of gas) is a no
            bytes32 what = bytes32(IPactolusOracle.check.selector);
            assembly ("memory-safe") {
                mstore(0, what)
                mstore(4, ref)
                ok := staticcall(1500000, o, 0, 36, 0, 32)
                ok := and(ok, eq(returndatasize(), 32))
            }
            if (!ok) return;
        }
        (anchorSqrtPriceX96, recentLowSqrtPriceX96, recentHighSqrtPriceX96) = IPactolusMath(pricer).follow(
            anchorSqrtPriceX96, recentLowSqrtPriceX96, recentHighSqrtPriceX96, ref, elapsed, maxDailyDriftBps
        );
    }

    function _swapPlan(uint160 sp) internal view returns (bool, uint256) {
        (uint256 x0, uint256 x1) = _amounts(lower, upper, sp, 1e24);
        return IPactolusMath(pricer).swapPlan(x0, x1, _bal(currency0), _bal(currency1), sp, maxSwapShareBps);
    }

    /// @dev `checked`: the price the check itself holds (0 = none); it binds the swap like the anchor
    function _swapLimit(uint160 sp, bool zeroForOne, uint160 checked) internal view returns (uint160) {
        uint160 a = anchorSqrtPriceX96;
        if (zeroForOne ? checked > a : checked != 0 && checked < a) a = checked;
        return IPactolusMath(pricer).swapLimit(a, refSqrtPriceX96, sp, maxSwapImpactBps, zeroForOne);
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

    function _checkReference() internal view returns (uint160 sqrtP) {
        uint160 ref = refSqrtPriceX96;
        if (ref == 0 || block.timestamp > refUpdatedAt + maxRefAge) revert StaleReference();
        (sqrtP,) = sqrtPrice();
        if (!_within(ref, sqrtP, maxDeviationBps)) revert PriceDeviation();
    }

    /// @dev reference and pool agree, and so does the vault's price check. Never used by withdrawals.
    /// @return the price the check itself holds (0 = none)
    function _checkPrices() internal view returns (uint160) {
        if (paused) revert IsPaused();
        uint160 sqrtP = _checkReference();
        return oracle == address(0) ? 0 : IPactolusOracle(oracle).check(sqrtP);
    }

    /// @dev what rebalance and redeploy have in common; returns the price the check itself holds (0 = none)
    function _checkMove() internal view returns (uint160) {
        if (block.timestamp < lastRebalance + minRebalanceInterval) revert TooSoon();
        return _checkPrices();
    }

    function _within(uint160 a, uint160 b, uint16 bps) internal view returns (bool) {
        return IPactolusMath(pricer).within(a, b, bps);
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

/// @notice The vault. Rarely used and admin functions (income mode, owner settings) live in
///         PactolusVaultV9Module and run here via delegatecall (fallback), on this vault's own storage.
contract PactolusVaultV9 is PactolusVaultV9Base, IUnlockCallback {
    address public immutable module;

    constructor(address _module) {
        if (_module.code.length == 0) revert BadConfig();
        module = _module;
    }

    fallback() external payable {
        address m = module;
        assembly ("memory-safe") {
            let p := mload(0x40)
            calldatacopy(p, 0, calldatasize())
            let ok := delegatecall(gas(), m, p, calldatasize(), 0, 0)
            returndatacopy(p, 0, returndatasize())
            switch ok
            case 0 { revert(p, returndatasize()) }
            default { return(p, returndatasize()) }
        }
    }

    function initialize(Init calldata p) external {
        if (initialized) revert BadConfig();
        initialized = true;
        int24 w = p.upper - p.lower;
        if (p.perfFeeBps > _MAX_PERF_FEE || p.creatorShareBps > 10_000 || p.key.currency0 >= p.key.currency1
            || p.cap == CAP_FROM_OWNER || p.owner == address(0) || p.feeRecipient == address(0)
            || p.timelockDelay < _MIN_TIMELOCK || p.timelockDelay > 30 days
            || w < 4 * p.key.tickSpacing || w > 20_000 || w % (2 * p.key.tickSpacing) != 0) revert BadConfig();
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
        _cap = p.cap;
        (name, symbol) = (p.name, p.symbol);
        (maxRefAge, maxDeviationBps, maxRefStepBps, minRefInterval) = (15 minutes, 150, 50, 1 minutes);
        (maxDailyDriftBps, maxSwapImpactBps, maxSwapShareBps, minRebalanceInterval) = (500, 50, 6000, 10 minutes);
        (refSqrtPriceX96, anchorSqrtPriceX96) = (p.seedSqrtPriceX96, p.seedSqrtPriceX96);
        (refUpdatedAt, anchorAt) = (uint64(block.timestamp), uint64(block.timestamp));
        if (p.pricer.code.length == 0) revert BadConfig();
        pricer = p.pricer;
        (recentLowSqrtPriceX96, recentHighSqrtPriceX96, oneSidedAt) = (p.seedSqrtPriceX96, p.seedSqrtPriceX96, uint64(block.timestamp));
        oracle = p.oracle;
    }

    receive() external payable {}

    /// @notice The most shares there may be after a deposit. It limits deposits, not holdings: tokens sent to the vault pass it.
    ///         Community vaults ask their factory for it at each deposit; without an answer only deposits wait.
    function maxTotalSupply() public view returns (uint256) {
        return _cap == CAP_FROM_OWNER ? ICapSource(owner).capFor(address(this)) : _cap;
    }

    function deposit(uint256 amount0Max, uint256 amount1Max, uint256 minShares, address to)
        external
        payable
        nonReentrant
        returns (uint256 shares, uint256 amount0, uint256 amount1)
    {
        uint160 checked = _checkPrices();
        if (currency0 == address(0) ? msg.value < amount0Max : msg.value != 0) revert BadValue();
        _realiseFees();
        (uint160 sqrtP0,) = sqrtPrice();

        uint256 supply = totalSupply;
        if (supply <= MIN_SHARES) {
            // new vault, or everyone left (only the locked starter shares remain): amounts in the base range's ratio
            uint160 sa = TickMath.getSqrtPriceAtTick(lower);
            uint160 sb = TickMath.getSqrtPriceAtTick(upper);
            uint128 liq = _liquidityFor(sqrtP0, sa, sb, amount0Max, amount1Max);
            (amount0, amount1) = LiquidityAmounts.getAmountsForLiquidity(sqrtP0, sa, sb, liq);
            if (amount0 > 0) amount0 += 1;
            if (amount1 > 0) amount1 += 1;
            if (amount0 > amount0Max) amount0 = amount0Max;
            if (amount1 > amount1Max) amount1 = amount1Max;
            shares = amount0 > amount1 ? amount0 : amount1;
            if (shares <= MIN_SHARES) revert ZeroShares();
            if (supply == 0) {
                _mint(address(0xdead), MIN_SHARES);
                shares -= MIN_SHARES;
            }
        } else {
            (amount0, amount1) = (amount0Max, amount1Max);
            shares = _price(amount0, amount1, supply, sqrtP0, checked);
        }
        if (shares == 0) revert ZeroShares();
        if (shares < minShares) revert Slippage();

        if (currency0 != address(0) && amount0 > 0) _pull(currency0, amount0);
        if (amount1 > 0) _pull(currency1, amount1);
        _mint(to, shares);

        if (currency0 == address(0) && msg.value > amount0) _send(address(0), msg.sender, msg.value - amount0);
        (uint160 sqrtP1,) = sqrtPrice();
        if (sqrtP1 != sqrtP0) revert PriceMoved();

        _addAllLiquidity(shares, supply > MIN_SHARES ? supply : 0);
        if (totalSupply > maxTotalSupply()) revert CapExceeded(); // last: only now holdings and supply both count this deposit
        emit Deposit(msg.sender, to, shares, amount0, amount1);
    }

    /// @dev shares for any mix of the two tokens: the part in the vault's ratio pro-rata, the rest at the worst of
    ///      reference, pool, the check's price, anchor and recent low / high (see PactolusMathV9)
    function _price(uint256 amount0, uint256 amount1, uint256 supply, uint160 sp, uint160 checked) internal returns (uint256 shares) {
        IPactolusMath.Quote memory q;
        (q.a0, q.a1, q.supply, q.used, q.elapsed) = (amount0, amount1, supply, oneSidedUsed, block.timestamp - oneSidedAt);
        (q.t0, q.t1) = _principal();
        q.t0 += _bal(currency0) - msg.value;
        q.t1 += _bal(currency1);
        if (q.t0 == 0 && q.t1 == 0) revert ZeroShares();
        uint160 ref = refSqrtPriceX96;
        (q.low, q.high) = sp < ref ? (sp, ref) : (ref, sp);
        uint160 a = anchorSqrtPriceX96;
        (q.wideLow, q.wideHigh) = (recentLowSqrtPriceX96, recentHighSqrtPriceX96);
        if (a < q.wideLow) q.wideLow = a;
        if (a > q.wideHigh) q.wideHigh = a;
        // with the slow prices, not with the market ones: what it costs the depositor counts toward the refusal
        if (checked != 0 && checked < q.wideLow) q.wideLow = checked;
        if (checked > q.wideHigh) q.wideHigh = checked;
        (shares, oneSidedUsed) = IPactolusMath(pricer).sharesFor(q);
        oneSidedAt = uint64(block.timestamp);
    }

    function withdraw(uint256 shares, uint256 amount0Min, uint256 amount1Min, address to)
        external
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        // these shares take their fees along: the income credit goes down with them
        _settle(msg.sender);
        uint256 b = balanceOf[msg.sender];
        if (shares < b) {
            income0[msg.sender] -= FullMath.mulDiv(income0[msg.sender], shares, b);
            income1[msg.sender] -= FullMath.mulDiv(income1[msg.sender], shares, b);
        } else {
            (income0[msg.sender], income1[msg.sender]) = (0, 0);
        }
        (amount0, amount1) = _withdraw(msg.sender, shares, to);
        if (amount0 < amount0Min || amount1 < amount1Min) revert Slippage();
    }

    function compound() external nonReentrant {
        _checkPrices();
        _realiseFees();
        _addAllLiquidity(0, 0);
    }

    function claimFees() external nonReentrant returns (uint256 a0, uint256 a1) {
        (a0, a1) = (owed0, owed1);
        (owed0, owed1) = (0, 0);
        if (a1 > 0) _send(currency1, feeRecipient, a1);
        if (a0 > 0) _send(currency0, feeRecipient, a0);
        emit FeesClaimed(feeRecipient, a0, a1);
    }

    /// @notice Move the reference toward the pool price by at most maxRefStepBps. A price past the pool's counts as the pool's,
    ///         one behind the old reference as the old one; what was stored is in the event.
    function postReferencePrice(uint160 sqrtPriceX96) external onlyKeeper {
        if (sqrtPriceX96 < TickMath.MIN_SQRT_PRICE || sqrtPriceX96 > TickMath.MAX_SQRT_PRICE) revert BadConfig();
        (uint160 pool,) = sqrtPrice();
        uint160 ref = refSqrtPriceX96;
        if (block.timestamp < refUpdatedAt + minRefInterval) revert TooSoon();
        // between the old reference and the pool price: the pool may have moved since the keeper looked
        (uint160 lo, uint160 hi) = pool < ref ? (pool, ref) : (ref, pool);
        if (sqrtPriceX96 < lo) sqrtPriceX96 = lo;
        if (sqrtPriceX96 > hi) sqrtPriceX96 = hi;
        if (!_within(ref, sqrtPriceX96, maxRefStepBps)) revert ReferenceStep();
        _followReference(sqrtPriceX96);
        refSqrtPriceX96 = sqrtPriceX96;
        refUpdatedAt = uint64(block.timestamp);
        emit ReferencePrice(sqrtPriceX96, anchorSqrtPriceX96);
    }

    /// @notice Re-centre the base on the anchor (only near/outside an edge), guarded swap toward the base ratio,
    ///         then put whatever is left into the limit position next to the price. maxSwapImpactBps should stay below the
    ///         band of the price check: then the swap ends at a price the check still accepts.
    function rebalance() external onlyKeeper nonReentrant {
        uint160 checked = _checkMove();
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
            // no worse than anchor, reference, the check's price and the current one ± maxSwapImpactBps; otherwise the
            // limit position takes it
            uint160 limit = _swapLimit(sp, zeroForOne, checked);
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
        _checkMove();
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
            // The limit binds the pool's price only. A hook that may change a swap's amounts takes its fee outside of it: then
            // what came in has to be worth what went out at the limit, less the pool's own fee. Otherwise no swap.
            if (uint160(hooks) & 12 != 0) {
                (,,, uint24 lpFee) = stateView.getSlot0(poolId);
                if (!IPactolusMath(pricer).swapPays(delta, limit, lpFee, zeroForOne)) revert Slippage();
            }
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

/// @notice Code for income mode and owner settings. Runs only inside a PactolusVaultV9 via
///         delegatecall; called directly it has no state (never initialised, no keeper, no owner) and does nothing.
contract PactolusVaultV9Module is PactolusVaultV9Base {
    // ------------------------------------------------------------------ views kept here to leave the vault room for its own code
    uint16 public constant MAX_PERF_FEE = _MAX_PERF_FEE;
    uint16 public constant MAX_IMBALANCE_BPS = 2000;  // one-sided shares per day, at most 20% of the supply (same)
    uint32 public constant MIN_TIMELOCK = _MIN_TIMELOCK;
    uint32 public constant GRACE = _GRACE;            // a queued change can be applied this long after its delay

    /// @notice Fee on the one-sided part of a deposit: that of the vault's maths contract.
    function IMBALANCE_FEE_BPS() external view returns (uint16) { return uint16(IPactolusMath(pricer).ONE_SIDED_FEE_BPS()); }

    /// @notice Queued changes and the time from which each can be applied (0: nothing is queued).
    function pendingParams() external view returns (uint32, uint16, uint16, uint32, uint16, uint16, uint16, uint32) {
        Params memory p = _pendingParams;
        return (p.maxRefAge, p.maxDeviationBps, p.maxRefStepBps, p.minRefInterval,
            p.maxDailyDriftBps, p.maxSwapImpactBps, p.maxSwapShareBps, p.minRebalanceInterval);
    }
    function paramsReadyAt() external view returns (uint64) { return _paramsReadyAt; }
    function pendingKeeper() external view returns (address) { return _pendingKeeper; }
    function keeperReadyAt() external view returns (uint64) { return _keeperReadyAt; }
    function pendingPerformanceFeeBps() external view returns (uint16) { return _pendingPerformanceFeeBps; }
    function perfFeeReadyAt() external view returns (uint64) { return _perfFeeReadyAt; }
    function pendingOwner() external view returns (address) { return _pendingOwner; }
    function ownerReadyAt() external view returns (uint64) { return _ownerReadyAt; }
    function pendingFeeRecipient() external view returns (address) { return _pendingFeeRecipient; }
    function feeRecipientReadyAt() external view returns (uint64) { return _feeRecipientReadyAt; }
    function pendingOracle() external view returns (address) { return _pendingOracle; }
    function oracleReadyAt() external view returns (uint64) { return _oracleReadyAt; }

    // ------------------------------------------------------------------ income, creator fees, owner settings
    /// @notice True while a deposit, withdrawal, payout or move of this vault is under way: what it holds and its supply do
    ///         not have to fit each other then. Contracts that read both ask this first.
    function locked() external view returns (bool) { return _lock != 1; }

    /// @notice Take your fees as income (true) or let them compound (false). The vault's fees are collected first, so
    ///         each counts for the mode it was earned in. Income earned so far stays claimable.
    function setIncomeMode(bool on) external nonReentrant {
        _realiseFees();
        _settle(msg.sender);
        incomeMode[msg.sender] = on;
        emit IncomeMode(msg.sender, on);
    }

    /// @notice Fees earned by `holder` in income mode and not yet paid (token amounts, before conversion). A withdrawal
    ///         takes the fees of its shares along, so this goes down with the holder's balance. Fees count when the vault
    ///         collects them, for whoever holds the shares then; a transfer does not collect, and leaves this with the
    ///         sender. Shares parked elsewhere are not in the balance: claim before parking some and withdrawing the rest.
    function incomeOf(address holder) public view returns (uint256 e0, uint256 e1) {
        (e0, e1) = (income0[holder], income1[holder]);
        if (incomeMode[holder]) {
            uint256 b = balanceOf[holder];
            e0 += FullMath.mulDiv(b, accFee0 - incomeSnap0[holder], ACC);
            e1 += FullMath.mulDiv(b, accFee1 - incomeSnap1[holder], ACC);
        }
    }

    /// @notice Pay out your earned fees, as far as the shares you hold here cover them; the rest stays due: burns your own shares worth them (at the reference price) and sends the
    ///         pro-rata tokens to `to`. Never touches anyone else's shares.
    function claimIncome(address to, uint256 amount0Min, uint256 amount1Min)
        external nonReentrant returns (uint256 amount0, uint256 amount1)
    {
        (amount0, amount1) = _payIncome(msg.sender, to);
        if (amount0 < amount0Min || amount1 < amount1Min) revert Slippage();
    }

    /// @notice The keeper pays income out on the holder's behalf, always to the holder, and only while the price check
    ///         agrees with the pool. The holder's own claim does not ask it.
    function payIncome(address holder) external onlyKeeper nonReentrant returns (uint256, uint256) {
        if (!incomeMode[holder]) revert NotNeeded();
        (uint160 sqrtP,) = sqrtPrice();
        if (oracle != address(0)) IPactolusOracle(oracle).check(sqrtP);
        return _payIncome(holder, holder);
    }

    /// @notice The creator pulls their own share, so a creator that can't receive never blocks anyone else.
    function claimCreatorFees() external nonReentrant returns (uint256 a0, uint256 a1) {
        (a0, a1) = (creatorOwed0, creatorOwed1);
        (creatorOwed0, creatorOwed1) = (0, 0);
        if (a1 > 0) _send(currency1, creator, a1);
        if (a0 > 0) _send(currency0, creator, a0);
        emit FeesClaimed(creator, a0, a1);
    }

    /// @notice One currency of claimCreatorFees() on its own, for a creator that cannot receive the other one.
    function claimCreatorFeesIn(address currency) external nonReentrant returns (uint256 a) {
        if (currency == currency0) {
            (a, creatorOwed0) = (creatorOwed0, 0);
            emit FeesClaimed(creator, a, 0);
        } else if (currency == currency1) {
            (a, creatorOwed1) = (creatorOwed1, 0);
            emit FeesClaimed(creator, 0, a);
        } else {
            revert BadConfig();
        }
        if (a > 0) _send(currency, creator, a);
    }

    /// @notice Where the protocol's performance fee goes (e.g. the PCTLS staking fee router): timelocked, so
    ///         holders and stakers see any change coming.
    function proposeFeeRecipient(address r) external onlyOwner {
        if (r == address(0)) revert BadConfig();
        (_pendingFeeRecipient, _feeRecipientReadyAt) = (r, _readyAt());
        emit ChangeQueued("feeRecipient", uint256(uint160(r)), _feeRecipientReadyAt);
    }

    function applyFeeRecipient() external onlyOwner {
        _ready(_feeRecipientReadyAt);
        (feeRecipient, _pendingFeeRecipient, _feeRecipientReadyAt) = (_pendingFeeRecipient, address(0), 0);
        emit ConfigChanged();
    }

    /// @notice Another price check: timelocked, like every price setting. It can be replaced, never removed.
    function proposeOracle(address o) external onlyOwner {
        if (o.code.length == 0) revert BadConfig();
        (_pendingOracle, _oracleReadyAt) = (o, _readyAt());
        emit ChangeQueued("oracle", uint256(uint160(o)), _oracleReadyAt);
    }

    function applyOracle() external onlyOwner {
        _ready(_oracleReadyAt);
        (oracle, _pendingOracle, _oracleReadyAt) = (_pendingOracle, address(0), 0);
        emit ConfigChanged();
    }

    /// @notice The most shares there may be after a deposit. CAP_FROM_OWNER only from an owner that answers capFor().
    function setCap(uint256 cap) external onlyOwner {
        if (cap == CAP_FROM_OWNER) ICapSource(owner).capFor(address(this));
        _cap = cap;
        emit ConfigChanged();
    }

    function setPaused(bool p) external onlyOwner { paused = p; emit ConfigChanged(); }

    function revokeKeeper() external onlyOwner {
        (keeper, _pendingKeeper, _keeperReadyAt) = (address(0), address(0), 0);
        emit ConfigChanged();
    }

    function proposeKeeper(address k) external onlyOwner {
        (_pendingKeeper, _keeperReadyAt) = (k, _readyAt());
        emit ChangeQueued("keeper", uint256(uint160(k)), _keeperReadyAt);
    }

    function applyKeeper() external onlyOwner {
        _ready(_keeperReadyAt);
        (keeper, _pendingKeeper, _keeperReadyAt) = (_pendingKeeper, address(0), 0);
        emit ConfigChanged();
    }

    function proposePerformanceFee(uint16 bps) external onlyOwner {
        if (bps > _MAX_PERF_FEE) revert BadConfig();
        (_pendingPerformanceFeeBps, _perfFeeReadyAt) = (bps, _readyAt());
        emit ChangeQueued("perfFee", bps, _perfFeeReadyAt);
    }

    function applyPerformanceFee() external onlyOwner nonReentrant {
        _ready(_perfFeeReadyAt);
        _realiseFees();
        (performanceFeeBps, _perfFeeReadyAt) = (_pendingPerformanceFeeBps, 0);
        emit ConfigChanged();
    }

    function proposeParams(Params calldata p) external onlyOwner {
        if (p.maxRefAge < 5 minutes || p.maxRefAge > 1 days || p.maxDeviationBps < 10 || p.maxDeviationBps > 500
            || p.maxRefStepBps < 5 || p.maxRefStepBps > 100 || p.maxRefStepBps > p.maxDeviationBps
            || p.minRefInterval < 1 minutes || p.minRefInterval >= p.maxRefAge
            || p.maxDailyDriftBps < 50 || p.maxDailyDriftBps > 2000
            || p.maxSwapImpactBps < 4 || p.maxSwapImpactBps > 200
            || p.maxSwapShareBps < 100 || p.maxSwapShareBps > 9_000
            || p.minRebalanceInterval < 5 minutes || p.minRebalanceInterval > 1 days
            || rangeWidth * 35 / 100 <= int24(uint24(p.maxSwapImpactBps)) + 100 + tickSpacing) revert BadConfig(); // 100: the price check's band
        _pendingParams = p;
        _paramsReadyAt = _readyAt();
        emit ChangeQueued("params", 0, _paramsReadyAt);
    }

    function applyParams() external onlyOwner {
        _ready(_paramsReadyAt);
        Params memory p = _pendingParams;
        (maxRefAge, maxDeviationBps, maxRefStepBps, minRefInterval) =
            (p.maxRefAge, p.maxDeviationBps, p.maxRefStepBps, p.minRefInterval);
        (maxDailyDriftBps, maxSwapImpactBps, maxSwapShareBps, minRebalanceInterval) =
            (p.maxDailyDriftBps, p.maxSwapImpactBps, p.maxSwapShareBps, p.minRebalanceInterval);
        _paramsReadyAt = 0;
        emit ConfigChanged();
    }

    function cancelPending(bytes32 what) external onlyOwner {
        if (what == "keeper") (_pendingKeeper, _keeperReadyAt) = (address(0), 0);
        else if (what == "perfFee") _perfFeeReadyAt = 0;
        else if (what == "params") _paramsReadyAt = 0;
        else if (what == "owner") (_pendingOwner, _ownerReadyAt) = (address(0), 0);
        else if (what == "feeRecipient") (_pendingFeeRecipient, _feeRecipientReadyAt) = (address(0), 0);
        else if (what == "oracle") (_pendingOracle, _oracleReadyAt) = (address(0), 0);
        else revert BadConfig();
        emit ChangeCancelled(what);
    }

    function transferOwnership(address o) external onlyOwner {
        (_pendingOwner, _ownerReadyAt) = (o, _readyAt());
        emit ChangeQueued("owner", uint256(uint160(o)), _ownerReadyAt);
    }

    /// @dev a cap that asks the owner does not pass on to the next one: deposits wait until that one sets a cap
    function acceptOwnership() external {
        if (msg.sender != _pendingOwner) revert NotOwner();
        _ready(_ownerReadyAt);
        if (_cap == CAP_FROM_OWNER) { _cap = 0; emit ConfigChanged(); }
        emit OwnershipTransferred(owner, _pendingOwner);
        (owner, _pendingOwner, _ownerReadyAt) = (_pendingOwner, address(0), 0);
    }
}
