// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {TickMath} from "./lib/TickMath.sol";
import {FullMath} from "./lib/FullMath.sol";
import {LiquidityAmounts} from "./lib/LiquidityAmounts.sol";
import {IERC20} from "./interfaces/IUniswapV3.sol";
import {
    PoolKey, ModifyLiquidityParams, SwapParams, IPoolManager, IUnlockCallback, IStateView
} from "./interfaces/IUniswapV4.sol";

/// @title PactolusVaultV2
/// @notice Auto-ranging liquidity vault for one Uniswap v4 pool on Elysium. Depositors get ERC20 shares;
///         a keeper re-centres the single range position as price drifts, and fees compound into it.
///
///         v2 hardens the trust model found in review (v1: keeper/owner could drain via a self-posted
///         reference; owner could block withdrawals via the fee recipient; deposit refund re-entry):
///         - the reference price can only move TOWARD the live pool price, by at most `maxRefStepBps`
///           per post and at most once per `minRefInterval`, so it cannot be teleported;
///         - rebalance swaps are capped in size (`maxSwapShareBps` of the input token) and in price
///           impact (`maxSwapImpactBps` vs the pre-swap pool price), the new range must contain the
///           current tick and be at least `minRangeWidth` wide, and rebalances are rate-limited;
///         - performance fees accrue to the vault (`owed0/owed1`) and are claimed separately, so a
///           failing fee recipient can never block a withdrawal;
///         - deposits mint before refunding HYPE and re-check that the pool price did not move before
///           liquidity is added;
///         - keeper / reference-parameter / fee-increase changes go through a timelock; revoking the
///           keeper and lowering the fee are instant.
///         Withdrawals never depend on the keeper, the reference price, pausing or the fee recipient.
contract PactolusVaultV2 is IUnlockCallback {
    // ------------------------------------------------------------------ ERC20 shares
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    // ------------------------------------------------------------------ immutable pool config
    IPoolManager public immutable poolManager;
    IStateView public immutable stateView;
    bytes32 public immutable poolId;
    address public immutable currency0; // address(0) = native HYPE
    address public immutable currency1;
    uint24 public immutable fee;
    int24 public immutable tickSpacing;
    address public immutable hooks;
    uint32 public immutable timelockDelay; // delay for keeper / parameter / fee-increase changes
    int24 public immutable minRangeWidth;  // in ticks

    // ------------------------------------------------------------------ mutable config
    address public owner;
    address public pendingOwner;
    address public keeper;
    address public feeRecipient;
    uint16 public performanceFeeBps;      // cut of earned swap fees (max 20%)
    uint256 public maxTotalSupply;        // share cap; 0 closes deposits
    bool public paused;

    uint160 public refSqrtPriceX96;       // keeper-posted reference price
    uint64 public refUpdatedAt;
    uint32 public maxRefAge = 15 minutes;
    uint16 public maxDeviationBps = 150;  // pool price vs reference for deposits / compound / rebalance
    uint16 public maxRefStepBps = 50;     // max move of the reference per post (price, not sqrt)
    uint32 public minRefInterval = 2 minutes;
    uint16 public maxSwapImpactBps = 50;  // rebalance swap: post-swap vs pre-swap pool price
    uint16 public maxSwapShareBps = 6000; // rebalance swap: share of the input token's holdings
    uint32 public minRebalanceInterval = 10 minutes;
    uint16 public maxDailyDriftBps = 1000; // total reference move per rolling 24h window (vs the anchor)
    uint64 public lastRebalance;
    uint160 public anchorSqrtPriceX96;     // reference at the start of the current 24h window
    uint64 public anchorAt;

    int24 public lower;
    int24 public upper;

    uint256 public owed0;                 // performance fees set aside for feeRecipient
    uint256 public owed1;

    // timelocked changes
    address public pendingKeeper;
    uint64 public keeperReadyAt;
    struct Params { uint32 maxRefAge; uint16 maxDeviationBps; uint16 maxRefStepBps; uint32 minRefInterval;
        uint16 maxSwapImpactBps; uint16 maxSwapShareBps; uint32 minRebalanceInterval; uint16 maxDailyDriftBps; }
    Params public pendingParams;
    uint64 public paramsReadyAt;
    uint16 public pendingPerformanceFeeBps;
    uint64 public perfFeeReadyAt;
    uint160 public pendingRefReset;
    uint64 public refResetReadyAt;
    uint64 public ownerReadyAt;

    uint16 public constant MAX_PERF_FEE = 2000;
    uint16 public constant MAX_DEVIATION = 500;
    uint32 public constant MIN_TIMELOCK = 1 hours;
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
    event ReferencePrice(uint160 sqrtPriceX96);
    event ConfigChanged();
    event ChangeQueued(bytes32 indexed what, uint256 value, uint64 readyAt);
    event ChangeCancelled(bytes32 indexed what);
    event OwnershipTransferStarted(address indexed from, address indexed to);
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
    error DriftLimit();
    error TooSoon();
    error BadRange();
    error SwapTooLarge();
    error SwapImpact();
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

    /// @dev the owner is deliberately NOT a keeper: keeper changes are timelocked, so a stolen owner key
    ///      cannot act as keeper without users seeing it a full timelock ahead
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
        int24 minRangeWidth;
    }

    constructor(Init memory p) {
        if (p.perfFeeBps > MAX_PERF_FEE || p.key.currency0 >= p.key.currency1 || p.owner == address(0)
            || p.feeRecipient == address(0) || p.minRangeWidth < p.key.tickSpacing || p.minRangeWidth > 20_000
            || p.timelockDelay < MIN_TIMELOCK || p.timelockDelay > 30 days) revert BadConfig();
        poolManager = p.poolManager;
        stateView = p.stateView;
        poolId = keccak256(abi.encode(p.key));
        (currency0, currency1, fee, tickSpacing, hooks) =
            (p.key.currency0, p.key.currency1, p.key.fee, p.key.tickSpacing, p.key.hooks);
        timelockDelay = p.timelockDelay;
        minRangeWidth = p.minRangeWidth;
        _checkRange(p.lower, p.upper);
        (lower, upper) = (p.lower, p.upper);
        (owner, keeper, feeRecipient) = (p.owner, p.keeper, p.feeRecipient);
        performanceFeeBps = p.perfFeeBps;
        maxTotalSupply = p.cap;
        (name, symbol) = (p.name, p.symbol);
    }

    receive() external payable {}

    // ------------------------------------------------------------------ views
    function poolKey() public view returns (PoolKey memory) {
        return PoolKey(currency0, currency1, fee, tickSpacing, hooks);
    }

    function sqrtPrice() public view returns (uint160 sqrtP, int24 tick) {
        (sqrtP, tick,,) = stateView.getSlot0(poolId);
    }

    function positionLiquidity() public view returns (uint128 liq) {
        (liq,,) = stateView.getPositionInfo(poolId, address(this), lower, upper, bytes32(0));
    }

    /// @notice Uncollected fees in the position (before performance fee).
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

    /// @notice Everything depositors own: idle balances (excluding owed fees) + position principal +
    ///         pending fees net of the performance fee.
    function getTotalAmounts() public view returns (uint256 total0, uint256 total1) {
        (uint256 p0, uint256 p1) = _principal();
        (uint256 f0, uint256 f1) = pendingFees();
        total0 = _bal(currency0) + p0 + f0 - f0 * performanceFeeBps / 10_000;
        total1 = _bal(currency1) + p1 + f1 - f1 * performanceFeeBps / 10_000;
    }

    // ------------------------------------------------------------------ user actions
    /// @notice Deposit up to the given amounts in the vault's current ratio. For native HYPE send msg.value
    ///         >= amount0Max; anything unused is refunded (after shares are minted).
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
            _mint(address(0xdead), MIN_SHARES); // dead shares block first-depositor inflation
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

        // refund only after shares exist; then make sure nobody moved the pool during the refund call
        if (currency0 == address(0) && msg.value > amount0) _send(address(0), msg.sender, msg.value - amount0);
        (uint160 sqrtP1,) = sqrtPrice();
        if (sqrtP1 != sqrtP0) revert PriceMoved();

        _addAllLiquidity();
        emit Deposit(msg.sender, to, shares, amount0, amount1);
    }

    /// @notice Burn shares for a pro-rata slice of everything depositors own. Always available, even paused;
    ///         never calls the fee recipient.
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
            // removing liquidity also pays out the whole position's fees; holder gets only their slice of those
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

    /// @notice Anyone may compound earned fees back into the position.
    function compound() external nonReentrant {
        if (paused) revert IsPaused();
        _checkReference();
        _realiseFees();
        _addAllLiquidity();
    }

    /// @notice Send the accrued performance fees to the fee recipient. Anyone may call it; if the recipient
    ///         cannot receive, only this call fails.
    function claimFees() external nonReentrant returns (uint256 a0, uint256 a1) {
        (a0, a1) = (owed0, owed1);
        (owed0, owed1) = (0, 0);
        if (a0 > 0) _send(currency0, feeRecipient, a0);
        if (a1 > 0) _send(currency1, feeRecipient, a1);
        emit FeesClaimed(feeRecipient, a0, a1);
    }

    // ------------------------------------------------------------------ keeper
    /// @notice Move the reference toward the live pool price. The first reference (or one for an empty
    ///         vault) may be set anywhere within `maxDeviationBps` of the pool price; after that each post
    ///         moves it at most `maxRefStepBps`, never past the pool price, at most once per `minRefInterval`.
    function postReferencePrice(uint160 sqrtPriceX96) external onlyKeeper {
        if (sqrtPriceX96 < TickMath.MIN_SQRT_PRICE || sqrtPriceX96 > TickMath.MAX_SQRT_PRICE) revert BadConfig();
        (uint160 pool,) = sqrtPrice();
        uint160 ref = refSqrtPriceX96;
        if (ref == 0 || totalSupply == 0) {
            if (!_within(pool, sqrtPriceX96, maxDeviationBps)) revert PriceDeviation();
        } else {
            if (block.timestamp < refUpdatedAt + minRefInterval) revert TooSoon();
            // toward the pool price and not past it
            bool up = pool >= ref;
            if (up ? (sqrtPriceX96 < ref || sqrtPriceX96 > pool) : (sqrtPriceX96 > ref || sqrtPriceX96 < pool)) {
                revert ReferenceStep();
            }
            if (!_within(ref, sqrtPriceX96, maxRefStepBps)) revert ReferenceStep();
        }
        _applyDrift(sqrtPriceX96, ref == 0 || totalSupply == 0);
        refSqrtPriceX96 = sqrtPriceX96;
        refUpdatedAt = uint64(block.timestamp);
        emit ReferencePrice(sqrtPriceX96);
    }

    /// @dev the reference may drift at most maxDailyDriftBps from the anchor taken at the start of each
    ///      rolling 24h window; bigger moves need the owner's timelocked reset, visible a full delay ahead
    function _applyDrift(uint160 next, bool fresh) internal {
        if (fresh || anchorSqrtPriceX96 == 0) {
            (anchorSqrtPriceX96, anchorAt) = (next, uint64(block.timestamp));
            return;
        }
        if (block.timestamp >= anchorAt + 1 days) {
            (anchorSqrtPriceX96, anchorAt) = (refSqrtPriceX96, uint64(block.timestamp));
        }
        if (!_within(anchorSqrtPriceX96, next, maxDailyDriftBps)) revert DriftLimit();
    }

    /// @notice Move the position to [newLower, newUpper] around the current price, optionally swapping
    ///         `swapAmount` (exact input, at most `maxSwapShareBps` of that token) in the pool first. The swap
    ///         may move the pool price at most `maxSwapImpactBps`, and the price is checked against the
    ///         reference before and after.
    function rebalance(int24 newLower, int24 newUpper, bool zeroForOne, uint256 swapAmount, uint160 sqrtPriceLimitX96)
        external
        onlyKeeper
        nonReentrant
    {
        if (paused) revert IsPaused();
        if (block.timestamp < lastRebalance + minRebalanceInterval) revert TooSoon();
        _checkRange(newLower, newUpper);
        (, int24 tick) = sqrtPrice();
        if (tick < newLower || tick >= newUpper || newUpper - newLower < minRangeWidth) revert BadRange();
        _checkReference();

        uint128 liq = positionLiquidity();
        if (liq > 0) {
            (, int256 fees) = _modify(-int256(uint256(liq)));
            _accrueFees(_pos0(fees), _pos1(fees));
        }
        if (swapAmount > 0) {
            address cin = zeroForOne ? currency0 : currency1;
            if (swapAmount > _bal(cin) * maxSwapShareBps / 10_000) revert SwapTooLarge();
            (uint160 pre,) = sqrtPrice();
            // never let the swap walk the price further than maxSwapImpactBps
            uint160 bound = _impactLimit(pre, zeroForOne);
            if (sqrtPriceLimitX96 == 0 || (zeroForOne ? sqrtPriceLimitX96 < bound : sqrtPriceLimitX96 > bound)) {
                sqrtPriceLimitX96 = bound;
            }
            _unlock(abi.encode(uint8(1), abi.encode(zeroForOne, swapAmount, sqrtPriceLimitX96)));
            (uint160 post,) = sqrtPrice();
            if (!_within(pre, post, maxSwapImpactBps)) revert SwapImpact();
            _checkReference();
        }
        (lower, upper) = (newLower, newUpper);
        lastRebalance = uint64(block.timestamp);
        _addAllLiquidity();
        (uint256 t0, uint256 t1) = getTotalAmounts();
        (, int24 tickNow) = sqrtPrice();
        emit Rebalance(tickNow, newLower, newUpper, t0, t1);
    }

    // ------------------------------------------------------------------ owner
    function setFeeRecipient(address r) external onlyOwner {
        if (r == address(0)) revert BadConfig();
        feeRecipient = r;
        emit ConfigChanged();
    }

    function setCap(uint256 cap) external onlyOwner { maxTotalSupply = cap; emit ConfigChanged(); }
    function setPaused(bool p) external onlyOwner { paused = p; emit ConfigChanged(); }

    /// @notice Instant: remove the keeper (e.g. if its key may be compromised). The owner can still act.
    function revokeKeeper() external onlyOwner {
        (keeper, pendingKeeper, keeperReadyAt) = (address(0), address(0), 0);
        emit ConfigChanged();
    }

    /// @notice Timelocked: re-anchor the reference after a move bigger than the daily drift allows.
    ///         Applied only if the pool is within maxDeviationBps of it at that moment.
    function proposeReferenceReset(uint160 sqrtPriceX96) external onlyOwner {
        if (sqrtPriceX96 < TickMath.MIN_SQRT_PRICE || sqrtPriceX96 > TickMath.MAX_SQRT_PRICE) revert BadConfig();
        (pendingRefReset, refResetReadyAt) = (sqrtPriceX96, uint64(block.timestamp + timelockDelay));
        emit ChangeQueued("refReset", sqrtPriceX96, refResetReadyAt);
    }

    function applyReferenceReset() external onlyOwner {
        if (refResetReadyAt == 0 || block.timestamp < refResetReadyAt) revert NotReady();
        (uint160 pool,) = sqrtPrice();
        if (!_within(pool, pendingRefReset, maxDeviationBps)) revert PriceDeviation();
        (refSqrtPriceX96, refUpdatedAt) = (pendingRefReset, uint64(block.timestamp));
        (anchorSqrtPriceX96, anchorAt) = (pendingRefReset, uint64(block.timestamp));
        refResetReadyAt = 0;
        emit ReferencePrice(pendingRefReset);
    }

    function cancelPending(bytes32 what) external onlyOwner {
        if (what == "keeper") (pendingKeeper, keeperReadyAt) = (address(0), 0);
        else if (what == "perfFee") perfFeeReadyAt = 0;
        else if (what == "params") paramsReadyAt = 0;
        else if (what == "refReset") refResetReadyAt = 0;
        else if (what == "owner") (pendingOwner, ownerReadyAt) = (address(0), 0);
        else revert BadConfig();
        emit ChangeCancelled(what);
    }

    /// @notice Timelocked: queue a new keeper, apply it after `timelockDelay`.
    function proposeKeeper(address k) external onlyOwner {
        (pendingKeeper, keeperReadyAt) = (k, uint64(block.timestamp + timelockDelay));
        emit ChangeQueued("keeper", uint256(uint160(k)), keeperReadyAt);
    }

    function applyKeeper() external onlyOwner {
        if (keeperReadyAt == 0 || block.timestamp < keeperReadyAt) revert NotReady();
        (keeper, pendingKeeper, keeperReadyAt) = (pendingKeeper, address(0), 0);
        emit ConfigChanged();
    }

    /// @notice Instant: lower the performance fee (fees earned so far are charged at the old rate).
    function lowerPerformanceFee(uint16 bps) external onlyOwner nonReentrant {
        if (bps > performanceFeeBps) revert BadConfig();
        _realiseFees();
        performanceFeeBps = bps;
        emit ConfigChanged();
    }

    /// @notice Timelocked: queue a fee increase (max 20%).
    function proposePerformanceFee(uint16 bps) external onlyOwner {
        if (bps > MAX_PERF_FEE) revert BadConfig();
        (pendingPerformanceFeeBps, perfFeeReadyAt) = (bps, uint64(block.timestamp + timelockDelay));
        emit ChangeQueued("perfFee", bps, perfFeeReadyAt);
    }

    function applyPerformanceFee() external onlyOwner nonReentrant {
        if (perfFeeReadyAt == 0 || block.timestamp < perfFeeReadyAt) revert NotReady();
        _realiseFees();
        (performanceFeeBps, perfFeeReadyAt) = (pendingPerformanceFeeBps, 0);
        emit ConfigChanged();
    }

    /// @notice Timelocked: queue new reference / rebalance limits.
    function proposeParams(Params calldata p) external onlyOwner {
        // floors keep v1's single-block "teleport" closed for good; ceilings keep the vault live
        if (p.maxRefAge < 5 minutes || p.maxRefAge > 1 days || p.maxDeviationBps < 10 || p.maxDeviationBps > MAX_DEVIATION
            || p.maxRefStepBps < 5 || p.maxRefStepBps > 100 || p.maxRefStepBps > p.maxDeviationBps
            || p.minRefInterval < 1 minutes || p.minRefInterval >= p.maxRefAge
            || p.maxSwapImpactBps < 4 || p.maxSwapImpactBps > 200 || p.maxSwapImpactBps > p.maxDeviationBps
            || p.maxSwapShareBps < 100 || p.maxSwapShareBps > 9_000
            || p.minRebalanceInterval < 5 minutes || p.minRebalanceInterval > 1 days
            || p.maxDailyDriftBps < 100 || p.maxDailyDriftBps > 3_000) revert BadConfig();
        pendingParams = p;
        paramsReadyAt = uint64(block.timestamp + timelockDelay);
        emit ChangeQueued("params", 0, paramsReadyAt);
    }

    function applyParams() external onlyOwner {
        if (paramsReadyAt == 0 || block.timestamp < paramsReadyAt) revert NotReady();
        Params memory p = pendingParams;
        (maxRefAge, maxDeviationBps, maxRefStepBps, minRefInterval) =
            (p.maxRefAge, p.maxDeviationBps, p.maxRefStepBps, p.minRefInterval);
        (maxSwapImpactBps, maxSwapShareBps, minRebalanceInterval, maxDailyDriftBps) =
            (p.maxSwapImpactBps, p.maxSwapShareBps, p.minRebalanceInterval, p.maxDailyDriftBps);
        paramsReadyAt = 0;
        emit ConfigChanged();
    }

    /// @notice Timelocked two-step transfer: the new owner can accept only after `timelockDelay`.
    function transferOwnership(address o) external onlyOwner {
        (pendingOwner, ownerReadyAt) = (o, uint64(block.timestamp + timelockDelay));
        emit OwnershipTransferStarted(owner, o);
        emit ChangeQueued("owner", uint256(uint160(o)), ownerReadyAt);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        if (block.timestamp < ownerReadyAt) revert NotReady();
        emit OwnershipTransferred(owner, pendingOwner);
        (owner, pendingOwner, ownerReadyAt) = (pendingOwner, address(0), 0);
    }

    // ------------------------------------------------------------------ v4 flash accounting
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager) || !_inUnlock) revert BadCallback();
        (uint8 action, bytes memory args) = abi.decode(data, (uint8, bytes));
        PoolKey memory key = poolKey();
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
    function _realiseFees() internal {
        if (positionLiquidity() == 0) return;
        (, int256 fees) = _modify(0);
        _accrueFees(_pos0(fees), _pos1(fees));
    }

    /// @dev set the performance fee aside (claimed later via claimFees); returns the depositors' net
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
            sqrtP,
            TickMath.getSqrtPriceAtTick(lower),
            TickMath.getSqrtPriceAtTick(upper),
            _bal(currency0),
            _bal(currency1)
        );
        // leave a hair of headroom for the pool's round-up on owed amounts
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

    /// @dev true if the price ratio (b/a)^2 is within ±bps of 1 (inputs are sqrt prices)
    function _within(uint160 a, uint160 b, uint16 bps) internal pure returns (bool) {
        uint256 r = FullMath.mulDiv(b, Q96, a);
        if (r > 2 * Q96) return false;                // far outside any allowed band; avoid overflow below
        r = FullMath.mulDiv(r, r, Q96);
        uint256 dev = Q96 * bps / 10_000;
        return r <= Q96 + dev && r >= Q96 - dev;
    }

    /// @dev sqrt price after a price move of 98% of `maxSwapImpactBps` in the swap's direction (exact sqrt,
    ///      so the post-swap check always passes for any allowed setting)
    function _impactLimit(uint160 pre, bool zeroForOne) internal view returns (uint160) {
        uint256 x = uint256(maxSwapImpactBps) * 1e14 * 98 / 100;              // 1e18 = 100%
        uint256 f = _isqrt((zeroForOne ? 1e18 - x : 1e18 + x) * 1e18);        // sqrt(1 ± x) in 1e18
        uint256 l = uint256(pre) * f / 1e18;
        if (l <= TickMath.MIN_SQRT_PRICE) return TickMath.MIN_SQRT_PRICE + 1;
        if (l >= TickMath.MAX_SQRT_PRICE) return TickMath.MAX_SQRT_PRICE - 1;
        return uint160(l);
    }

    function _isqrt(uint256 y) internal pure returns (uint256 z) {
        if (y == 0) return 0;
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

    /// @dev holdings that belong to depositors: the raw balance minus performance fees set aside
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
