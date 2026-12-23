// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FullMath} from "../src/lib/FullMath.sol";
import {TickMath} from "../src/lib/TickMath.sol";
import {IERC20} from "../src/interfaces/IUniswapV3.sol";
import {PoolKey, SwapParams, IPoolManager, IUnlockCallback, IStateView} from "../src/interfaces/IUniswapV4.sol";

/// @dev the parts of a Pactolus two-sided vault (V4, V6, V7) this contract uses
interface IPactolusVault {
    function currency0() external view returns (address);
    function currency1() external view returns (address);
    function fee() external view returns (uint24);
    function tickSpacing() external view returns (int24);
    function poolId() external view returns (bytes32);
    function refSqrtPriceX96() external view returns (uint160);
    function refUpdatedAt() external view returns (uint64);
    function maxRefAge() external view returns (uint32);
    function maxDeviationBps() external view returns (uint16);
    function keeper() external view returns (address);
    function withdraw(uint256 shares, uint256 amount0Min, uint256 amount1Min, address to)
        external returns (uint256, uint256);
    function transfer(address to, uint256 v) external returns (bool);
    function transferFrom(address from, address to, uint256 v) external returns (bool);
}

/// @title PactolusExitsV8
/// @notice Same as PactolusExits, and also works for V8 vaults on hooked pools (reads the vault's hooks()).
/// @notice Stop-loss / take-profit for Pactolus vault shares. You park shares here with a lower and/or upper price;
///         once the price has been past one of them, the shares are withdrawn and the other token is swapped into
///         the token you chose, and everything is sent to you. Cancel any time to get the shares back.
///
///         Against price pushes:
///         - the trigger is the vault's keeper reference price past the line. The reference can only step toward
///           the pool price by a small amount per interval (maxRefStepBps per minRefInterval), so it crosses only
///           when the pool has stayed there, not for one block. The pool price itself decides nothing;
///         - only the vault's keeper can arm, disarm and fire (an outsider could wrap them in its own pool pushes);
///           fire needs ARM_DELAY since arm and the reference still past the line; an arm not fired within
///           FIRE_WINDOW after that expires and must be armed again;
///         - at fire the pool must be within the vault's deviation band of the reference AND not worse than the
///           reference by more than FIRE_BAND_BPS in the exit's direction; the swap is limited to `slippageBps`
///           beyond the reference; what can't be swapped inside that limit is paid out as it is.
///         The contract holds no funds between transactions except the parked shares.
contract PactolusExitsV8 is IUnlockCallback {
    struct Order {
        address owner;
        address vault;
        uint256 shares;
        uint160 lowerSqrtPriceX96; // exit when the price (token1 per token0) is at or below this; 0 = off
        uint160 upperSqrtPriceX96; // exit when the price is at or above this; 0 = off
        bool toToken1;             // exit into currency1 (true) or currency0 (false)
        uint16 slippageBps;
        uint64 armedAt;
    }

    IPoolManager public immutable poolManager;
    IStateView public immutable stateView;
    Order[] public orders;
    mapping(address => uint256[]) internal _ordersOf;

    uint32 public constant ARM_DELAY = 5 minutes;
    uint32 public constant FIRE_WINDOW = 15 minutes; // an arm not fired within ARM_DELAY + this expires
    uint16 public constant FIRE_BAND_BPS = 10;       // at fire the pool may not be worse than the reference by more
                                                     // than this (sqrt price, ~0.2% in price) in the exit direction
    uint16 public constant MAX_SLIPPAGE_BPS = 500;
    uint256 private constant Q96 = 1 << 96;

    uint256 private _lock = 1;
    address private _swapVault;

    event Placed(uint256 indexed id, address indexed owner, address indexed vault, uint256 shares);
    event Updated(uint256 indexed id);
    event Cancelled(uint256 indexed id);
    event Armed(uint256 indexed id);
    event Disarmed(uint256 indexed id);
    event Fired(uint256 indexed id, address indexed owner, bool lower, uint256 amount0, uint256 amount1);

    error Locked();
    error NotOwner();
    error BadOrder();
    error NotTriggered();
    error StillTriggered();
    error NotArmed();
    error NotKeeper();
    error TooSoon();
    error PriceDeviation();
    error BadCallback();
    error TransferFailed();

    modifier nonReentrant() {
        if (_lock != 1) revert Locked();
        _lock = 2;
        _;
        _lock = 1;
    }

    constructor(IPoolManager pm, IStateView sv) { (poolManager, stateView) = (pm, sv); }

    receive() external payable {}

    // ------------------------------------------------------------------ owner of an order
    function place(address vault, uint256 shares, uint160 lowerSqrtP, uint160 upperSqrtP, bool toToken1, uint16 slippageBps)
        external nonReentrant returns (uint256 id)
    {
        _check(lowerSqrtP, upperSqrtP, slippageBps);
        if (shares == 0) revert BadOrder();
        if (!IPactolusVault(vault).transferFrom(msg.sender, address(this), shares)) revert TransferFailed();
        id = orders.length;
        orders.push(Order(msg.sender, vault, shares, lowerSqrtP, upperSqrtP, toToken1, slippageBps, 0));
        _ordersOf[msg.sender].push(id);
        emit Placed(id, msg.sender, vault, shares);
    }

    function update(uint256 id, uint160 lowerSqrtP, uint160 upperSqrtP, bool toToken1, uint16 slippageBps) external {
        Order storage o = _own(id);
        _check(lowerSqrtP, upperSqrtP, slippageBps);
        (o.lowerSqrtPriceX96, o.upperSqrtPriceX96, o.toToken1, o.slippageBps, o.armedAt) =
            (lowerSqrtP, upperSqrtP, toToken1, slippageBps, 0);
        emit Updated(id);
    }

    function cancel(uint256 id) external nonReentrant {
        Order storage o = _own(id);
        uint256 s = o.shares;
        o.shares = 0;
        if (!IPactolusVault(o.vault).transfer(o.owner, s)) revert TransferFailed();
        emit Cancelled(id);
    }

    // ------------------------------------------------------------------ anyone (the keeper)
    /// @return 0 = not triggered, 1 = lower line, 2 = upper line
    function triggered(uint256 id) public view returns (uint8) {
        Order storage o = orders[id];
        if (o.shares == 0) return 0;
        IPactolusVault v = IPactolusVault(o.vault);
        if (block.timestamp > v.refUpdatedAt() + v.maxRefAge()) return 0; // stale reference: never trigger
        // the keeper's slow reference only: a pool price can be pushed inside one transaction, so it decides nothing
        uint160 ref = v.refSqrtPriceX96();
        uint160 lo = o.lowerSqrtPriceX96;
        uint160 hi = o.upperSqrtPriceX96;
        if (lo != 0 && ref <= lo) return 1;
        if (hi != 0 && ref >= hi) return 2;
        return 0;
    }

    /// @dev arm / disarm / fire: only the order's vault keeper (an outsider could wrap them in its own pool pushes)
    function _onlyKeeper(Order storage o) internal view {
        if (msg.sender != IPactolusVault(o.vault).keeper()) revert NotKeeper();
    }

    function _expired(Order storage o) internal view returns (bool) {
        return o.armedAt != 0 && block.timestamp > uint256(o.armedAt) + ARM_DELAY + FIRE_WINDOW;
    }

    function arm(uint256 id) external {
        Order storage o = orders[id];
        _onlyKeeper(o);
        if ((o.armedAt != 0 && !_expired(o)) || triggered(id) == 0) revert NotTriggered();
        o.armedAt = uint64(block.timestamp);
        emit Armed(id);
    }

    function disarm(uint256 id) external {
        Order storage o = orders[id];
        _onlyKeeper(o);
        if (o.armedAt == 0) revert NotArmed();
        if (triggered(id) != 0 && !_expired(o)) revert StillTriggered();
        o.armedAt = 0;
        emit Disarmed(id);
    }

    function fire(uint256 id) external nonReentrant returns (uint256 out0, uint256 out1) {
        Order storage o = orders[id];
        _onlyKeeper(o);
        if (o.armedAt == 0 || _expired(o)) revert NotArmed();
        if (block.timestamp < o.armedAt + ARM_DELAY) revert TooSoon();
        uint8 side = triggered(id);
        if (side == 0) revert NotTriggered();
        IPactolusVault v = IPactolusVault(o.vault);
        uint160 ref = v.refSqrtPriceX96();
        (uint160 pool,,,) = stateView.getSlot0(v.poolId());
        if (!_within(ref, pool, v.maxDeviationBps())) revert PriceDeviation();
        // and not pushed against the order: selling token0 (exit to token1) needs the pool not below the reference,
        // selling token1 needs it not above (within FIRE_BAND_BPS)
        if (o.toToken1 ? uint256(pool) * 10_000 < uint256(ref) * (10_000 - FIRE_BAND_BPS)
                       : uint256(pool) * 10_000 > uint256(ref) * (10_000 + FIRE_BAND_BPS)) revert PriceDeviation();

        (address owner_, uint256 shares, bool toToken1, uint16 slip) = (o.owner, o.shares, o.toToken1, o.slippageBps);
        o.shares = 0;
        o.armedAt = 0;
        address c0 = v.currency0();
        address c1 = v.currency1();
        uint256 b0 = _bal(c0);
        uint256 b1 = _bal(c1);
        v.withdraw(shares, 0, 0, address(this));
        uint256 got0 = _bal(c0) - b0;
        uint256 got1 = _bal(c1) - b1;

        uint256 amountIn = toToken1 ? got0 : got1;
        if (amountIn > 0) {
            uint256 x = uint256(slip) * 1e14;
            uint256 lim = uint256(ref) * _isqrt((toToken1 ? 1e18 - x : 1e18 + x) * 1e18) / 1e18;
            if (lim <= TickMath.MIN_SQRT_PRICE) lim = TickMath.MIN_SQRT_PRICE + 1;
            if (lim >= TickMath.MAX_SQRT_PRICE) lim = TickMath.MAX_SQRT_PRICE - 1;
            PoolKey memory key = PoolKey(c0, c1, v.fee(), v.tickSpacing(), _hooksOf(address(v)));
            if (keccak256(abi.encode(key)) != v.poolId()) revert BadCallback();
            // V8: some hooks reject a swap that stops at the limit before filling; try 1/1, 1/2, 1/4, then pay out as is
            _swapVault = address(v);
            for (uint256 i; i < 3 && amountIn > 0; i++) {
                try poolManager.unlock(abi.encode(key, toToken1, amountIn, uint160(lim))) { break; }
                catch { amountIn /= 2; }
            }
            _swapVault = address(0);
        }
        out0 = _bal(c0) - b0;
        out1 = _bal(c1) - b1;
        if (out0 > 0) _send(c0, owner_, out0);
        if (out1 > 0) _send(c1, owner_, out1);
        emit Fired(id, owner_, side == 1, out0, out1);
    }

    // ------------------------------------------------------------------ views
    function orderCount() external view returns (uint256) { return orders.length; }
    function ordersOf(address owner_) external view returns (uint256[] memory) { return _ordersOf[owner_]; }

    // ------------------------------------------------------------------ swap
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager) || _swapVault == address(0)) revert BadCallback();
        (PoolKey memory key, bool zeroForOne, uint256 amountIn, uint160 lim) =
            abi.decode(data, (PoolKey, bool, uint256, uint160));
        int256 delta = poolManager.swap(key, SwapParams(zeroForOne, -int256(amountIn), lim), "");
        _settle(key.currency0, int128(delta >> 128));
        _settle(key.currency1, int128(delta));
        return "";
    }

    function _settle(address c, int128 amt) internal {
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
    function _own(uint256 id) internal view returns (Order storage o) {
        o = orders[id];
        if (o.owner != msg.sender) revert NotOwner();
        if (o.shares == 0) revert BadOrder();
    }

    function _check(uint160 lo, uint160 hi, uint16 slip) internal pure {
        if ((lo == 0 && hi == 0) || (lo != 0 && hi != 0 && lo >= hi) || slip == 0 || slip > MAX_SLIPPAGE_BPS) {
            revert BadOrder();
        }
    }

    function _within(uint160 a, uint160 b, uint16 bps) internal pure returns (bool) {
        uint256 r = FullMath.mulDiv(b, Q96, a);
        if (r > 2 * Q96) return false;
        r = FullMath.mulDiv(r, r, Q96);
        uint256 dev = Q96 * bps / 10_000;
        return r <= Q96 + dev && r >= Q96 - dev;
    }

    /// @dev V8 vaults expose their pool's hook; older vaults have none (hookless pools)
    function _hooksOf(address v) internal view returns (address h) {
        (bool ok, bytes memory r) = v.staticcall(abi.encodeWithSignature("hooks()"));
        if (ok && r.length == 32) h = abi.decode(r, (address));
    }

    function _isqrt(uint256 y) internal pure returns (uint256 z) {
        if (y < 4) return y == 0 ? 0 : 1;
        z = y;
        uint256 x = y / 2 + 1;
        while (x < z) { z = x; x = (y / x + x) / 2; }
    }

    function _bal(address c) internal view returns (uint256) {
        return c == address(0) ? address(this).balance : IERC20(c).balanceOf(address(this));
    }

    function _send(address t, address to, uint256 v) internal {
        bool ok;
        bytes memory r;
        if (t == address(0)) (ok,) = to.call{value: v}("");
        else (ok, r) = t.call(abi.encodeCall(IERC20.transfer, (to, v)));
        if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert TransferFailed();
    }
}
