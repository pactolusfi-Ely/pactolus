// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {TickMath} from "./lib/TickMath.sol";
import {FullMath} from "./lib/FullMath.sol";
import {LiquidityAmounts} from "./lib/LiquidityAmounts.sol";
import {IERC20} from "./interfaces/IUniswapV3.sol";
import {PoolKey, ModifyLiquidityParams, IPoolManager, IUnlockCallback, IStateView} from "./interfaces/IUniswapV4.sol";

/// @title PactolusLaunchVault
/// @dev Anyone can open one through the factory and fund it at once (the launcher is exempt from the deposit cap);
///      other depositors are held to the cap, which stays 0 until Pactolus has reviewed the vault.
/// @notice Single-sided liquidity for one Uniswap v4 pool, deployed as an EIP-1167 clone by PactolusFactoryV5.
///
///         The vault holds ONE position on one side of the price, set once at creation and never moved:
///         - side 0: holds currency0, range above the current tick (it sells currency0 as the price rises);
///         - side 1: holds currency1, range below the current tick (it sells currency1 as the price falls).
///         A token launch puts the launched token on its side (a sell wall that only sells into buyers); a buy wall
///         puts the quote token on its side (it buys the token on the way down).
///
///         No swaps, no keeper, no price oracle:
///         - deposits are pro-rata to what the vault holds (while nothing has traded yet that is the side token
///           alone); a pro-rata deposit cannot be gamed by moving the pool price, because a liquidity position's
///           holdings at its own price are worth the least there, so any pushed state only overcharges the attacker;
///         - the range never moves toward a falling price, so a dump cannot drag a sell wall down to a cheaper
///           level. With `trailing` on, it does follow a RISING price: once the price is a quarter of the way into
///           the range, anyone may call `trail()`, which re-places the unsold token just beyond the new price
///           (same width). It only ever moves in the direction that sells higher, never back;
///         - withdraw returns your share of the position and of the idle balance, always, even when paused.
///         Fees: performanceFeeBps of the swap fees earned (fixed at creation), creatorShareBps of that to the
///         creator (claimed by the creator), the rest to feeRecipient. `compound()` (anyone) puts fees back in range.
contract PactolusLaunchVault is IUnlockCallback {
    // ------------------------------------------------------------------ ERC20 shares
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    // ------------------------------------------------------------------ config (set once in initialize)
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
    int24 public lower;
    int24 public upper;
    int24 public width;       // range width in ticks, kept when the range trails
    bool public trailing;     // follow a rising price (see trail())
    uint16 public performanceFeeBps;
    address public creator;        // receives the creator fees (the project, or a PactolusSplit with a partner)
    uint16 public creatorShareBps;
    address public launcher;       // who opened the vault: may always fund it, cap or not (it is their own token)

    // ------------------------------------------------------------------ roles and state
    address public owner;
    address public pendingOwner;
    address public feeRecipient;
    uint256 public maxTotalSupply;
    bool public paused;
    uint256 public owed0;          // performance fee owed to feeRecipient
    uint256 public owed1;
    uint256 public creatorOwed0;   // the creator's part of it
    uint256 public creatorOwed1;

    uint8 private _lock;
    bool private _inUnlock;

    uint16 public constant MAX_PERF_FEE = 2000;
    uint256 private constant MIN_SHARES = 1000;
    bytes32 private constant SALT = bytes32(0);

    struct Init {
        IPoolManager poolManager;
        IStateView stateView;
        PoolKey key;
        uint8 side;
        int24 lower;
        int24 upper;
        bool trailing;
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
    event Trailed(int24 lower, int24 upper, uint128 liquidity);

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

    /// @dev the implementation itself can never be initialised; clones start uninitialised
    constructor() { initialized = true; }

    function initialize(Init calldata p) external {
        if (initialized) revert BadConfig();
        initialized = true;
        int24 ts = p.key.tickSpacing;
        if (p.perfFeeBps > MAX_PERF_FEE || p.creatorShareBps > 10_000 || p.key.currency0 >= p.key.currency1
            || p.owner == address(0) || p.feeRecipient == address(0) || p.side > 1 || ts <= 0
            || p.lower >= p.upper || p.lower < TickMath.MIN_TICK || p.upper > TickMath.MAX_TICK
            || p.lower % ts != 0 || p.upper % ts != 0) revert BadConfig();
        _lock = 1;
        poolManager = p.poolManager;
        stateView = p.stateView;
        poolId = keccak256(abi.encode(p.key));
        (currency0, currency1, fee, tickSpacing, hooks) =
            (p.key.currency0, p.key.currency1, p.key.fee, p.key.tickSpacing, p.key.hooks);
        (side, lower, upper, width, trailing) = (p.side, p.lower, p.upper, p.upper - p.lower, p.trailing);
        (, int24 tick) = sqrtPrice();
        // the range must start entirely on its side of the price, so the first deposit needs only that token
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

    function positionLiquidity() public view returns (uint128 liq) {
        (liq,,) = stateView.getPositionInfo(poolId, address(this), lower, upper, SALT);
    }

    /// @notice Uncollected swap fees in the position, before the performance fee.
    function pendingFees() public view returns (uint256 f0, uint256 f1) {
        (uint128 liq, uint256 last0, uint256 last1) = stateView.getPositionInfo(poolId, address(this), lower, upper, SALT);
        if (liq == 0) return (0, 0);
        (uint256 g0, uint256 g1) = stateView.getFeeGrowthInside(poolId, lower, upper);
        unchecked {
            f0 = FullMath.mulDiv(g0 - last0, liq, 1 << 128);
            f1 = FullMath.mulDiv(g1 - last1, liq, 1 << 128);
        }
    }

    /// @notice Everything depositors own: idle (excluding fees owed) + the position + pending fees net of the cut.
    function getTotalAmounts() public view returns (uint256 total0, uint256 total1) {
        (uint256 p0, uint256 p1) = _principal();
        (uint256 f0, uint256 f1) = pendingFees();
        total0 = _bal(currency0) + p0 + f0 - f0 * performanceFeeBps / 10_000;
        total1 = _bal(currency1) + p1 + f1 - f1 * performanceFeeBps / 10_000;
    }

    // ------------------------------------------------------------------ user actions
    /// @notice First deposit: the side token only. Later: both tokens in the vault's current ratio (while nothing
    ///         has traded that is the side token alone). Unused native HYPE is refunded.
    function deposit(uint256 amount0Max, uint256 amount1Max, uint256 minShares, address to)
        external
        payable
        nonReentrant
        returns (uint256 shares, uint256 amount0, uint256 amount1)
    {
        if (paused) revert IsPaused();
        if (currency0 == address(0) ? msg.value < amount0Max : msg.value != 0) revert BadValue();
        _realiseFees();
        (uint160 sqrtP0,) = sqrtPrice();

        uint256 supply = totalSupply;
        if (supply == 0) {
            // single-sided start: the range is still on its side of the price, so only that token goes in
            (, int24 tick) = sqrtPrice();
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
        // the cap protects other depositors until a vault is reviewed; the launcher funds their own wall freely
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

    /// @notice Burn shares for the same share of the position and of the idle balance. Never paused, no oracle.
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
        uint128 liqShare = uint128(FullMath.mulDiv(positionLiquidity(), shares, supply));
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

    /// @notice Anyone: collect fees and put back into the range whatever fits at the current price.
    function compound() external nonReentrant {
        if (paused) revert IsPaused();
        _realiseFees();
        _addAll();
    }

    /// @notice With `trailing` on: once the price has moved a quarter of the way into the range (or past it), move
    ///         the range so it starts right beyond the current price again, same width, holding all the unsold
    ///         token. What was already sold stays in the vault. Only ever moves the way the held token's price
    ///         rises (side 0: up in ticks; side 1: down), so it never sells cheaper. Anyone may call it.
    function trail() external nonReentrant {
        if (!trailing || paused) revert NotDue();
        (, int24 tick) = sqrtPrice();
        int24 ts = tickSpacing;
        int24 c = tick / ts * ts;
        if (tick < 0 && c != tick) c -= ts;
        int24 l;
        int24 u;
        if (side == 0) {
            if (tick < lower + width / 4) revert NotDue();
            l = c + ts;
            u = l + width;
            if (l <= lower || u > TickMath.MAX_TICK) revert NotDue();
        } else {
            if (tick >= upper - width / 4) revert NotDue();
            u = c;
            l = u - width;
            if (u >= upper || l < TickMath.MIN_TICK) revert NotDue();
        }
        uint128 liq = positionLiquidity();
        if (liq > 0) {
            (, int256 fees) = _modify(-int256(uint256(liq)));
            _accrueFees(_pos0(fees), _pos1(fees));
        }
        (lower, upper) = (l, u);
        _addAll();
        emit Trailed(l, u, positionLiquidity());
    }

    /// @notice True when trail() would move the range now.
    function trailDue() external view returns (bool) {
        if (!trailing || paused) return false;
        (, int24 tick) = sqrtPrice();
        return side == 0 ? tick >= lower + width / 4 : tick < upper - width / 4;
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
        int256 liqDelta = abi.decode(data, (int256));
        (int256 delta, int256 fees) =
            poolManager.modifyLiquidity(poolKey(), ModifyLiquidityParams(lower, upper, liqDelta, SALT), "");
        _settleOne(currency0, int128(delta >> 128));
        _settleOne(currency1, int128(delta));
        return abi.encode(delta, fees);
    }

    function _modify(int256 liqDelta) internal returns (int256 delta, int256 fees) {
        _inUnlock = true;
        (delta, fees) = abi.decode(poolManager.unlock(abi.encode(liqDelta)), (int256, int256));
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

    // ------------------------------------------------------------------ internals
    function _principal() internal view returns (uint256, uint256) {
        uint128 liq = positionLiquidity();
        if (liq == 0) return (0, 0);
        (uint160 sp,) = sqrtPrice();
        return LiquidityAmounts.getAmountsForLiquidity(
            sp, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), liq
        );
    }

    function _realiseFees() internal {
        if (positionLiquidity() == 0) return;
        (, int256 fees) = _modify(0);
        _accrueFees(_pos0(fees), _pos1(fees));
    }

    /// @dev add as much of the idle balance as fits into the range at the current price
    function _addAll() internal {
        (uint160 sp,) = sqrtPrice();
        uint128 liq = LiquidityAmounts.getLiquidityForAmounts(
            sp, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), _bal(currency0), _bal(currency1)
        );
        liq -= liq / 100_000;
        if (liq <= 1000) return;
        _modify(int256(uint256(liq - 1)));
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
