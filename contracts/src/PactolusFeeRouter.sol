// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FullMath} from "./lib/FullMath.sol";
import {TickMath} from "./lib/TickMath.sol";
import {PoolKey, SwapParams, IPoolManager, IUnlockCallback, IStateView} from "./interfaces/IUniswapV4.sol";
import {PactolusBase} from "./PactolusBase.sol";

interface IFeeVault {
    function claimFees() external returns (uint256, uint256);
}

interface IStakingRewards {
    function notifyReward(address token, uint256 amount) external payable;
    function usdc() external view returns (address);
}

/// @title PactolusFeeRouter
/// @notice The vaults' `feeRecipient`. 100% of the performance fee that reaches it goes to the PCTLS stakers:
///         native HYPE and USDC as they are, other tokens after a guarded swap. No buyback, no treasury share.
///
///         FULLY IMMUTABLE AND PERMISSIONLESS: no owner, no keeper, no pause, no upgrade, no rescue. Everything is
///         fixed at construction (staking contract, conversion routes, caller tip) and every function can be called
///         by anyone. The only places value can go: PactolusStaking, and a small fixed tip to whoever runs a swap.
///
///         Flow (anyone)
///         1. collect(vaults)     calls claimFees() on each vault; the fees land here in the pools' tokens.
///         2. distribute(token)   HYPE / USDC: the whole balance goes to PactolusStaking (streamed over 7 days there).
///         3. poke(token)         records the route's pool price into its slow reference (see below).
///         4. convert(token, ..)  sells a fee token (KNTQ, ICE, ...) on its route, one fixed hookless v4 pool, under
///                                the guards below. The output is HYPE / USDC (then distribute) or another routed token.
///         A token with no route just accumulates here forever (routes cannot be added). New tokens need a new
///         router, and the vaults' feeRecipient pointed at it.
///
///         Swap guards (no trusted price: everything comes from the pool, over time)
///         - Slow reference per route: poke() moves it toward the current pool price, at most REF_STEP_BPS per
///           REF_INTERVAL (0.5% per 30 min). One block of manipulation moves it one small step at most.
///         - Sustained price: a swap needs the last MIN_AGREE pokes in a row (>= 30 min apart) to have found the
///           pool within BAND_BPS of the reference, a reference poked within MAX_REF_AGE, and the pool within
///           BAND_BPS of it right now. A new route therefore needs about an hour of quiet price before its first
///           swap, and swaps stop on their own while the price is moving fast.
///         - Price limit: the swap uses a v4 sqrtPriceLimit at reference -/+ IMPACT_BPS, so no part of it executes
///           worse than that (plus the pool's LP fee); what does not fit stays unswapped.
///         - Size and rate: at most `maxSwap` (fixed per route) per swap, one swap per SWAP_INTERVAL per route.
///         - The caller's minOut can only make a swap stricter. The caller gets tipBps of the output (fixed, <= 0.5%).
///
///         Residual risk: with no outside oracle, someone who moves the pool AND wins the poke slot for many
///         consecutive half-hours (each costing a round trip of swap fees, and undone by any honest poke) can walk
///         the reference and then buy the fee tokens below market. What is exposed is only the not-yet-converted
///         fee tokens of that route, at most maxSwap per 30 minutes; never the stake or rewards already in staking.
///         In normal operation a sandwich can take at most about BAND + IMPACT (~1-2%) of a converted amount.
contract PactolusFeeRouter is PactolusBase, IUnlockCallback {
    IPoolManager public immutable poolManager;
    IStateView public immutable stateView;
    IStakingRewards public immutable staking;
    address public immutable usdc;
    uint16 public immutable tipBps;

    uint32 public constant REF_INTERVAL = 30 minutes;
    uint16 public constant REF_STEP_BPS = 50;
    uint16 public constant BAND_BPS = 100;
    uint16 public constant IMPACT_BPS = 100;
    uint32 public constant MAX_REF_AGE = 2 hours;
    uint8 public constant MIN_AGREE = 2;
    uint32 public constant SWAP_INTERVAL = 30 minutes;
    uint16 public constant MAX_TIP_BPS = 50;
    uint24 public constant MAX_POOL_FEE = 50_000; // 5% (some fee tokens only trade on 2-4% pools)
    uint256 private constant Q96 = 2 ** 96;

    struct Route {
        address currency0;
        address currency1;
        uint24 fee;
        int24 tickSpacing;
        uint160 refSqrtPriceX96;
        uint64 refUpdatedAt;
        uint64 lastSwapAt;
        uint8 agree;       // pokes in a row that found the pool within the band of the reference
        uint256 maxSwap;   // per swap, in tokenIn units
    }

    struct RouteInit {
        address tokenIn;
        PoolKey key;
        uint256 maxSwap;
    }

    mapping(address => Route) public routes; // tokenIn => the pool it is sold on; written once in the constructor
    address[] public routedTokens;

    bool private _inUnlock;

    event Collected(address indexed vault, bool ok);
    event Distributed(address indexed token, uint256 amount);
    event Converted(address indexed tokenIn, address indexed tokenOut, uint256 amountIn, uint256 amountOut, uint256 tip);
    event ReferencePrice(address indexed tokenIn, uint160 sqrtPriceX96, uint8 agree);

    error NotPayout();
    error NoRoute();
    error NotSettled();
    error StaleReference();
    error PriceDeviation();
    error TooSoon();
    error Slippage();
    error BadCallback();
    error ZeroAmount();

    constructor(IPoolManager _pm, IStateView _sv, address _staking, uint16 _tipBps, RouteInit[] memory _routes) {
        if (_staking.code.length == 0 || _tipBps > MAX_TIP_BPS) revert BadConfig();
        (poolManager, stateView, staking, tipBps) = (_pm, _sv, IStakingRewards(_staking), _tipBps);
        usdc = IStakingRewards(_staking).usdc();
        for (uint256 i; i < _routes.length; i++) {
            RouteInit memory ri = _routes[i];
            PoolKey memory k = ri.key;
            // hookless, static fee <= 1%, the token is in the pool, HYPE / USDC are never sold, one route per token
            if (k.hooks != address(0) || k.currency0 >= k.currency1 || k.fee > MAX_POOL_FEE || k.tickSpacing <= 0
                || (ri.tokenIn != k.currency0 && ri.tokenIn != k.currency1) || isPayout(ri.tokenIn)
                || ri.maxSwap == 0 || routes[ri.tokenIn].currency1 != address(0)) revert BadConfig();
            Route memory r = Route(k.currency0, k.currency1, k.fee, k.tickSpacing, 0, uint64(block.timestamp), 0, 0, ri.maxSwap);
            r.refSqrtPriceX96 = _poolPrice(r);
            if (r.refSqrtPriceX96 == 0) revert BadConfig(); // pool must exist
            routes[ri.tokenIn] = r;
            routedTokens.push(ri.tokenIn);
            emit ReferencePrice(ri.tokenIn, r.refSqrtPriceX96, 0);
        }
    }

    receive() external payable {}

    function isPayout(address token) public view returns (bool) { return token == address(0) || token == usdc; }
    function getRoutedTokens() external view returns (address[] memory) { return routedTokens; }

    // ------------------------------------------------------------------ anyone
    /// @notice Pull the performance fees of `vaults` (they must have this contract as feeRecipient). A vault that
    ///         fails is skipped.
    function collect(address[] calldata vaults) external nonReentrant {
        for (uint256 i; i < vaults.length; i++) {
            (bool ok,) = vaults[i].call(abi.encodeCall(IFeeVault.claimFees, ()));
            emit Collected(vaults[i], ok);
        }
    }

    /// @notice Send everything held in HYPE (address(0)) or USDC to the stakers.
    function distribute(address token) external nonReentrant returns (uint256 amount) {
        if (!isPayout(token)) revert NotPayout();
        amount = _balOf(token);
        if (amount == 0) return 0;
        if (token == address(0)) {
            staking.notifyReward{value: amount}(token, amount);
        } else {
            _approve(token, amount);
            staking.notifyReward(token, amount);
        }
        emit Distributed(token, amount);
    }

    /// @notice Record the pool price of `tokenIn`'s route: the reference moves toward it by at most REF_STEP_BPS,
    ///         once per REF_INTERVAL.
    function poke(address tokenIn) external {
        Route storage r = routes[tokenIn];
        uint160 ref = r.refSqrtPriceX96;
        if (ref == 0) revert NoRoute();
        if (block.timestamp < uint256(r.refUpdatedAt) + REF_INTERVAL) revert TooSoon();
        uint160 pool = _poolPrice(r);
        uint8 agree = _within(ref, pool, BAND_BPS) ? (r.agree < type(uint8).max ? r.agree + 1 : r.agree) : 0;
        uint160 lo = _shift(ref, false, REF_STEP_BPS);
        uint160 hi = _shift(ref, true, REF_STEP_BPS);
        ref = pool < lo ? lo : pool > hi ? hi : pool;
        (r.refSqrtPriceX96, r.refUpdatedAt, r.agree) = (ref, uint64(block.timestamp), agree);
        emit ReferencePrice(tokenIn, ref, agree);
    }

    /// @notice Sell a fee token on its route: always min(balance, maxSwap); `amountIn` is ignored (kept for the ABI).
    ///         The output stays here for distribute() (or the next convert); the caller gets the tip.
    function convert(address tokenIn, uint256 amountIn, uint256 minOut)
        external nonReentrant returns (uint256 used, uint256 got)
    {
        Route storage rs = routes[tokenIn];
        Route memory r = rs;
        uint160 ref = r.refSqrtPriceX96;
        if (ref == 0) revert NoRoute();
        if (r.agree < MIN_AGREE) revert NotSettled();
        if (block.timestamp > uint256(r.refUpdatedAt) + MAX_REF_AGE) revert StaleReference();
        if (r.lastSwapAt != 0 && block.timestamp < uint256(r.lastSwapAt) + SWAP_INTERVAL) revert TooSoon();
        if (!_within(ref, _poolPrice(r), BAND_BPS)) revert PriceDeviation();
        // always the full slot (balance, capped at maxSwap): a caller can't burn the 30-minute slot on dust
        uint256 bal = _balOf(tokenIn);
        amountIn = bal < r.maxSwap ? bal : r.maxSwap;
        if (amountIn == 0) revert ZeroAmount();
        rs.lastSwapAt = uint64(block.timestamp);

        bool zeroForOne = tokenIn == r.currency0;
        address out = zeroForOne ? r.currency1 : r.currency0;
        PoolKey memory key = PoolKey(r.currency0, r.currency1, r.fee, r.tickSpacing, address(0));
        SwapParams memory sp = SwapParams(zeroForOne, -int256(amountIn), _shift(ref, !zeroForOne, IMPACT_BPS));
        _inUnlock = true;
        int256 delta = abi.decode(poolManager.unlock(abi.encode(key, sp)), (int256));
        _inUnlock = false;
        (int128 d0, int128 d1) = (int128(delta >> 128), int128(delta));
        (int128 dIn, int128 dOut) = zeroForOne ? (d0, d1) : (d1, d0);
        used = dIn < 0 ? uint256(uint128(-dIn)) : 0;
        got = dOut > 0 ? uint256(uint128(dOut)) : 0;
        if (got == 0 || got < minOut) revert Slippage();
        uint256 tip = got * tipBps / 10_000;
        if (tip > 0) _send(out, msg.sender, tip);
        emit Converted(tokenIn, out, used, got, tip);
    }

    // ------------------------------------------------------------------ v4
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager) || !_inUnlock) revert BadCallback();
        (PoolKey memory key, SwapParams memory sp) = abi.decode(data, (PoolKey, SwapParams));
        int256 delta = poolManager.swap(key, sp, "");
        _settleOne(key.currency0, int128(delta >> 128));
        _settleOne(key.currency1, int128(delta));
        return abi.encode(delta);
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
    /// @dev sqrt price moved by `bps` (in price terms) up or down
    function _shift(uint160 p, bool up, uint16 bps) internal pure returns (uint160) {
        uint256 x = uint256(bps) * 1e14;
        uint256 l = uint256(p) * _isqrt((up ? 1e18 + x : 1e18 - x) * 1e18) / 1e18;
        if (l <= TickMath.MIN_SQRT_PRICE) return TickMath.MIN_SQRT_PRICE + 1;
        if (l >= TickMath.MAX_SQRT_PRICE) return TickMath.MAX_SQRT_PRICE - 1;
        return uint160(l);
    }

    function _poolPrice(Route memory r) internal view returns (uint160 sqrtP) {
        (sqrtP,,,) = stateView.getSlot0(keccak256(abi.encode(PoolKey(r.currency0, r.currency1, r.fee, r.tickSpacing, address(0)))));
    }

    function _approve(address t, uint256 v) internal {
        (bool ok, bytes memory r) = t.call(abi.encodeWithSignature("approve(address,uint256)", address(staking), v));
        if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert TransferFailed();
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
}
