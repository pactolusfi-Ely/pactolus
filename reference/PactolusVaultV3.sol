// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {TickMath} from "../src/lib/TickMath.sol";
import {FullMath} from "../src/lib/FullMath.sol";
import {LiquidityAmounts} from "../src/lib/LiquidityAmounts.sol";
import {IERC20} from "../src/interfaces/IUniswapV3.sol";
import {
    PoolKey, ModifyLiquidityParams, SwapParams, IPoolManager, IUnlockCallback, IStateView
} from "../src/interfaces/IUniswapV4.sol";

/// @title PactolusVaultV3
/// @notice Auto-ranging liquidity vault for one Uniswap v4 pool on Elysium. Depositors get ERC20 shares;
///         the position is re-centred as price drifts, and fees compound into it.
///
///         v3 removes the keeper's discretion (reviews of v1/v2 showed any keeper that chooses ranges and swaps
///         can be turned against the vault by manipulating the pool):
///         - the keeper only (a) steps a reference price toward the live pool price and (b) triggers
///           `rebalance()`, which takes NO arguments;
///         - an ANCHOR price follows the reference at most `maxDailyDriftBps` per day (continuous leak). It is
///           the only price the vault trades and places ranges against: the new range is centred on the
///           anchor with a fixed width, and the rebalance swap may never trade worse than anchor ± maxSwapImpactBps
///           (otherwise it is skipped). Manipulating the pool or the reference therefore moves what the vault
///           does by at most the anchor's daily drift;
///         - rebalance only runs when the pool is near an edge of (or outside) the current range, at most once
///           per `minRebalanceInterval`, and the new range must contain the current price;
///         - performance fees accrue (`owed0/owed1`) and are claimed separately, so withdrawals never call
///           the fee recipient; deposits mint before refunding HYPE and re-check the pool price;
///         - parameter, keeper, fee-increase and ownership changes are timelocked and expire if not applied.
///         Withdrawals never depend on the keeper, the reference, the anchor, pausing or the fee recipient.
contract PactolusVaultV3 is IUnlockCallback {
    // ------------------------------------------------------------------ ERC20 shares
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    // ------------------------------------------------------------------ immutable config
    IPoolManager public immutable poolManager;
    IStateView public immutable stateView;
    bytes32 public immutable poolId;
    address public immutable currency0; // address(0) = native HYPE
    address public immutable currency1;
    uint24 public immutable fee;
    int24 public immutable tickSpacing;
    address public immutable hooks;
    uint32 public immutable timelockDelay;
    int24 public immutable rangeWidth;  // every range is exactly this wide (ticks)
    int24 public immutable edgeTicks;   // rebalance allowed once the pool is this close to an edge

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

    uint32 public maxRefAge = 15 minutes;
    uint16 public maxDeviationBps = 150;   // pool vs reference for deposits / compound / rebalance
    uint16 public maxRefStepBps = 50;      // per reference post
    uint32 public minRefInterval = 2 minutes;
    uint16 public maxDailyDriftBps = 500;  // anchor follows the reference at most this much per day
    uint16 public maxSwapImpactBps = 50;   // rebalance swap never trades worse than anchor ± this
    uint16 public maxSwapShareBps = 6000;  // rebalance swap at most this share of the input token
    uint32 public minRebalanceInterval = 10 minutes;

    int24 public lower;
    int24 public upper;
    uint256 public owed0;
    uint256 public owed1;

    // timelocked changes (each must be applied within GRACE after it becomes ready)
    struct Params { uint32 maxRefAge; uint16 maxDeviationBps; uint16 maxRefStepBps; uint32 minRefInterval;
        uint16 maxDailyDriftBps; uint16 maxSwapImpactBps; uint16 maxSwapShareBps; uint32 minRebalanceInterval; }
    Params public pendingParams;
    uint64 public paramsReadyAt;
    address public pendingKeeper;
    uint64 public keeperReadyAt;
    uint16 public pendingPerformanceFeeBps;
    uint64 public perfFeeReadyAt;
    uint64 public ownerReadyAt;

    uint16 public constant MAX_PERF_FEE = 2000;
    uint32 public constant MIN_TIMELOCK = 1 hours;
    uint32 public constant GRACE = 3 days;
    uint256 private constant MIN_SHARES = 1000;
    uint256 private constant Q96 = 2 ** 96;

    uint256 private _lock = 1;
    bool private _inUnlock;

    // ------------------------------------------------------------------ events / errors
    event Deposit(address indexed sender, address indexed to, uint256 shares, uint256 amount0, uint256 amount1);
    event Withdraw(address indexed sender, address indexed to, uint256 shares, uint256 amount0, uint256 amount1);
    event Rebalance(int24 tick, int24 lower, int24 upper, uint256 total0, uint256 total1);
    event FeesEarned(uint256 fees0, uint256 fees1, uint256 perf0, uint256 perf1);
    event FeesClaimed(address indexed to, uint256 amount0, uint256 amount1);
    event ReferencePrice(uint160 sqrtPriceX96, uint160 anchorSqrtPriceX96);
    event ConfigChanged();
    event ChangeQueued(bytes32 indexed what, uint256 value, uint64 readyAt);
    event ChangeCancelled(bytes32 indexed what);
    event OwnershipTransferred(address indexed from, address indexed to);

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

    /// @dev the owner is deliberately not a keeper (keeper changes are timelocked)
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
        uint16 perfFeeBps;
        uint256 cap;
        string name;
        string symbol;
        uint32 timelockDelay;
        uint160 seedSqrtPriceX96; // owner-supplied starting reference + anchor (checked against the pool)
    }

    constructor(Init memory p) {
        int24 w = p.upper - p.lower;
        if (p.perfFeeBps > MAX_PERF_FEE || p.key.currency0 >= p.key.currency1 || p.owner == address(0)
            || p.feeRecipient == address(0) || p.timelockDelay < MIN_TIMELOCK || p.timelockDelay > 30 days
            || w < 4 * p.key.tickSpacing || w > 20_000 || (w / 2) % p.key.tickSpacing != 0) revert BadConfig();
        poolManager = p.poolManager;
        stateView = p.stateView;
        poolId = keccak256(abi.encode(p.key));
        (currency0, currency1, fee, tickSpacing, hooks) =
            (p.key.currency0, p.key.currency1, p.key.fee, p.key.tickSpacing, p.key.hooks);
        timelockDelay = p.timelockDelay;
        rangeWidth = w;
        edgeTicks = w * 15 / 100;
        _checkRange(p.lower, p.upper);
        (lower, upper) = (p.lower, p.upper);
        (owner, keeper, feeRecipient) = (p.owner, p.keeper, p.feeRecipient);
        performanceFeeBps = p.perfFeeBps;
        maxTotalSupply = p.cap;
        (name, symbol) = (p.name, p.symbol);
        // the reference and the anchor start at the owner's price, never at a keeper's: the anchor can then only
        // ever move by the daily drift budget (audit v3 H-1: a keeper could plant it while the vault was empty)
        // (the factory checks the seed against the pool price)
        (refSqrtPriceX96, anchorSqrtPriceX96) = (p.seedSqrtPriceX96, p.seedSqrtPriceX96);
        (refUpdatedAt, anchorAt) = (uint64(block.timestamp), uint64(block.timestamp));
    }

    receive() external payable {}

    // ------------------------------------------------------------------ views
    function _poolKey() internal view returns (PoolKey memory) {
        return PoolKey(currency0, currency1, fee, tickSpacing, hooks);
    }

    function sqrtPrice() public view returns (uint160 sqrtP, int24 tick) {
        (sqrtP, tick,,) = stateView.getSlot0(poolId);
    }

    function positionLiquidity() public view returns (uint128 liq) {
        (liq,,) = stateView.getPositionInfo(poolId, address(this), lower, upper, bytes32(0));
    }

    function pendingFees() public view returns (uint256 f0, uint256 f1) {
        (uint128 liq, uint256 last0, uint256 last1) =
            stateView.getPositionInfo(poolId, address(this), lower, upper, bytes32(0));
        if (liq == 0) return (0, 0);
        (uint256 g0, uint256 g1) = stateView.getFeeGrowthInside(poolId, lower, upper);
        unchecked {
            f0 = FullMath.mulDiv(g0 - last0, liq, 1 << 128);
            f1 = FullMath.mulDiv(g1 - last1, liq, 1 << 128);
        }
    }

    /// @notice Everything depositors own: idle (excluding owed fees) + principal + pending fees net of the cut.
    function getTotalAmounts() public view returns (uint256 total0, uint256 total1) {
        (uint256 p0, uint256 p1) = _principal();
        (uint256 f0, uint256 f1) = pendingFees();
        total0 = _bal(currency0) + p0 + f0 - f0 * performanceFeeBps / 10_000;
        total1 = _bal(currency1) + p1 + f1 - f1 * performanceFeeBps / 10_000;
    }

    /// @notice The range the next rebalance would use: centred on the anchor, fixed width, on tick spacing.
    function _targetRange() internal view returns (int24 l, int24 u) {
        int24 t = TickMath.getTickAtSqrtPrice(anchorSqrtPriceX96);
        int24 c = t / tickSpacing * tickSpacing;
        if (t < 0 && c != t) c -= tickSpacing;           // floor toward -inf
        l = c - rangeWidth / 2;
        u = l + rangeWidth;
    }

    // ------------------------------------------------------------------ user actions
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
            uint256 total0 = _bal(currency0) - msg.value;
            uint256 total1 = _bal(currency1);
            (uint256 p0, uint256 p1) = _principal();
            total0 += p0;
            total1 += p1;
            if (total0 == 0 && total1 == 0) revert ZeroShares();
            if (total0 == 0) {
                shares = FullMath.mulDiv(amount1Max, supply, total1);
            } else if (total1 == 0) {
                shares = FullMath.mulDiv(amount0Max, supply, total0);
            } else {
                uint256 s0 = FullMath.mulDiv(amount0Max, supply, total0);
                uint256 s1 = FullMath.mulDiv(amount1Max, supply, total1);
                shares = s0 < s1 ? s0 : s1;
            }
            amount0 = FullMath.mulDivRoundingUp(shares, total0, supply);
            amount1 = FullMath.mulDivRoundingUp(shares, total1, supply);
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
        if (shares == 0) revert ZeroShares();
        uint256 supply = totalSupply;
        _burn(msg.sender, shares);

        amount0 = FullMath.mulDiv(_bal(currency0), shares, supply);
        amount1 = FullMath.mulDiv(_bal(currency1), shares, supply);

        uint128 liq = positionLiquidity();
        uint128 liqShare = uint128(FullMath.mulDiv(liq, shares, supply));
        if (liqShare > 0) {
            (int256 delta, int256 fees) = _modify(-int256(uint256(liqShare)));
            (uint256 n0, uint256 n1) = _accrueFees(_pos0(fees), _pos1(fees));
            amount0 += _pos0(delta) - _pos0(fees) + FullMath.mulDiv(n0, shares, supply);
            amount1 += _pos1(delta) - _pos1(fees) + FullMath.mulDiv(n1, shares, supply);
        }
        if (amount0 < amount0Min || amount1 < amount1Min) revert Slippage();
        if (amount0 > 0) _send(currency0, to, amount0);
        if (amount1 > 0) _send(currency1, to, amount1);
        emit Withdraw(msg.sender, to, shares, amount0, amount1);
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

    // ------------------------------------------------------------------ keeper
    /// @notice Move the reference toward the live pool price (never past it), at most `maxRefStepBps` per post
    ///         and once per `minRefInterval`. The anchor then follows the reference at most `maxDailyDriftBps` per day.
    ///         Both start at the owner's seed price; there is no "first post" path.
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

    /// @notice Re-centre the position on the anchor. No arguments: the range, the swap size and the worst
    ///         swap price are all decided here. Only when the pool is near an edge or outside the range.
    function rebalance() external onlyKeeper nonReentrant {
        if (paused) revert IsPaused();
        if (block.timestamp < lastRebalance + minRebalanceInterval) revert TooSoon();
        _checkReference();
        (, int24 tick) = sqrtPrice();
        if (tick >= lower + edgeTicks && tick < upper - edgeTicks) revert NotNeeded();
        (int24 nl, int24 nu) = _targetRange();
        _checkRange(nl, nu);
        if (tick < nl || tick >= nu || (nl == lower && nu == upper)) revert BadRange();

        uint128 liq = positionLiquidity();
        if (liq > 0) {
            (, int256 fees) = _modify(-int256(uint256(liq)));
            _accrueFees(_pos0(fees), _pos1(fees));
        }
        (lower, upper) = (nl, nu);

        (uint160 sp,) = sqrtPrice();
        (bool zeroForOne, uint256 amountIn) = _swapPlan(sp);
        if (amountIn > 0) {
            uint160 limit = _anchorLimit(zeroForOne);
            // only trade at prices no worse than anchor ± maxSwapImpactBps; otherwise leave the rest idle
            if (zeroForOne ? sp > limit : sp < limit) {
                _unlock(abi.encode(uint8(1), abi.encode(zeroForOne, amountIn, limit)));
            }
        }
        lastRebalance = uint64(block.timestamp);
        _addAllLiquidity();
        (uint256 t0, uint256 t1) = getTotalAmounts();
        (, int24 tickNow) = sqrtPrice();
        emit Rebalance(tickNow, nl, nu, t0, t1);
    }

    // ------------------------------------------------------------------ owner
    function setFeeRecipient(address r) external onlyOwner {
        if (r == address(0)) revert BadConfig();
        feeRecipient = r;
        emit ConfigChanged();
    }

    function setCap(uint256 cap) external onlyOwner { maxTotalSupply = cap; emit ConfigChanged(); }
    function setPaused(bool p) external onlyOwner { paused = p; emit ConfigChanged(); }

    /// @notice Instant: remove the keeper (e.g. if its key may be compromised).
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

    function _readyAt() internal view returns (uint64) { return uint64(block.timestamp + timelockDelay); }

    /// @dev ready, and not expired (a queued change must be applied within GRACE)
    function _ready(uint64 at) internal view {
        if (at == 0 || block.timestamp < at || block.timestamp > at + GRACE) revert NotReady();
    }

    // ------------------------------------------------------------------ v4 flash accounting
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager) || !_inUnlock) revert BadCallback();
        (uint8 action, bytes memory args) = abi.decode(data, (uint8, bytes));
        PoolKey memory key = _poolKey();
        if (action == 0) {
            int256 liqDelta = abi.decode(args, (int256));
            (int256 delta, int256 fees) =
                poolManager.modifyLiquidity(key, ModifyLiquidityParams(lower, upper, liqDelta, bytes32(0)), "");
            _settleDelta(delta);
            return abi.encode(delta, fees);
        } else {
            (bool zeroForOne, uint256 amountIn, uint160 limit) = abi.decode(args, (bool, uint256, uint160));
            int256 delta = poolManager.swap(key, SwapParams(zeroForOne, -int256(amountIn), limit), "");
            _settleDelta(delta);
            return abi.encode(delta);
        }
    }

    function _unlock(bytes memory data) internal returns (bytes memory r) {
        _inUnlock = true;
        r = poolManager.unlock(data);
        _inUnlock = false;
    }

    function _modify(int256 liqDelta) internal returns (int256 delta, int256 fees) {
        (delta, fees) = abi.decode(_unlock(abi.encode(uint8(0), abi.encode(liqDelta))), (int256, int256));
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

    // ------------------------------------------------------------------ internals
    /// @dev move the anchor toward `ref` by at most maxDailyDriftBps * elapsed / 1 day
    function _leakAnchor(uint160 ref) internal {
        uint160 a = anchorSqrtPriceX96;
        uint256 elapsed = block.timestamp - anchorAt;
        if (elapsed > 1 days) elapsed = 1 days;
        uint256 allowed = uint256(maxDailyDriftBps) * 1e14 * elapsed / 1 days;          // 1e18 = 100%
        if (allowed > 0) {
            if (ref >= a) {
                uint256 hi = uint256(a) * _isqrt((1e18 + allowed) * 1e18) / 1e18;
                a = ref <= hi ? ref : uint160(hi);
            } else {
                uint256 lo = uint256(a) * _isqrt((1e18 - allowed) * 1e18) / 1e18;
                a = ref >= lo ? ref : uint160(lo);
            }
            anchorSqrtPriceX96 = a;
        }
        anchorAt = uint64(block.timestamp);
    }

    /// @dev how much to swap so the idle balances match the new range's ratio at price `sp` (capped)
    function _swapPlan(uint160 sp) internal view returns (bool zeroForOne, uint256 amountIn) {
        (uint256 x0, uint256 x1) = LiquidityAmounts.getAmountsForLiquidity(
            sp, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), 1e24
        );
        uint256 b0 = _bal(currency0);
        uint256 b1 = _bal(currency1);
        if (x0 == 0) { zeroForOne = true; amountIn = b0; }
        else if (x1 == 0) { zeroForOne = false; amountIn = b1; }
        else {
            uint256 r = FullMath.mulDiv(x1, 1e18, x0);                                 // token1 per token0 (1e18)
            uint256 p = FullMath.mulDiv(FullMath.mulDiv(sp, sp, Q96), 1e18, Q96);      // price (1e18)
            uint256 need1 = FullMath.mulDiv(b0, r, 1e18);
            if (b1 < need1) { zeroForOne = true; amountIn = FullMath.mulDiv(need1 - b1, 1e18, r + p); }
            else { zeroForOne = false; amountIn = FullMath.mulDiv(b1 - need1, p, p + r); }
        }
        uint256 cap = (zeroForOne ? b0 : b1) * maxSwapShareBps / 10_000;
        if (amountIn > cap) amountIn = cap;
    }

    /// @dev worst price the rebalance swap may trade at: anchor moved by maxSwapImpactBps in the swap's direction
    function _anchorLimit(bool zeroForOne) internal view returns (uint160) {
        uint256 x = uint256(maxSwapImpactBps) * 1e14;
        uint256 l = uint256(anchorSqrtPriceX96) * _isqrt((zeroForOne ? 1e18 - x : 1e18 + x) * 1e18) / 1e18;
        if (l <= TickMath.MIN_SQRT_PRICE) return TickMath.MIN_SQRT_PRICE + 1;
        if (l >= TickMath.MAX_SQRT_PRICE) return TickMath.MAX_SQRT_PRICE - 1;
        return uint160(l);
    }

    function _realiseFees() internal {
        if (positionLiquidity() == 0) return;
        (, int256 fees) = _modify(0);
        _accrueFees(_pos0(fees), _pos1(fees));
    }

    function _accrueFees(uint256 fees0, uint256 fees1) internal returns (uint256 net0, uint256 net1) {
        uint256 p0 = fees0 * performanceFeeBps / 10_000;
        uint256 p1 = fees1 * performanceFeeBps / 10_000;
        owed0 += p0;
        owed1 += p1;
        if (fees0 > 0 || fees1 > 0) emit FeesEarned(fees0, fees1, p0, p1);
        return (fees0 - p0, fees1 - p1);
    }

    function _addAllLiquidity() internal {
        (uint160 sqrtP,) = sqrtPrice();
        uint128 liq = LiquidityAmounts.getLiquidityForAmounts(
            sqrtP, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper),
            _bal(currency0), _bal(currency1)
        );
        liq -= liq / 100_000;
        if (liq > 1000) _modify(int256(uint256(liq - 1)));
    }

    function _principal() internal view returns (uint256 a0, uint256 a1) {
        uint128 liq = positionLiquidity();
        if (liq == 0) return (0, 0);
        (uint160 sqrtP,) = sqrtPrice();
        (a0, a1) = LiquidityAmounts.getAmountsForLiquidity(
            sqrtP, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), liq
        );
    }

    function _checkReference() internal view {
        uint160 ref = refSqrtPriceX96;
        if (ref == 0 || block.timestamp > refUpdatedAt + maxRefAge) revert StaleReference();
        (uint160 sqrtP,) = sqrtPrice();
        if (!_within(ref, sqrtP, maxDeviationBps)) revert PriceDeviation();
    }

    function _within(uint160 a, uint160 b, uint16 bps) internal pure returns (bool) {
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

    function _bal(address c) internal view returns (uint256) {
        uint256 b = c == address(0) ? address(this).balance : IERC20(c).balanceOf(address(this));
        uint256 owed = c == currency0 ? owed0 : owed1;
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

    // ------------------------------------------------------------------ ERC20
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

    function _transfer(address f, address to, uint256 v) internal {
        balanceOf[f] -= v;
        balanceOf[to] += v;
        emit Transfer(f, to, v);
    }

    function _mint(address to, uint256 v) internal {
        totalSupply += v;
        balanceOf[to] += v;
        emit Transfer(address(0), to, v);
    }

    function _burn(address f, uint256 v) internal {
        balanceOf[f] -= v;
        totalSupply -= v;
        emit Transfer(f, address(0), v);
    }
}
