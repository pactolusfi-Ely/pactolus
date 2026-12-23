// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {TickMath} from "../src/lib/TickMath.sol";
import {FullMath} from "../src/lib/FullMath.sol";
import {LiquidityAmounts} from "../src/lib/LiquidityAmounts.sol";
import {IERC20} from "../src/interfaces/IUniswapV3.sol";
import {
    PoolKey, ModifyLiquidityParams, SwapParams, IPoolManager, IUnlockCallback, IStateView
} from "../src/interfaces/IUniswapV4.sol";

/// @title PactolusVault
/// @notice Auto-ranging liquidity vault for one Uniswap v4 pool on Elysium. Depositors get ERC20 shares;
///         a keeper re-centres the single range position as price drifts, and fees compound into it.
///         Uniswap v4 has no on-chain TWAP, so deposits and rebalances are checked against a reference
///         price the keeper posts (max age + max deviation). Withdrawals never depend on it.
contract PactolusVault is IUnlockCallback {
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
    uint16 public maxDeviationBps = 150;  // 1.5% price deviation from reference

    int24 public lower;
    int24 public upper;

    uint16 public constant MAX_PERF_FEE = 2000;
    uint256 private constant MIN_SHARES = 1000;
    uint256 private constant Q96 = 2 ** 96;

    uint256 private _lock = 1;
    bool private _inUnlock;

    // ------------------------------------------------------------------ events / errors
    event Deposit(address indexed sender, address indexed to, uint256 shares, uint256 amount0, uint256 amount1);
    event Withdraw(address indexed sender, address indexed to, uint256 shares, uint256 amount0, uint256 amount1);
    event Rebalance(int24 tick, int24 lower, int24 upper, uint256 total0, uint256 total1);
    event FeesEarned(uint256 fees0, uint256 fees1, uint256 perf0, uint256 perf1);
    event ReferencePrice(uint160 sqrtPriceX96);
    event ConfigChanged();

    error Locked();
    error NotOwner();
    error NotKeeper();
    error IsPaused();
    error ZeroShares();
    error CapExceeded();
    error Slippage();
    error PriceDeviation();
    error StaleReference();
    error BadRange();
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

    modifier onlyKeeper() {
        if (msg.sender != keeper && msg.sender != owner) revert NotKeeper();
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
    }

    constructor(Init memory p) {
        if (p.perfFeeBps > MAX_PERF_FEE || p.key.currency0 >= p.key.currency1) revert BadConfig();
        poolManager = p.poolManager;
        stateView = p.stateView;
        poolId = keccak256(abi.encode(p.key));
        (currency0, currency1, fee, tickSpacing, hooks) =
            (p.key.currency0, p.key.currency1, p.key.fee, p.key.tickSpacing, p.key.hooks);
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

    /// @notice Everything the vault owns: idle balances + position principal + pending fees (net of perf fee).
    function getTotalAmounts() public view returns (uint256 total0, uint256 total1) {
        (uint256 p0, uint256 p1) = _principal();
        (uint256 f0, uint256 f1) = pendingFees();
        total0 = _bal(currency0) + p0 + f0 - f0 * performanceFeeBps / 10_000;
        total1 = _bal(currency1) + p1 + f1 - f1 * performanceFeeBps / 10_000;
    }

    // ------------------------------------------------------------------ user actions
    /// @notice Deposit up to the given amounts in the vault's current ratio. For native HYPE send msg.value
    ///         >= amount0Max; anything unused is refunded.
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

        uint256 supply = totalSupply;
        if (supply == 0) {
            (uint160 sqrtP,) = sqrtPrice();
            uint160 sa = TickMath.getSqrtPriceAtTick(lower);
            uint160 sb = TickMath.getSqrtPriceAtTick(upper);
            uint128 liq = LiquidityAmounts.getLiquidityForAmounts(sqrtP, sa, sb, amount0Max, amount1Max);
            (amount0, amount1) = LiquidityAmounts.getAmountsForLiquidity(sqrtP, sa, sb, liq);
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

        if (currency0 == address(0)) {
            if (msg.value > amount0) _send(address(0), msg.sender, msg.value - amount0);
        } else if (amount0 > 0) {
            _pull(currency0, amount0);
        }
        if (amount1 > 0) _pull(currency1, amount1);

        _mint(to, shares);
        _addAllLiquidity();
        emit Deposit(msg.sender, to, shares, amount0, amount1);
    }

    /// @notice Burn shares for a pro-rata slice of everything the vault owns. Always available, even paused.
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
            (uint256 n0, uint256 n1) = _takePerfFee(_pos0(fees), _pos1(fees));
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

    // ------------------------------------------------------------------ keeper
    function postReferencePrice(uint160 sqrtPriceX96) external onlyKeeper {
        if (sqrtPriceX96 < TickMath.MIN_SQRT_PRICE || sqrtPriceX96 > TickMath.MAX_SQRT_PRICE) revert BadConfig();
        refSqrtPriceX96 = sqrtPriceX96;
        refUpdatedAt = uint64(block.timestamp);
        emit ReferencePrice(sqrtPriceX96);
    }

    /// @notice Move the position to [newLower, newUpper], optionally swapping `swapAmount` (exact input) in the
    ///         pool first so the new range can absorb most funds. Price is checked against the reference
    ///         before and after the swap.
    function rebalance(int24 newLower, int24 newUpper, bool zeroForOne, uint256 swapAmount, uint160 sqrtPriceLimitX96)
        external
        onlyKeeper
        nonReentrant
    {
        if (paused) revert IsPaused();
        _checkRange(newLower, newUpper);
        _checkReference();

        uint128 liq = positionLiquidity();
        if (liq > 0) {
            (, int256 fees) = _modify(-int256(uint256(liq)));
            _takePerfFee(_pos0(fees), _pos1(fees));
        }
        if (swapAmount > 0) {
            if (swapAmount > uint256(uint128(type(int128).max))) revert BadConfig();
            _unlock(abi.encode(uint8(1), abi.encode(zeroForOne, swapAmount, sqrtPriceLimitX96)));
            _checkReference();
        }
        (lower, upper) = (newLower, newUpper);
        _addAllLiquidity();
        (uint256 t0, uint256 t1) = getTotalAmounts();
        (, int24 tick) = sqrtPrice();
        emit Rebalance(tick, newLower, newUpper, t0, t1);
    }

    // ------------------------------------------------------------------ owner
    function setKeeper(address k) external onlyOwner { keeper = k; emit ConfigChanged(); }
    function setFeeRecipient(address r) external onlyOwner { feeRecipient = r; emit ConfigChanged(); }
    function setCap(uint256 cap) external onlyOwner { maxTotalSupply = cap; emit ConfigChanged(); }
    function setPaused(bool p) external onlyOwner { paused = p; emit ConfigChanged(); }

    function setPerformanceFee(uint16 bps) external onlyOwner nonReentrant {
        if (bps > MAX_PERF_FEE) revert BadConfig();
        _realiseFees(); // fees earned so far are charged at the old rate
        performanceFeeBps = bps;
        emit ConfigChanged();
    }

    function setReferenceParams(uint32 maxAge, uint16 maxDevBps) external onlyOwner {
        if (maxAge < 30 || maxAge > 1 days || maxDevBps == 0 || maxDevBps > 2000) revert BadConfig();
        (maxRefAge, maxDeviationBps) = (maxAge, maxDevBps);
        emit ConfigChanged();
    }

    function transferOwnership(address o) external onlyOwner { pendingOwner = o; }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        (owner, pendingOwner) = (pendingOwner, address(0));
        emit ConfigChanged();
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
            if (limit == 0) limit = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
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
        _takePerfFee(_pos0(fees), _pos1(fees));
    }

    function _takePerfFee(uint256 fees0, uint256 fees1) internal returns (uint256 net0, uint256 net1) {
        uint256 p0 = fees0 * performanceFeeBps / 10_000;
        uint256 p1 = fees1 * performanceFeeBps / 10_000;
        if (p0 > 0) _send(currency0, feeRecipient, p0);
        if (p1 > 0) _send(currency1, feeRecipient, p1);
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
        // price ratio = (sqrtP/ref)^2, in Q96
        uint256 r = FullMath.mulDiv(sqrtP, Q96, ref);
        r = FullMath.mulDiv(r, r, Q96);
        uint256 dev = Q96 * maxDeviationBps / 10_000;
        if (r > Q96 + dev || r < Q96 - dev) revert PriceDeviation();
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
        return c == address(0) ? address(this).balance : IERC20(c).balanceOf(address(this));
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
