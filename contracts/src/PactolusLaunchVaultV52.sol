// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {TickMath} from "./lib/TickMath.sol";
import {FullMath} from "./lib/FullMath.sol";
import {LiquidityAmounts} from "./lib/LiquidityAmounts.sol";
import {IERC20} from "./interfaces/IUniswapV3.sol";
import {PoolKey, ModifyLiquidityParams, IPoolManager, IUnlockCallback, IStateView} from "./interfaces/IUniswapV4.sol";

/// @title PactolusLaunchVaultV52
/// @notice Single-sided liquidity for one Uniswap v4 pool (EIP-1167 clone of PactolusFactoryV52). The vault starts
///         holding one token on one side of the price, with no swap and no oracle:
///         - side 0 holds currency0 in a range above the tick (sold as the price rises);
///         - side 1 holds currency1 in a range below the tick (sold as currency1's price rises, i.e. the tick falls).
///
///         Four modes, chosen at creation:
///         - FIXED: the range stays where it was set. If the price passes it and comes back, it trades back.
///         - LOCK:  like FIXED, but once the range is fully converted anyone may call `close()`: the position is
///                  removed and the proceeds are kept, so a price coming back cannot trade them back.
///         - TRAIL: the range follows the held token's price UP (see `trail()`); what was sold stays in the vault.
///         - GROW:  like TRAIL, and the proceeds are put to work in a second range on the other side of the price,
///                  so the vault sells above and buys back below: it grows into a two-sided pool around the price.
///
///         Ranges only ever move in the direction in which the held token's price rises, never back, so a dump
///         cannot drag a sell range down to a cheaper level. Deposits are pro-rata to holdings (a pushed price only
///         overcharges the depositor); withdraw returns your share of both ranges and of the idle balance, always.
///         Fees: performanceFeeBps of swap fees, creatorShareBps of that to the creator, the rest to feeRecipient.
contract PactolusLaunchVaultV52 is IUnlockCallback {
    // ------------------------------------------------------------------ ERC20 shares
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    // ------------------------------------------------------------------ config
    bool public initialized;
    IPoolManager public poolManager;
    IStateView public stateView;
    bytes32 public poolId;
    address public currency0; // address(0) = native HYPE
    address public currency1;
    uint24 public fee;
    int24 public tickSpacing;
    address public hooks;
    uint8 public side;        // 0: holds currency0 above the price; 1: holds currency1 below it
    uint8 public mode;        // FIXED, LOCK, TRAIL, GROW
    int24 public width;       // range width in ticks, kept when ranges move
    uint16 public performanceFeeBps;
    address public creator;
    uint16 public creatorShareBps;
    address public launcher;  // who opened the vault: may always fund it, cap or not (it is their own token)

    // ------------------------------------------------------------------ state
    int24 public lower;       // sell range (salt 0): holds the side token beyond the price
    int24 public upper;
    int24 public buyLower;    // GROW only (salt 1): the other token on the other side of the price
    int24 public buyUpper;
    bool public closed;       // LOCK: proceeds taken out of the pool for good
    address public owner;
    address public pendingOwner;
    address public feeRecipient;
    uint256 public maxTotalSupply;
    bool public paused;
    uint256 public owed0;
    uint256 public owed1;
    uint256 public creatorOwed0;
    uint256 public creatorOwed1;

    uint8 private _lock;
    bool private _inUnlock;

    uint8 public constant FIXED = 0;
    uint8 public constant LOCK = 1;
    uint8 public constant TRAIL = 2;
    uint8 public constant GROW = 3;
    uint16 public constant MAX_PERF_FEE = 2000;
    uint256 private constant MIN_SHARES = 1000;
    bytes32 private constant SELL = bytes32(0);
    bytes32 private constant BUY = bytes32(uint256(1));

    struct Init {
        IPoolManager poolManager;
        IStateView stateView;
        PoolKey key;
        uint8 side;
        uint8 mode;
        int24 lower;
        int24 upper;
        address owner;
        address feeRecipient;
        address creator;
        address launcher;
        uint16 creatorShareBps;
        uint16 perfFeeBps;
        uint256 cap;
        string name;
        string symbol;
    }

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event Deposit(address indexed sender, address indexed to, uint256 shares, uint256 amount0, uint256 amount1);
    event Withdraw(address indexed sender, address indexed to, uint256 shares, uint256 amount0, uint256 amount1);
    event FeesEarned(uint256 fees0, uint256 fees1, uint256 perf0, uint256 perf1);
    event FeesClaimed(address indexed to, uint256 amount0, uint256 amount1);
    event ConfigChanged();
    event OwnershipTransferred(address indexed from, address indexed to);
    event Trailed(int24 lower, int24 upper, int24 buyLower, int24 buyUpper);
    event Closed(uint256 amount0, uint256 amount1);

    error Locked();
    error NotOwner();
    error IsPaused();
    error ZeroShares();
    error CapExceeded();
    error Slippage();
    error PriceMoved();
    error WrongSide();
    error NotDue();
    error BadCallback();
    error BadConfig();
    error BadValue();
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

    constructor() { initialized = true; }

    function initialize(Init calldata p) external {
        if (initialized) revert BadConfig();
        initialized = true;
        int24 ts = p.key.tickSpacing;
        if (p.perfFeeBps > MAX_PERF_FEE || p.creatorShareBps > 10_000 || p.key.currency0 >= p.key.currency1
            || p.owner == address(0) || p.feeRecipient == address(0) || p.side > 1 || p.mode > GROW || ts <= 0
            || p.lower >= p.upper || p.lower < TickMath.MIN_TICK || p.upper > TickMath.MAX_TICK
            || p.lower % ts != 0 || p.upper % ts != 0) revert BadConfig();
        _lock = 1;
        poolManager = p.poolManager;
        stateView = p.stateView;
        poolId = keccak256(abi.encode(p.key));
        (currency0, currency1, fee, tickSpacing, hooks) =
            (p.key.currency0, p.key.currency1, p.key.fee, p.key.tickSpacing, p.key.hooks);
        (side, mode, lower, upper, width) = (p.side, p.mode, p.lower, p.upper, p.upper - p.lower);
        (, int24 tick) = sqrtPrice();
        if (p.side == 0 ? tick >= p.lower : tick < p.upper) revert WrongSide();
        (owner, feeRecipient) = (p.owner, p.feeRecipient);
        (creator, creatorShareBps) = (p.creator, p.creator == address(0) ? 0 : p.creatorShareBps);
        launcher = p.launcher;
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

    /// @notice True in TRAIL and GROW (the site reads this to label the vault).
    function trailing() external view returns (bool) { return mode >= TRAIL; }

    function positionLiquidity() public view returns (uint128) { return _liq(lower, upper, SELL); }
    function buyLiquidity() public view returns (uint128) { return _liq(buyLower, buyUpper, BUY); }

    function pendingFees() public view returns (uint256 f0, uint256 f1) {
        (f0, f1) = _pendingFees(lower, upper, SELL);
        (uint256 g0, uint256 g1) = _pendingFees(buyLower, buyUpper, BUY);
        (f0, f1) = (f0 + g0, f1 + g1);
    }

    function getTotalAmounts() public view returns (uint256 total0, uint256 total1) {
        (uint256 p0, uint256 p1) = _principal();
        (uint256 f0, uint256 f1) = pendingFees();
        total0 = _bal(currency0) + p0 + f0 - f0 * performanceFeeBps / 10_000;
        total1 = _bal(currency1) + p1 + f1 - f1 * performanceFeeBps / 10_000;
    }

    /// @notice TRAIL/GROW: the price has moved a quarter of the way into the sell range (or past it).
    function trailDue() public view returns (bool) {
        if (mode < TRAIL || paused) return false;
        (, int24 tick) = sqrtPrice();
        return side == 0 ? tick >= lower + width / 4 : tick < upper - width / 4;
    }

    /// @notice LOCK: the sell range is fully converted and not closed yet.
    function closeDue() public view returns (bool) {
        if (mode != LOCK || closed || positionLiquidity() == 0) return false;
        (, int24 tick) = sqrtPrice();
        return side == 0 ? tick >= upper : tick < lower;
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
        _realiseFees();
        (uint160 sqrtP0, int24 tick) = sqrtPrice();

        uint256 supply = totalSupply;
        if (supply == 0) {
            if (side == 0 ? (tick >= lower || amount1Max != 0) : (tick < upper || amount0Max != 0)) revert WrongSide();
            (amount0, amount1) = (amount0Max, amount1Max);
            shares = side == 0 ? amount0 : amount1;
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
        if (msg.sender != launcher && totalSupply + shares > maxTotalSupply) revert CapExceeded();

        if (currency0 != address(0) && amount0 > 0) _pull(currency0, amount0);
        if (amount1 > 0) _pull(currency1, amount1);
        _mint(to, shares);
        if (currency0 == address(0) && msg.value > amount0) _send(address(0), msg.sender, msg.value - amount0);

        _addAll();
        (uint160 sqrtP1,) = sqrtPrice();
        if (sqrtP1 != sqrtP0) revert PriceMoved();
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
        (uint256 a0, uint256 a1) = _withdrawShare(lower, upper, SELL, shares, supply);
        (uint256 b0, uint256 b1) = _withdrawShare(buyLower, buyUpper, BUY, shares, supply);
        amount0 += a0 + b0;
        amount1 += a1 + b1;
        if (amount0 < amount0Min || amount1 < amount1Min) revert Slippage();
        if (amount0 > 0) _send(currency0, to, amount0);
        if (amount1 > 0) _send(currency1, to, amount1);
        emit Withdraw(msg.sender, to, shares, amount0, amount1);
    }

    function compound() external nonReentrant {
        if (paused) revert IsPaused();
        _realiseFees();
        _addAll();
    }

    /// @notice TRAIL/GROW, anyone, when `trailDue()`: re-place the unsold side token right beyond the price (same
    ///         width), in the direction its price rises, never back. GROW also re-places the proceeds in a range
    ///         right on the other side of the price.
    function trail() external nonReentrant {
        if (!trailDue()) revert NotDue();
        (, int24 tick) = sqrtPrice();
        int24 c = _floor(tick);
        int24 ts = tickSpacing;
        int24 l;
        int24 u;
        if (side == 0) { l = c + ts; u = l + width; if (l <= lower || u > TickMath.MAX_TICK) revert NotDue(); }
        else { u = c; l = u - width; if (u >= upper || l < TickMath.MIN_TICK) revert NotDue(); }
        _removeAll(lower, upper, SELL);
        _removeAll(buyLower, buyUpper, BUY);
        (lower, upper) = (l, u);
        if (mode == GROW) {
            // the proceeds sit on the other side of the price: currency1 below for side 0, currency0 above for side 1
            (int24 bl, int24 bu) = side == 0 ? (c - width, c) : (c + ts, c + ts + width);
            if (bl < TickMath.MIN_TICK || bu > TickMath.MAX_TICK) (bl, bu) = (int24(0), int24(0));
            (buyLower, buyUpper) = (bl, bu);
        }
        _addAll();
        emit Trailed(lower, upper, buyLower, buyUpper);
    }

    /// @notice LOCK, anyone, when `closeDue()`: take the fully converted position out of the pool for good.
    function close() external nonReentrant {
        if (!closeDue()) revert NotDue();
        _removeAll(lower, upper, SELL);
        closed = true;
        emit Closed(_bal(currency0), _bal(currency1));
    }

    function claimFees() external nonReentrant returns (uint256 a0, uint256 a1) {
        (a0, a1) = (owed0, owed1);
        (owed0, owed1) = (0, 0);
        if (a0 > 0) _send(currency0, feeRecipient, a0);
        if (a1 > 0) _send(currency1, feeRecipient, a1);
        emit FeesClaimed(feeRecipient, a0, a1);
    }

    function claimCreatorFees() external nonReentrant returns (uint256 a0, uint256 a1) {
        (a0, a1) = (creatorOwed0, creatorOwed1);
        (creatorOwed0, creatorOwed1) = (0, 0);
        if (a0 > 0) _send(currency0, creator, a0);
        if (a1 > 0) _send(currency1, creator, a1);
        emit FeesClaimed(creator, a0, a1);
    }

    // ------------------------------------------------------------------ owner (cannot touch funds)
    function setCap(uint256 cap) external onlyOwner { maxTotalSupply = cap; emit ConfigChanged(); }
    function setPaused(bool p) external onlyOwner { paused = p; emit ConfigChanged(); }

    function setFeeRecipient(address r) external onlyOwner {
        if (r == address(0)) revert BadConfig();
        feeRecipient = r;
        emit ConfigChanged();
    }

    function transferOwnership(address o) external onlyOwner { pendingOwner = o; }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        emit OwnershipTransferred(owner, msg.sender);
        (owner, pendingOwner) = (msg.sender, address(0));
    }

    // ------------------------------------------------------------------ v4 flash accounting
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager) || !_inUnlock) revert BadCallback();
        (int24 l, int24 u, bytes32 salt, int256 liqDelta) = abi.decode(data, (int24, int24, bytes32, int256));
        (int256 delta, int256 fees) = poolManager.modifyLiquidity(poolKey(), ModifyLiquidityParams(l, u, liqDelta, salt), "");
        _settleOne(currency0, int128(delta >> 128));
        _settleOne(currency1, int128(delta));
        return abi.encode(delta, fees);
    }

    function _modify(int24 l, int24 u, bytes32 salt, int256 liqDelta) internal returns (int256 delta, int256 fees) {
        _inUnlock = true;
        (delta, fees) = abi.decode(poolManager.unlock(abi.encode(l, u, salt, liqDelta)), (int256, int256));
        _inUnlock = false;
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

    // ------------------------------------------------------------------ positions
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
        uint128 ls = positionLiquidity();
        uint128 lb = buyLiquidity();
        if (ls > 0) (a0, a1) = _amounts(lower, upper, sp, ls);
        if (lb > 0) {
            (uint256 b0, uint256 b1) = _amounts(buyLower, buyUpper, sp, lb);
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
        (uint256 n0, uint256 n1) = _accrueFees(_pos0(fees), _pos1(fees));
        out0 = _pos0(delta) - _pos0(fees) + FullMath.mulDiv(n0, shares, supply);
        out1 = _pos1(delta) - _pos1(fees) + FullMath.mulDiv(n1, shares, supply);
    }

    function _removeAll(int24 l, int24 u, bytes32 salt) internal {
        uint128 liq = _liq(l, u, salt);
        if (liq == 0) return;
        (, int256 fees) = _modify(l, u, salt, -int256(uint256(liq)));
        _accrueFees(_pos0(fees), _pos1(fees));
    }

    function _realiseFees() internal {
        if (positionLiquidity() > 0) {
            (, int256 fees) = _modify(lower, upper, SELL, 0);
            _accrueFees(_pos0(fees), _pos1(fees));
        }
        if (buyLiquidity() > 0) {
            (, int256 fees) = _modify(buyLower, buyUpper, BUY, 0);
            _accrueFees(_pos0(fees), _pos1(fees));
        }
    }

    /// @dev idle into the sell range first (only its side token fits there), then into the buy range (GROW)
    function _addAll() internal {
        if (closed) return;
        _addTo(lower, upper, SELL);
        if (buyUpper > buyLower) _addTo(buyLower, buyUpper, BUY);
    }

    function _addTo(int24 l, int24 u, bytes32 salt) internal {
        (uint160 sp,) = sqrtPrice();
        uint128 liq = LiquidityAmounts.getLiquidityForAmounts(
            sp, TickMath.getSqrtPriceAtTick(l), TickMath.getSqrtPriceAtTick(u), _bal(currency0), _bal(currency1)
        );
        liq -= liq / 100_000;
        if (liq <= 1000) return;
        _modify(l, u, salt, int256(uint256(liq - 1)));
    }

    function _floor(int24 t) internal view returns (int24 c) {
        int24 ts = tickSpacing;
        c = t / ts * ts;
        if (t < 0 && c != t) c -= ts;
    }

    function _accrueFees(uint256 fees0, uint256 fees1) internal returns (uint256 net0, uint256 net1) {
        uint256 p0 = fees0 * performanceFeeBps / 10_000;
        uint256 p1 = fees1 * performanceFeeBps / 10_000;
        uint256 c0 = p0 * creatorShareBps / 10_000;
        uint256 c1 = p1 * creatorShareBps / 10_000;
        (owed0, owed1) = (owed0 + p0 - c0, owed1 + p1 - c1);
        (creatorOwed0, creatorOwed1) = (creatorOwed0 + c0, creatorOwed1 + c1);
        if (fees0 > 0 || fees1 > 0) emit FeesEarned(fees0, fees1, p0, p1);
        return (fees0 - p0, fees1 - p1);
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
