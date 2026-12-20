// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {TickMath} from "../lib/TickMath.sol";
import {FullMath} from "../lib/FullMath.sol";
import {LiquidityAmounts} from "../lib/LiquidityAmounts.sol";
import {IERC20} from "../interfaces/IUniswapV3.sol";
import {PoolKey, ModifyLiquidityParams, IPoolManager, IUnlockCallback, IStateView} from "../interfaces/IUniswapV4.sol";

/// @title PactolusRangeOrders
/// @notice Pactolus Range Orders: "a limit order that earns fees." Buy orders (below the price) and sell orders
///         (above the price) on one hookless Uniswap v4 pool. Launch caps limit the total input of open orders.
///
///         Every deposit is its own ORDER: a one-sided range position in the pool, owned by this contract and keyed
///         by salt = order id, so orders never share liquidity, price or fees (no pooled NAV, no share classes).
///         - sell1 order (buy the dip on HYPE/USDC): token1 (USDC) in a band BELOW the price. As the price falls
///           through the band, traders swap token0 into it; once the price is below the band's lower edge the
///           order is 100% token0 (HYPE).
///         - sell0 order (take profit on HYPE/USDC): token0 (HYPE) in a band ABOVE the price; 100% token1 once the
///           price is at or above the band's upper edge.
///         - settle(id): PERMISSIONLESS once the order is fully converted. Removes the liquidity so the fill can't
///           un-convert when the price comes back ("exit on fill"), and parks the output + fees for the owner.
///         - claim(id) after settle; cancel(id) any time (returns whatever the band holds now: input, output or
///           a mix if partly filled, plus fees). Neither depends on the keeper, the owner or the pause flag.
///         - trail(id): keeper only, for orders the owner opted into trailing, and only while the order is still
///           100% input token. Moves the band (same width) toward the price, by at most the order's drift
///           (maxDriftTicksPerDay snapshotted at placement, pro rata since the order last moved, capped at one
///           day), never past the owner's capTick (validated at placement: at most maxCapOffsetTicks beyond the
///           price at placement), and never closer than the order's trailBuffer ticks to the observation window's low
///           (dip) / high (take profit), a reference that spans at least minObsAge and that every poke(),
///           place() and trail() widens. A same-block price push can't move that reference in its favour.
///         - Performance fee: perfFeeBps of the LP fees only (never of principal), snapshotted per order at
///           placement so later changes can't touch open orders.
contract PactolusRangeOrders is IUnlockCallback {
    enum Status { None, Open, Filled, Closed }

    struct Order {
        address owner;
        bool sell0;       // true: sells token0 (band above the price), false: sells token1 (band below)
        bool trail;       // owner allows the keeper to trail the band toward the price
        Status status;
        uint16 perfFeeBps;
        int24 lower;
        int24 upper;
        int24 capTick;    // trail limit: sell1 bands never end above it, sell0 bands never start below it (0 if !trail)
        uint64 movedAt;   // placement or last trail
        uint128 liquidity;
        uint16 drift;     // maxDriftTicksPerDay snapshotted at placement
        uint16 trailBuffer; // trailBufferTicks snapshotted at placement
        uint256 amountIn; // deposited input token (for display)
        uint256 owed0;    // claimable by the owner: net fees, rounding dust and, once removed, the principal
        uint256 owed1;
    }

    // ------------------------------------------------------------------ immutable pool config
    IPoolManager public immutable poolManager;
    IStateView public immutable stateView;
    bytes32 public immutable poolId;
    address public immutable currency0; // address(0) = native HYPE
    address public immutable currency1;
    uint24 public immutable fee;
    int24 public immutable tickSpacing;

    // ------------------------------------------------------------------ roles / config
    address public owner;
    address public pendingOwner;
    address public keeper;
    address public feeRecipient;
    uint16 public perfFeeBps;          // for new orders
    uint16 public maxDriftTicksPerDay; // trailing speed (488 ticks ~ 5%)
    bool public paused;                // blocks place() and trail() only
    uint256 public minAmount0;         // smallest order, per input token (anti-spam for keepers / UIs)
    uint256 public minAmount1;
    /// @notice launch caps: total input of all open orders, per input token (owner can raise or lower; lowering
    ///         only blocks new orders, never touches open ones)
    uint256 public maxOpen0 = 75 ether;   // HYPE in open take-profit orders
    uint256 public maxOpen1 = 5_000e6;    // USDC in open dip orders
    uint256 public open0;
    uint256 public open1;

    /// @notice price observation window used by trail(). low/high = lowest/highest tick seen by poke(), place()
    ///         or trail() since `start`. A new window starts at the first observation after maxObsAge.
    struct Obs {
        int24 low;
        int24 high;
        uint64 start;
    }
    Obs public obs;
    uint32 public minObsAge = 10 minutes; // trail() needs a window at least this old
    uint32 public maxObsAge = 6 hours;    // windows older than this are replaced by the next observation
    uint16 public trailBufferTicks = 100; // for new orders: band edge stays this far from the window's low/high
    uint16 public maxCapOffsetTicks = 2000; // for new orders: capTick at most this far past the price (~22%)

    uint256 public nextId;
    mapping(uint256 => Order) public orders;
    mapping(address => uint256[]) internal _ordersOf;
    uint256 public protocol0; // perf fees owed to feeRecipient
    uint256 public protocol1;

    uint256 private _lock = 1;
    bool private _inUnlock;

    uint16 public constant MAX_PERF_FEE = 2000;
    uint16 public constant MAX_DRIFT_TICKS = 1000; // ~10.5%/day
    uint128 public constant MIN_LIQUIDITY = 1000;
    uint16 public constant MIN_TRAIL_BUFFER = 10;
    uint16 public constant MAX_TRAIL_BUFFER = 2000;
    uint16 public constant MAX_CAP_OFFSET = 4000;

    // ------------------------------------------------------------------ events / errors
    event OrderPlaced(uint256 indexed id, address indexed owner, bool sell0, int24 lower, int24 upper,
        uint256 amountIn, uint128 liquidity, bool trail, int24 capTick);
    event OrderTrailed(uint256 indexed id, int24 lower, int24 upper, uint128 liquidity);
    event OrderSettled(uint256 indexed id, address indexed caller, uint256 owed0, uint256 owed1);
    event OrderClosed(uint256 indexed id, address indexed to, uint256 amount0, uint256 amount1);
    event FeesCollected(uint256 indexed id, uint256 fees0, uint256 fees1, uint256 perf0, uint256 perf1);
    event ProtocolFeesClaimed(address indexed to, uint256 amount0, uint256 amount1);
    event ConfigChanged();
    event OwnershipTransferStarted(address indexed from, address indexed to);
    event OwnershipTransferred(address indexed from, address indexed to);
    event ObservationWindow(int24 tick, uint64 start);

    error Locked();
    error NotOwner();
    error NotKeeper();
    error NotOrderOwner();
    error IsPaused();
    error BadRange();
    error BadStatus();
    error NotFilled();
    error NotTrailable();
    error ObsNotReady();
    error TooSmall();
    error BadValue();
    error BadConfig();
    error BadCallback();
    error Slippage();
    error TransferFailed();
    error Accounting();
    error CapReached();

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

    constructor(
        IPoolManager pm,
        IStateView sv,
        PoolKey memory key,
        address owner_,
        address keeper_,
        address feeRecipient_,
        uint16 perfFeeBps_,
        uint16 maxDriftTicksPerDay_,
        uint256 minAmount0_,
        uint256 minAmount1_
    ) {
        // hookless pools only: a hook could block removals or skim liquidity
        if (key.hooks != address(0) || key.currency0 >= key.currency1 || key.tickSpacing <= 0) revert BadConfig();
        if (perfFeeBps_ > MAX_PERF_FEE || maxDriftTicksPerDay_ > MAX_DRIFT_TICKS) revert BadConfig();
        if (owner_ == address(0) || feeRecipient_ == address(0)) revert BadConfig();
        bytes32 id = keccak256(abi.encode(key));
        (uint160 sp, int24 t0,,) = sv.getSlot0(id);
        if (sp == 0) revert BadConfig(); // pool not initialised
        poolManager = pm;
        stateView = sv;
        poolId = id;
        currency0 = key.currency0;
        currency1 = key.currency1;
        fee = key.fee;
        tickSpacing = key.tickSpacing;
        owner = owner_;
        keeper = keeper_;
        feeRecipient = feeRecipient_;
        perfFeeBps = perfFeeBps_;
        maxDriftTicksPerDay = maxDriftTicksPerDay_;
        minAmount0 = minAmount0_;
        minAmount1 = minAmount1_;
        emit OwnershipTransferred(address(0), owner_);
        obs = Obs(t0, t0, uint64(block.timestamp));
        emit ObservationWindow(t0, uint64(block.timestamp));
    }

    /// @dev native HYPE only arrives from the PoolManager (take) or through place()
    receive() external payable {
        if (msg.sender != address(poolManager)) revert BadValue();
    }

    // ================================================================== user actions

    /// @notice Place an order. sell0=false: token1 (USDC) in [lower, upper) below the price (buy the dip);
    ///         sell0=true: token0 (HYPE) above the price (take profit). Ticks must be multiples of tickSpacing.
    ///         With native token0, send exactly amountIn as msg.value.
    /// @param trailing let the keeper move the band toward the price while it is unfilled (bounded, see trail())
    /// @param capTick only with trailing (ignored and stored as 0 otherwise): trailing never moves a sell1 band's
    ///        upper edge above capTick (a sell0 band's lower edge below capTick), the worst price the owner
    ///        accepts. Must be a multiple of tickSpacing with upper <= capTick <= tick + maxCapOffsetTicks (sell1)
    ///        or tick - maxCapOffsetTicks <= capTick <= lower (sell0), tick = current tick. Sentinels such as 0 or
    ///        type(int24).max are out of range and revert.
    function place(bool sell0, int24 lower, int24 upper, uint256 amountIn, bool trailing, int24 capTick)
        external
        payable
        nonReentrant
        returns (uint256 id)
    {
        if (paused) revert IsPaused();
        (, int24 tick) = _slot0();
        _checkBand(sell0, lower, upper, tick);
        if (trailing) {
            if (capTick % tickSpacing != 0) revert BadRange();
            int24 off = int24(uint24(maxCapOffsetTicks));
            if (sell0 ? (capTick < tick - off || capTick > lower) : (capTick < upper || capTick > tick + off)) {
                revert BadRange();
            }
        } else {
            capTick = 0;
        }
        _observe(tick);
        address cin = sell0 ? currency0 : currency1;
        uint256 received;
        if (cin == address(0)) {
            if (msg.value != amountIn) revert BadValue();
            received = amountIn;
        } else {
            if (msg.value != 0) revert BadValue();
            uint256 b = IERC20(cin).balanceOf(address(this));
            (bool ok, bytes memory r) = cin.call(abi.encodeCall(IERC20.transferFrom, (msg.sender, address(this), amountIn)));
            if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert TransferFailed();
            received = IERC20(cin).balanceOf(address(this)) - b;
        }
        if (received < (sell0 ? minAmount0 : minAmount1)) revert TooSmall();
        if (sell0) { if ((open0 += received) > maxOpen0) revert CapReached(); }
        else if ((open1 += received) > maxOpen1) revert CapReached();
        id = ++nextId;
        Order storage o = orders[id];
        o.owner = msg.sender;
        o.sell0 = sell0;
        o.trail = trailing;
        o.status = Status.Open;
        o.perfFeeBps = perfFeeBps;
        o.capTick = capTick;
        o.drift = maxDriftTicksPerDay;
        o.trailBuffer = trailBufferTicks;
        o.movedAt = uint64(block.timestamp);
        o.amountIn = received;
        if (sell0) o.owed0 = received; else o.owed1 = received;
        _deploy(id, o, lower, upper);
        _ordersOf[msg.sender].push(id);
        emit OrderPlaced(id, msg.sender, sell0, lower, upper, received, o.liquidity, trailing, capTick);
    }

    /// @notice Anyone may settle an order once the price has crossed its far edge (100% output token): removes the
    ///         liquidity and parks output + net fees for the owner to claim. Keepers call it right after a fill.
    function settle(uint256 id) external nonReentrant {
        if (!_settle(id)) revert NotFilled();
    }

    /// @notice Settle every filled order in `ids`; skips the rest. Returns how many were settled.
    function settleMany(uint256[] calldata ids) external nonReentrant returns (uint256 n) {
        for (uint256 i; i < ids.length; i++) if (_settle(ids[i])) n++;
    }

    /// @notice Owner of a settled order takes its output + fees.
    function claim(uint256 id, address to) external nonReentrant returns (uint256 a0, uint256 a1) {
        Order storage o = orders[id];
        if (o.owner != msg.sender) revert NotOrderOwner();
        if (o.status != Status.Filled) revert BadStatus();
        (a0, a1) = _payOut(id, o, to);
    }

    /// @notice Close an open (or settled) order now: returns whatever its band holds at the current price (input,
    ///         output, or both if partly filled) plus net fees. Never blocked by pause, keeper or owner.
    function cancel(uint256 id, address to, uint256 min0, uint256 min1)
        external
        nonReentrant
        returns (uint256 a0, uint256 a1)
    {
        Order storage o = orders[id];
        if (o.owner != msg.sender) revert NotOrderOwner();
        if (o.status == Status.Open) { _release(o); _removeAll(id, o); }
        else if (o.status != Status.Filled) revert BadStatus();
        if (o.owed0 < min0 || o.owed1 < min1) revert Slippage();
        (a0, a1) = _payOut(id, o, to);
    }

    // ================================================================== keeper

    /// @notice Record the current tick in the observation window (starts a new window if the current one is older
    ///         than maxObsAge). Permissionless: an observation can only widen the window, which only restricts
    ///         trailing, and it can't restart a window that is still live.
    function poke() external {
        (, int24 tick) = _slot0();
        _observe(tick);
    }

    /// @notice Move an unfilled trailing order's band (same width) toward the price. The new band must still be
    ///         entirely on the input side of the price, closer to it than the old one by at most
    ///         o.drift * min(time since last move, 1 day) / 1 day, within the owner's capTick, and at least
    ///         o.trailBuffer ticks beyond the observation window's low (dip: newUpper + buffer <= obs.low) or high
    ///         (take profit: newLower - buffer >= obs.high). The window must be at least minObsAge old (else
    ///         ObsNotReady: poke() and retry after minObsAge). The window includes the current tick.
    function trail(uint256 id, int24 newLower) external nonReentrant {
        if (msg.sender != keeper) revert NotKeeper();
        if (paused) revert IsPaused();
        Order storage o = orders[id];
        if (o.status != Status.Open || !o.trail) revert NotTrailable();
        (, int24 tick) = _slot0();
        _observe(tick);
        Obs memory w = obs;
        if (block.timestamp - w.start < minObsAge) revert ObsNotReady();
        int24 buf = int24(uint24(o.trailBuffer));
        int24 width = o.upper - o.lower;
        int24 newUpper = newLower + width;
        uint256 elapsed = block.timestamp - o.movedAt;
        if (elapsed > 1 days) elapsed = 1 days;
        uint256 allowed = uint256(o.drift) * elapsed / 1 days;
        uint256 step;
        if (o.sell0) {
            // 100% token0 now: price below the band; move down, stay above the price (and the window's high plus
            // the buffer), not below capTick
            if (tick >= o.lower || newLower >= o.lower || newLower < o.capTick || newLower < w.high + buf) {
                revert NotTrailable();
            }
            step = uint256(int256(o.lower - newLower));
        } else {
            // 100% token1 now: price at/above the band; move up, stay below the price (and the window's low minus
            // the buffer), not above capTick
            if (tick < o.upper || newUpper <= o.upper || newUpper > o.capTick || newUpper > w.low - buf) {
                revert NotTrailable();
            }
            step = uint256(int256(newUpper - o.upper));
        }
        if (step > allowed) revert NotTrailable();
        _checkBand(o.sell0, newLower, newUpper, tick);
        _removeAll(id, o);
        o.movedAt = uint64(block.timestamp);
        _deploy(id, o, newLower, newUpper);
        emit OrderTrailed(id, newLower, newUpper, o.liquidity);
    }

    // ================================================================== admin

    function setKeeper(address k) external onlyOwner { keeper = k; emit ConfigChanged(); }

    function setFeeRecipient(address r) external onlyOwner {
        if (r == address(0)) revert BadConfig();
        feeRecipient = r;
        emit ConfigChanged();
    }

    /// @notice trailing guard. buffer applies to orders placed afterwards only; the window ages apply to all.
    function setTrailGuard(uint16 buffer, uint32 minAge, uint32 maxAge) external onlyOwner {
        if (buffer < MIN_TRAIL_BUFFER || buffer > MAX_TRAIL_BUFFER) revert BadConfig();
        if (minAge < 1 minutes || minAge > 1 days || maxAge <= minAge || maxAge > 7 days) revert BadConfig();
        trailBufferTicks = buffer;
        minObsAge = minAge;
        maxObsAge = maxAge;
        emit ConfigChanged();
    }

    /// @notice how far past the current price a new trailing order's capTick may be (validated at placement)
    function setMaxCapOffsetTicks(uint16 t) external onlyOwner {
        if (t > MAX_CAP_OFFSET) revert BadConfig();
        maxCapOffsetTicks = t;
        emit ConfigChanged();
    }

    /// @notice applies to orders placed afterwards only
    function setPerfFeeBps(uint16 bps) external onlyOwner {
        if (bps > MAX_PERF_FEE) revert BadConfig();
        perfFeeBps = bps;
        emit ConfigChanged();
    }

    /// @notice applies to orders placed afterwards only (snapshotted per order)
    function setMaxDriftTicksPerDay(uint16 t) external onlyOwner {
        if (t > MAX_DRIFT_TICKS) revert BadConfig();
        maxDriftTicksPerDay = t;
        emit ConfigChanged();
    }

    function setMaxOpen(uint256 m0, uint256 m1) external onlyOwner {
        maxOpen0 = m0;
        maxOpen1 = m1;
        emit ConfigChanged();
    }

    function setMinAmounts(uint256 m0, uint256 m1) external onlyOwner {
        minAmount0 = m0;
        minAmount1 = m1;
        emit ConfigChanged();
    }

    /// @notice owner or keeper can pause (new orders, trailing); only the owner can unpause.
    function setPaused(bool p) external {
        if (msg.sender != owner && !(p && msg.sender == keeper)) revert NotOwner();
        paused = p;
        emit ConfigChanged();
    }

    function transferOwnership(address n) external onlyOwner {
        pendingOwner = n;
        emit OwnershipTransferStarted(owner, n);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    function claimProtocolFees(address to) external nonReentrant returns (uint256 a0, uint256 a1) {
        if (msg.sender != feeRecipient) revert NotOwner();
        (a0, a1) = (protocol0, protocol1);
        protocol0 = 0;
        protocol1 = 0;
        if (a0 > 0) _send(currency0, to, a0);
        if (a1 > 0) _send(currency1, to, a1);
        emit ProtocolFeesClaimed(to, a0, a1);
    }

    // ================================================================== views

    function ordersOf(address user) external view returns (uint256[] memory) { return _ordersOf[user]; }

    function getOrder(uint256 id) external view returns (Order memory) { return orders[id]; }

    function sqrtPrice() public view returns (uint160 sp, int24 tick) { return _slot0(); }

    /// @notice true once the order is 100% output token (settle() would succeed)
    function isFilled(uint256 id) public view returns (bool) {
        Order storage o = orders[id];
        if (o.status != Status.Open) return false;
        (, int24 tick) = _slot0();
        return o.sell0 ? tick >= o.upper : tick < o.lower;
    }

    /// @notice What cancel() would return now (principal at the current price + fees net of the perf fee + owed).
    function orderValue(uint256 id) external view returns (uint256 a0, uint256 a1) {
        Order storage o = orders[id];
        (a0, a1) = (o.owed0, o.owed1);
        if (o.status != Status.Open || o.liquidity == 0) return (a0, a1);
        (uint160 sp,) = _slot0();
        (uint256 p0, uint256 p1) = LiquidityAmounts.getAmountsForLiquidity(
            sp, TickMath.getSqrtPriceAtTick(o.lower), TickMath.getSqrtPriceAtTick(o.upper), o.liquidity
        );
        (uint256 f0, uint256 f1) = pendingFees(id);
        a0 += p0 + f0 - f0 * o.perfFeeBps / 10_000;
        a1 += p1 + f1 - f1 * o.perfFeeBps / 10_000;
    }

    /// @notice uncollected LP fees of an open order (gross, before the perf fee)
    function pendingFees(uint256 id) public view returns (uint256 f0, uint256 f1) {
        Order storage o = orders[id];
        if (o.liquidity == 0) return (0, 0);
        (uint128 liq, uint256 last0, uint256 last1) =
            stateView.getPositionInfo(poolId, address(this), o.lower, o.upper, bytes32(id));
        (uint256 g0, uint256 g1) = stateView.getFeeGrowthInside(poolId, o.lower, o.upper);
        unchecked {
            f0 = FullMath.mulDiv(g0 - last0, liq, 1 << 128);
            f1 = FullMath.mulDiv(g1 - last1, liq, 1 << 128);
        }
    }

    // ================================================================== internals

    function _slot0() internal view returns (uint160 sp, int24 tick) {
        (sp, tick,,) = stateView.getSlot0(poolId);
    }

    /// @dev band aligned, non-empty, inside usable ticks, and entirely on the input side of the current price
    ///      (v4: tick < lower => all token0; tick >= upper => all token1)
    function _checkBand(bool sell0, int24 lower, int24 upper, int24 tick) internal view {
        if (lower >= upper || lower % tickSpacing != 0 || upper % tickSpacing != 0) revert BadRange();
        if (lower < TickMath.minUsableTick(tickSpacing) || upper > TickMath.maxUsableTick(tickSpacing)) revert BadRange();
        if (sell0 ? tick >= lower : tick < upper) revert BadRange();
    }

    /// @dev widen the live observation window by `tick`, or start a new one if it is older than maxObsAge
    function _observe(int24 tick) internal {
        Obs memory w = obs;
        if (block.timestamp > w.start + maxObsAge) {
            obs = Obs(tick, tick, uint64(block.timestamp));
            emit ObservationWindow(tick, uint64(block.timestamp));
        } else if (tick < w.low) {
            obs.low = tick;
        } else if (tick > w.high) {
            obs.high = tick;
        }
    }

    function _settle(uint256 id) internal returns (bool) {
        if (!isFilled(id)) return false;
        Order storage o = orders[id];
        _release(o);
        _removeAll(id, o);
        o.status = Status.Filled;
        emit OrderSettled(id, msg.sender, o.owed0, o.owed1);
        return true;
    }

    /// @dev put the order's whole input-token balance into [lower, upper); leftover dust stays owed to it
    function _deploy(uint256 id, Order storage o, int24 lower, int24 upper) internal {
        uint160 sl = TickMath.getSqrtPriceAtTick(lower);
        uint160 su = TickMath.getSqrtPriceAtTick(upper);
        uint256 avail = o.sell0 ? o.owed0 : o.owed1;
        uint128 liq = o.sell0
            ? LiquidityAmounts.getLiquidityForAmount0(sl, su, avail)
            : LiquidityAmounts.getLiquidityForAmount1(sl, su, avail);
        liq -= liq / 1_000_000; // pool rounds amounts up; stay below what the order holds
        if (liq <= MIN_LIQUIDITY) revert TooSmall();
        (int256 delta,) = _modify(lower, upper, bytes32(id), int256(uint256(liq)));
        int128 d0 = int128(delta >> 128);
        int128 d1 = int128(delta);
        // adding liquidity only costs: never more than the order holds, never the other token
        uint256 paid = uint256(uint128(-(o.sell0 ? d0 : d1)));
        if ((o.sell0 ? d1 : d0) != 0 || (o.sell0 ? d0 : d1) > 0 || paid > avail) revert Accounting();
        if (o.sell0) o.owed0 = avail - paid; else o.owed1 = avail - paid;
        o.lower = lower;
        o.upper = upper;
        o.liquidity = liq;
    }

    /// @dev remove all of an order's liquidity; credit principal + fees (minus the perf fee) to the order
    /// @dev an order leaves Open: its input no longer counts against the cap
    function _release(Order storage o) internal {
        if (o.sell0) open0 -= o.amountIn; else open1 -= o.amountIn;
    }

    function _removeAll(uint256 id, Order storage o) internal {
        uint128 liq = o.liquidity;
        if (liq == 0) return;
        o.liquidity = 0;
        (int256 delta, int256 fees) = _modify(o.lower, o.upper, bytes32(id), -int256(uint256(liq)));
        uint256 f0 = _pos(int128(fees >> 128));
        uint256 f1 = _pos(int128(fees));
        uint256 out0 = _pos(int128(delta >> 128)); // principal + fees
        uint256 out1 = _pos(int128(delta));
        uint256 perf0 = f0 * o.perfFeeBps / 10_000;
        uint256 perf1 = f1 * o.perfFeeBps / 10_000;
        protocol0 += perf0;
        protocol1 += perf1;
        o.owed0 += out0 - perf0;
        o.owed1 += out1 - perf1;
        if (f0 + f1 > 0) emit FeesCollected(id, f0, f1, perf0, perf1);
    }

    function _payOut(uint256 id, Order storage o, address to) internal returns (uint256 a0, uint256 a1) {
        (a0, a1) = (o.owed0, o.owed1);
        o.owed0 = 0;
        o.owed1 = 0;
        o.status = Status.Closed;
        if (a0 > 0) _send(currency0, to, a0);
        if (a1 > 0) _send(currency1, to, a1);
        emit OrderClosed(id, to, a0, a1);
    }

    function _modify(int24 l, int24 u, bytes32 salt, int256 liqDelta) internal returns (int256 delta, int256 fees) {
        _inUnlock = true;
        bytes memory r = poolManager.unlock(abi.encode(l, u, salt, liqDelta));
        _inUnlock = false;
        (delta, fees) = abi.decode(r, (int256, int256));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager) || !_inUnlock) revert BadCallback();
        (int24 l, int24 u, bytes32 salt, int256 liqDelta) = abi.decode(data, (int24, int24, bytes32, int256));
        (int256 delta, int256 fees) = poolManager.modifyLiquidity(
            PoolKey(currency0, currency1, fee, tickSpacing, address(0)), ModifyLiquidityParams(l, u, liqDelta, salt), ""
        );
        _settleOne(currency0, int128(delta >> 128));
        _settleOne(currency1, int128(delta));
        return abi.encode(delta, fees);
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

    function _send(address t, address to, uint256 v) internal {
        bool ok;
        bytes memory r;
        if (t == address(0)) (ok,) = to.call{value: v}("");
        else (ok, r) = t.call(abi.encodeCall(IERC20.transfer, (to, v)));
        if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert TransferFailed();
    }

    function _pos(int128 a) internal pure returns (uint256) {
        return a > 0 ? uint256(uint128(a)) : 0;
    }
}
